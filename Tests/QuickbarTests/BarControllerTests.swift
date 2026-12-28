import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

@MainActor private final class StubSource: ResultSource {
    var titles = ["Discord", "Disk Utility", "Dictionary"]
    var performed: [String] = []
    var whenPerformed: () -> Void = {}

    /// Answers an empty query too, so the tests show that the bar does not ask.
    func results(for query: String) -> [ResultItem] {
        titles.filter { query.isEmpty || $0.lowercased().contains(query) }.map { title in
            let open = Action(id: "open", title: "Open \(title)", symbol: "app", shortcut: nil, confirm: nil) { [unowned self] in
                performed.append(title)
                whenPerformed()
            }
            let other = Action(id: "other", title: "Other", symbol: "app", shortcut: nil, confirm: nil) { [unowned self] in
                performed.append("other")
            }
            return ResultItem(
                id: title, title: title, detail: nil, kind: "Application", icon: nil, mainAction: open,
                otherActions: [other])
        }
    }
}

/// Collects what the input holds after each change in the editor.
@MainActor private final class TypingWatcher: NSObject {
    private let panel: BarPanel
    private(set) var typed: [String] = []

    init(_ panel: BarPanel) {
        self.panel = panel
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(changed), name: NSText.didChangeNotification, object: nil)
    }

    @objc private func changed(_ note: Notification) {
        guard let text = note.object as? NSTextView, text.window === panel else { return }
        typed.append(text.string)
    }
}

@MainActor struct BarControllerTests {
    private let source = StubSource()
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let bar: BarController

    init() { bar = BarController(sources: [source], usage: usage, panel: OffscreenPanel()) }

    private var titles: [String] { bar.items.map(\.title) }

    private func orderIn() {
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    private func editor() throws -> NSTextView {
        try #require(bar.panel.input.currentEditor() as? NSTextView)
    }

    private func press(_ keyCode: UInt16, _ characters: String) throws {
        try bar.panel.press(keyCode, characters)
    }

    @Test func queryFillsItemsAndSelectsTheFirst() {
        bar.queryChanged("dis")
        #expect(titles == ["Discord", "Disk Utility"])
        #expect(bar.selection == 0)
        bar.move(1)
        bar.queryChanged("di")
        #expect(titles == ["Discord", "Disk Utility", "Dictionary"])
        #expect(bar.selection == 0)
    }

    /// Or the owner would wait for what AppKit loads at the first letter.
    @Test func warmingUpTypesALetterAndLeavesNothing() throws {
        let watcher = TypingWatcher(bar.panel)
        bar.warmUp(in: NSRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(watcher.typed == ["a"])
        #expect(!bar.panel.isVisible)
        #expect(bar.panel.input.stringValue.isEmpty)
        #expect(bar.items.isEmpty)
        #expect(source.performed.isEmpty)
        #expect(bar.panel.undoManager?.canUndo != true)
        orderIn()
        try press(2, "d")
        #expect(bar.panel.input.stringValue == "d")
        #expect(titles == ["Discord", "Disk Utility", "Dictionary"])
    }

    @Test func sourcesFollowEachOther() {
        let second = StubSource()
        second.titles = ["Distance"]
        let bar = BarController(sources: [source, second], usage: usage, panel: OffscreenPanel())
        bar.queryChanged("dis")
        #expect(bar.items.map(\.title) == ["Discord", "Disk Utility", "Distance"])
    }

    @Test func moveStopsAtBothEnds() {
        bar.queryChanged("di")
        bar.move(-1)
        #expect(bar.selection == 0)
        for _ in 0..<5 { bar.move(1) }
        #expect(bar.selection == 2)
        bar.move(-1)
        #expect(bar.selection == 1)
    }

    @Test func emptyQueryAndNoMatchesShowNothing() {
        for query in ["", "zzz"] {
            bar.queryChanged("dis")
            bar.queryChanged(query)
            #expect(bar.items.isEmpty)
            #expect(bar.panel.frame.height == BarPanel.inputHeight)
            bar.move(1)
            bar.runSelected()
            #expect(bar.selection == 0)
        }
        #expect(source.performed.isEmpty)
    }

    @Test func runningPerformsTheFirstActionAfterHiding() {
        orderIn()
        var wasVisible: Bool?
        source.whenPerformed = { [bar] in wasVisible = bar.panel.isVisible }
        bar.queryChanged("dis")
        bar.move(1)
        bar.runSelected()
        #expect(source.performed == ["Disk Utility"])
        #expect(wasVisible == false)
        #expect(usage.pickScore(id: "Disk Utility", query: "dis") == 1)
        #expect(usage.score(id: "Discord") == 0)
        #expect(bar.items.isEmpty)
    }

    /// Typing, arrows and Enter through the real key path.
    @Test func keysReachTheList() throws {
        orderIn()
        try editor().insertText("dis", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(titles == ["Discord", "Disk Utility"])
        try press(125, "\u{F701}")
        #expect(bar.selection == 1)
        try press(126, "\u{F700}")
        #expect(bar.selection == 0)
        try press(125, "\u{F701}")
        try press(36, "\r")
        #expect(source.performed == ["Disk Utility"])
        #expect(!bar.panel.isVisible)
    }

    /// The benchmark gives every letter the same key code, so the text must come from the characters.
    @Test func benchmarkKeysTypeTheirLetter() throws {
        orderIn()
        for letter in "Zoé 2.x" {
            bar.panel.sendEvent(try #require(Bench.keyEvent(letter, in: bar.panel)))
        }
        #expect(try editor().string == "Zoé 2.x")
    }

    @Test func enterDuringCompositionOnlyConfirmsIt() throws {
        orderIn()
        let editor = try editor()
        editor.setMarkedText(
            "dis", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        #expect(bar.control(bar.panel.input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline)))
        #expect(!editor.hasMarkedText())
        #expect(editor.string == "dis")
        #expect(bar.panel.isVisible)
        #expect(source.performed.isEmpty)
        #expect(titles == ["Discord", "Disk Utility"])

        #expect(bar.control(bar.panel.input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline)))
        #expect(source.performed == ["Discord"])
    }

    @Test func escapeClearsTheListThenCloses() throws {
        orderIn()
        try editor().insertText("dis", replacementRange: NSRange(location: NSNotFound, length: 0))
        try press(53, "\u{1B}")
        #expect(bar.items.isEmpty)
        #expect(bar.panel.frame.height == BarPanel.inputHeight)
        #expect(bar.panel.isVisible)
        // Typing goes on in the same place.
        try editor().insertText("dic", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(titles == ["Dictionary"])
        try press(53, "\u{1B}")
        try press(53, "\u{1B}")
        #expect(!bar.panel.isVisible)
    }

    @Test func closingClearsAndReports() {
        var closed = 0
        bar.onHide = { closed += 1 }
        orderIn()
        bar.queryChanged("dis")
        bar.panel.resignKey()
        #expect(bar.items.isEmpty)
        #expect(closed == 1)
    }

    @Test func barGrowsDownwardToAtMostEightRows() {
        orderIn()
        let top = bar.panel.frame.maxY
        source.titles = (1...20).map { "App \($0)" }
        bar.queryChanged("app 1")
        let eight = bar.panel.frame.height
        #expect(titles.count == 11)
        #expect(bar.panel.frame.maxY == top)
        bar.queryChanged("app")
        #expect(bar.panel.frame.height == eight)
        bar.queryChanged("app 20")
        #expect(bar.panel.frame.height == eight - 7 * ResultList.rowHeight)
        #expect(bar.panel.frame.maxY == top)
    }

    @Test func listScrollsOnlyWhenTheSelectionLeavesIt() {
        orderIn()
        source.titles = (1...20).map { "App \($0)" }
        bar.queryChanged("app")
        func firstVisible() -> Int { bar.list.table.rows(in: bar.list.table.visibleRect).location }
        bar.move(7)
        #expect(firstVisible() == 0)
        bar.move(1)
        #expect(firstVisible() == 1)
        bar.queryChanged("app 1")
        #expect(firstVisible() == 0)
    }

    @Test func titlesThatFitAreNotCut() throws {
        orderIn()
        source.titles = ["Discord", "Adobe Creative Cloud Diagnostics", "Disk Utility"]
        bar.queryChanged("di")
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        for row in 0..<3 {
            let cell = try #require(bar.list.table.view(atColumn: 0, row: row, makeIfNecessary: false))
            let text = try #require(cell.subviews.compactMap { $0 as? RowText }.first)
            #expect(text.accessibilityLabel()?.hasPrefix(bar.items[row].title) == true)
            let frames = text.frames()
            #expect(frames[0].width >= title(row).size().width)
            #expect(frames[0].maxX < frames[2].minX)
            #expect(frames[2].maxX == text.bounds.maxX)
        }
        func title(_ row: Int) -> NSAttributedString {
            NSAttributedString(
                string: bar.items[row].title, attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium)])
        }
    }

    @Test func longTitleIsCutBeforeTheKind() {
        let text = RowText(frame: NSRect(x: 0, y: 0, width: 400, height: 44))
        text.show(title: String(repeating: "Long ", count: 40), detail: "Detail", kind: "Application")
        let frames = text.frames()
        #expect(frames[0].maxX == frames[2].minX - 12)
        #expect(frames[1].width == 0)
        #expect(frames[2].maxX == 400)
    }

    @Test func refreshKeepsTheSelectedItem() {
        bar.queryChanged("di")
        bar.move(1)
        source.titles = ["Discus", "Discord", "Disk Utility"]
        bar.refresh()
        #expect(titles == ["Discus", "Discord", "Disk Utility"])
        #expect(bar.selection == 2)

        source.titles = ["Discus", "Discord"]
        bar.refresh()
        #expect(bar.selection == 0)

        source.titles = []
        bar.refresh()
        #expect(bar.items.isEmpty)
        #expect(bar.selection == 0)
    }

    @Test func errorShowsUntilTheNextQuery() {
        orderIn()
        bar.showError("Could not open Discord.")
        #expect(bar.message == "Could not open Discord.")
        #expect(bar.panel.frame.height > BarPanel.inputHeight)
        bar.refresh()
        #expect(bar.message != nil)
        bar.queryChanged("dis")
        #expect(bar.message == nil)
    }

    @Test func errorReopensAClosedBar() {
        var reopened = 0
        bar.reopen = { reopened += 1; orderIn() }
        bar.showError("Could not open Discord.")
        #expect(reopened == 1)
        bar.showError("Could not open Discord.")
        #expect(reopened == 1)
        #expect(bar.message != nil)
        bar.panel.hide()
        #expect(bar.message == nil)
    }

    @Test func clickRunsTheRowAndKeepsTheKeyboard() throws {
        orderIn()
        bar.queryChanged("di")
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        let table = bar.list.table
        let row = table.convert(table.rect(ofRow: 1), to: nil)
        let point = NSPoint(x: row.minX + 60, y: row.midY)
        // The panel only passes clicks on while it is on screen, so this goes to the view the click would reach.
        let target = try #require(bar.panel.contentView?.hitTest(point))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: bar.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
            if type == .leftMouseDown {
                #expect(source.performed.isEmpty)
                #expect(bar.panel.input.currentEditor() != nil)
            }
        }
        #expect(source.performed == ["Disk Utility"])
    }
}
