import AppKit
import Carbon.HIToolbox
import CryptoKit
import QuickbarCore
import os

/// Never the Keychain, which holds the key of the real history.
private struct BenchKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

/// `Quickbar --bench [folder]` checks the speed budgets. It needs the real screen and takes the keyboard while it runs.
@MainActor enum Bench {
    /// 0 when every budget is met, 1 when any is missed.
    static func run(_ arguments: [String]) -> Int32 {
        let base = folder(in: arguments)
        guard let fixtures = fixtures(in: base) else {
            print("FAIL, there is no \(fixtureNames.joined(separator: " and ")) for the benchmark in \(base.path). "
                + "Run it from Quickbar's source folder, or give that folder: Quickbar --bench FOLDER")
            return 1
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-bench-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let delegate = makeDelegate(folder: folder, pasteboard: pasteboard, fixtures: fixtures)
        delegate.start()
        defer { delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification)) }
        guard let hotKey = delegate.hotKeys[.bar] as? HotKey, let bar = delegate.bar, let apps = delegate.apps else {
            print("FAIL, the hotkey is taken. Quit Quickbar first.")
            return 1
        }

        guard wait(20, for: { delegate.isIdle }) else {
            print("FAIL, the app list, icons and seeding were not done after 20 seconds.")
            return 1
        }
        guard let clipboardHotKey = delegate.hotKeys[.clipboard] as? HotKey else {
            print("FAIL, the clipboard hotkey is taken.")
            return 1
        }
        let history = makeHistory(pasteboard: pasteboard) { try fullStore(in: folder) }
        delegate.use(history)
        Task { await history.start() }
        guard wait(20, for: { history.store != nil }), let store = history.store else {
            print("FAIL, the clipboard history was not ready after 20 seconds.")
            return 1
        }
        store.flush()
        bar.usage.flush()

        let results = [
            hotKeyToFrame(delegate, hotKey, bar.panel, "hotkey event to committed frame", budget: 25),
            textToFrame(delegate, bar, apps), emojiToFrame(delegate, bar),
            answerToFrame(delegate, bar, fixtures),
            hotKeyToFrame(delegate, clipboardHotKey, bar.panel, "clipboard hotkey event to committed frame", budget: 50),
            clipboardToFrame(delegate, bar, store),
        ]
        return results.allSatisfy { $0 } ? 0 : 1
    }

    /// The app, except that it opens and presses nothing, and has its rates from a file. Without a clipboard history.
    static func makeDelegate(
        folder: URL, pasteboard: NSPasteboard, fixtures: URL, system: AppDelegate.System = .live
    ) -> AppDelegate {
        var actions = FinderActions.live
        actions.open = { app, _ in print("error: tried to open \(app.name)") }
        actions.openFolder = { folder, _, _ in print("error: tried to open \(folder.path)") }
        return AppDelegate(
            dataFolder: folder, actions: actions, pasteboard: pasteboard, pasting: noPasting,
            clipboardSystem: clipboardSystem(folder),
            downloadRates: { try Data(contentsOf: fixtures.appending(path: "eurofxref-daily.xml")) }, system: system)
    }

    /// Only shows what is in it, and records nothing.
    static func makeHistory(
        pasteboard: NSPasteboard, open: @escaping @Sendable () throws -> ClipboardStore
    ) -> ClipboardHistory {
        ClipboardHistory(pasteboard: pasteboard, records: false, open: open)
    }

    /// From the hotkey event's own timestamp to the finished frame being handed to the system.
    /// The time macOS takes from the physical key to that event is not included.
    private static func hotKeyToFrame(
        _ delegate: AppDelegate, _ hotKey: HotKey, _ panel: BarPanel, _ name: String, budget: Double
    ) -> Bool {
        settle()

        var samples: [Double] = []
        for _ in 0..<200 {
            guard let event = hotKey.makePressEvent() else {
                print("\(name): FAIL, could not create the hotkey event")
                return false
            }
            let pressed = GetEventTime(event)
            PostEventToQueue(GetMainEventQueue(), event, EventPriority(kEventPriorityStandard))
            ReleaseEvent(event)
            // Polls instead of waiting, since a wait would go on after the hotkey was handled.
            while !panel.isVisible, GetCurrentEventTime() - pressed < 1 {
                handleEvents(until: .distantPast)
            }
            panel.displayIfNeeded()
            CATransaction.flush()
            let committed = GetCurrentEventTime()

            guard panel.isVisible else {
                print("\(name): FAIL, the bar did not appear")
                return false
            }
            samples.append((committed - pressed) * 1000)
            settle()
            panel.hide()
            // Closing checks the icons again.
            guard wait(2, for: { delegate.isIdle }) else {
                print("\(name): FAIL, checking the icons took over 2 seconds")
                return false
            }
            settle()
        }
        return report(name, samples, budget: budget)
    }

    /// From a key event's own timestamp to the finished frame, for 20 app names typed letter by letter.
    /// The events go through the app's own queue, which needs no permission.
    /// The time macOS takes from the physical key to that queue is not included.
    private static func textToFrame(_ delegate: AppDelegate, _ bar: BarController, _ apps: AppSource) -> Bool {
        let name = "key event to committed frame"
        let step = max(1, apps.apps.count / 20)
        let names = stride(from: 0, to: apps.apps.count, by: step).prefix(20).map { apps.apps[$0].name }
        guard names.count == 20 else {
            print("\(name): FAIL, found only \(apps.apps.count) apps")
            return false
        }
        for app in apps.apps where names.contains(app.name) {
            bar.usage.recordUse(id: app.url.path, query: String(app.name.prefix(2)))
        }
        bar.usage.flush()

        delegate.toggle()
        settle()
        var samples: [Double] = []
        for query in names {
            var typed = ""
            for letter in query {
                typed.append(letter)
                guard let sample = type(letter, for: typed, in: bar.panel, name) else { return false }
                samples.append(sample)
            }
            guard bar.items.contains(where: { $0.title == query }) else {
                print("\(name): FAIL, typing \(query) did not find it")
                return false
            }
            // Esc clears the input.
            bar.panel.cancelOperation(nil)
            settle()
        }
        bar.panel.hide()
        settle()
        print("\(name): \(names.count) names among \(apps.apps.count) apps")
        return report(name, samples, budget: 20)
    }

    /// The same for a colon, which lists every emoji.
    private static func emojiToFrame(_ delegate: AppDelegate, _ bar: BarController) -> Bool {
        let name = "colon to committed frame"
        delegate.toggle()
        settle()
        var samples: [Double] = []
        for _ in 0..<50 {
            guard let sample = type(":", for: ":", in: bar.panel, name) else { return false }
            samples.append(sample)
            guard bar.items.count > 1000 else {
                print("\(name): FAIL, found only \(bar.items.count) emoji")
                return false
            }
            bar.panel.cancelOperation(nil)
            settle()
        }
        bar.panel.hide()
        settle()
        return report(name, samples, budget: 20)
    }

    private nonisolated static let fixtureNames = ["calculations.tsv", "eurofxref-daily.xml"]

    /// The one after `--bench`, else the current one.
    nonisolated static func folder(in arguments: [String]) -> URL {
        let given = arguments.drop { $0 != "--bench" }.dropFirst().first
        return URL(filePath: given ?? FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
    }

    /// The inputs and rates of the calculator's tests, in Quickbar's source folder or in this one. Nil if one is missing.
    nonisolated static func fixtures(in folder: URL) -> URL? {
        [folder.appending(path: "Tests/QuickbarCoreTests/Fixtures"), folder].first { place in
            fixtureNames.allSatisfy { FileManager.default.fileExists(atPath: place.appending(path: $0).path) }
        }
    }

    nonisolated static func calculations(in fixtures: URL) throws -> [String] {
        try String(contentsOf: fixtures.appending(path: "calculations.tsv"), encoding: .utf8)
            .split(separator: "\n").filter { !$0.hasPrefix("# ") }
            .compactMap { $0.split(separator: "\t").first.map(String.init) }
    }

    /// From the last key of a calculation to the frame with its answer, or to the certainty that there is none.
    private static func answerToFrame(_ delegate: AppDelegate, _ bar: BarController, _ fixtures: URL) -> Bool {
        let name = "key event to committed answer"
        guard let calculator = delegate.calculator, let inputs = try? calculations(in: fixtures), !inputs.isEmpty else {
            print("\(name): FAIL, no calculations at \(fixtures.path)")
            return false
        }
        delegate.toggle()
        settle()
        var samples: [Double] = []
        var answers = 0
        for input in inputs {
            guard let last = input.last, let editor = bar.panel.input.currentEditor() else {
                print("\(name): FAIL, the input has no keyboard")
                return false
            }
            editor.insertText(String(input.dropLast()))
            guard wait(2, for: { !calculator.isPending }),
                  let sample = type(last, for: input, in: bar.panel, name, until: { !calculator.isPending }) else {
                print("\(name): FAIL at \(input)")
                return false
            }
            samples.append(sample)
            if bar.items.contains(where: { $0.answer != nil }) { answers += 1 }
            bar.panel.cancelOperation(nil)
            settle()
        }
        bar.panel.hide()
        settle()
        print("\(name): \(answers) answers to \(inputs.count) inputs")
        return report(name, samples, budget: 20) && answers > inputs.count / 2
    }

    /// The same for searching the clipboard history.
    private static func clipboardToFrame(
        _ delegate: AppDelegate, _ bar: BarController, _ store: ClipboardStore
    ) -> Bool {
        let name = "clipboard key event to committed frame"
        delegate.toggleClipboard()
        settle()
        guard bar.isInClipboard else {
            print("\(name): FAIL, the clipboard history did not open")
            return false
        }
        var samples: [Double] = []
        let queries = ["item 12", "some words", "number 42", "words", "zzz", "wide json", "unspaced"]
        for query in queries + (0..<15).map({ "copy \($0 * 331)" }) {
            var typed = ""
            for letter in query {
                typed.append(letter)
                guard let sample = type(letter, for: typed, in: bar.panel, name) else { return false }
                samples.append(sample)
            }
            // Esc clears the input.
            bar.panel.cancelOperation(nil)
            settle()
        }
        bar.panel.hide()
        settle()
        let count = store.search("", kind: nil).count
        print("\(name): \(count) items")
        guard count == clipboardItems else {
            print("\(name): FAIL, there should be \(clipboardItems)")
            return false
        }
        return report(name, samples, budget: 20)
    }

    private nonisolated static let clipboardItems = 5000

    /// A line of 20,000 characters, the slowest text to show.
    nonisolated static func longLine(of part: String) -> String {
        String(String(repeating: part, count: 20_000 / part.count + 1).prefix(20_000))
    }

    /// A history over the last days, with a key that is never saved. The newest item and some older ones are one
    /// long line.
    private nonisolated static func fullStore(in folder: URL) throws -> ClipboardStore {
        let now = Date()
        let clock = OSAllocatedUnfairLock(initialState: now)
        let store = try ClipboardStore(directory: folder, keys: BenchKeys(), now: { clock.withLock { $0 } })
        for index in 1...clipboardItems {
            clock.withLock { $0 = now.addingTimeInterval(Double(index - clipboardItems) * 300) }
            let text = switch index % 500 {
            case 0: longLine(of: #"{"copy": \#(index), "name": "wide json", "tags": ["a", "b"]}, "#)
            case 250: longLine(of: "unspaced\(index)")
            default: "Copy \(index), an item with some words, number \(index % 97)"
            }
            store.add(
                Capture(kind: .text, text: text, richText: nil, imagePNG: nil, sourceBundleID: "com.apple.finder"))
        }
        return store
    }

    /// Presses no keys and asks for nothing.
    private static let noPasting = Paster.System(
        isTrusted: { false }, askForTrust: {}, hasAsked: { true }, isRunning: { _ in false },
        isFrontmost: { _ in false }, isSecureInput: { false }, wait: { _ in }, pressPaste: { false })

    private static func clipboardSystem(_ folder: URL) -> ClipboardSystem {
        ClipboardSystem(
            open: { _, done in
                print("error: tried to open an item")
                done(nil)
            },
            reveal: { _ in print("error: tried to show an item in Finder") },
            openSettings: { print("error: tried to open System Settings") }, askForAccess: { false },
            appName: { $0 }, downloads: folder)
    }

    /// Types a letter, after which the input should read `text`. Milliseconds until the frame, or nil if it failed.
    private static func type(
        _ letter: Character, for text: String, in panel: BarPanel, _ name: String, until done: () -> Bool = { true }
    ) -> Double? {
        guard let event = keyEvent(letter, in: panel) else {
            print("\(name): FAIL, could not create the key event")
            return nil
        }
        NSApp.postEvent(event, atStart: false)
        // Polls instead of waiting, since a wait would go on after the key was handled.
        while panel.input.currentEditor()?.string != text || !done(),
              ProcessInfo.processInfo.systemUptime - event.timestamp < 1 {
            handleEvents(until: .distantPast)
        }
        panel.displayIfNeeded()
        CATransaction.flush()
        let committed = ProcessInfo.processInfo.systemUptime

        guard panel.isVisible, panel.input.currentEditor()?.string == text, done() else {
            print("\(name): FAIL, a typed letter did not arrive")
            return nil
        }
        settle()
        return (committed - event.timestamp) * 1000
    }

    /// A press of the key for `letter`, created now.
    static func keyEvent(_ letter: Character, in panel: NSPanel) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil,
            characters: String(letter), charactersIgnoringModifiers: String(letter), isARepeat: false,
            keyCode: UInt16(letter == " " ? kVK_Space : kVK_ANSI_A))
    }

    /// Handles events until `done`. False after `seconds`.
    private static func wait(_ seconds: Double, for done: () -> Bool) -> Bool {
        let start = Date()
        while !done() {
            guard Date().timeIntervalSince(start) < seconds else { return false }
            settle()
        }
        return true
    }

    /// Lets the app handle pending events, as it would between two presses.
    private static func settle() {
        handleEvents(until: Date(timeIntervalSinceNow: 0.01))
    }

    private static func handleEvents(until end: Date) {
        while let event = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            NSApp.sendEvent(event)
        }
    }

    private static func report(_ name: String, _ samples: [Double], budget: Double) -> Bool {
        let p95 = p95(samples)
        let passed = p95 <= budget
        func ms(_ value: Double) -> String { String(format: "%.2f ms", value) }
        print("\(name): p95 \(ms(p95)), budget \(ms(budget)), \(passed ? "PASS" : "FAIL")"
            + " (max \(ms(samples.max()!)), n \(samples.count))")
        print("\(name): first \(ms(samples[0]))")
        return passed
    }

    /// Nearest-rank 95th percentile. `samples` must not be empty.
    nonisolated static func p95(_ samples: [Double]) -> Double {
        let rank = (Double(samples.count) * 0.95).rounded(.up)
        return samples.sorted()[Int(rank) - 1]
    }
}
