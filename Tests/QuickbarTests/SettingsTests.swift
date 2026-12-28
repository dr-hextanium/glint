import AppKit
import Carbon.HIToolbox
import QuickbarCore
import Testing
@testable import Quickbar

func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// Stands for all hotkeys of the Mac.
@MainActor final class HotKeyStub {
    /// Works for as long as it is kept, like the real one.
    private final class Registration {
        let release: @MainActor () -> Void
        init(release: @escaping @MainActor () -> Void) { self.release = release }
        deinit { MainActor.assumeIsolated(release) }
    }

    var taken: [KeyCombo] = []
    private(set) var notes: [String] = []
    private var held: [(combo: KeyCombo, press: @MainActor () -> Void)] = []

    var combos: [KeyCombo] { held.map(\.combo) }

    func register(_ combo: KeyCombo, _ press: @escaping @MainActor () -> Void) -> AnyObject? {
        guard !taken.contains(combo), !combos.contains(combo) else { return nil }
        held.append((combo, press))
        notes.append("+\(combo.keyCode)")
        return Registration { [self] in
            held.removeAll { $0.combo == combo }
            notes.append("-\(combo.keyCode)")
        }
    }

    func press(_ combo: KeyCombo) { held.first { $0.combo == combo }?.press() }
}

/// Stands for macOS around the settings window. Nothing is ever shown.
@MainActor final class SettingsSystemStub {
    var presented = 0
    var quits = 0
    var apps: [String] = []
    var folders: [URL] = []
    var isInstalled = true
    var login = LoginStatus.off
    var loginError: (any Error)?
    /// What macOS says after it was turned on.
    var loginResult = LoginStatus.on

    var system: SettingsSystem {
        SettingsSystem(
            present: { [unowned self] _ in presented += 1 },
            chooseApps: { [unowned self] _, done in done(apps) },
            chooseFolders: { [unowned self] _, done in done(folders) },
            appName: { $0 == "com.apple.Passwords" ? "Passwords" : nil },
            isInstalled: { [unowned self] in isInstalled },
            loginStatus: { [unowned self] in login },
            setLogin: { [unowned self] on in
                if let loginError { throw loginError }
                login = on ? loginResult : .off
            },
            quit: { [unowned self] in quits += 1 })
    }
}

private func combo(_ key: Int, _ modifiers: Int) -> KeyCombo {
    KeyCombo(keyCode: UInt32(key), modifiers: UInt32(modifiers))
}

@MainActor struct SettingsStoreTests {
    @Test func defaults() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appending(path: "settings.json"))
        #expect(store.settings.barHotKey == combo(kVK_Space, optionKey))
        #expect(store.settings.clipboardHotKey == combo(kVK_ANSI_V, cmdKey | shiftKey))
        #expect(store.settings.retentionDays == 90)
        #expect(store.settings.ignoredApps == ["com.apple.Passwords", "com.apple.Passwords.MenuBarExtra"])
        #expect(store.settings.folders.isEmpty)
        #expect(!store.settings.startsAtLogin)
        #expect(!store.settings.usesRPN)
        #expect(!store.wasReset)
        // Only looking writes nothing.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func everythingSurvivesAReload() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The data folder is not there yet either.
        let file = folder.appending(path: "Data/settings.json")
        let store = SettingsStore(file: file)
        try store.change {
            $0.barHotKey = combo(kVK_Space, cmdKey)
            $0.clipboardHotKey = combo(kVK_ANSI_C, controlKey)
            $0.retentionDays = 30
            $0.ignoredApps = ["com.example.secret"]
            $0.folders = ["/nowhere/Textbooks"]
            $0.startsAtLogin = true
            $0.usesRPN = true
        }
        let again = SettingsStore(file: file)
        #expect(again.settings == store.settings)
        #expect(again.settings.barHotKey == combo(kVK_Space, cmdKey))
        #expect(again.settings.clipboardHotKey == combo(kVK_ANSI_C, controlKey))
        #expect(again.settings.retentionDays == 30)
        #expect(again.settings.ignoredApps == ["com.example.secret"])
        #expect(again.settings.folders == ["/nowhere/Textbooks"])
        #expect(again.settings.startsAtLogin)
        #expect(again.settings.usesRPN)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test(arguments: ["", "{", "[]", #"{"retentionDays": "many"}"#])
    func damagedFileIsMovedAside(_ text: String) throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data(text.utf8).write(to: file)
        let store = SettingsStore(file: file)
        var expected = Settings()
        expected.retentionDays = nil
        #expect(store.settings == expected)
        #expect(store.wasReset)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let aside = try #require(names.first { $0.hasPrefix("settings-damaged-") })
        #expect(try String(contentsOf: folder.appending(path: aside), encoding: .utf8) == text)
        // Still so at the next launch, also after another setting was changed. It is said only once.
        #expect(SettingsStore(file: file).settings.retentionDays == nil)
        #expect(!SettingsStore(file: file).wasReset)
        try store.change { $0.folders = ["/a"] }
        #expect(SettingsStore(file: file).settings.retentionDays == nil)
        // The disk was full, so only the damaged file is there.
        try FileManager.default.removeItem(at: file)
        #expect(SettingsStore(file: file).settings.retentionDays == nil)
        try store.change { $0.retentionDays = 7 }
        #expect(SettingsStore(file: file).settings.retentionDays == 7)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: aside).path))
    }

    /// The usual time could delete copies that were to be kept longer.
    @Test(arguments: ["clipboard.sqlite", "clipboard.sqlite.damaged-2026-01-02-030405"])
    func missingFileBesideAHistoryKeepsIt(_ name: String) throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appending(path: name))
        let file = folder.appending(path: "settings.json")
        let store = SettingsStore(file: file)
        var expected = Settings()
        expected.retentionDays = nil
        #expect(store.settings == expected)
        #expect(store.wasReset)
        // Quitting before the history was looked at settles nothing.
        #expect(SettingsStore(file: file).wasReset)
        store.settle(useDefault: false)
        #expect(store.settings == expected)
        // Said once, and kept until a time is chosen.
        let again = SettingsStore(file: file)
        #expect(again.settings.retentionDays == nil)
        #expect(!again.wasReset)
        try again.change { $0.retentionDays = 7 }
        #expect(SettingsStore(file: file).settings.retentionDays == 7)
    }

    /// Such as from an older version, or edited by hand.
    @Test func missingAndImpossibleValuesAreRepaired() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data(#"{"retentionDays": 0, "barHotKey": {"keyCode": 49, "modifiers": 512}, "folders": ["/a", "/a"]}"#.utf8)
            .write(to: file)
        let settings = SettingsStore(file: file).settings
        // A guess could delete the history.
        #expect(settings.retentionDays == nil)
        #expect(settings.barHotKey == Settings().barHotKey)
        #expect(settings.folders == ["/a"])
        #expect(settings.ignoredApps == Settings().ignoredApps)
        for text in [#"{"retentionDays": 9999}"#, "{}"] {
            try Data(text.utf8).write(to: file)
            #expect(SettingsStore(file: file).settings.retentionDays == nil)
        }
    }

    @Test func aFileWithoutRPNStillLoads() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data(#"{"retentionDays": 30}"#.utf8).write(to: file)
        let store = SettingsStore(file: file)
        #expect(!store.wasReset)
        #expect(!store.settings.usesRPN)
        #expect(store.settings.retentionDays == 30)
    }

    @Test func failedSaveIsReported() throws {
        let file = try makeFolder()
        defer { try? FileManager.default.removeItem(at: file) }
        try Data().write(to: file.appending(path: "a"))
        let store = SettingsStore(file: file.appending(path: "a/settings.json"))
        #expect(throws: (any Error).self) { try store.change { $0.retentionDays = 5 } }
        #expect(store.settings.retentionDays == 5)
    }
}

@MainActor private final class WindowFixture {
    let folder: URL
    let store: SettingsStore
    let hotKeyStub = HotKeyStub()
    let hotKeys: HotKeys
    let stub = SettingsSystemStub()
    let controller: SettingsController
    var changes: [Settings] = []
    /// How many copies are older than the days asked for.
    var older: (Int) -> Int? = { _ in 0 }

    init() throws {
        folder = try makeFolder()
        store = SettingsStore(file: folder.appending(path: "settings.json"))
        hotKeys = HotKeys(register: hotKeyStub.register)
        controller = SettingsController(store: store, hotKeys: hotKeys, system: stub.system)
        controller.countOlder = { [unowned self] in older($0) }
        controller.onChange = { [unowned self] in changes.append($0) }
        for name in HotKeys.Name.allCases { _ = hotKeys.set(store.settings[name], for: name) }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    var saved: Settings { SettingsStore(file: folder.appending(path: "settings.json")).settings }

    /// Types into the days field, without leaving it.
    func type(_ days: String) throws -> NSTextView {
        controller.window.makeFirstResponder(controller.daysField)
        let editor = try #require(controller.daysField.currentEditor() as? NSTextView)
        editor.string = days
        return editor
    }

    func press(_ key: Int, _ modifiers: NSEvent.ModifierFlags, in name: HotKeys.Name) throws {
        let field = try #require(controller.hotKeyFields[name])
        field.performClick(nil)
        #expect(field.isRecording)
        try send(key, modifiers, to: field)
    }

    func send(_ key: Int, _ modifiers: NSEvent.ModifierFlags, to field: HotKeyField) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: UInt16(key)))
        // The way it arrives: first as a shortcut, then as a key.
        if !controller.window.performKeyEquivalent(with: event) { field.keyDown(with: event) }
    }
}

@MainActor struct SettingsWindowTests {
    @Test func newHotKeyIsRegisteredBeforeTheOldOneGoes() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        #expect(fixture.stub.presented == 1)
        #expect(fixture.controller.hotKeyFields[.bar]?.title == "⌥Space")
        #expect(fixture.controller.hotKeyFields[.clipboard]?.title.hasPrefix("⇧⌘") == true)
        try fixture.press(kVK_Space, .command, in: .bar)
        #expect(fixture.hotKeyStub.notes.suffix(2) == ["+49", "-49"])
        #expect(fixture.hotKeyStub.combos.contains(combo(kVK_Space, cmdKey)))
        #expect(!fixture.hotKeyStub.combos.contains(combo(kVK_Space, optionKey)))
        #expect(fixture.controller.hotKeyFields[.bar]?.title == "⌘Space")
        #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "")
        #expect(fixture.saved.barHotKey == combo(kVK_Space, cmdKey))
    }

    @Test func takenHotKeyKeepsTheOldOne() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        fixture.hotKeyStub.taken = [combo(kVK_Space, cmdKey)]
        try fixture.press(kVK_Space, .command, in: .bar)
        #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "That shortcut is in use.")
        #expect(fixture.controller.hotKeyMessages[.clipboard]?.stringValue == "")
        #expect(fixture.hotKeyStub.combos.contains(combo(kVK_Space, optionKey)))
        #expect(fixture.controller.hotKeyFields[.bar]?.title == "⌥Space")
        #expect(fixture.saved.barHotKey == combo(kVK_Space, optionKey))
        #expect(fixture.changes.isEmpty)
        // The other hotkey of Quickbar is taken too.
        try fixture.press(kVK_Space, .option, in: .clipboard)
        #expect(fixture.controller.hotKeyMessages[.clipboard]?.stringValue == "That shortcut is in use.")
        // Once it is free, it works.
        fixture.hotKeyStub.taken = []
        try fixture.press(kVK_Space, .command, in: .bar)
        #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "")
        #expect(fixture.saved.barHotKey == combo(kVK_Space, cmdKey))
    }

    @Test func hotKeyNeedsAModifier() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let field = try #require(fixture.controller.hotKeyFields[.bar])
        for modifiers in [NSEvent.ModifierFlags(), .shift, .capsLock, .function] {
            try fixture.press(kVK_ANSI_K, modifiers, in: .bar)
            #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "Use Command, Option or Control.")
            #expect(field.isRecording)
            // Esc gives up.
            try fixture.send(kVK_Escape, [], to: field)
            #expect(!field.isRecording)
        }
        #expect(field.title == "⌥Space")
        #expect(fixture.saved == Settings())
        #expect(fixture.hotKeyStub.combos.count == 2)
    }

    /// The keys of a hotkey in use never reach the window, only its press does.
    @Test func pressingAHotKeyInUseWhileRecordingRunsNothing() throws {
        let fixture = try WindowFixture()
        var pressed: [HotKeys.Name] = []
        fixture.hotKeys.onPress = { pressed.append($0) }
        fixture.controller.open()
        let field = try #require(fixture.controller.hotKeyFields[.bar])
        field.performClick(nil)
        fixture.hotKeyStub.press(combo(kVK_Space, optionKey))
        #expect(!field.isRecording)
        #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "")
        field.performClick(nil)
        fixture.hotKeyStub.press(combo(kVK_ANSI_V, cmdKey | shiftKey))
        #expect(!field.isRecording)
        #expect(fixture.controller.hotKeyMessages[.bar]?.stringValue == "That shortcut is in use.")
        #expect(pressed.isEmpty)
        fixture.hotKeyStub.press(combo(kVK_Space, optionKey))
        #expect(pressed == [.bar])
    }

    @Test func closingEndsRecording() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let field = try #require(fixture.controller.hotKeyFields[.bar])
        field.performClick(nil)
        fixture.controller.window.close()
        #expect(!field.isRecording)
        #expect(fixture.hotKeys.intercept == nil)
    }

    @Test func daysAreClampedAndSaved() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let field = fixture.controller.daysField
        #expect(field.stringValue == "90")
        for (text, days) in [("30", 30), ("0", 1), ("-4", 1), ("9999", 365), (" 12 ", 12), ("", 12), ("soon", 12)] {
            try fixture.type(text).insertNewline(nil)
            #expect(fixture.saved.retentionDays == days)
            #expect(field.stringValue == "\(days)")
        }
        #expect(fixture.changes.map(\.retentionDays) == [30, 1, 365, 12])
    }

    @Test func ignoredAppsCanBeAddedAndRemoved() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let list = fixture.controller.appsList
        #expect(list.rows == ["Passwords", "com.apple.Passwords.MenuBarExtra"])
        #expect(!list.removeButton.isEnabled)
        fixture.stub.apps = ["com.example.secret", "com.apple.Passwords", "com.example.secret"]
        list.addButton.performClick(nil)
        #expect(fixture.saved.ignoredApps == Settings().ignoredApps + ["com.example.secret"])
        list.table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(list.removeButton.isEnabled)
        list.removeButton.performClick(nil)
        #expect(fixture.saved.ignoredApps == ["com.apple.Passwords.MenuBarExtra", "com.example.secret"])
        #expect(fixture.changes.last?.ignoredApps == fixture.saved.ignoredApps)
        #expect(list.rows.count == 2)
        // Cancelled.
        fixture.stub.apps = []
        list.addButton.performClick(nil)
        #expect(fixture.changes.count == 2)
    }

    @Test func foldersCanBeAddedAndRemoved() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let list = fixture.controller.foldersList
        #expect(list.rows.isEmpty)
        fixture.stub.folders = [
            URL.homeDirectory.appending(path: "Textbooks", directoryHint: .isDirectory),
            URL(filePath: "/nowhere/b/../a/"),
        ]
        list.addButton.performClick(nil)
        list.addButton.performClick(nil)
        #expect(fixture.saved.folders == [URL.homeDirectory.path + "/Textbooks", "/nowhere/a"])
        #expect(list.rows == ["~/Textbooks", "/nowhere/a"])
        list.table.selectRowIndexes([1], byExtendingSelection: false)
        list.removeButton.performClick(nil)
        #expect(fixture.saved.folders == [URL.homeDirectory.path + "/Textbooks"])
    }

    @Test func rpnModeIsSaved() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let box = fixture.controller.rpnBox
        #expect(box.state == .off)
        box.performClick(nil)
        #expect(fixture.saved.usesRPN)
        #expect(fixture.changes.map(\.usesRPN) == [true])
        // Switched in the bar while the window is open.
        #expect(fixture.controller.setRPN(false))
        #expect(box.state == .off)
        #expect(!fixture.saved.usesRPN)
        #expect(fixture.changes.map(\.usesRPN) == [true, false])
    }

    @Test func startAtLoginFollowsMacOS() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let (box, message) = (fixture.controller.loginBox, fixture.controller.message)
        #expect(box.state == .off)
        box.performClick(nil)
        #expect(fixture.stub.login == .on)
        #expect(fixture.saved.startsAtLogin)
        #expect(message.stringValue == "")
        // Turned off in System Settings.
        fixture.stub.login = .off
        fixture.controller.open()
        #expect(box.state == .off)
        #expect(!fixture.saved.startsAtLogin)

        fixture.stub.loginError = CocoaError(.fileReadUnknown)
        box.performClick(nil)
        #expect(box.state == .off)
        #expect(!fixture.saved.startsAtLogin)
        #expect(message.stringValue == "Could not change Start at login.")

        (fixture.stub.loginError, fixture.stub.loginResult) = (nil, .needsApproval)
        box.performClick(nil)
        #expect(box.state == .on)
        #expect(message.stringValue == "Allow Quickbar in System Settings, General, Login Items.")
        box.performClick(nil)
        #expect(fixture.stub.login == .off)
        #expect(!fixture.saved.startsAtLogin)
        #expect(message.stringValue == "")
    }

    @Test func saveButtonSavesTheDays() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        _ = try fixture.type("14")
        fixture.controller.saveDaysButton.performClick(nil)
        #expect(fixture.saved.retentionDays == 14)
        #expect(fixture.controller.daysField.stringValue == "14")
    }

    @Test(arguments: ["Tab", "another field", "Cmd+W", "Esc", "Quit", "another setting"])
    func unsavedDaysAreDiscarded(_ way: String) throws {
        let fixture = try WindowFixture()
        let controller = fixture.controller
        controller.open()
        let editor = try fixture.type("14")
        switch way {
        case "Tab": editor.insertTab(nil)
        case "another field": controller.window.makeFirstResponder(controller.appsList.table)
        case "Cmd+W":
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: UInt16(kVK_ANSI_W)))
            #expect(controller.window.performKeyEquivalent(with: event))
        case "Esc": controller.window.cancelOperation(nil)
        case "Quit": controller.quitButton.performClick(nil)
        default:
            fixture.stub.apps = ["com.example.secret"]
            controller.appsList.addButton.performClick(nil)
        }
        #expect(fixture.stub.quits == (way == "Quit" ? 1 : 0))
        #expect(fixture.saved.retentionDays == 90)
        #expect(controller.daysField.stringValue == "90")
        #expect(fixture.changes.allSatisfy { $0.retentionDays == 90 })
    }

    @Test func shorterTimeAsksBeforeDeleting() throws {
        let fixture = try WindowFixture()
        let controller = fixture.controller
        fixture.older = { $0 < 90 ? 214 : 0 }
        controller.open()
        #expect(controller.deleteButton.isHiddenOrHasHiddenAncestor)
        try fixture.type("30").insertNewline(nil)
        #expect(controller.daysMessage.stringValue == "This deletes 214 older items. Delete them?")
        #expect(!controller.deleteButton.isHiddenOrHasHiddenAncestor)
        #expect(controller.window.defaultButtonCell === controller.cancelButton.cell)
        #expect(controller.deleteButton.keyEquivalent == "")
        // Enter must not reach the field again.
        #expect(controller.daysField.currentEditor() == nil)
        #expect(fixture.saved.retentionDays == 90)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(content.bounds.contains(controller.quitButton.convert(controller.quitButton.bounds, to: content)))

        controller.cancelButton.performClick(nil)
        #expect(fixture.saved.retentionDays == 90)
        #expect(controller.daysField.stringValue == "90")
        #expect(controller.daysMessage.stringValue == "")
        #expect(controller.deleteButton.isHiddenOrHasHiddenAncestor)
        #expect(fixture.changes.isEmpty)

        _ = try fixture.type("30")
        controller.saveDaysButton.performClick(nil)
        // One more got old while it was asked.
        fixture.older = { _ in 215 }
        controller.deleteButton.performClick(nil)
        #expect(controller.daysMessage.stringValue == "This deletes 215 older items. Delete them?")
        #expect(fixture.saved.retentionDays == 90)
        controller.deleteButton.performClick(nil)
        #expect(fixture.saved.retentionDays == 30)
        #expect(fixture.changes.map(\.retentionDays) == [30])
        #expect(controller.deleteButton.isHiddenOrHasHiddenAncestor)

        fixture.older = { _ in 1 }
        try fixture.type("7").insertNewline(nil)
        #expect(controller.daysMessage.stringValue == "This deletes 1 older item. Delete it?")
        // Closing is no answer.
        controller.window.close()
        controller.open()
        #expect(controller.deleteButton.isHiddenOrHasHiddenAncestor)
        controller.deleteButton.performClick(nil)
        #expect(fixture.saved.retentionDays == 30)
        // A longer time deletes nothing.
        try fixture.type("60").insertNewline(nil)
        #expect(fixture.saved.retentionDays == 60)
    }

    /// It would delete later, when nobody can be asked.
    @Test func shorterTimeNeedsTheHistory() throws {
        let fixture = try WindowFixture()
        fixture.older = { _ in nil }
        fixture.controller.open()
        try fixture.type("30").insertNewline(nil)
        #expect(fixture.saved.retentionDays == 90)
        #expect(fixture.controller.daysField.stringValue == "90")
        #expect(fixture.controller.daysMessage.stringValue
            == "Clipboard history is not open, so the time cannot be shortened now.")
        try fixture.type("120").insertNewline(nil)
        #expect(fixture.saved.retentionDays == 120)
        #expect(fixture.controller.daysMessage.stringValue == "")
    }

    @Test func startAtLoginNeedsTheInstalledApp() throws {
        let fixture = try WindowFixture()
        let controller = fixture.controller
        (fixture.stub.isInstalled, fixture.stub.login) = (false, .on)
        controller.open()
        #expect(controller.loginBox.state == .off)
        #expect(!controller.loginBox.isEnabled)
        #expect(controller.loginNote.stringValue == "Move Quickbar to Applications first.")
        controller.loginBox.performClick(nil)
        #expect(fixture.stub.login == .on)
        // Another change keeps it off.
        try fixture.type("120").insertNewline(nil)
        #expect(controller.loginBox.state == .off)

        fixture.stub.isInstalled = true
        controller.open()
        #expect(controller.loginBox.state == .on)
        #expect(controller.loginBox.isEnabled)
        #expect(controller.loginNote.stringValue == "")
    }

    @Test func onlyApplicationsCountsAsInstalled() throws {
        #expect(SettingsSystem.isInstalled(URL(filePath: "/Applications/Quickbar.app")))
        for path in [
            "/nowhere/build/Quickbar.app", "/Applications/../nowhere/Quickbar.app", "/Applications2/Quickbar.app",
            URL.homeDirectory.path + "/Applications/Quickbar.app",
        ] {
            #expect(!SettingsSystem.isInstalled(URL(filePath: path)))
        }
    }

    @Test func namesTheSourcesOfItsDataAtTheBottom() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        defer { fixture.controller.window.close() }
        let stack = try #require(fixture.controller.window.contentView?.subviews.first as? NSStackView)
        let credit = try #require(stack.views.last as? NSTextField)
        #expect(credit.stringValue == "Places: GeoNames, CC BY 4.0. Emoji names: Unicode CLDR.")
        #expect(credit.font?.pointSize == NSFont.smallSystemFontSize)
        #expect(credit.textColor == .secondaryLabelColor)
    }

    @Test func saysWhenTheFileWasDamaged() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "settings.json")
        try Data("{".utf8).write(to: file)
        let stub = SettingsSystemStub()
        defer { withExtendedLifetime(stub) {} }
        let controller = SettingsController(
            store: SettingsStore(file: file), hotKeys: HotKeys(register: HotKeyStub().register), system: stub.system)
        #expect(controller.daysMessage.stringValue == """
            Settings could not be read and were reset. Clipboard history is kept until you choose a time.
            """)
        controller.open()
        #expect(controller.daysField.stringValue == "")
        #expect(!controller.daysMessage.isHidden)
        controller.window.close()
        controller.open()
        #expect(controller.daysMessage.stringValue == "")
    }

    @Test func saysWhenTheFileWasMissing() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appending(path: "clipboard.sqlite"))
        let stub = SettingsSystemStub()
        defer { withExtendedLifetime(stub) {} }
        let controller = SettingsController(
            store: SettingsStore(file: folder.appending(path: "settings.json")),
            hotKeys: HotKeys(register: HotKeyStub().register), system: stub.system)
        #expect(controller.daysMessage.stringValue == """
            The settings file was missing. Clipboard history is kept until you choose a time.
            """)
    }

    @Test func everythingFitsInTheWindow() throws {
        let fixture = try WindowFixture()
        fixture.controller.open()
        let content = try #require(fixture.controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        for view in [fixture.controller.quitButton, fixture.controller.appsList, fixture.controller.foldersList] {
            #expect(content.bounds.contains(view.convert(view.bounds, to: content)))
        }
    }
}
