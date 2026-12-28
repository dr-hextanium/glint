import AppKit
import Testing
@testable import Quickbar

@MainActor @Suite struct RowTableTests {
    /// Remembers which row it was filled with.
    private final class Row: RowView {
        var shown: Int?
        var fills = 0
    }

    private let window = OffscreenPanel()
    private let table = RowTable(rowHeight: 10) { Row() }
    private let scroll: NSScrollView

    init() {
        scroll = table.makeScrollView()
        table.fill = { view, row in
            guard let view = view as? Row else { return }
            view.shown = row
            view.fills += 1
        }
        window.contentView?.addSubview(scroll)
        scroll.frame = NSRect(x: 0, y: 0, width: 100, height: 40)
    }

    private var rows: [Row] { table.subviews.compactMap { $0 as? Row } }
    private var shown: [Int] { rows.filter { !$0.isHidden }.compactMap(\.shown).sorted() }
    private var highlight: NSView? { table.subviews.first { $0 is HighlightView } }
    private var top: CGFloat { scroll.contentView.bounds.minY }

    @Test func makesOnlyTheViewsThatFit() {
        table.show(5000)
        #expect(shown == [0, 1, 2, 3])
        table.scrollRowToVisible(4999)
        #expect(shown == [4996, 4997, 4998, 4999])
        #expect(rows.count == 5)
    }

    @Test func rowsStandWhereTheyBelong() {
        table.show(50)
        table.scrollRowToVisible(20)
        #expect(top == 170)
        for row in rows where !row.isHidden {
            #expect(row.shown.map { table.rect(ofRow: $0) } == row.frame)
        }
    }

    @Test func scrollingFillsOnlyNewRows() throws {
        table.show(50)
        let second = try #require(table.view(ofRow: 1) as? Row)
        let fills = second.fills
        table.scrollRowToVisible(4)
        #expect(table.view(ofRow: 1) === second)
        #expect(second.fills == fills)
        #expect(table.view(ofRow: 0) == nil)
    }

    @Test func rowsOutOfUseAreEmptied() {
        table.show(4)
        table.show(1)
        #expect(shown == [0])
        #expect(rows.compactMap(\.shown) == [0])
        table.show(0)
        #expect(rows.allSatisfy { $0.isHidden && $0.shown == nil })
        table.select(0)
        #expect(highlight?.isHidden == true)
    }

    @Test func fewerRowsScrollBack() {
        table.show(50)
        table.scrollRowToVisible(49)
        table.show(6)
        #expect(top == 20)
        #expect(shown == [2, 3, 4, 5])
        table.show(2)
        #expect(top == 0)
        #expect(shown == [0, 1])
    }

    @Test func aTallRowMovesTheRowsBelow() {
        table.show(4, tallRow: (1, 25))
        #expect(table.rect(ofRow: 1) == NSRect(x: 0, y: 10, width: table.bounds.width, height: 25))
        #expect(table.rect(ofRow: 2).minY == 35)
        #expect(table.row(at: NSPoint(x: 5, y: 34)) == 1)
        #expect(table.row(at: NSPoint(x: 5, y: 36)) == 2)
        #expect(table.view(ofRow: 1)?.frame.height == 25)
    }

    @Test func onlyTheSelectedRowIsMarked() {
        table.show(50)
        table.select(2)
        #expect(rows.filter(\.isSelected).map(\.shown) == [2])
        #expect(highlight?.frame == table.rect(ofRow: 2).insetBy(dx: 8, dy: 1))
        // Its view gets another row.
        table.scrollRowToVisible(30)
        #expect(rows.allSatisfy { !$0.isSelected })
        table.scrollRowToVisible(0)
        #expect(rows.filter(\.isSelected).map(\.shown) == [2])
        table.select(-1)
        #expect(rows.allSatisfy { !$0.isSelected })
        #expect(highlight?.isHidden == true)
    }

    @Test func rowsThatDoNotExistAreIgnored() {
        table.show(3)
        table.scrollRowToVisible(-1)
        table.scrollRowToVisible(3)
        table.select(7)
        #expect(top == 0)
        #expect(rows.allSatisfy { !$0.isSelected })
        #expect(highlight?.isHidden == true)
        #expect(table.row(at: NSPoint(x: 5, y: 35)) == -1)
        #expect(table.row(at: NSPoint(x: 5, y: -1)) == -1)
    }

    @Test func theSelectedRowFollowsDarkAndLight() {
        window.appearance = NSAppearance(named: .aqua)
        table.show(3)
        table.select(1)
        #expect(table.view(ofRow: 1)?.appearance?.name == .aqua)
        #expect(table.view(ofRow: 0)?.appearance == nil)
        window.appearance = NSAppearance(named: .darkAqua)
        #expect(table.view(ofRow: 1)?.appearance?.name == .darkAqua)
        table.select(0)
        #expect(table.view(ofRow: 1)?.appearance == nil)
        #expect(table.view(ofRow: 0)?.appearance?.name == .darkAqua)
    }

    @Test func aClickHasToEndWhereItBegan() throws {
        var clicked: [Int] = []
        var opened: [Int] = []
        table.onClick = { clicked.append($0) }
        table.onDoubleClick = { opened.append($0) }
        table.show(4)
        func event(_ type: NSEvent.EventType, _ row: Int, clicks: Int = 1) throws -> NSEvent {
            let point = table.convert(NSPoint(x: 20, y: table.rect(ofRow: row).midY), to: nil)
            return try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        }
        table.mouseDown(with: try event(.leftMouseDown, 1))
        table.mouseUp(with: try event(.leftMouseUp, 2))
        #expect(clicked.isEmpty)
        table.mouseDown(with: try event(.leftMouseDown, 1))
        table.mouseUp(with: try event(.leftMouseUp, 1))
        table.mouseDown(with: try event(.leftMouseDown, 1, clicks: 2))
        table.mouseUp(with: try event(.leftMouseUp, 1, clicks: 2))
        #expect(clicked == [1, 1])
        #expect(opened == [1])
    }
}
