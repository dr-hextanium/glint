import AppKit
import Carbon.HIToolbox
import CryptoKit
import QuickbarCore
import Synchronization
import Testing
@testable import Quickbar

private struct FixedKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

private struct FullTrash: TrashControl {
    func count() throws -> Int { 12 }
    func empty(expecting count: Int) throws {}
}

/// Refuses every request of the process, and counts them.
private final class NoNetwork: URLProtocol {
    static let requests = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { !(request.url?.isFileURL ?? true) }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0 += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// The whole app, on stubs and in a temporary folder.
@MainActor private final class LaunchFixture {
    let folder: URL
    let pasteboard = NSPasteboard.withUniqueName()
    let hotKeys = HotKeyStub()
    let settings = SettingsSystemStub()
    let actions = SystemStub()
    let paste = PasteStub()
    let panel = OffscreenPanel()

    init() throws {
        folder = try makeFolder()
        for name in ["Apps/Discord.app/Contents", "Apps/System Settings.app/Contents", "dev/quickbar", "Textbooks"] {
            try FileManager.default.createDirectory(
                at: folder.appending(path: name), withIntermediateDirectories: true)
        }
        for name in ["Discord", "System Settings"] {
            let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "test.\(name.count)"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: folder.appending(path: "Apps/\(name).app/Contents/Info.plist"))
        }
    }

    var data: URL { folder.appending(path: "Data") }

    var system: AppDelegate.System {
        let folder = folder
        return AppDelegate.System(
            registerHotKey: hotKeys.register, makeKeys: { FixedKeys() }, makePanel: { [panel] in panel },
            visibleFrame: { NSRect(x: 0, y: 0, width: 1440, height: 900) }, watchClicks: { _ in nil },
            appIndex: { AppIndex(roots: [folder.appending(path: "Apps")], extras: []) },
            folderIndex: { FolderIndex(fixed: [], parents: [folder.appending(path: "dev")], added: $0) },
            trash: FullTrash(), settings: settings.system)
    }

    func makeDelegate() -> AppDelegate {
        AppDelegate(
            dataFolder: data, actions: actions.actions, pasteboard: pasteboard, pasting: paste.system,
            clipboardSystem: ClipboardSystem(
                open: { _, _ in }, reveal: { _ in }, openSettings: {}, askForAccess: { false }, appName: { $0 },
                downloads: folder),
            downloadRates: { try Data(contentsOf: sourceFolder.appending(path: "Tests/QuickbarCoreTests/Fixtures/eurofxref-daily.xml")) },
            system: system)
    }

    func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func cleanUp(_ delegate: AppDelegate) {
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor private let launched = Notification(name: NSApplication.didFinishLaunchingNotification)

@MainActor private func wait(_ what: Comment, until done: () -> Bool) async throws {
    for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    try #require(done(), what)
}

@MainActor @Suite(.serialized) struct LaunchTests {
    private let option = Settings().barHotKey
    private let clipboard = Settings().clipboardHotKey

    private func titles(_ query: String, in bar: BarController) -> [String] {
        bar.queryChanged(query)
        return bar.items.map(\.title)
    }

    @Test func everyFeatureIsConnected() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        #expect(fixture.settings.presented == 0)
        let bar = try #require(delegate.bar)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.store != nil }

        // The hotkeys.
        fixture.hotKeys.press(option)
        #expect(bar.panel.isVisible)
        fixture.hotKeys.press(option)
        #expect(!bar.panel.isVisible)
        fixture.hotKeys.press(clipboard)
        #expect(bar.isInClipboard)
        fixture.hotKeys.press(clipboard)
        #expect(!bar.panel.isVisible)

        fixture.hotKeys.press(option)
        #expect(titles("discord", in: bar) == ["Discord"])
        #expect(titles("quickbar", in: bar).contains("quickbar"))
        #expect(titles("clipboard", in: bar) == ["Clipboard History"])
        bar.runSelected()
        #expect(bar.isInClipboard)
        fixture.hotKeys.press(option)

        // The Trash asks with the stub's count.
        fixture.hotKeys.press(option)
        #expect(titles("empty trash", in: bar).first == "Empty Trash")
        bar.runSelected()
        try await wait("the Trash") { bar.actions.isOpen }

        #expect(!titles(":smile", in: bar).isEmpty)
        #expect(bar.items.first?.kind == "Emoji")
        bar.queryChanged("2 + 3 * 4")
        try await wait("the calculator") { bar.items.first?.answer?.plain == "14" }
        bar.queryChanged("1 eur to usd")
        try await wait("the rates") { bar.items.first?.answer != nil }

        // Copies are recorded, except Quickbar's own.
        fixture.copy("from elsewhere")
        let store = try #require(delegate.clipboard?.store)
        try await wait("the clipboard") { store.search("elsewhere", kind: nil).count == 1 }
        bar.queryChanged("2 + 3 * 4")
        try await wait("the answer") { bar.items.first?.answer?.plain == "14" }
        bar.runSelected()
        #expect(fixture.pasteboard.string(forType: .string) == "14")
        #expect(fixture.paste.notes.contains("ask") == false)
        try await Task.sleep(for: .milliseconds(600))
        #expect(store.search("", kind: nil).map(\.text) == ["from elsewhere"])
    }

    @Test func settingsOpenFromTheBar() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.start()
        let bar = try #require(delegate.bar)
        try await wait("loading") { delegate.isIdle }
        fixture.hotKeys.press(option)
        #expect(titles("settings", in: bar) == ["Settings", "System Settings"])
        #expect(bar.items.first?.kind == "Command")
        bar.runSelected()
        #expect(fixture.settings.presented == 1)
        #expect(!bar.panel.isVisible)

        fixture.hotKeys.press(option)
        try bar.panel.press(UInt16(kVK_ANSI_Comma), ",", .command)
        #expect(fixture.settings.presented == 2)
        #expect(!bar.panel.isVisible)
        // Also from the clipboard history.
        fixture.hotKeys.press(clipboard)
        try bar.panel.press(UInt16(kVK_ANSI_Comma), ",", .command)
        #expect(fixture.settings.presented == 3)
        #expect(!bar.panel.isVisible)
        // Opening the app again is the way in without a hotkey.
        #expect(!delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
        #expect(fixture.settings.presented == 4)
    }

    @Test func changedSettingsTakeEffectAtOnce() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        let bar = try #require(delegate.bar)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.store != nil }
        let settings = delegate.settings
        settings.open()

        settings.daysField.stringValue = "7"
        settings.saveDaysButton.performClick(nil)
        #expect(delegate.clipboard?.store?.retentionDays == 7)

        fixture.settings.apps = ["com.example.secret"]
        settings.appsList.addButton.performClick(nil)
        #expect(delegate.clipboard?.monitor?.ignoredApps.contains("com.example.secret") == true)

        #expect(!titles("textbooks", in: bar).contains("Textbooks"))
        fixture.settings.folders = [fixture.folder.appending(path: "Textbooks")]
        settings.foldersList.addButton.performClick(nil)
        try await wait("the folder") { titles("textbooks", in: bar).contains("Textbooks") }
        settings.foldersList.table.selectRowIndexes([0], byExtendingSelection: false)
        settings.foldersList.removeButton.performClick(nil)
        try await wait("the folder to go") { !titles("textbooks", in: bar).contains("Textbooks") }
    }

    @Test func rpnModeIsSwitchedFromTheBarAndTheSettings() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        let bar = try #require(delegate.bar)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.store != nil }
        let calculator = try #require(delegate.calculator)
        func shown(_ query: String) async -> String? {
            bar.queryChanged(query)
            await calculator.finish(within: .seconds(10))
            return bar.items.first { $0.answer != nil }?.answer?.display
        }
        fixture.hotKeys.press(option)
        #expect(await shown("3 4 +") == "7")
        #expect(await shown("3 4") == nil)

        #expect(await shown("rpn 3 4") == "4")
        #expect(bar.items.map(\.title) == ["3, 4"])
        #expect(await shown("rpn") == nil)
        #expect(bar.items.map(\.title) == ["Turn On RPN Mode"])
        bar.runSelected()
        #expect(bar.panel.isVisible)
        #expect(bar.items.map(\.title) == ["Turn Off RPN Mode"])
        #expect(await shown("3 4") == "4")
        #expect(SettingsStore(file: fixture.data.appending(path: "settings.json")).settings.usesRPN)

        // The emoji keep what is theirs.
        #expect(await shown(":3 4 +") == nil)

        delegate.settings.rpnBox.performClick(nil)
        #expect(await shown("3 4") == nil)
        #expect(titles("rpn", in: bar) == ["Turn On RPN Mode"])

        // The next launch starts with the saved mode.
        delegate.settings.setRPN(true)
        let again = fixture.makeDelegate()
        defer { again.applicationWillTerminate(launched) }
        again.start()
        try await wait("loading") { again.isIdle }
        let second = try #require(again.bar)
        second.queryChanged("3 4")
        await again.calculator?.finish(within: .seconds(10))
        #expect(second.items.first?.answer?.display == "4")
    }

    @Test func aModeThatCannotBeSavedIsSaidInTheBar() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.start()
        let bar = try #require(delegate.bar)
        try await wait("loading") { delegate.isIdle }
        try FileManager.default.createDirectory(
            at: fixture.data.appending(path: "settings.json/full"), withIntermediateDirectories: true)
        fixture.hotKeys.press(option)
        #expect(titles("rpn", in: bar) == ["Turn On RPN Mode"])
        // Enter waits for a pending answer.
        await delegate.calculator?.finish(within: .seconds(10))
        bar.runSelected()
        #expect(bar.message == "Could not save the settings. They last until you quit.")
        #expect(titles("rpn", in: bar) == ["Turn Off RPN Mode"])
    }

    @Test func savedSettingsAreUsedAtLaunch() async throws {
        let fixture = try LaunchFixture()
        let bar = KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey))
        // Made with a longer time than the usual one, so opening must not remove the old copy.
        let old = Date(timeIntervalSinceNow: -200 * 86_400)
        try SettingsStore(file: fixture.data.appending(path: "settings.json")).change {
            $0.barHotKey = bar
            $0.retentionDays = 365
            $0.ignoredApps = ["com.example.secret"]
            $0.folders = [fixture.folder.path + "/Textbooks"]
        }
        let keys = SharedKeys()
        try addCopy("old", at: old, to: fixture.data, keys)

        var system = fixture.system
        system.makeKeys = { keys }
        let delegate = AppDelegate(
            dataFolder: fixture.data, actions: fixture.actions.actions, pasteboard: fixture.pasteboard,
            pasting: fixture.paste.system, downloadRates: { throw URLError(.notConnectedToInternet) }, system: system)
        defer { fixture.cleanUp(delegate) }
        // Known from the start, or it would remove old items before it is told.
        #expect(try delegate.openStore()().retentionDays == 365)
        delegate.applicationDidFinishLaunching(launched)
        #expect(fixture.hotKeys.combos == [bar, clipboard])
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.state.isStarting == false }
        let opened = try #require(delegate.clipboard?.store)
        #expect(opened.retentionDays == 365)
        opened.flush()
        #expect(opened.search("", kind: nil).map(\.text) == ["old"])
        #expect(delegate.clipboard?.monitor?.ignoredApps == ["com.example.secret"])
        #expect(titles("textbooks", in: try #require(delegate.bar)).contains("Textbooks"))
    }

    /// The defaults would delete nothing, so there is nothing to ask.
    @Test(arguments: [true, false])
    func missingSettingsBesideAYoungHistoryAreReplaced(_ hasHotKey: Bool) async throws {
        let fixture = try LaunchFixture()
        let keys = SharedKeys()
        try addCopy("young", at: Date(timeIntervalSinceNow: -80 * 86_400), to: fixture.data, keys)
        if !hasHotKey { fixture.hotKeys.taken = [Settings().barHotKey] }
        var system = fixture.system
        system.makeKeys = { keys }
        let delegate = AppDelegate(
            dataFolder: fixture.data, actions: fixture.actions.actions, pasteboard: fixture.pasteboard,
            pasting: fixture.paste.system, downloadRates: { throw URLError(.notConnectedToInternet) }, system: system)
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        let file = fixture.data.appending(path: "settings.json")
        try await wait("loading") { delegate.isIdle && FileManager.default.fileExists(atPath: file.path) }
        #expect(SettingsStore(file: file).settings == Settings())
        #expect(delegate.clipboard?.store?.retentionDays == 90)
        #expect(delegate.clipboard?.store?.search("", kind: nil).map(\.text) == ["young"])
        // Without a hotkey the window is the only way in.
        #expect(fixture.settings.presented == (hasHotKey ? 0 : 1))
        #expect(delegate.settings.daysMessage.stringValue.isEmpty)
        #expect(delegate.settings.daysField.stringValue == "90")
    }

    @Test func missingSettingsBesideAHistoryThatDoesNotOpenKeepIt() async throws {
        let fixture = try LaunchFixture()
        try addCopy("old", at: Date(timeIntervalSinceNow: -80 * 86_400), to: fixture.data, SharedKeys())
        var system = fixture.system
        system.makeKeys = { NoKeys() }
        let delegate = AppDelegate(
            dataFolder: fixture.data, actions: fixture.actions.actions, pasteboard: fixture.pasteboard,
            pasting: fixture.paste.system, downloadRates: { throw URLError(.notConnectedToInternet) }, system: system)
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        #expect(fixture.settings.presented == 0)
        try await wait("the window") { delegate.isIdle && fixture.settings.presented == 1 }
        #expect(delegate.clipboard?.failure != nil)
        #expect(delegate.settings.daysMessage.stringValue == SettingsController.wasMissing)
        let next = SettingsStore(file: fixture.data.appending(path: "settings.json"))
        #expect(next.settings.retentionDays == nil)
        #expect(!next.wasReset)
    }

    @Test func missingSettingsDeleteNoHistory() async throws {
        let fixture = try LaunchFixture()
        let keys = SharedKeys()
        try addCopy("old", at: Date(timeIntervalSinceNow: -200 * 86_400), to: fixture.data, keys)
        var system = fixture.system
        system.makeKeys = { keys }
        let delegate = AppDelegate(
            dataFolder: fixture.data, actions: fixture.actions.actions, pasteboard: fixture.pasteboard,
            pasting: fixture.paste.system, downloadRates: { throw URLError(.notConnectedToInternet) }, system: system)
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        try await wait("the window") { delegate.isIdle && fixture.settings.presented == 1 }
        #expect(delegate.settings.daysMessage.stringValue == SettingsController.wasMissing)
        let store = try #require(delegate.clipboard?.store)
        store.prune()
        store.flush()
        #expect(store.search("", kind: nil).map(\.text) == ["old"])
    }

    /// Or the second launch would take them for deleted.
    @Test func theFirstLaunchSavesTheSettings() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        #expect(fixture.settings.presented == 0)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.state.isStarting == false }
        let next = SettingsStore(file: fixture.data.appending(path: "settings.json"))
        #expect(next.settings == Settings())
        #expect(!next.wasReset)
    }

    @Test func damagedSettingsDeleteNoHistory() async throws {
        let fixture = try LaunchFixture()
        let keys = SharedKeys()
        try addCopy("old", at: Date(timeIntervalSinceNow: -200 * 86_400), to: fixture.data, keys)
        try addCopy("older", at: Date(timeIntervalSinceNow: -300 * 86_400), to: fixture.data, keys)
        try Data("{".utf8).write(to: fixture.data.appending(path: "settings.json"))
        var system = fixture.system
        system.makeKeys = { keys }
        let delegate = AppDelegate(
            dataFolder: fixture.data, actions: fixture.actions.actions, pasteboard: fixture.pasteboard,
            pasting: fixture.paste.system, downloadRates: { throw URLError(.notConnectedToInternet) }, system: system)
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        // The owner has to hear of it.
        #expect(fixture.settings.presented == 1)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.state.isStarting == false }
        let store = try #require(delegate.clipboard?.store)
        // Any other change leaves it so.
        fixture.settings.apps = ["com.example.secret"]
        delegate.settings.appsList.addButton.performClick(nil)
        store.prune()
        store.flush()
        #expect(store.search("", kind: nil).map(\.text) == ["old", "older"])

        delegate.settings.daysField.stringValue = "250"
        delegate.settings.saveDaysButton.performClick(nil)
        #expect(delegate.settings.daysMessage.stringValue == "This deletes 1 older item. Delete it?")
        store.setPinned(try #require(store.search("older", kind: nil).first?.id), true)
        delegate.settings.deleteButton.performClick(nil)
        #expect(store.retentionDays == 250)
        store.prune()
        try await wait("the pinned one stays") { store.search("", kind: nil).count == 2 }
        delegate.settings.daysField.stringValue = "100"
        delegate.settings.saveDaysButton.performClick(nil)
        #expect(delegate.settings.daysMessage.stringValue == "This deletes 1 older item. Delete it?")
        delegate.settings.deleteButton.performClick(nil)
        try await wait("deleting") { store.search("", kind: nil).map(\.text) == ["older"] }
    }

    @Test func takenHotKeyOpensTheSettingsInstead() async throws {
        let fixture = try LaunchFixture()
        fixture.hotKeys.taken = [option]
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        #expect(fixture.settings.presented == 1)
        #expect(fixture.settings.quits == 0)
        #expect(delegate.settings.hotKeyMessages[.bar]?.stringValue == "That shortcut is in use.")
        #expect(delegate.settings.hotKeyMessages[.clipboard]?.stringValue == "")
        // The other app was quit, and the same keys are chosen again.
        fixture.hotKeys.taken = []
        let field = try #require(delegate.settings.hotKeyFields[.bar])
        field.performClick(nil)
        field.take(option)
        #expect(delegate.settings.hotKeyMessages[.bar]?.stringValue == "")
        fixture.hotKeys.press(option)
        #expect(delegate.bar?.panel.isVisible == true)
        try await wait("the clipboard") { delegate.clipboard?.store != nil }
    }

    /// The bar works, so this can wait until the owner opens the settings.
    @Test func takenClipboardHotKeyIsShownInTheSettings() throws {
        let fixture = try LaunchFixture()
        fixture.hotKeys.taken = [clipboard]
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.start()
        #expect(fixture.settings.presented == 0)
        delegate.settings.open()
        #expect(delegate.settings.hotKeyMessages[.clipboard]?.stringValue == "That shortcut is in use.")
    }

    @Test func quittingSavesRankingsAndCopies() async throws {
        let fixture = try LaunchFixture()
        let delegate = fixture.makeDelegate()
        defer { fixture.cleanUp(delegate) }
        delegate.applicationDidFinishLaunching(launched)
        try await wait("loading") { delegate.isIdle && delegate.clipboard?.store != nil }
        delegate.bar?.usage.recordUse(id: "a", query: "q")
        delegate.applicationWillTerminate(launched)
        #expect(AppDelegate.makeUsage(in: fixture.data).score(id: "a") > 0.99)
        // Stopped for good.
        fixture.copy("late")
        try await Task.sleep(for: .milliseconds(600))
        #expect(delegate.clipboard?.store?.search("", kind: nil).isEmpty == true)
    }

    @Test func benchmarkNeitherRecordsNorDownloads() async throws {
        URLProtocol.registerClass(NoNetwork.self)
        defer { URLProtocol.unregisterClass(NoNetwork.self) }
        let before = NoNetwork.requests.withLock { $0 }
        let fixture = try LaunchFixture()
        let delegate = Bench.makeDelegate(
            folder: fixture.data, pasteboard: fixture.pasteboard,
            fixtures: try #require(Bench.fixtures(in: sourceFolder)), system: fixture.system)
        defer { fixture.cleanUp(delegate) }
        delegate.start()
        try await wait("loading") { delegate.isIdle }
        #expect(delegate.clipboard == nil)
        #expect(fixture.settings.presented == 0)
        // The rates came, but from the file.
        #expect(FileManager.default.fileExists(atPath: fixture.data.appending(path: "rates.json").path))
        #expect(NoNetwork.requests.withLock { $0 } == before)

        let history = Bench.makeHistory(pasteboard: fixture.pasteboard) { [data = fixture.data] in
            try ClipboardStore(directory: data, keys: FixedKeys(), now: { Date() })
        }
        delegate.use(history)
        await history.start()
        let store = try #require(history.store)
        fixture.copy("a")
        try await Task.sleep(for: .milliseconds(600))
        #expect(store.search("", kind: nil).isEmpty)
    }

    /// The store is gone afterwards, so that the app can open the folder.
    private func addCopy(_ text: String, at date: Date, to folder: URL, _ keys: SharedKeys) throws {
        let store = try ClipboardStore(directory: folder, keys: keys, now: { date }, retentionDays: 365)
        store.add(Capture(kind: .text, text: text, richText: nil, imagePNG: nil, sourceBundleID: nil))
        store.flush()
    }
}

/// The Keychain is locked.
private struct NoKeys: KeyProvider {
    func key() throws -> SymmetricKey? { throw CocoaError(.fileReadNoPermission) }
    func create() throws -> SymmetricKey { throw CocoaError(.fileReadNoPermission) }
}

private final class SharedKeys: KeyProvider, Sendable {
    private let saved = Mutex<SymmetricKey?>(nil)
    func key() throws -> SymmetricKey? { saved.withLock { $0 } }
    func create() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        saved.withLock { $0 = key }
        return key
    }
}

private extension ClipboardState {
    var isStarting: Bool { if case .starting = self { true } else { false } }
}
