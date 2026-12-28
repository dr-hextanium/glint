import AppKit
import CryptoKit
import Testing
import UniformTypeIdentifiers
import os
@testable import QuickbarCore

private struct FixedKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

private func makeStore(in directory: TemporaryDirectory) throws -> ClipboardStore {
    try ClipboardStore(directory: directory.url, keys: FixedKeys(), now: { Date() })
}

/// A value that tests change while other threads read it.
private final class Shared<Value: Sendable>: Sendable {
    private let state: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { state = OSAllocatedUnfairLock(initialState: value) }
    var value: Value {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
    func change(_ body: @Sendable (inout Value) -> Void) { state.withLock { body(&$0) } }
}

/// The result of `condition`, once it is true or after `seconds`.
private func eventually(
    within seconds: Double = 10, isolation: isolated (any Actor)? = #isolation, _ condition: () -> Bool
) async -> Bool {
    let end = SuspendingClock.now + .seconds(seconds)
    while !condition(), SuspendingClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
}

extension PasteboardTests {
@MainActor @Suite struct ClipboardMonitorTests {
    private let directory: TemporaryDirectory
    private let pasteboard = TestPasteboard()
    private let store: ClipboardStore
    private let access = Shared(PasteboardAccess.allowed)
    private let app = Shared("test.app")

    init() throws {
        directory = try TemporaryDirectory()
        store = try makeStore(in: directory)
    }

    /// Runs on the thread that reads, before anything is read.
    private let beforeReading = Shared<(@Sendable () -> Void)?>(nil)

    private func start(
        on queue: DispatchQueue = .global(qos: .utility),
        _ change: (inout ClipboardMonitor.Timing) -> Void = { _ in }
    ) -> ClipboardMonitor {
        var timing = ClipboardMonitor.Timing(interval: 0.02, settle: 0.005)
        change(&timing)
        let monitor = ClipboardMonitor(
            store: store, pasteboard: pasteboard.board, timing: timing, access: { [access] in access.value },
            sourceApp: { [app] in app.value }, readingQueue: queue,
            beforeReading: { [beforeReading] in beforeReading.value?() },
            imageText: ImageTextFinder(
                store: store, queue: DispatchQueue(label: "test"), isLowPower: { false }, recognize: { _ in "found" }))
        monitor.start()
        return monitor
    }

    private var texts: [String] { store.search("", kind: nil).map(\.text) }

    /// Copies something else and waits for that, so everything before it has been handled.
    private func settle(_ text: String = "last") async -> Bool {
        pasteboard.copy(text)
        return await eventually { texts.first == text }
    }

    @Test func recordsWhatIsCopiedFromNowOn() async {
        pasteboard.copy("before")
        let monitor = start()
        pasteboard.copy("one")
        #expect(await eventually { texts == ["one"] })
        #expect(store.search("one", kind: nil).first?.sourceBundleID == "test.app")
        app.value = "other.app"
        pasteboard.copy("two")
        #expect(await eventually { texts == ["two", "one"] })
        #expect(store.search("two", kind: nil).first?.sourceBundleID == "other.app")
        // Nothing is recorded twice.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.search("", kind: nil).map(\.copyCount) == [1, 1])
        #expect(monitor.stop(within: 5))
    }

    @Test func markedAndIgnoredCopiesAreNotRecorded() async {
        let monitor = start()
        #expect(monitor.ignoredApps == ["com.apple.Passwords", "com.apple.Passwords.MenuBarExtra"])
        pasteboard.copy("secret", and: [.concealed: Data()])
        #expect(await settle("a"))
        app.value = "com.apple.Passwords"
        pasteboard.copy("secret")
        try? await Task.sleep(for: .milliseconds(200))
        app.value = "test.app"
        #expect(await settle("b"))
        #expect(texts == ["b", "a"])
        #expect(monitor.stop(within: 5))
    }

    @Test func ownChangeIsNotRecorded() async {
        let monitor = start()
        monitor.ignoreNextChange()
        pasteboard.copy("own")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await settle())
        #expect(texts == ["last"])
        #expect(monitor.stop(within: 5))
    }

    /// Both changes happen before the monitor looks again.
    @Test func copyRightAfterTheOwnChangeIsRecorded() async {
        let monitor = start()
        monitor.ignoreNextChange()
        pasteboard.copy("own")
        pasteboard.copy("theirs")
        #expect(await eventually { texts == ["theirs"] })
        #expect(monitor.stop(within: 5))
    }

    /// From the copy itself, before the monitor looks, until it is in the store.
    @Test func knowsWhileACopyIsNotRecordedYet() async {
        let monitor = start { $0.interval = 60 }
        #expect(!monitor.isRecording())
        pasteboard.copy("a")
        #expect(monitor.isRecording())
        #expect(await eventually { !monitor.isRecording() })
        #expect(texts == ["a"])
        monitor.ignoreNextChange()
        pasteboard.copy("own")
        #expect(!monitor.isRecording())
        #expect(monitor.stop(within: 5))
        pasteboard.copy("b")
        #expect(!monitor.isRecording())
    }

    @Test func ignoringExpires() async {
        let monitor = start { $0.ignoreFor = 0.05 }
        monitor.ignoreNextChange()
        try? await Task.sleep(for: .milliseconds(100))
        pasteboard.copy("theirs")
        #expect(await eventually { texts == ["theirs"] })
        #expect(monitor.stop(within: 5))
    }

    /// Clearing is what changes the count. The content can come later.
    @Test func contentThatComesLateIsRecorded() async {
        let monitor = start()
        pasteboard.board.clearContents()
        try? await Task.sleep(for: .milliseconds(200))
        pasteboard.board.setString("late", forType: .string)
        #expect(await eventually { texts == ["late"] })
        #expect(monitor.stop(within: 5))
    }

    @Test func withoutAccessNothingIsRead() async {
        access.value = .asksEveryTime
        let monitor = start()
        #expect(monitor.access == .asksEveryTime)
        let text = LazyData { $0.setString("a", forType: $1) }
        text.copy([.string], to: pasteboard.board)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(text.asked.isEmpty)
        access.value = .allowed
        #expect(monitor.access == .allowed)
        #expect(await settle())
        #expect(texts == ["last"])
        #expect(monitor.stop(within: 5))
    }

    /// Hangs in the reading thread. A provider in this process would block the pasteboard for all threads, which
    /// one in another process does not.
    @Test func recordsTheLatestAfterAnAppThatHangs() async {
        let monitor = start { $0.deadline = 0.1 }
        let hang = DispatchSemaphore(value: 0)
        let readings = Shared(0)
        beforeReading.value = {
            readings.change { $0 += 1 }
            hang.wait()
        }
        for number in 1...3 {
            pasteboard.copy("slow \(number)")
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(readings.value == 1)
        beforeReading.value = nil
        hang.signal()
        #expect(await eventually { texts == ["slow 3"] })
        #expect(await settle())
        #expect(texts == ["last", "slow 3"])
        #expect(monitor.stop(within: 5))
    }

    @Test func whatComesAfterTheDeadlineIsDropped() async {
        let monitor = start { $0.deadline = 0.05 }
        beforeReading.value = { Thread.sleep(forTimeInterval: 0.2) }
        pasteboard.copy("late")
        try? await Task.sleep(for: .milliseconds(400))
        beforeReading.value = nil
        #expect(await settle())
        #expect(texts == ["last"])
        #expect(monitor.stop(within: 5))
    }

    /// A busy Mac can take seconds to start the reading, which is not the copying app's fault.
    @Test func waitingForTheQueueIsNotLate() async {
        let queue = DispatchQueue(label: "test")
        let isBusy = DispatchSemaphore(value: 0)
        queue.async { isBusy.wait() }
        let monitor = start(on: queue) { $0.deadline = 0.5 }
        pasteboard.copy("a")
        try? await Task.sleep(for: .milliseconds(800))
        isBusy.signal()
        #expect(await eventually { texts == ["a"] })
        #expect(monitor.stop(within: 5))
    }

    /// Declaring the types changes the count, setting the data does not.
    @Test func declaredContentThatComesLateIsRecorded() async {
        let monitor = start()
        pasteboard.board.declareTypes([.string], owner: nil)
        try? await Task.sleep(for: .milliseconds(200))
        pasteboard.board.setString("late", forType: .string)
        #expect(await eventually { texts == ["late"] })
        #expect(monitor.stop(within: 5))
    }

    /// The content comes with the second reading, and its marker before the third.
    @Test func lateContentGetsTimeToBeMarked() async {
        let times = Shared<[SuspendingClock.Instant]>([])
        beforeReading.value = { [pasteboard] in
            times.change { $0.append(.now) }
            DispatchQueue.main.sync {
                if times.value.count == 2 { pasteboard.board.setString("secret", forType: .string) }
                if times.value.count == 3 { pasteboard.board.addTypes([.concealed], owner: nil) }
            }
        }
        let monitor = start { $0.settle = 0.1 }
        pasteboard.board.clearContents()
        #expect(await eventually { times.value.count == 3 })
        try? await Task.sleep(for: .milliseconds(200))
        #expect(texts.isEmpty)
        #expect(times.value.count == 3)
        if times.value.count == 3 { #expect(times.value[2] - times.value[1] >= .milliseconds(100)) }
        beforeReading.value = nil
        #expect(await settle())
        #expect(texts == ["last"])
        #expect(monitor.stop(within: 5))
    }

    /// Late content is read twice, and looked at once more after saving. Only the first two delay a paste.
    @Test func lateContentIsNotRecordedUntilItsSecondRead() async {
        let reads = Shared(0)
        beforeReading.value = { [pasteboard] in
            reads.change { $0 += 1 }
            if reads.value == 2 {
                DispatchQueue.main.sync { _ = pasteboard.board.setString("late", forType: .string) }
            }
        }
        let monitor = start {
            $0.settle = 0.1
            $0.recheck = 60
        }
        pasteboard.board.clearContents()
        // Whenever it says that nothing is left to record, the content is in the store.
        #expect(await eventually { !monitor.isRecording() })
        #expect(reads.value == 3)
        #expect(texts == ["late"])
        #expect(monitor.stop(within: 5))
    }

    @Test func contentMarkedAfterSavingIsDeleted() async {
        let monitor = start()
        pasteboard.copy("secret")
        #expect(await eventually { texts == ["secret"] })
        let count = pasteboard.board.changeCount
        pasteboard.board.addTypes([.concealed], owner: nil)
        #expect(pasteboard.board.changeCount == count)
        #expect(await eventually { texts.isEmpty })
        #expect(monitor.stop(within: 5))
    }

    /// Copying it again replaces the content that would have been looked at a second time.
    @Test func contentCopiedAgainAndThenMarkedIsDeleted() async {
        let monitor = start { $0.recheck = 0.8 }
        for count in 1...3 {
            pasteboard.copy("secret")
            #expect(await eventually { store.search("", kind: nil).first?.copyCount == count })
        }
        pasteboard.board.addTypes([.concealed], owner: nil)
        #expect(await eventually { texts.isEmpty })
        #expect(monitor.stop(within: 5))
    }

    /// By the time it is copied again, the item is one that existed before.
    @Test(arguments: [true, false]) func contentCopiedAgainLaterStays(withAnotherBetween: Bool) async {
        let monitor = start { $0.recheck = 0.2 }
        #expect(await settle("known"))
        if withAnotherBetween { #expect(await settle("other")) }
        try? await Task.sleep(for: .milliseconds(600))
        pasteboard.copy("known")
        #expect(await eventually { store.search("", kind: nil).first?.copyCount == 2 })
        pasteboard.board.addTypes([.concealed], owner: nil)
        try? await Task.sleep(for: .milliseconds(600))
        #expect(texts.first == "known")
        #expect(monitor.stop(within: 5))
    }

    @Test func whatWasThereBeforeAMarkedCopyStays() async {
        store.add(Capture(kind: .text, text: "known", richText: nil, imagePNG: nil, sourceBundleID: nil))
        let monitor = start { $0.recheck = 0.3 }
        pasteboard.copy("known")
        #expect(await eventually { store.search("", kind: nil).first?.copyCount == 2 })
        pasteboard.board.addTypes([.concealed], owner: nil)
        try? await Task.sleep(for: .milliseconds(600))
        #expect(texts == ["known"])
        #expect(monitor.stop(within: 5))
    }

    /// The marker belongs to the next copy, or there is none.
    @Test func unmarkedCopiesStayAfterTheSecondLook() async {
        let monitor = start { $0.recheck = 0.3 }
        #expect(await settle("a"))
        pasteboard.copy("secret", and: [.concealed: Data()])
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await settle("b"))
        try? await Task.sleep(for: .milliseconds(600))
        #expect(texts == ["b", "a"])
        #expect(monitor.stop(within: 5))
    }

    /// The content is the second app's by the time it is read, and that one is ignored.
    @Test func contentOfAnotherChangeIsNotRecorded() async {
        let monitor = start()
        beforeReading.value = { [pasteboard, app, beforeReading] in
            beforeReading.value = nil
            DispatchQueue.main.sync {
                app.value = "com.apple.Passwords"
                pasteboard.copy("secret")
            }
        }
        pasteboard.copy("old")
        try? await Task.sleep(for: .milliseconds(200))
        app.value = "test.app"
        #expect(await settle())
        #expect(texts == ["last"])
        #expect(monitor.stop(within: 5))
    }

    @Test func imagesGetTheirText() async {
        let monitor = start()
        pasteboard.copy([.tiff: encode([makeImage(30, 20)], as: .tiff)])
        #expect(await eventually { store.search("found", kind: .image).count == 1 })
        #expect(store.search("", kind: nil).first?.imageSize == CGSize(width: 30, height: 20))
        #expect(monitor.stop(within: 5))
    }

    @Test func stoppingSavesAndEndsIt() async throws {
        let monitor = start()
        #expect(await settle())
        #expect(monitor.stop(within: 5))
        let database = try Database(path: directory.path("clipboard.sqlite"))
        #expect(try database.rows("SELECT count(*) FROM clips", [])[0][0] == .integer(1))
        pasteboard.copy("more")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(texts == ["last"])
    }

    @Test func monitorGoesAway() async {
        weak let monitor = start()
        #expect(await eventually { monitor == nil })
    }
}
}

@Suite struct ImageTextFinderTests {
    private let directory: TemporaryDirectory
    private let store: ClipboardStore
    private let isLowPower = Shared(false)
    /// The width of each image that was looked at.
    private let seen = Shared<[Int]>([])

    init() throws {
        directory = try TemporaryDirectory()
        store = try makeStore(in: directory)
    }

    private func add(width: Int) {
        let png = encode([makeImage(width, 10)], as: .png)
        store.add(Capture(kind: .image, text: "", richText: nil, imagePNG: png, sourceBundleID: nil))
    }

    private func finder(
        startDelay: Double = 0, pause: Double = 0,
        // A busy Mac gives a background queue no time for many seconds.
        queue: DispatchQueue = DispatchQueue(label: "test", qos: .userInitiated),
        _ result: @escaping @Sendable (Int) throws -> String = { "w\($0)" }
    ) -> ImageTextFinder {
        ImageTextFinder(
            store: store, startDelay: startDelay, pause: pause, queue: queue,
            isLowPower: { [isLowPower] in isLowPower.value },
            recognize: { [seen] in
                let source = CGImageSourceCreateWithData($0 as CFData, nil)
                let width = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil)?.width } ?? 0
                seen.change { $0.append(width) }
                return try result(width)
            })
    }

    private var missing: Int { store.search("", kind: .image).filter { $0.imageText == nil }.count }

    @Test func imagesFromBeforeAreCaughtUpNewestFirst() async {
        for width in 1...3 { add(width: width) }
        store.add(Capture(kind: .text, text: "t", richText: nil, imagePNG: nil, sourceBundleID: nil))
        let finder = finder()
        finder.start()
        #expect(await eventually { missing == 0 })
        #expect(seen.value == [3, 2, 1])
        #expect(store.search("w2", kind: nil).count == 1)
        finder.stop()
    }

    @Test func oldImagesWaitButNewOnesDoNot() async {
        for width in 1...3 { add(width: width) }
        try? await Task.sleep(for: .milliseconds(10))
        // Blocked until both are there, or 4 could be looked at before 5 is added.
        let queue = DispatchQueue(label: "test", qos: .userInitiated)
        let isBusy = DispatchSemaphore(value: 0)
        queue.async { isBusy.wait() }
        let finder = finder(startDelay: 60, pause: 60, queue: queue)
        finder.start()
        add(width: 4)
        add(width: 5)
        isBusy.signal()
        finder.look()
        #expect(await eventually { seen.value.count == 2 })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(seen.value == [5, 4])
        finder.stop()
    }

    /// Its queue has a low priority, so it can get to work long after `start`.
    @Test func imageCopiedBeforeTheQueueRunsIsNew() async {
        let queue = DispatchQueue(label: "test")
        let isBusy = DispatchSemaphore(value: 0)
        queue.async { isBusy.wait() }
        let finder = finder(startDelay: 60, pause: 60, queue: queue)
        finder.start()
        try? await Task.sleep(for: .milliseconds(10))
        add(width: 1)
        try? await Task.sleep(for: .milliseconds(10))
        isBusy.signal()
        finder.look()
        #expect(await eventually(within: 2) { seen.value == [1] })
        finder.stop()
    }

    @Test func waitsForLowPowerModeToEnd() async {
        isLowPower.value = true
        add(width: 1)
        let finder = finder()
        finder.start()
        finder.look()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(seen.value.isEmpty)
        isLowPower.value = false
        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        #expect(await eventually { missing == 0 })
        finder.stop()
    }

    /// A failed one is tried again after the next launch, one without text never.
    @Test func eachImageIsLookedAtOnce() async {
        struct Failure: Error {}
        add(width: 1)
        add(width: 2)
        let finder = finder { if $0 == 1 { throw Failure() } else { "" } }
        finder.start()
        #expect(await eventually { seen.value.count == 2 })
        finder.look()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(seen.value == [2, 1])
        #expect(missing == 1)
        #expect(store.search("", kind: .image).first?.imageText == "")
        finder.stop()
    }

    @Test func savesTheTextItFinds() async throws {
        let png = encode([makeImage(3, 10)], as: .png)
        store.add(Capture(kind: .image, text: "", richText: nil, imagePNG: png, sourceBundleID: nil))
        let finder = ImageTextFinder(
            store: store, startDelay: 0, pause: 0, queue: DispatchQueue(label: "test", qos: .userInitiated),
            isLowPower: { false }, recognize: { $0 == png ? "Quarterly report" : "other" })
        finder.start()
        #expect(await eventually { missing == 0 })
        #expect(store.search("quarterly", kind: .image).map(\.imageText) == ["Quarterly report"])
        finder.stop()
    }

    /// Off by default, because Apple's text model fails to load now and then.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUICKBAR_REAL_TEXT"] == "1"))
    func findsRealText() throws {
        let context = try #require(CGContext(
            data: nil, width: 600, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 120))
        context.textPosition = CGPoint(x: 20, y: 40)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
            string: "Quarterly report", attributes: [.font: NSFont.systemFont(ofSize: 56)])), context)
        let png = encode([try #require(context.makeImage())], as: .png)
        #expect(try ImageTextFinder.recognizeText(in: png) == "Quarterly report")
    }
}
