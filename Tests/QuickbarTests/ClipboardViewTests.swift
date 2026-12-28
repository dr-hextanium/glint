import AppKit
import CryptoKit
import QuickbarCore
import Testing
@testable import Quickbar

private struct FixedKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

private final class Clock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

/// Notes from any thread.
private final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ note: String) { lock.withLock { all.append(note) } }
    var list: [String] { lock.withLock { all } }
}

private func date(_ day: Int, _ hour: Int, _ minute: Int, month: Int = 12, year: Int = 2026) -> Date {
    Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
}

private func png(width: Int = 40, height: Int = 20) -> Data {
    let image = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    return image.representation(using: .png, properties: [:])!
}

/// The view in a bar that never reaches the screen, over a store and a pasteboard of its own.
@MainActor private final class Fixture {
    let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-tests-\(UUID().uuidString)")
    let pasteboard = NSPasteboard.withUniqueName()
    let clock = Clock(date(26, 14, 5))
    let paste = PasteStub()
    let notes = Notes()
    let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    let store: ClipboardStore
    let page: ClipboardPage
    let bar: BarController
    var state: ClipboardState?
    var access = PasteboardAccess.allowed
    /// Whether a copy is still to be recorded.
    var isRecording: () -> Bool = { false }
    /// How many changes of the pasteboard were kept out of the history.
    var ignored = 0

    /// - Parameter answer: What the calculator answers. Without it, there is none.
    init(answer: (@Sendable (String) -> Answer?)? = nil) throws {
        store = try ClipboardStore(directory: folder, keys: FixedKeys(), now: { [clock] in clock.now })
        let (notes, folder) = (notes, folder)
        let system = ClipboardSystem(
            open: { urls, done in
                notes.add("open " + urls.map(\.absoluteString).joined(separator: " "))
                done(nil)
            },
            reveal: { notes.add("reveal " + $0.map(\.path).joined(separator: " ")) },
            openSettings: { notes.add("settings") },
            askForAccess: {
                notes.add(Thread.isMainThread ? "asked on the main thread" : "asked")
                return true
            },
            appName: { $0 == "com.apple.Safari" ? "Safari" : nil }, downloads: folder.appending(path: "Downloads"))
        weak var fixture: Fixture?
        let paster = Paster(
            pasteboard: pasteboard, system: paste.system, ignoreNextChange: { fixture?.ignored += 1 },
            hide: { fixture?.bar.panel.hide() })
        page = ClipboardPage(
            state: { fixture?.currentState ?? .starting }, paster: paster, system: system,
            isRecording: { fixture?.isRecording() ?? false }, now: { [clock] in clock.now })
        let calculator = answer.map { [page] in
            CalculatorSource(answer: $0, paste: { page.paste(text: $0) }, copy: { page.copy(text: $0) })
        }
        bar = BarController(
            sources: [ClipboardCommand(usage: usage) { fixture?.bar.openClipboard(returnsToBar: true) }], usage: usage,
            calculator: calculator, clipboard: page, panel: OffscreenPanel())
        bar.previousApp = NSRunningApplication.current
        fixture = self
        bar.reopen = { [unowned self] in show() }
        try FileManager.default.createDirectory(
            at: folder.appending(path: "Downloads"), withIntermediateDirectories: true)
    }

    private var currentState: ClipboardState { state ?? .on(store, access) }

    func show() {
        bar.willOpen()
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    /// As the hotkey does.
    func open() {
        bar.openClipboard(returnsToBar: false)
        show()
    }

    func cleanUp() {
        bar.panel.hide()
        store.flush()
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult func add(
        _ text: String, _ kind: ClipKind = .text, rich: Data? = nil, image: Data? = nil,
        source: String? = "com.apple.Safari", at date: Date? = nil
    ) throws -> ClipboardItem {
        clock.now = date ?? clock.now.addingTimeInterval(1)
        store.add(Capture(kind: kind, text: text, richText: rich, imagePNG: image, sourceBundleID: source))
        return try #require(store.search("", kind: nil).max { $0.id < $1.id })
    }

    func type(_ text: String) {
        bar.panel.input.stringValue = text
        bar.queryChanged(text)
    }

    func titles(_ item: ClipboardItem) -> [String] { page.clipActions(for: item).map(\.title) }

    func run(_ title: String, _ item: ClipboardItem) throws {
        try #require(page.clipActions(for: item).first { $0.title == title }).perform()
    }

    var selectedText: String? { page.selectedItem?.text }

    /// Waits for work in the background.
    func wait(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }
}

@MainActor @Suite(.serialized) struct ClipboardViewTests {
    private let fixture: Fixture
    private var bar: BarController { fixture.bar }
    private var page: ClipboardPage { fixture.page }

    init() throws { fixture = try Fixture() }

    private func enter(_ modifiers: NSEvent.ModifierFlags = []) throws { try bar.panel.press(36, "\r", modifiers) }
    private func escape() throws { try bar.panel.press(53, "\u{1B}") }

    // MARK: Details

    @Test func detailsOfText() async throws {
        defer { fixture.cleanUp() }
        try fixture.add("two words\n", at: date(24, 9, 12))
        try fixture.add("two words\n", at: date(25, 9, 12))
        let item = try fixture.add("two words\n", at: date(26, 14, 5))
        fixture.open()
        try await fixture.wait { page.details(for: item).first?.value == "Safari" }
        let details = page.details(for: item)
        #expect(details.map(\.label) == [
            "Source", "Type", "Characters", "Words", "Copied", "First copied", "Last copied",
        ])
        #expect(details.map(\.value) == [
            "Safari", "Text", "10", "2", "3 times", "Dec 24, 2026 at 09:12", "Today at 14:05",
        ])
    }

    @Test func datesAndCountsReadWell() throws {
        defer { fixture.cleanUp() }
        let item = try fixture.add("a", source: nil, at: date(25, 9, 12))
        fixture.clock.now = date(26, 14, 5)
        let details = page.details(for: item)
        #expect(details.first { $0.label == "Last copied" }?.value == "Yesterday at 09:12")
        #expect(details.first { $0.label == "Copied" }?.value == "1 time")
        #expect(details.first { $0.label == "Source" }?.value == "Unknown")
    }

    @Test func sourceIsTheIdentifierOfAnAppThatIsGone() async throws {
        defer { fixture.cleanUp() }
        let item = try fixture.add("a", source: "com.example.gone")
        fixture.open()
        #expect(page.details(for: item).first?.value == "com.example.gone")
    }

    @Test func detailsOfImages() throws {
        defer { fixture.cleanUp() }
        let id = try fixture.add("", .image, image: png()).id
        fixture.store.setImageText(id, "\n first line \n\nsecond " + String(repeating: "x", count: 5000))
        let item = try #require(fixture.store.search("", kind: nil).first)
        let details = page.details(for: item)
        #expect(details.map(\.label) == [
            "Source", "Type", "Dimensions", "Size", "Copied", "First copied", "Last copied", "Text in image",
        ])
        #expect(details[2].value == "40 × 20")
        #expect(details[3].value == item.byteCount.formatted(.byteCount(style: .file)))
        #expect(details[7].value.hasPrefix("first line second x"))
        #expect(details[7].value.count < 400)
    }

    /// ASCII is counted in another way than the rest, with the same result.
    @Test(arguments: [
        "", " ", "one", " one  two\n", "a\tb\u{B}c\u{C}d", "a\u{1C}b\u{1F}c", "one\r\ntwo\r\n", "one\rtwo", "caf\u{E9} au lait",
        "a\u{A0}b\u{2003}c", "\u{1F469}\u{200D}\u{1F680} up", "e\u{301} e",
    ])
    func countsAreThoseOfSwift(_ text: String) {
        let counted = ClipboardPage.count(text)
        #expect(counted.characters == text.count)
        #expect(counted.words == text.split(whereSeparator: \.isWhitespace).count)
    }

    @Test func longTextIsCountedInTheBackground() async throws {
        defer { fixture.cleanUp() }
        let item = try fixture.add(String(repeating: "ab ", count: 100_000))
        fixture.open()
        #expect(page.details(for: item)[2].value == "...")
        try await fixture.wait { page.details(for: item)[2].value == "300,000" }
        #expect(page.details(for: item)[3].value == "100,000")
    }

    // MARK: Actions

    @Test func actionsFitTheKind() throws {
        defer { fixture.cleanUp() }
        let end = ["Delete", "Delete All"]
        #expect(try fixture.titles(fixture.add("a")) == ["Paste", "Copy", "Paste as Plain Text", "Pin"] + end)
        #expect(try fixture.titles(fixture.add("#fff", .color)) == ["Paste", "Copy", "Paste as Plain Text", "Pin"] + end)
        #expect(try fixture.titles(fixture.add("https://a.b", .link))
            == ["Paste", "Copy", "Paste as Plain Text", "Pin", "Open"] + end)
        #expect(try fixture.titles(fixture.add("/a/b", .file))
            == ["Paste", "Copy", "Paste as Plain Text", "Pin", "Open", "Show in Finder"] + end)
        let image = try fixture.add("", .image, image: png())
        #expect(fixture.titles(image) == ["Paste", "Copy", "Pin", "Save as File"] + end)
        fixture.store.setPinned(image.id, true)
        #expect(fixture.titles(try #require(fixture.store.search("", kind: nil).first))[2] == "Unpin")
    }

    @Test func actionsHaveTheirShortcuts() throws {
        defer { fixture.cleanUp() }
        let actions = page.clipActions(for: try fixture.add("https://a.b", .link))
        #expect(actions.map(\.shortcut) == [
            Shortcut(key: "\r", modifiers: []), Shortcut(key: "\r", modifiers: .command),
            Shortcut(key: "\r", modifiers: .shift), Shortcut(key: ".", modifiers: .command), nil,
            Shortcut(key: "x", modifiers: .control), nil,
        ])
        #expect(actions.filter { $0.confirm != nil }.map(\.title) == ["Delete All"])
        #expect(actions.last?.confirm == "Delete all unpinned items? Older copies set aside are removed too.")
        for action in actions {
            #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil, "\(action.symbol)")
        }
    }

    // MARK: Pasting

    @Test func textIsPastedWithItsFormatInOneChange() throws {
        defer { fixture.cleanUp() }
        let rtf = Data(#"{\rtf1 a}"#.utf8)
        let item = try fixture.add("a", rich: rtf)
        let before = fixture.pasteboard.changeCount
        try fixture.run("Paste", item)
        #expect(fixture.pasteboard.changeCount == before + 1)
        #expect(fixture.pasteboard.string(forType: .string) == "a")
        #expect(fixture.pasteboard.data(forType: .rtf) == rtf)
        #expect(fixture.pasteboard.data(forType: .html) == nil)
        #expect(fixture.paste.notes == ["press"])

        let html = Data("<b>b</b>".utf8)
        try fixture.run("Copy", fixture.add("b", rich: html))
        #expect(fixture.pasteboard.data(forType: .html) == html)
        #expect(fixture.pasteboard.data(forType: .rtf) == nil)
        #expect(fixture.paste.notes == ["press"])
    }

    @Test func plainTextHasNoFormat() throws {
        defer { fixture.cleanUp() }
        try fixture.run("Paste as Plain Text", fixture.add("a", rich: Data(#"{\rtf1 a}"#.utf8)))
        #expect(fixture.pasteboard.types?.contains(.rtf) == false)
        #expect(fixture.pasteboard.string(forType: .string) == "a")
        #expect(fixture.paste.notes == ["press"])
    }

    @Test func filesAreFilesAndImagesArePNG() async throws {
        defer { fixture.cleanUp() }
        let before = fixture.pasteboard.changeCount
        try fixture.run("Paste", fixture.add("/nowhere/a b.txt\n/nowhere/c.txt", .file))
        #expect(fixture.pasteboard.changeCount == before + 1)
        let urls = fixture.pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(urls?.map(\.path) == ["/nowhere/a b.txt", "/nowhere/c.txt"])

        let image = png()
        try fixture.run("Paste", fixture.add("", .image, image: image))
        try await fixture.wait { fixture.paste.notes.count == 2 }
        #expect(fixture.pasteboard.changeCount == before + 2)
        #expect(fixture.pasteboard.data(forType: .png) == image)
    }

    @Test func enterPastesTheLastCopyAndCloses() throws {
        defer { fixture.cleanUp() }
        let pinned = try fixture.add("pinned")
        fixture.store.setPinned(pinned.id, true)
        try fixture.add("older")
        try fixture.add("newest")
        fixture.open()
        #expect(fixture.selectedText == "newest")
        try enter()
        #expect(!bar.panel.isVisible)
        #expect(fixture.pasteboard.string(forType: .string) == "newest")
        #expect(fixture.paste.notes == ["press"])
        // What was searched and pasted must not end up in the usage database, which is not encrypted.
        #expect(fixture.usage.score(id: "clip:\(pinned.id + 2)") == 0)
    }

    @Test func shiftEnterPastesPlainTextAndCommandEnterCopies() throws {
        defer { fixture.cleanUp() }
        try fixture.add("a", rich: Data(#"{\rtf1 a}"#.utf8))
        fixture.open()
        try enter(.shift)
        #expect(fixture.pasteboard.types?.contains(.rtf) == false)
        #expect(fixture.paste.notes == ["press"])
        #expect(!bar.panel.isVisible)
        fixture.open()
        try enter(.command)
        #expect(fixture.pasteboard.types?.contains(.rtf) == true)
        #expect(fixture.paste.notes == ["press"])
        #expect(!bar.panel.isVisible)
    }

    @Test func aFailedPasteIsSaidInTheBar() throws {
        defer { fixture.cleanUp() }
        try fixture.add("a")
        fixture.paste.isTrusted = false
        fixture.open()
        try enter()
        // macOS asks now, and the bar would cover that.
        #expect(fixture.paste.notes == ["ask"])
        #expect(!bar.panel.isVisible)
        // Whatever part of the bar opens next says it, once.
        let message = "Copied. Turn on Accessibility for Quickbar to paste."
        fixture.show()
        #expect(bar.message == message)
        bar.panel.hide()
        fixture.open()
        #expect(bar.message == nil)
        try enter()
        #expect(bar.panel.isVisible)
        #expect(bar.message == message)
        #expect(fixture.pasteboard.string(forType: .string) == "a")
    }

    @Test func enterPastesAPinnedItemThatWasCopiedLast() throws {
        defer { fixture.cleanUp() }
        for text in ["also pinned", "pinned"] {
            fixture.store.setPinned(try fixture.add(text).id, true)
        }
        try fixture.add("other")
        try fixture.add("pinned")
        fixture.open()
        #expect(fixture.selectedText == "pinned")
        try enter()
        #expect(fixture.pasteboard.string(forType: .string) == "pinned")
    }

    // MARK: A copy that is not recorded yet

    @Test func theNewestIsSelectedUntilTheOwnerChooses() async throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        fixture.open()
        try fixture.add("new")
        bar.refresh()
        #expect(fixture.selectedText == "new")
        // The panel is about the item it was opened for.
        try bar.panel.press(40, "k", .command)
        try fixture.add("newer")
        bar.refresh()
        #expect(bar.actions.isOpen)
        #expect(fixture.selectedText == "new")
        try escape()

        fixture.type("n")
        fixture.type("ne")
        bar.move(1)
        try fixture.add("newest")
        bar.refresh()
        #expect(fixture.selectedText == "new")
    }

    @Test func enterTakesACopyRecordedSinceTheLastLook() throws {
        defer { fixture.cleanUp() }
        try fixture.add("old")
        fixture.open()
        try fixture.add("new")
        try enter()
        #expect(fixture.pasteboard.string(forType: .string) == "new")
        fixture.open()
        bar.move(1)
        try fixture.add("newer")
        try enter()
        #expect(fixture.pasteboard.string(forType: .string) == "old")
    }

    @Test(arguments: [NSEvent.ModifierFlags(), .shift, .command].map(\.rawValue))
    func enterWaitsForACopyThatIsBeingRecorded(_ modifiers: UInt) async throws {
        defer { fixture.cleanUp() }
        let modifiers = NSEvent.ModifierFlags(rawValue: modifiers)
        var isRecording = true
        fixture.isRecording = { isRecording }
        // Nothing is selected yet.
        fixture.open()
        let before = fixture.pasteboard.changeCount
        try enter(modifiers)
        try enter(modifiers)
        #expect(bar.panel.isVisible)
        #expect(fixture.pasteboard.changeCount == before)
        try fixture.add("new")
        isRecording = false
        try await fixture.wait { !bar.panel.isVisible }
        #expect(fixture.pasteboard.string(forType: .string) == "new")
        #expect(fixture.pasteboard.changeCount == before + 1)
        #expect(fixture.paste.notes == (modifiers == .command ? [] : ["press"]))
    }

    /// The item before the last copy is not what was meant.
    @Test func enterWaitsHalfASecondAndThenPastesNothing() async throws {
        defer { fixture.cleanUp() }
        try fixture.add("old")
        var isRecording = true
        fixture.isRecording = { isRecording }
        fixture.open()
        let before = fixture.pasteboard.changeCount
        for _ in 1...2 {
            bar.showError("")
            let start = ContinuousClock.now
            try enter()
            try await fixture.wait { bar.message == "Still reading the last copy. Try again." }
            #expect(ContinuousClock.now - start >= .milliseconds(450))
            #expect(bar.panel.isVisible)
            #expect(fixture.pasteboard.changeCount == before)
            #expect(fixture.paste.notes.isEmpty)
        }
        try fixture.add("new")
        isRecording = false
        try enter()
        try await fixture.wait { !bar.panel.isVisible }
        #expect(fixture.pasteboard.string(forType: .string) == "new")
        #expect(bar.message == nil)
    }

    @Test func goingOnWhileWaitingPastesNothing() async throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        var isRecording = true
        fixture.isRecording = { isRecording }
        let before = fixture.pasteboard.changeCount
        for goOn in [{ fixture.type("b") }, { bar.move(1) }, { bar.panel.hide() }] {
            isRecording = true
            fixture.open()
            try enter()
            goOn()
            isRecording = false
            try await Task.sleep(for: .milliseconds(60))
            #expect(fixture.pasteboard.changeCount == before)
            bar.panel.hide()
        }
    }

    // MARK: Opening and closing

    @Test func opensFromTheBarAndGoesBack() throws {
        defer { fixture.cleanUp() }
        try fixture.add("apple")
        fixture.show()
        for query in ["clipboard history", "clipboard"] {
            fixture.type(query)
            #expect(bar.items.map(\.title) == ["Clipboard History"])
            #expect(bar.items.first?.kind == "Command")
        }
        try enter()
        #expect(bar.isInClipboard)
        #expect(bar.panel.isVisible)
        #expect(bar.panel.input.stringValue.isEmpty)
        #expect(bar.panel.input.placeholderString == "Search clipboard...")
        #expect(!page.view.isHidden && bar.list.isHidden)
        #expect(fixture.usage.score(id: "command:clipboard-history") > 0)

        fixture.type("app")
        try escape()
        #expect(bar.isInClipboard)
        #expect(bar.panel.input.stringValue.isEmpty)
        #expect(fixture.selectedText == "apple")
        try escape()
        #expect(!bar.isInClipboard)
        #expect(bar.panel.isVisible)
        #expect(bar.panel.input.placeholderString == "Search...")
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
        try escape()
        #expect(!bar.panel.isVisible)
    }

    @Test func answersArePastedAndCopiedLikeEmoji() async throws {
        let fixture = try Fixture { Answer(display: "1,\($0)", plain: "1\($0)", readAs: $0, note: nil) }
        defer {
            fixture.cleanUp()
            self.fixture.cleanUp()
        }
        for (modifiers, notes) in [(NSEvent.ModifierFlags(), []), (.command, ["press"])] {
            fixture.pasteboard.clearContents()
            fixture.show()
            fixture.type("500")
            try await fixture.wait { fixture.bar.items.first?.answer != nil }
            let ignored = fixture.ignored
            try fixture.bar.panel.press(36, "\r", modifiers)
            #expect(fixture.pasteboard.string(forType: .string) == "1,500")
            #expect(fixture.ignored == ignored + 1)
            #expect(fixture.paste.notes == notes)
            #expect(!fixture.bar.panel.isVisible)
        }
    }

    /// The answer was asked for in the bar, and arrives when the history is open.
    @Test func aLateAnswerLeavesTheHistoryAlone() async throws {
        let gate = DispatchSemaphore(value: 0)
        let fixture = try Fixture {
            gate.wait()
            return Answer(display: $0, plain: $0, readAs: $0, note: nil)
        }
        defer {
            fixture.cleanUp()
            self.fixture.cleanUp()
        }
        let item = try fixture.add("apple")
        fixture.show()
        fixture.type("5")
        // Waits for the answer.
        fixture.bar.runSelected()
        fixture.bar.openClipboard(returnsToBar: true)
        fixture.type("7")
        fixture.type("")
        gate.signal()
        try await Task.sleep(for: .milliseconds(200))
        #expect(fixture.bar.isInClipboard && fixture.bar.panel.isVisible)
        #expect(fixture.bar.selectedItem?.answer == nil)
        #expect(fixture.selectedText == item.text)
        #expect(fixture.pasteboard.string(forType: .string) == nil)
        fixture.bar.runSelected()
        #expect(fixture.pasteboard.string(forType: .string) == "apple")
        #expect(fixture.bar.items.isEmpty)
    }

    @Test func fromTheHotkeyEscapeCloses() throws {
        defer { fixture.cleanUp() }
        try fixture.add("a")
        fixture.open()
        #expect(bar.panel.frame.height == BarPanel.inputHeight + ClipboardView.height)
        try escape()
        #expect(!bar.panel.isVisible)
        #expect(!bar.isInClipboard)
        // The next opening of the bar is the usual one.
        fixture.show()
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
    }

    // MARK: The list

    @Test func itemsAreGroupedByDay() throws {
        defer { fixture.cleanUp() }
        try fixture.add("old", at: date(3, 12, 0, month: 1, year: 2025))
        try fixture.add("before", at: date(24, 23, 59))
        try fixture.add("yesterday", at: date(25, 0, 0))
        let pinned = try fixture.add("pinned", at: date(25, 1, 0))
        try fixture.add("today", at: date(26, 0, 0))
        fixture.store.setPinned(pinned.id, true)
        fixture.clock.now = date(26, 14, 5)
        fixture.open()
        #expect(page.rowTitles == [
            "Pinned", "pinned", "Today", "today", "Yesterday", "yesterday", "December 24", "before",
            "January 3, 2025", "old",
        ])
        #expect(fixture.selectedText == "today")
        bar.move(1)
        #expect(fixture.selectedText == "yesterday")
        for _ in 0..<9 { bar.move(-1) }
        #expect(fixture.selectedText == "pinned")
    }

    @Test func titlesFitTheKind() throws {
        defer { fixture.cleanUp() }
        try fixture.add("\n\n  first\nsecond")
        try fixture.add("", .image, image: png())
        try fixture.add("https://github.com/a", .link)
        try fixture.add("/nowhere/notes.txt", .file)
        try fixture.add("/nowhere/a\n/nowhere/b", .file)
        try fixture.add("#fff", .color)
        fixture.open()
        #expect(page.rowTitles.dropFirst() == [
            "#fff", "a and 1 more", "notes.txt", "github.com/a", "Image 40 × 20", "first second",
        ])
    }

    @Test func searchFiltersAndKeepsTheHistoryPrivate() throws {
        defer { fixture.cleanUp() }
        try fixture.add("apple")
        try fixture.add("pear")
        fixture.open()
        fixture.type("APP")
        #expect(page.items.map(\.text) == ["apple"])
        fixture.type("zzz")
        #expect(page.items.isEmpty)
        #expect(page.view.note == "No matches.")
        #expect(bar.selectedItem == nil)
        // Not the emoji.
        fixture.type(":")
        #expect(!bar.list.showsGrid)
    }

    @Test func typeFilterOpensWithCommandP() throws {
        defer { fixture.cleanUp() }
        try fixture.add("https://a.b", .link)
        try fixture.add("text")
        fixture.open()
        try bar.panel.press(35, "p", .command)
        #expect(bar.actions.visible.map(\.title) == ["All types", "Text", "Links", "Images", "Files", "Colors"])
        #expect(bar.actions.frame.maxY <= bar.panel.frame.height - BarPanel.inputHeight)
        bar.actions.move(2)
        bar.actions.runSelected()
        #expect(!bar.actions.isOpen)
        #expect(page.items.map(\.text) == ["https://a.b"])
        #expect(fixture.selectedText == "https://a.b")
        #expect(page.view.filter.title.hasPrefix("Links"))
        // Every opening starts with all of them.
        try escape()
        fixture.open()
        #expect(page.items.count == 2)
    }

    @Test func pinAndDeleteKeepTheViewOpen() throws {
        defer { fixture.cleanUp() }
        for text in ["c", "b", "a"] { try fixture.add(text) }
        fixture.open()
        bar.move(1)
        try bar.panel.press(47, ".", .command)
        #expect(page.items.map(\.text) == ["b", "a", "c"])
        #expect(fixture.selectedText == "b")
        try bar.panel.press(7, "x", .control)
        #expect(page.items.map(\.text) == ["a", "c"])
        #expect(fixture.selectedText == "a")
        #expect(bar.panel.isVisible)
    }

    @Test func deleteAllAsksAndKeepsPinnedItems() async throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        fixture.store.setPinned(1, true)
        fixture.open()
        try bar.panel.press(40, "k", .command)
        bar.actions.filter("delete all")
        bar.actions.runSelected()
        #expect(bar.actions.isConfirming)
        #expect(page.items.count == 2)
        // The question must be readable to its end.
        let question = try #require(bar.actions.visible.first?.confirm)
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let width = (question as NSString).size(withAttributes: [.font: font]).width
        #expect(bar.actions.frame.width >= width + 62)
        #expect(bar.actions.frame.maxX <= BarPanel.width)
        bar.actions.runSelected()
        try await fixture.wait { page.items.map(\.text) == ["b"] }
        #expect(bar.message == nil)
    }

    // MARK: Effects outside

    @Test func opensAndShowsFiles() async throws {
        defer { fixture.cleanUp() }
        try fixture.run("Open", fixture.add("https://a.b/c", .link))
        let there = fixture.folder.path
        let file = try fixture.add("\(there)\n/nowhere/x", .file)
        try fixture.run("Open", file)
        try await fixture.wait { fixture.notes.list.count == 2 }
        try fixture.run("Show in Finder", file)
        try await fixture.wait { fixture.notes.list.count == 3 }
        let url = URL(filePath: there)
        #expect(fixture.notes.list == ["open https://a.b/c", "open \(url.absoluteString)", "reveal \(there)"])
        try fixture.run("Open", fixture.add("/nowhere/x", .file))
        try await fixture.wait { bar.message == "Could not find the file." }
        #expect(fixture.notes.list.count == 3)
    }

    /// Any other kind of link could make an app do something.
    @Test func onlyWebLinksOpen() throws {
        defer { fixture.cleanUp() }
        fixture.show()
        for text in ["file:///etc/hosts", "tel:123", "x-other://a", "a.b"] {
            let item = try fixture.add(text, .link)
            bar.queryChanged("")
            try fixture.run("Open", item)
            #expect(bar.message == "Could not open the link.")
        }
        #expect(fixture.notes.list.isEmpty)
        try fixture.run("Open", fixture.add("HTTPS://a.b/", .link))
        #expect(fixture.notes.list.count == 1)
    }

    @Test func savingNeverOverwrites() async throws {
        defer { fixture.cleanUp() }
        let image = png()
        let item = try fixture.add("", .image, image: image)
        fixture.open()
        fixture.clock.now = date(26, 14, 5)
        let downloads = fixture.folder.appending(path: "Downloads")
        for name in ["Clipboard 2026-12-26 at 14.05.00.png", "Clipboard 2026-12-26 at 14.05.00 2.png"] {
            try fixture.run("Save as File", item)
            try await fixture.wait { bar.message == "Saved to Downloads as \(name)." }
            #expect(try Data(contentsOf: downloads.appending(path: name)) == image)
        }
        try FileManager.default.removeItem(at: downloads)
        try fixture.run("Save as File", item)
        try await fixture.wait { bar.message == "Could not save the image." }
    }

    // MARK: States

    @Test func emptyAndClosedHistoriesSaySo() throws {
        defer { fixture.cleanUp() }
        fixture.open()
        #expect(page.view.note == "Nothing copied yet.")
        try enter()
        #expect(bar.panel.isVisible)

        for (error, reason) in [
            (ClipboardStoreError.inUse as any Error, "Another copy of Quickbar is using it."),
            (
                KeychainKeyProvider.Failure(status: errSecAuthFailed),
                "macOS did not give Quickbar its key from the Keychain."
            ),
            (CocoaError(.fileReadUnknown), "It could not be opened."),
        ] {
            fixture.state = .off(error)
            bar.refresh()
            #expect(page.view.note == "Clipboard history is off. \(reason)")
        }
        fixture.state = .starting
        bar.refresh()
        #expect(page.view.note == "Clipboard history is starting...")
    }

    @Test func offersToAllowAccess() async throws {
        defer { fixture.cleanUp() }
        fixture.access = .notAskedYet
        fixture.open()
        #expect(page.rowTitles.last == "Allow clipboard access")
        #expect(page.view.previewText?.contains("does not let Quickbar read the clipboard") == true)
        try enter()
        try await fixture.wait { fixture.notes.list == ["asked"] }
        #expect(!bar.panel.isVisible)

        try fixture.add("a")
        fixture.access = .denied
        fixture.open()
        #expect(fixture.selectedText == "a")
        bar.move(-1)
        try enter()
        #expect(fixture.notes.list == ["asked", "settings"])
    }

    @Test func aResetIsSaidOnce() async throws {
        defer { fixture.cleanUp() }
        try fixture.add("a")
        // With another key, the history cannot be read.
        let folder = fixture.folder.appending(path: "reset")
        do {
            let first = try ClipboardStore(directory: folder, keys: FixedKeys(), now: { Date() })
            first.add(Capture(kind: .text, text: "x", richText: nil, imagePNG: nil, sourceBundleID: nil))
            first.flush()
        }
        let second = try ClipboardStore(directory: folder, keys: FixedKeys(), now: { Date() })
        #expect(second.historyWasReset)
        fixture.state = .on(second, .allowed)
        fixture.open()
        #expect(bar.message
            == "Clipboard history could not be read and was started over. The old copy is kept for 7 days.")
        bar.panel.hide()
        fixture.open()
        #expect(bar.message == nil)
    }

    // MARK: Following the store

    @Test func followsTheStoreAndKeepsTheSelection() async throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        fixture.open()
        bar.move(1)
        #expect(fixture.selectedText == "b")
        try fixture.add("new")
        try await fixture.wait { page.items.count == 3 }
        #expect(fixture.selectedText == "b")
        #expect(page.rowTitles == ["Today", "new", "a", "b"])
    }

    @Test func loadsPicturesInTheBackground() async throws {
        defer { fixture.cleanUp() }
        try fixture.add("", .image, image: png(width: 3000, height: 1000))
        fixture.open()
        #expect(page.view.image == nil)
        try await fixture.wait { page.view.image != nil && page.thumbnailCount == 1 }
        let image = try #require(page.view.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(image.width == ClipboardPage.previewPixels)
    }

    @Test func previewIsPlainAndCut() async throws {
        defer { fixture.cleanUp() }
        try fixture.add(String(repeating: "x", count: 30_000), rich: Data("<img src='https://a.b'>".utf8))
        fixture.open()
        try await fixture.wait { page.view.previewText?.count { $0 == "x" } == 20_000 }
    }

    @Test func longTextIsShownInPartsAndPastedWhole() async throws {
        defer { fixture.cleanUp() }
        let long = String(repeating: "word and ", count: 2000)
        try fixture.add("short")
        try fixture.add(long)
        fixture.open()
        let first = try #require(page.view.previewText)
        #expect(first.count < 3000)
        #expect(long.hasPrefix(first.replacing("\n", with: "")))
        // The rest of it must not end up below another item.
        bar.move(1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(page.view.previewText == "short")
        bar.move(-1)
        try await fixture.wait { page.view.previewText?.replacing("\n", with: "") == long }
        // A look at the store must not start over.
        bar.refresh()
        let shown = try #require(page.view.previewText)
        #expect(shown.replacing("\n", with: "") == long)
        #expect(shown.split(separator: "\n").allSatisfy { $0.utf16.count <= 500 })
        try enter()
        #expect(fixture.pasteboard.string(forType: .string) == long)
    }

    @Test func longLinesAreBrokenForThePreview() {
        defer { fixture.cleanUp() }
        func broken(_ text: String, parts: Int = 1) -> [Int] {
            var breaker = LineBreaker()
            var (result, rest) = ("", Substring(text))
            while !rest.isEmpty {
                let part = rest.prefix(max(1, text.count / parts))
                result += breaker.add(part)
                rest = rest.dropFirst(part.count)
            }
            return result.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(\.utf16.count)
        }
        #expect(broken("") == [0])
        #expect(broken("a\n\nb\r\n") == [1, 0, 1, 0])
        let line = String(repeating: "x", count: 500)
        #expect(broken(line) == [500])
        // A break of its own right there needs no second one.
        #expect(broken(line + "\n" + line) == [500, 500])
        for parts in [1, 7, 400] { #expect(broken(line + line + "x", parts: parts) == [500, 500, 1]) }
        // Between words if there are any, and never inside an emoji.
        #expect(broken(String(repeating: "x", count: 450) + " " + line) == [451, 500])
        #expect(broken(String(repeating: "👨‍👩‍👧‍👦", count: 50)) == [495, 55])
    }

    // MARK: What was deleted or closed

    @Test func closingForgetsWhatWasShown() async throws {
        defer { fixture.cleanUp() }
        try fixture.add("", .image, image: png())
        try fixture.add("#ff0000", .color)
        try fixture.add("secret")
        fixture.open()
        try await fixture.wait { page.thumbnailCount == 1 }
        bar.panel.displayIfNeeded()
        #expect(fixture.shownTexts.contains { $0.contains("secret") })
        bar.panel.hide()
        #expect(page.items.isEmpty)
        #expect(page.rowTitles.isEmpty)
        #expect(page.selectedItem == nil)
        #expect(page.thumbnailCount == 0)
        #expect(page.view.heldText.isEmpty)
        #expect(fixture.shownTexts.allSatisfy { !$0.contains("secret") && !$0.contains("ff0000") })
    }

    @Test func deletingClearsThePreviewAndTheThumbnail() async throws {
        defer { fixture.cleanUp() }
        let text = try fixture.add("secret")
        let image = try fixture.add("", .image, image: png())
        fixture.open()
        try await fixture.wait { page.thumbnailCount == 1 && page.view.image != nil }
        fixture.store.delete(image.id)
        bar.refresh()
        #expect(page.thumbnailCount == 0)
        #expect(page.view.heldImage == nil)
        #expect(page.view.previewText == "secret")
        fixture.store.delete(text.id)
        bar.refresh()
        #expect(page.view.heldText.isEmpty)
        #expect(fixture.shownTexts.allSatisfy { !$0.contains("secret") })
    }

    @Test func clicksSelectAndDoubleClicksPaste() throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        fixture.open()
        let table = page.view.table
        // The title of the group is no item.
        table.onDoubleClick(0)
        #expect(bar.panel.isVisible)
        table.onClick(2)
        #expect(fixture.selectedText == "b")
        #expect(bar.panel.isVisible)
        table.onDoubleClick(2)
        #expect(fixture.pasteboard.string(forType: .string) == "b")
        #expect(!bar.panel.isVisible)
    }

    @Test func filterPanelBlocksTheShortcutsOfTheItem() throws {
        defer { fixture.cleanUp() }
        for text in ["b", "a"] { try fixture.add(text) }
        fixture.open()
        try bar.panel.press(35, "p", .command)
        try bar.panel.press(7, "x", .control)
        #expect(page.items.count == 2)
        // Closes only the panel.
        try escape()
        #expect(!bar.actions.isOpen)
        #expect(bar.isInClipboard)
        try bar.panel.press(35, "p", .command)
        try bar.panel.press(35, "p", .command)
        #expect(!bar.actions.isOpen)
    }

    @Test func colorsAreRead() {
        defer { fixture.cleanUp() }
        #expect(ClipboardPage.color("#fff") == NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        #expect(ClipboardPage.color("#FF000080")?.alphaComponent == 128.0 / 255)
        for text in ["", "#", "#ff", "#ggg", "#12345"] { #expect(ClipboardPage.color(text) == nil) }
    }

    /// Not the real budget: nothing reaches the screen, and tests are not optimized unless run with `-c release`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUICKBAR_TIMING"] != nil))
    func offscreenTimings() throws {
        defer { fixture.cleanUp() }
        for index in 0..<5000 {
            try fixture.addFast("Item \(index) with some words, number \(index % 97)", at: index)
        }
        fixture.store.flush()
        fixture.open()
        bar.panel.hide()
        func measure(_ name: String, _ count: Int, _ body: (Int) -> Void, after: () -> Void = {}) {
            var samples: [Double] = []
            for index in 0..<count {
                let start = ContinuousClock.now
                body(index)
                bar.panel.displayIfNeeded()
                CATransaction.flush()
                samples.append((ContinuousClock.now - start) / .milliseconds(1))
                after()
            }
            print("offscreen \(name): p95 \(Bench.p95(samples)) ms, max \(samples.max()!) ms")
        }
        measure("opening", 100, { _ in fixture.open() }, after: { bar.panel.hide() })
        fixture.open()
        let queries = ["i", "it", "item", "item 1", "w", "number 9", "zzz", ""]
        measure("filtering", 200) { bar.queryChanged(queries[$0 % queries.count]) }
        measure("moving", 200) { _ in bar.move(1) }

        // One long line is the slowest text to lay out.
        let json = #"{"id": 1234, "name": "json", "tags": ["a", "b"]}, "#
        for (name, start) in [("JSON", json), ("unspaced", "xyz0"), ("short lines", "a short line of text\n")] {
            let long = Bench.longLine(of: start)
            try fixture.addFast("newer than the long one", at: 5000)
            try fixture.addFast(long, at: 5001)
            bar.panel.hide()
            measure("opening, \(name)", 50, { _ in fixture.open() }, after: { bar.panel.hide() })
            fixture.open()
            let queries = [String(start.prefix(4)), "newer than"]
            measure("filtering, \(name)", 100) { bar.queryChanged(queries[$0 % 2]) }
            bar.queryChanged("")
            measure("moving, \(name)", 100) { bar.move($0 % 2 == 0 ? 1 : -1) }
        }
    }
}

private extension Fixture {
    func addFast(_ text: String, at index: Int) throws {
        clock.now = date(26, 14, 5).addingTimeInterval(Double(index - 5000) * 600)
        store.add(Capture(kind: .text, text: text, richText: nil, imagePNG: nil, sourceBundleID: "com.apple.Safari"))
    }
}

private extension Fixture {
    /// Everything the view holds as text, also where it is hidden.
    var shownTexts: [String] {
        func texts(_ view: NSView) -> [String] {
            var found = [view.accessibilityLabel() ?? ""]
            if let field = view as? NSTextField { found.append(field.stringValue) }
            if let text = view as? TextPreview { found.append(text.text) }
            return found + view.subviews.flatMap(texts)
        }
        return texts(page.view)
    }
}
