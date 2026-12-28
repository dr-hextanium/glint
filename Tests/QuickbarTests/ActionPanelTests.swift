import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

/// Stands in for everything the app actions do outside Quickbar. Only takes notes.
@MainActor final class SystemStub {
    var calls: [String] = []
    var messages: [String] = []
    var isRunning = false
    /// How often something asked whether an app is running.
    var lookups = 0
    var error: any Error = CocoaError(.fileReadUnknown)
    var works = true
    var ghostty: URL?

    var actions: FinderActions {
        func note(_ call: String) -> Bool {
            calls.append(call)
            return works
        }
        let error = error
        var actions = FinderActions(
            open: { app, _ in _ = note("open \(app.name)") },
            reveal: { _ = note("reveal \($0.path)") },
            showInfo: { url, done in done(note("info \(url.path)") ? nil : error) },
            isRunning: { [unowned self] _ in
                lookups += 1
                return isRunning
            },
            quit: { note("quit \($0.name)") },
            trash: { url, done in done(note("trash \(url.path)") ? nil : error) },
            copy: { note("copy \($0)") },
            openFolder: { url, app, done in
                done(note("open \(url.path) in \(app?.lastPathComponent ?? "Finder")") ? nil : error)
            },
            ghostty: { [unowned self] in ghostty })
        actions.onFailure = { [unowned self] in messages.append($0) }
        return actions
    }
}

private extension FinderActions {
    /// The full list, as the panel gets it.
    @MainActor func appActions(for app: AppEntry, usage: UsageStore) -> [Action] {
        [mainAction(for: app)] + otherActions(for: app, usage: usage)
    }
}

@MainActor private func makeAppEntry(
    _ path: String = "/nowhere/Discord.app", name: String = "Discord", bundleID: String? = "com.hnc.Discord"
) -> AppEntry {
    AppEntry(url: URL(fileURLWithPath: path, isDirectory: true), name: name, bundleID: bundleID)
}

@MainActor private func makeUsage() -> UsageStore {
    UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
}

@MainActor struct AppActionTests {
    private let system = SystemStub()
    private let usage = makeUsage()

    private func action(_ id: String, _ app: AppEntry) throws -> Action {
        try #require(system.actions.appActions(for: app, usage: usage).first { $0.id == id })
    }

    /// Runs `body` with a fake app on disk.
    private func withApp(_ body: (AppEntry) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quickbar-tests-\(UUID().uuidString)")
        let app = folder.appendingPathComponent("Discord.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(makeAppEntry(app.path))
    }

    @Test func actionsHaveTheirOrderAndShortcuts() {
        system.isRunning = true
        let actions = system.actions.appActions(for: makeAppEntry(), usage: usage)
        let expected: [(String, Shortcut?)] = [
            ("Open Application", Shortcut(key: "\r", modifiers: [])),
            ("Show in Finder", Shortcut(key: "\r", modifiers: .command)),
            ("Show Info in Finder", Shortcut(key: "i", modifiers: .command)),
            ("Show Package Contents", Shortcut(key: "i", modifiers: [.option, .command])),
            ("Add to Favorites", Shortcut(key: "f", modifiers: [.shift, .command])),
            ("Copy Name", nil), ("Copy Path", nil), ("Copy Bundle Identifier", nil), ("Quit", nil),
            ("Reset Ranking", nil), ("Move to Trash", nil),
        ]
        #expect(actions.map(\.title) == expected.map(\.0))
        #expect(actions.map(\.shortcut) == expected.map(\.1))
        #expect(actions.filter { $0.confirm != nil }.map(\.title) == ["Move to Trash"])
        #expect(actions.last?.confirm == "Move Discord to Trash? Press Enter again")
        #expect(actions.filter(\.keepsOpen).map(\.title) == ["Add to Favorites", "Reset Ranking"])
        #expect(Set(actions.map(\.id)).count == actions.count)
        for action in actions {
            #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil, "\(action.symbol)")
        }
    }

    @Test func actionsThatDoNotApplyAreLeftOut() {
        func titles(_ app: AppEntry) -> [String] { system.actions.appActions(for: app, usage: usage).map(\.title) }
        #expect(!titles(makeAppEntry()).contains("Quit"))
        #expect(!titles(makeAppEntry(bundleID: nil)).contains("Copy Bundle Identifier"))
        system.isRunning = true
        let finder = titles(makeAppEntry(
            "/System/Library/CoreServices/Finder.app", name: "Finder", bundleID: "com.apple.finder"))
        #expect(!finder.contains("Quit"))
        #expect(!finder.contains("Move to Trash"))
        // In /Applications this one is a link into /System.
        #expect(!titles(makeAppEntry("/Applications/Safari.app", name: "Safari")).contains("Move to Trash"))
    }

    @Test func favoriteCanBeRemoved() throws {
        let app = makeAppEntry()
        try action("favorite", app).perform()
        #expect(usage.favorites == ["/nowhere/Discord.app"])
        #expect(try action("favorite", app).title == "Remove from Favorites")
        try action("favorite", app).perform()
        #expect(usage.favorites.isEmpty)
        #expect(system.calls.isEmpty)
    }

    @Test func actionsReachTheSystem() throws {
        system.isRunning = true
        usage.recordUse(id: "/nowhere/Discord.app", query: "dis")
        try withApp { app in
            for action in system.actions.appActions(for: app, usage: usage) { action.perform() }
            let path = app.url.path
            #expect(system.calls == [
                "open Discord", "reveal \(path)", "info \(path)", "reveal \(path)/Contents", "copy Discord",
                "copy \(path)", "copy com.hnc.Discord", "quit Discord", "trash \(path)",
            ])
        }
        #expect(system.messages.isEmpty)
        try action("reset", makeAppEntry()).perform()
        #expect(usage.score(id: "/nowhere/Discord.app") == 0)
    }

    @Test func failuresAreReported() async throws {
        system.isRunning = true
        system.works = false
        try withApp { app in
            for id in ["info", "copyName", "quit", "trash"] { try action(id, app).perform() }
        }
        for _ in 0..<1000 where system.messages.count < 4 { await Task.yield() }
        #expect(Set(system.messages) == [
            "Could not show info for Discord.", "Could not copy.", "Could not quit Discord.",
            "Could not move Discord to Trash.",
        ])
    }

    @Test func deniedPermissionSaysWhereToAllowIt() async throws {
        system.works = false
        system.error = FinderActions.ScriptError(
            status: 1, output: "148:156: execution error: Not authorized to send Apple events to Finder. (-1743)\n")
        try withApp { try action("info", $0).perform() }
        for _ in 0..<1000 where system.messages.isEmpty { await Task.yield() }
        #expect(system.messages == [
            "Allow Quickbar to control Finder in System Settings, Privacy & Security, Automation."
        ])
    }

    @Test func onlyTheDeniedPermissionErrorCounts() {
        func isDenied(_ output: String) -> Bool {
            FinderActions.ScriptError(status: 1, output: output).isPermissionDenied
        }
        #expect(isDenied("148:156: execution error: Not authorized to send Apple events to Finder. (-1743)\n"))
        // The text depends on the language of the Mac, the number does not.
        #expect(isDenied("0:9: execution error: Nicht autorisiert. (-1743)"))
        #expect(!isDenied("12:40: execution error: File /Applications/Foo.app wasn\u{2019}t found. (-43)\n"))
        #expect(!isDenied("12:40: execution error: File /Applications/Foo (-1743).app wasn\u{2019}t found. (-43)\n"))
        #expect(!isDenied("execution error: Finder got an error: AppleEvent timed out. (-1712)\n"))
        #expect(!isDenied(""))
    }

    /// With a shell standing in for the script.
    @Test func errorOutputOfAProgramIsRead() async {
        func run(_ command: String) async -> (any Error)? {
            await withCheckedContinuation { done in
                FinderActions.run("/bin/sh", ["-c", command]) { done.resume(returning: $0) }
            }
        }
        #expect(await run("echo ignored >&2") == nil)
        let failure = await run("echo 'Not authorized. (-1743)' >&2; exit 3") as? FinderActions.ScriptError
        #expect(failure?.status == 3)
        #expect(failure?.output == "Not authorized. (-1743)\n")
    }

    /// Finder would say nothing at all.
    @Test func missingAppIsReportedInsteadOfShown() throws {
        for id in ["show", "info", "contents"] { try action(id, makeAppEntry()).perform() }
        #expect(system.calls.isEmpty)
        #expect(system.messages == [
            "Could not show Discord in Finder.", "Could not show info for Discord.",
            "Could not show the contents of Discord.",
        ])
    }

    @Test func copyReplacesWhatIsOnThePasteboard() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("quickbar-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(FinderActions.copy("one", to: pasteboard))
        #expect(FinderActions.copy("two", to: pasteboard))
        #expect(pasteboard.string(forType: .string) == "two")
    }

    /// Which of the running copies with the app's bundle identifier Quit ends.
    @Test func quitFindsTheRunningCopiesOfThisApp() {
        func copies(_ app: String, _ running: String...) -> [String] {
            FinderActions.copies(
                of: URL(fileURLWithPath: app), among: running.map { URL(fileURLWithPath: $0) }).map(\.path)
        }
        let home = URL.homeDirectory.path
        let (foo, download) = ("/Applications/Foo.app", "\(home)/Downloads/Foo.app")
        let build = "\(home)/dev/foo/build/Release/Foo.app"
        #expect(copies(foo, foo) == [foo])
        #expect(copies(foo, download, foo) == [foo])
        #expect(copies(foo, download).isEmpty)
        #expect(copies(foo, build).isEmpty)
        #expect(copies(foo, build, foo) == [foo])
        #expect(copies(foo).isEmpty)
        // Opened twice.
        #expect(copies(foo, foo, foo) == [foo, foo])

        // Discord's updater keeps the copy that runs here.
        let discord = "\(home)/Library/Application Support/discord/0.0.1/Discord.app"
        #expect(copies("/Applications/Discord.app", discord) == [discord])
        #expect(copies("/Applications/Discord.app", "\(home)/Downloads/Discord.app", discord) == [discord])
        #expect(copies("/Applications/Discord.app", discord, "/Applications/Discord.app") == ["/Applications/Discord.app"])
        #expect(copies(foo, "\(home)/Library/Application Support Old/Foo.app").isEmpty)

        // Two are installed, and only one can be what runs there: the one that macOS opens.
        let both = ["\(home)/Downloads/Discord.app", "/Applications/Discord.app", "\(home)/Applications/Discord.app"]
            .map { URL(fileURLWithPath: $0) }
        let offering = both.filter {
            !FinderActions.copies(of: $0, among: [URL(fileURLWithPath: discord)], installed: both).isEmpty
        }
        #expect(offering.map(\.path) == ["/Applications/Discord.app"])

        #expect(copies("/Applications/Xcode.app", "/Applications/Xcode-beta.app").isEmpty)
        #expect(copies("/Applications/Xcode.app", "\(home)/Applications/Xcode.app").isEmpty)
    }
}

@MainActor private final class PanelSource: ResultSource {
    var titles = ["Discord", "Disk Utility"]
    var performed: [String] = []
    var isVisible: () -> Bool = { false }
    var visibleWhenPerformed: Bool?
    /// How often the full list of actions was made.
    var listsMade = 0

    func results(for query: String) -> [ResultItem] {
        titles.filter { $0.lowercased().contains(query) }.map(item)
    }

    func item(id: String) -> ResultItem? { titles.contains(id) ? item(id) : nil }

    func item(_ title: String) -> ResultItem {
        func action(
            _ name: String, _ shortcut: Shortcut? = nil, confirm: String? = nil, keepsOpen: Bool = false
        ) -> Action {
            Action(id: name, title: name, symbol: "app", shortcut: shortcut, confirm: confirm, keepsOpen: keepsOpen) {
                [unowned self] in
                performed.append("\(name) \(title)")
                visibleWhenPerformed = isVisible()
            }
        }
        func others() -> [Action] {
            listsMade += 1
            return [
                action("Show", Shortcut(key: "\r", modifiers: .command)),
                action("Info", Shortcut(key: "i", modifiers: .command)),
                action("Contents", Shortcut(key: "i", modifiers: [.option, .command])),
                action("Keep", Shortcut(key: "f", modifiers: [.shift, .command]), keepsOpen: true),
                action("Copy", Shortcut(key: "c", modifiers: .command)),
                action("Trash", Shortcut(key: "t", modifiers: .command), confirm: "Trash \(title)?"),
            ]
        }
        return ResultItem(
            id: title, title: title, detail: nil, kind: "Application", icon: nil,
            mainAction: action("Open", Shortcut(key: "\r", modifiers: [])), otherActions: others())
    }
}

@MainActor struct ActionPanelTests {
    private let source = PanelSource()
    private let usage = makeUsage()
    private let bar: BarController

    init() {
        bar = BarController(sources: [source], usage: usage, panel: OffscreenPanel())
        source.isVisible = { [panel = bar.panel] in panel.isVisible }
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    private var actions: ActionPanel { bar.actions }
    private var titles: [String] { actions.visible.map(\.title) }

    /// What the rows read, from the views themselves.
    private var shownTitles: [String] {
        (0..<actions.table.numberOfRows).compactMap { row in
            actions.table.view(atColumn: 0, row: row, makeIfNecessary: true)?.subviews
                .compactMap { ($0 as? RowText)?.accessibilityLabel()?.components(separatedBy: ", ").first }.first
        }
    }

    private func type(_ text: String) throws {
        let editor = try #require(bar.panel.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func enter(isARepeat: Bool = false) throws { try bar.panel.press(36, "\r", isARepeat: isARepeat) }
    private func escape() throws { try bar.panel.press(53, "\u{1B}") }
    private func up() throws { try bar.panel.press(126, "\u{F700}") }
    private func down() throws { try bar.panel.press(125, "\u{F701}") }
    private func commandK() throws { try bar.panel.press(40, "k", .command) }

    /// Opens the panel for Discord with Move to Trash asking.
    private func askToTrash() throws {
        try commandK()
        try type("tra")
        #expect(shownTitles == ["Trash"])
        try enter()
        #expect(actions.isConfirming)
    }

    @Test func filterKeepsTheActionOrder() {
        let system = SystemStub()
        let app = makeAppEntry()
        actions.open(for: ResultItem(
            id: "a", title: "Discord", detail: nil, kind: "", icon: nil,
            mainAction: system.actions.mainAction(for: app),
            otherActions: system.actions.otherActions(for: app, usage: usage)))
        #expect(actions.visible.count == 10)
        actions.filter("pack")
        #expect(titles == ["Show Package Contents"])
        actions.filter("copy")
        #expect(titles == ["Copy Name", "Copy Path", "Copy Bundle Identifier"])
        actions.filter("zzz")
        #expect(titles.isEmpty)
        actions.filter(" ")
        #expect(actions.visible.count == 10)
    }

    @Test func typingMovingAndEnterNeverMakeTheFullList() throws {
        usage.toggleFavorite(id: "Discord")
        bar.refresh()
        try type("dis")
        try down()
        try up()
        bar.refresh()
        try enter()
        #expect(source.performed == ["Open Discord"])
        #expect(usage.pickScore(id: "Discord", query: "dis") == 1)
        #expect(source.listsMade == 0)

        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
        try type("dis")
        try commandK()
        #expect(source.listsMade == 1)
        #expect(titles.first == bar.items[0].mainAction.title)
        try escape()
        try bar.panel.press(34, "i", .command)
        #expect(source.listsMade == 2)
        #expect(source.performed.last == "Info Discord")
    }

    /// The same with real app results.
    @Test func typingMovingAndEnterNeverLookUpRunningApps() throws {
        let system = SystemStub()
        let apps = AppSource(icons: IconCache(), usage: usage, actions: system.actions)
        apps.apps = [makeAppEntry(), makeAppEntry("/nowhere/Disk Utility.app", name: "Disk Utility")]
        let bar = BarController(sources: [apps], usage: usage, panel: OffscreenPanel())
        bar.queryChanged("dis")
        bar.move(1)
        #expect(bar.items.count == 2)
        #expect(system.lookups == 0)
        bar.runSelected()
        #expect(system.calls.count == 1)
        #expect(system.lookups == 0)
        bar.queryChanged("dis")
        bar.panel.orderFrontRegardless()
        try bar.panel.press(40, "k", .command)
        #expect(system.lookups == 1)
        #expect(bar.actions.visible.first?.title == "Open Application")
    }

    /// The longest message, beside the footer of a list.
    @Test func permissionMessageIsNotCut() throws {
        let system = SystemStub()
        let apps = AppSource(icons: IconCache(), usage: usage, actions: system.actions)
        apps.apps = [makeAppEntry()]
        let bar = BarController(sources: [apps], usage: usage, panel: OffscreenPanel())
        bar.panel.orderFrontRegardless()
        bar.queryChanged("dis")
        bar.showError(FinderActions.permissionMessage)
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        let label = try #require(bar.list.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue == FinderActions.permissionMessage })
        #expect(label.frame.width >= label.cell?.cellSize.width ?? .infinity)
    }

    @Test func panelHasItsOwnTypingAndArrows() throws {
        try type("dis")
        try down()
        try commandK()
        #expect(actions.isOpen)
        #expect(titles.first == "Open")
        #expect(titles.count == 7)
        try up()
        #expect(actions.selection == 0)
        for _ in 0..<9 { try down() }
        #expect(actions.selection == 6)
        try type("co")
        #expect(titles == ["Contents", "Copy"])
        #expect(actions.selection == 0)
        #expect(bar.selection == 1)
        #expect(bar.items.count == 2)
        #expect(bar.panel.input.stringValue == "dis")
        try down()
        try enter()
        #expect(source.performed == ["Copy Disk Utility"])
        #expect(!actions.isOpen)
    }

    @Test func escapeAndCommandKCloseOnlyThePanel() throws {
        try type("dis")
        try down()
        for close in [escape, commandK] {
            try commandK()
            try type("zzz")
            try enter()
            try close()
            #expect(!actions.isOpen)
            #expect(bar.panel.isVisible)
            #expect(bar.selection == 1)
        }
        // Typing goes on where it was, with nothing selected that it would replace.
        try type("k")
        #expect(bar.panel.input.stringValue == "disk")
        #expect(bar.items.map(\.title) == ["Disk Utility"])
        #expect(source.performed.isEmpty)
        // Opening again starts with all actions.
        try escape()
        try type("dis")
        try commandK()
        #expect(titles.count == 7)
        #expect(actions.search.stringValue.isEmpty)
    }

    @Test func nothingToActOnOpensNothing() throws {
        try commandK()
        #expect(!actions.isOpen)
        try type("zzz")
        try commandK()
        try bar.panel.press(34, "i", .command)
        #expect(!actions.isOpen)
        #expect(source.performed.isEmpty)
    }

    @Test func shortcutsNeedTheExactModifiers() throws {
        try type("dis")
        try bar.panel.press(34, "i", [.command, .shift])
        try bar.panel.press(34, "i", [.command, .control])
        #expect(source.performed.isEmpty)
        try bar.panel.press(34, "i", [.option, .command, .capsLock])
        #expect(source.performed == ["Contents Discord"])
        #expect(source.visibleWhenPerformed == false)
    }

    @Test func shortcutRunsForTheSelectedRowWithThePanelClosedOrOpen() throws {
        try type("dis")
        try down()
        // With Shift, the key arrives as a capital.
        try bar.panel.press(3, "F", [.shift, .command])
        try commandK()
        try type("open")
        try bar.panel.press(36, "\r", .command)
        #expect(source.performed == ["Keep Disk Utility", "Show Disk Utility"])
    }

    /// macOS offers keys with Command here first, before the menu.
    @Test func shortcutWorksAsAKeyEquivalent() throws {
        try type("dis")
        func event(_ key: String, _ code: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: bar.panel.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code))
        }
        #expect(try !bar.panel.performKeyEquivalent(with: event("v", 9)))
        #expect(try bar.panel.performKeyEquivalent(with: event("i", 34)))
        #expect(source.performed == ["Info Discord"])
    }

    /// On a Russian layout, the keys arrive as Cyrillic letters.
    @Test func shortcutsWorkWithoutLatinLetters() throws {
        bar.latinCharacter = { [40: "k", 34: "i", 3: "f"][$0] }
        try type("dis")
        try bar.panel.press(40, "\u{43B}", .command)
        #expect(bar.actions.isOpen)
        try bar.panel.press(40, "\u{43B}", .command)
        #expect(!bar.actions.isOpen)
        try bar.panel.press(34, "\u{448}", .command)
        #expect(source.performed == ["Info Discord"])
        // One that types a Latin letter keeps it, wherever it is.
        try type("dis")
        try bar.panel.press(3, "i", .command)
        #expect(source.performed == ["Info Discord", "Info Discord"])
        // A key without any does nothing.
        try type("dis")
        try bar.panel.press(19, "\u{E9}", .command)
        #expect(source.performed.count == 2)
    }

    @Test func textEditingWinsWhileTextIsSelected() throws {
        try type("dis")
        let editor = try #require(bar.panel.input.currentEditor())
        editor.selectedRange = NSRange(location: 0, length: 3)
        let copy = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: bar.panel.windowNumber, context: nil, characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8))
        #expect(!bar.panel.performKeyEquivalent(with: copy))
        #expect(source.performed.isEmpty)
        // Info is no editing command.
        editor.selectedRange = NSRange(location: 3, length: 0)
        #expect(bar.panel.performKeyEquivalent(with: copy))
        #expect(source.performed == ["Copy Discord"])
    }

    @Test func holdingAKeyRunsNothingAgain() throws {
        try type("dis")
        try bar.panel.press(3, "f", [.shift, .command], isARepeat: true)
        try enter(isARepeat: true)
        #expect(source.performed.isEmpty)
        try askToTrash()
        try enter(isARepeat: true)
        #expect(source.performed.isEmpty)
        #expect(actions.isConfirming)
    }

    @Test func confirmedActionNeedsASecondEnter() throws {
        try type("dis")
        try askToTrash()
        #expect(source.performed.isEmpty)
        #expect(bar.panel.isVisible)
        #expect(shownTitles == ["Trash Discord?"])
        try enter()
        #expect(source.performed == ["Trash Discord"])
        #expect(!bar.panel.isVisible)
    }

    @Test func anythingElseCancelsTheQuestion() throws {
        try type("dis")
        try askToTrash()
        try type("s")
        #expect(!actions.isConfirming)
        #expect(shownTitles == ["Trash"])

        try escape()
        try askToTrash()
        try up()
        #expect(!actions.isConfirming)

        try escape()
        try askToTrash()
        try escape()
        #expect(!actions.isConfirming)
        try askToTrash()
        #expect(source.performed.isEmpty)
    }

    /// There is no place to ask while the panel is closed.
    @Test func shortcutOfAConfirmedActionOpensThePanelToAsk() throws {
        try type("dis")
        for _ in 0..<2 {
            try bar.panel.press(17, "t", .command)
            #expect(actions.isOpen)
            #expect(actions.isConfirming)
            #expect(actions.visible[actions.selection].title == "Trash")
            #expect(source.performed.isEmpty)
        }
        try enter()
        #expect(source.performed == ["Trash Discord"])
    }

    @Test func onlyTheFirstActionCountsAsUse() throws {
        try type("dis")
        try bar.panel.press(34, "i", .command)
        #expect(usage.score(id: "Discord") == 0)
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
        try type("dis")
        try commandK()
        try enter()
        #expect(source.performed == ["Info Discord", "Open Discord"])
        #expect(usage.pickScore(id: "Discord", query: "dis") == 1)
    }

    @Test func actionThatKeepsTheBarOpenRefreshesTheList() throws {
        try type("dis")
        try down()
        try commandK()
        try type("keep")
        source.titles = ["Discus", "Disk Utility"]
        try enter()
        #expect(source.performed == ["Keep Disk Utility"])
        #expect(source.visibleWhenPerformed == true)
        #expect(bar.panel.isVisible)
        #expect(!actions.isOpen)
        #expect(bar.items.map(\.title) == ["Discus", "Disk Utility"])
        #expect(bar.selection == 1)
        #expect(bar.panel.input.stringValue == "dis")
    }

    @Test func refreshClosesThePanelOnlyWhenItsItemIsGone() throws {
        try type("dis")
        try down()
        try askToTrash()
        source.titles = ["Discus", "Discord", "Disk Utility"]
        bar.refresh()
        #expect(actions.isConfirming)
        #expect(bar.selection == 2)
        source.titles = ["Discord"]
        bar.refresh()
        #expect(!actions.isOpen)
        #expect(!actions.isConfirming)
        #expect(bar.selection == 0)
    }

    @Test func closingTheBarClosesThePanel() throws {
        try type("dis")
        try commandK()
        try type("x")
        bar.panel.resignKey()
        #expect(!actions.isOpen)
        #expect(bar.panel.input.stringValue.isEmpty)
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
    }

    /// With few results the bar is lower than the panel.
    @Test func barMakesRoomForThePanel() throws {
        try type("disc")
        let (before, top) = (bar.panel.frame.height, bar.panel.frame.maxY)
        try commandK()
        #expect(bar.panel.frame.maxY == top)
        #expect(actions.frame.maxY < bar.panel.frame.height - BarPanel.inputHeight)
        #expect(actions.frame.maxX <= BarPanel.width)
        #expect(actions.frame.minY >= ResultList.footerHeight)
        let height = bar.panel.frame.height
        try type("trash")
        #expect(bar.panel.frame.height == height)
        try commandK()
        #expect(bar.panel.frame.height == before)
    }

    @Test func clickBesideThePanelClosesOnlyThePanel() throws {
        func click(_ point: NSPoint) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                bar.panel.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: bar.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }
        try type("dis")
        try down()
        try commandK()
        try click(NSPoint(x: actions.frame.midX, y: actions.frame.maxY - 2))
        #expect(actions.isOpen)
        try click(NSPoint(x: 40, y: bar.list.frame.maxY - 30))
        #expect(!actions.isOpen)
        #expect(bar.panel.isVisible)
        #expect(bar.selection == 1)
        #expect(source.performed.isEmpty)
        try type("k")
        #expect(bar.panel.input.stringValue == "disk")
    }

    /// The question says to press Enter, so a double click must not answer it.
    @Test func clickRunsAnActionButNeverConfirmsOne() throws {
        try type("dis")
        try commandK()
        actions.click(6)
        actions.click(6)
        #expect(actions.isConfirming)
        #expect(source.performed.isEmpty)
        actions.click(99)
        #expect(source.performed.isEmpty)
        actions.click(2)
        #expect(source.performed == ["Info Discord"])
    }

    @Test func emptyBarListsFavorites() throws {
        #expect(bar.items.isEmpty)
        for id in ["Disk Utility", "Gone", "Discord"] { usage.toggleFavorite(id: id) }
        bar.refresh()
        #expect(bar.items.map(\.title) == ["Disk Utility", "Discord"])
        #expect(bar.panel.frame.height > BarPanel.inputHeight)
        try type("disc")
        #expect(bar.items.map(\.title) == ["Discord"])
        try escape()
        #expect(bar.items.map(\.title) == ["Disk Utility", "Discord"])

        // The app comes back.
        source.titles.append("Gone")
        bar.refresh()
        #expect(bar.items.map(\.title) == ["Disk Utility", "Gone", "Discord"])
        try enter()
        #expect(source.performed == ["Open Disk Utility"])
        #expect(usage.score(id: "Disk Utility") == 1)
    }

    @Test func barOpensWithRoomForFavorites() throws {
        let screen = try #require(NSScreen.screens.first)
        usage.toggleFavorite(id: "Discord")
        bar.refresh()
        let height = bar.panel.frame.height
        bar.panel.hide()
        bar.panel.show(in: screen.visibleFrame)
        #expect(bar.items.map(\.title) == ["Discord"])
        #expect(bar.panel.frame.height == height)
        #expect(bar.panel.frame.maxY == BarPanel.frame(in: screen.visibleFrame, contentHeight: 56).maxY)
    }

    @Test func shortcutLabelsUseTheUsualSymbols() {
        #expect(Shortcut(key: "\r", modifiers: []).label == "↵")
        #expect(Shortcut(key: "\r", modifiers: .command).label == "⌘↵")
        #expect(Shortcut(key: "i", modifiers: [.command, .option]).label == "⌥⌘I")
        #expect(Shortcut(key: "f", modifiers: [.command, .shift]).label == "⇧⌘F")
    }
}
