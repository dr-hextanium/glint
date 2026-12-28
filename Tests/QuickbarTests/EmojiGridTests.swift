import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

@MainActor private final class LetterSource: ResultSource {
    func results(for query: String) -> [ResultItem] {
        let open = Action(id: "open", title: "Open", symbol: "app", shortcut: nil, confirm: nil) {}
        return [ResultItem(
            id: "app", title: "App \(query)", detail: nil, kind: "Application", icon: nil, mainAction: open,
            otherActions: [])]
    }
}

@MainActor struct EmojiGridTests {
    private final class Notes {
        var pasted: [String] = []
        var copied: [String] = []
    }

    private let notes = Notes()
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let emoji: EmojiSource
    private let bar: BarController

    init() {
        emoji = EmojiSource(
            usage: usage, paste: { [notes] in notes.pasted.append($0) }, copy: { [notes] in notes.copied.append($0) })
        let names = ["fire", "fire engine"] + (2..<20).map { "face \($0)" }
        emoji.index = EmojiIndex(names.enumerated().map { Emoji(symbol: "\($0)", name: $1, keywords: ["any"]) })
        bar = BarController(sources: [LetterSource()], usage: usage, grid: emoji, panel: OffscreenPanel())
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    private func type(_ text: String) throws {
        let editor = try #require(bar.panel.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func left() throws { try bar.panel.press(123, "\u{F702}") }
    private func right() throws { try bar.panel.press(124, "\u{F703}") }
    private func down() throws { try bar.panel.press(125, "\u{F701}") }
    private func up() throws { try bar.panel.press(126, "\u{F700}") }
    private var ids: [String] { bar.items.map(\.id) }

    private var footer: [String] {
        bar.list.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
    }

    @Test func colonInFrontOpensTheGrid() throws {
        try type(":fire")
        #expect(bar.list.showsGrid)
        #expect(ids == ["emoji:0", "emoji:1"])
        try type(" en")
        #expect(ids == ["emoji:1"])

        bar.queryChanged("a:fire")
        #expect(!bar.list.showsGrid)
        #expect(ids == ["app"])
        bar.queryChanged("")
        #expect(!bar.list.showsGrid)
        #expect(bar.items.isEmpty)
        bar.queryChanged(":zzzz")
        #expect(bar.items.isEmpty)
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
    }

    @Test func arrowsMoveInTheGrid() throws {
        try type(":")
        #expect(ids.count == 20)
        try left()
        try up()
        #expect(bar.selection == 0)
        try right()
        try right()
        try down()
        #expect(bar.selection == 10)
        try left()
        #expect(bar.selection == 9)
        try up()
        #expect(bar.selection == 1)
        // There is no emoji right above or below, so up stays and down takes the last one.
        try up()
        #expect(bar.selection == 1)
        for _ in 0..<6 { try right() }
        try down()
        try down()
        #expect(bar.selection == 19)
        try down()
        try right()
        #expect(bar.selection == 19)
        #expect(bar.panel.input.currentEditor()?.selectedRange == NSRange(location: 1, length: 0))
    }

    @Test func leftAndRightMoveTheCursorInAList() throws {
        try type("ab")
        try left()
        #expect(bar.selection == 0)
        #expect(bar.panel.input.currentEditor()?.selectedRange.location == 1)
    }

    @Test func footerNamesTheSelectedEmoji() throws {
        try type(":")
        #expect(footer.contains("Fire"))
        try right()
        #expect(footer.contains("Fire engine"))
        #expect(footer.contains { $0.hasPrefix("Paste") })
        bar.showError("Could not copy.")
        #expect(footer.contains("Could not copy."))
        #expect(!footer.contains("Fire engine"))
        bar.queryChanged("app")
        #expect(!footer.contains("Fire"))
    }

    @Test func enterPastesAndCommandEnterCopies() throws {
        try type(":fire")
        try bar.panel.press(36, "\r")
        #expect(notes.pasted == ["0"])
        #expect(!bar.panel.isVisible)
        #expect(usage.score(id: "emoji:0") == 1)

        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
        try type(":fire")
        try right()
        try bar.panel.press(36, "\r", .command)
        #expect(notes.copied == ["1"])
        #expect(notes.pasted == ["0"])
    }

    @Test func actionsHaveTheirOrderAndPinsStayOutOfTheEmptyBar() throws {
        try type(":")
        try right()
        let actions = bar.items[1].actions
        #expect(actions.map(\.title) == ["Paste", "Copy", "Copy Name", "Pin"])
        for action in actions {
            #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil, "\(action.symbol)")
        }
        actions[2].perform()
        #expect(notes.copied == ["fire engine"])

        try bar.panel.press(47, ".", .command)
        #expect(ids.first == "emoji:1")
        #expect(bar.selection == 0)
        #expect(bar.items[0].actions.last?.title == "Unpin")
        bar.queryChanged("")
        #expect(bar.items.isEmpty)
        #expect(usage.favorites == ["emoji:1"])
    }

    @Test func gridDrawsItsItemsAndReusesItsViews() throws {
        try type(":")
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        #expect(bar.list.frame.height == 3 * EmojiGrid.rowHeight + 48)
        #expect(bar.list.grid.shown(row: 0) == (0..<8).map { "emoji:\($0)" })
        #expect(bar.list.grid.shown(row: 2) == (16..<20).map { "emoji:\($0)" })
        let row = bar.list.grid.table.view(atColumn: 0, row: 0, makeIfNecessary: false)
        try type("fire")
        #expect(bar.list.grid.shown(row: 0) == ["emoji:0", "emoji:1"])
        #expect(bar.list.grid.shown(row: 1).isEmpty)
        #expect(row != nil)
        #expect(bar.list.grid.table.view(atColumn: 0, row: 0, makeIfNecessary: false) === row)
    }

    @Test func gridScrollsToTheSelection() throws {
        emoji.index = EmojiIndex((0..<100).map { Emoji(symbol: "\($0)", name: "face \($0)", keywords: []) })
        try type(":")
        let table = bar.list.grid.table
        func firstVisible() -> Int { table.rows(in: table.visibleRect).location }
        for _ in 0..<5 { try down() }
        #expect(firstVisible() == 0)
        try down()
        #expect(firstVisible() == 1)
        try type("face")
        #expect(firstVisible() == 0)
    }

    @Test func clickPastesTheEmojiUnderIt() throws {
        try type(":")
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        let table = bar.list.grid.table
        let row = table.convert(table.rect(ofRow: 1), to: nil)
        let point = NSPoint(x: row.minX + EmojiGrid.margin + 2.5 * EmojiGrid.cellWidth, y: row.midY)
        let target = try #require(bar.panel.contentView?.hitTest(point))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: bar.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
        }
        #expect(notes.pasted == ["10"])
    }

    @Test func loadingFillsTheOpenGrid() async throws {
        emoji.index = EmojiIndex([])
        emoji.onChange = { [bar] in bar.refresh() }
        try type(":fire")
        #expect(bar.items.isEmpty)
        #expect(emoji.isLoading)
        await emoji.load()
        #expect(!emoji.isLoading)
        #expect(ids.first == "emoji:🔥")
        #expect(bar.items.allSatisfy { $0.icon != nil })
    }

    /// The images reach the layers while the bar is hidden, and nothing of it is left to see.
    @Test func gridWarmsUpWithItsImagesWhileHidden() async throws {
        let emoji = EmojiSource(usage: usage, paste: { _ in }, copy: { _ in })
        await emoji.load()
        let bar = BarController(sources: [], usage: usage, grid: emoji, panel: OffscreenPanel())
        func drawn(_ view: NSView) -> Int {
            (view.accessibilityRole() == .image && view.layer?.contents != nil ? 1 : 0)
                + view.subviews.map(drawn).reduce(0, +)
        }
        bar.panel.orderFrontRegardless()
        bar.warmUpGrid()
        #expect(drawn(bar.list) == 0)

        bar.panel.orderOut(nil)
        bar.warmUpGrid()
        #expect(drawn(bar.list) >= EmojiGrid.columns * EmojiGrid.maxRows)
        #expect(!bar.panel.isVisible)
        #expect(!bar.panel.isKeyWindow)
        #expect(bar.items.isEmpty)
        #expect(!bar.list.showsGrid)
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
    }
}
