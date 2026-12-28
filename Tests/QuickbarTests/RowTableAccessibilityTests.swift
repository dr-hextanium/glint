import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

/// What VoiceOver gets has to be what the `NSTableView` of before gave, and in addition the text of each row.
@MainActor @Suite struct RowTableAccessibilityTests {
    private final class Rows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        func numberOfRows(in tableView: NSTableView) -> Int { 50 }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? { NSTableCellView() }
    }

    private let window = OffscreenPanel()
    private let table = RowTable(rowHeight: 10) { RowView() }
    private let scroll: NSScrollView

    init() {
        window.setContentHeight(100)
        scroll = table.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 100, height: 40)
        table.label = { "Row \($0)" }
        window.contentView?.addSubview(scroll)
    }

    /// By the getters that AppKit calls when another app asks. The rows of an `NSTableView` only have the old one.
    private func value(_ element: Any?, _ name: NSAccessibility.Attribute) -> Any? {
        guard let element = element as? NSAccessibilityProtocol else {
            return (element as? NSObject)?.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: name)?.takeUnretainedValue()
        }
        switch name {
        case .role: return element.accessibilityRole()?.rawValue
        case .subrole: return element.accessibilitySubrole()?.rawValue
        case .roleDescription: return element.accessibilityRoleDescription()
        case .description: return element.accessibilityLabel()
        case .rows: return element.accessibilityRows()
        case .visibleRows: return element.accessibilityVisibleRows()
        case .selectedRows: return element.accessibilitySelectedRows()
        case .columns: return element.accessibilityColumns()
        case .children: return element.accessibilityChildren()
        case .selectedCells: return element.accessibilitySelectedCells()
        case .index: return element.accessibilityIndex()
        case .selected: return element.isAccessibilitySelected() ? 1 : 0
        case .size: return NSValue(size: element.accessibilityFrame().size)
        case .position: return NSValue(point: element.accessibilityFrame().origin)
        case .parent: return element.accessibilityParent()
        case .rowIndexRange: return NSValue(range: element.accessibilityRowIndexRange())
        default: return nil
        }
    }

    private func elements(_ element: Any?, _ name: NSAccessibility.Attribute) -> [NSObject] {
        value(element, name) as? [NSObject] ?? []
    }

    private func indexes(_ element: Any?, _ name: NSAccessibility.Attribute) -> [Int] {
        elements(element, name).compactMap { value($0, .index) as? Int }
    }

    @Test func isWhatATableViewIs() throws {
        let rows = Rows()
        let old = NSTableView()
        let column = NSTableColumn()
        column.width = 100
        old.addTableColumn(column)
        old.headerView = nil
        old.style = .plain
        old.rowHeight = 10
        old.intercellSpacing = .zero
        (old.dataSource, old.delegate) = (rows, rows)
        let oldScroll = NSScrollView(frame: scroll.frame)
        oldScroll.documentView = old
        window.contentView?.addSubview(oldScroll)
        // Whether the scrollers take room is up to the system, and each view gets to know at its own time.
        for scroll in [scroll, oldScroll] {
            scroll.scrollerStyle = .overlay
            scroll.tile()
        }
        old.reloadData()
        old.selectRowIndexes([2], byExtendingSelection: false)
        table.show(50)
        table.select(2)

        for name in [NSAccessibility.Attribute.role, .roleDescription] {
            #expect(value(table, name) as? String == value(old, name) as? String)
        }
        for name in [NSAccessibility.Attribute.rows, .visibleRows, .selectedRows] {
            #expect(!indexes(old, name).isEmpty)
            #expect(indexes(table, name) == indexes(old, name), "\(name)")
        }
        #expect(elements(table, .children).count == elements(old, .children).count)
        #expect(elements(table, .columns).count == 1)
        #expect(elements(table, .selectedCells).count == elements(old, .selectedCells).count)
        for row in [0, 2, 3] {
            let new = try #require(elements(table, .rows).dropFirst(row).first)
            let before = try #require(elements(old, .rows).dropFirst(row).first)
            for name in [NSAccessibility.Attribute.role, .subrole, .roleDescription] {
                #expect(value(new, name) as? String == value(before, name) as? String, "\(name)")
            }
            for name in [NSAccessibility.Attribute.selected, .index] {
                #expect(value(new, name) as? Int == value(before, name) as? Int, "\(name)")
            }
            #expect(value(new, .size) as? NSValue == value(before, .size) as? NSValue)
            #expect(value(new, .position) as? NSValue == value(before, .position) as? NSValue)
            #expect(value(new, .parent) as? NSView === table)
            let (cell, oldCell) = (try #require(elements(new, .children).first), elements(before, .children).first)
            #expect(value(cell, .role) as? String == value(oldCell, .role) as? String)
            #expect(value(cell, .selected) as? Int == value(oldCell, .selected) as? Int)
            #expect(value(cell, .rowIndexRange) as? NSValue == value(oldCell, .rowIndexRange) as? NSValue)
            #expect(value(cell, .parent) as? NSObject === new)
        }
    }

    @Test func everyRowHasItsText() {
        table.show(50)
        #expect(elements(table, .rows).map { value($0, .description) as? String } == (0..<50).map { "Row \($0)" })
        #expect(table.accessibilityRowCount() == 50)
        #expect(value(elements(table, .rows).last, .index) as? Int == 49)
    }

    /// Otherwise VoiceOver would lose its place at every key.
    @Test func aRowStaysTheSameElement() {
        table.show(50)
        let before = elements(table, .rows)
        table.select(3)
        table.scrollRowToVisible(20)
        table.show(10)
        #expect(elements(table, .rows).elementsEqual(before.prefix(10), by: ===))
    }

    /// What `NSTableView` posts, seen in a debugger, except that a change is told once and no change not at all.
    @Test func changesAreTold() {
        var posted: [NSAccessibility.Notification] = []
        table.post = { posted.append($0) }
        func told(_ change: () -> Void) -> [NSAccessibility.Notification] {
            posted = []
            change()
            return posted
        }
        #expect(told { table.show(50) } == [.rowCountChanged])
        #expect(told { table.select(2) } == [.selectedRowsChanged])
        #expect(told { table.select(2) }.isEmpty)
        #expect(told { table.show(50) }.isEmpty)
        #expect(told { table.show(2) } == [.rowCountChanged, .selectedRowsChanged])
        #expect(elements(table, .selectedRows).isEmpty)
        #expect(told { table.select(-1) }.isEmpty)
        #expect(told { table.scrollRowToVisible(1) }.isEmpty)
    }

    /// The texts are made when they are asked for, which without such an app is never.
    @Test func nothingIsMadeUntilAskedFor() {
        var asked = 0
        table.label = { _ in
            asked += 1
            return ""
        }
        table.show(50)
        table.select(4)
        table.scrollRowToVisible(30)
        #expect(asked == 0)
    }

    // MARK: The four places

    private static func item(_ title: String, answer: Answer? = nil) -> ResultItem {
        ResultItem(
            id: title, title: title, detail: nil, kind: "Kind", icon: nil, answer: answer,
            mainAction: Action(id: "open", title: "Open", symbol: "app", shortcut: nil, confirm: nil) {},
            otherActions: [
                Action(
                    id: "copy", title: "Copy", symbol: "doc", shortcut: Shortcut(key: "c", modifiers: .command),
                    confirm: nil) {}
            ])
    }

    private func labels(_ table: RowTable, _ name: NSAccessibility.Attribute = .rows) -> [String] {
        elements(table, name).compactMap { value($0, .description) as? String }
    }

    @Test func resultsAreRead() {
        let list = ResultList()
        window.contentView?.addSubview(list)
        list.frame = NSRect(x: 0, y: 0, width: 750, height: 400)
        let answer = Answer(display: "10", plain: "10", readAs: "5 + 5", note: nil)
        list.show(
            [Self.item("Mail"), Self.item("x", answer: answer)], selection: 1, message: nil, scroll: true)
        #expect(labels(list.table) == ["Mail, Kind", "5 + 5, 10, Kind"])
        #expect(labels(list.table, .selectedRows) == ["5 + 5, 10, Kind"])
    }

    @Test func emojiAreRead() throws {
        let grid = EmojiGrid()
        window.contentView?.addSubview(grid)
        grid.frame = NSRect(x: 0, y: 0, width: 750, height: 348)
        var posted: [NSAccessibility.Notification] = []
        grid.table.post = { posted.append($0) }
        grid.show((0..<20).map { Self.item("Emoji \($0)") })
        grid.select(9, scroll: true)
        #expect(labels(grid.table).last == "Emoji 16, Emoji 17, Emoji 18, Emoji 19")
        #expect(indexes(grid.table, .selectedRows) == [1])
        #expect(posted == [.rowCountChanged, .selectedRowsChanged, .selectedCellsChanged])
        posted = []
        grid.select(10, scroll: true)
        #expect(posted == [.selectedCellsChanged])
        let cell = try #require(elements(grid.table, .selectedCells).first)
        let selected = elements(cell, .children).filter { ($0 as? NSView)?.isAccessibilitySelected() == true }
        #expect(selected.compactMap { value($0, .description) as? String } == ["Emoji 10"])
        // The row marks the emoji, not itself.
        #expect(grid.table.subviews.first { $0 is HighlightView }?.isHidden == true)
    }

    @Test func actionsAreRead() {
        let actions = ActionPanel()
        window.contentView?.addSubview(actions)
        actions.open(for: Self.item("Mail"))
        actions.move(1)
        #expect(labels(actions.table) == ["Open", "Copy, ⌘C"])
        #expect(labels(actions.table, .selectedRows) == ["Copy, ⌘C"])
    }

    @Test func clipboardRowsAreRead() {
        let view = ClipboardView()
        window.contentView?.addSubview(view)
        view.title = { "Clip \($0)" }
        view.showRows(30, note: nil)
        view.select(29, scroll: true)
        #expect(labels(view.table).count == 30)
        #expect(labels(view.table, .selectedRows) == ["Clip 29"])
        #expect(labels(view.table, .visibleRows).last == "Clip 29")
    }
}
