import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

/// Many lists after each other, the way `BarController` shows them. What is in view always has to be what the list is.
@MainActor struct ResultListTests {
    private let window = OffscreenPanel()
    private let list = ResultList()

    init() { window.contentView?.addSubview(list) }

    private static let answer = Answer(display: "10", plain: "10", readAs: "5 + 5", note: nil)

    private func item(_ title: String, isAnswer: Bool = false) -> ResultItem {
        ResultItem(
            id: title, title: title, detail: nil, kind: "Kind", icon: nil, answer: isAnswer ? Self.answer : nil,
            mainAction: Action(id: "open", title: "Open", symbol: "app", shortcut: nil, confirm: nil) {},
            otherActions: [])
    }

    private func items(_ count: Int, answer: Int? = nil, name: String = "Item") -> [ResultItem] {
        (0..<count).map { item("\(name) \($0)", isAnswer: $0 == answer) }
    }

    private func resize(for items: [ResultItem], inGrid: Bool = false) {
        let height = ResultList.height(
            rows: items.count, hasMessage: false, inGrid: inGrid, answerRow: ResultList.answerRow(in: items))
        window.setContentHeight(BarPanel.inputHeight + height)
        list.frame = NSRect(x: 0, y: 0, width: BarPanel.width, height: height)
    }

    /// The answer below the eighth row leaves the list lower than the one before it, which had the answer higher up.
    @Test func aShorterListWithAnotherHeightIsShown() {
        for (before, after) in [
            (items(12, answer: 3), items(2)), (items(12, answer: 8), items(2, answer: 0)),
            (items(12), items(2, answer: 1)), (items(2, answer: 0), items(12, answer: 10)),
        ] {
            for shown in [before, after] {
                resize(for: shown)
                list.show(shown, selection: 0, message: nil, scroll: true)
                expectModel(shown, selection: 0, "\(before.count) then \(after.count)")
            }
        }
    }

    /// The same by typing, as it was found.
    @Test func typingOnFromAnAnswerFarDownShowsTheShorterList() {
        let source = FixedSource(lists: ["e": items(13, answer: 9), "ex": items(3, answer: 2)])
        let bar = BarController(sources: [source], usage: UsageStore(database: nil, now: { .now }), panel: OffscreenPanel())
        for (query, count) in [("e", 13), ("ex", 3), ("e", 13), ("", 0), ("ex", 3)] {
            bar.queryChanged(query)
            #expect(bar.items.count == count)
            #expect(bar.list.table.numberOfRows == count)
            let shown = bar.list.table.subviews.filter { $0 is RowView && !$0.isHidden }
            #expect(shown.count == min(count, ResultList.maxRows))
        }
    }

    @Test(arguments: 0..<8) func randomChangesAlwaysShowTheList(seed: UInt64) {
        var random = Seeded(state: seed &* 7919 &+ 1)
        var (shown, selection) = ([ResultItem](), 0)
        // The system may show scrollers that take room, for example with a mouse.
        list.table.enclosingScrollView?.scrollerStyle = seed % 2 == 0 ? .overlay : .legacy
        list.table.enclosingScrollView?.tile()
        for step in 0..<1000 {
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<5:
                let count = Int.random(in: 0...30, using: &random)
                let answer = count > 0 && Bool.random(using: &random) ? Int.random(in: 0..<count, using: &random) : nil
                shown = items(count, answer: answer, name: "Item \(step)")
                selection = count == 0 ? 0 : Int.random(in: 0..<count, using: &random)
                // The bar takes the new height before it shows the list, but nothing here should depend on that.
                let isResizedFirst = Bool.random(using: &random)
                if isResizedFirst { resize(for: shown) }
                list.show(shown, selection: selection, message: nil, scroll: Bool.random(using: &random))
                if !isResizedFirst { resize(for: shown) }
            case 5, 6:
                guard !shown.isEmpty else { continue }
                selection = Int.random(in: 0..<shown.count, using: &random)
                list.select(selection, scroll: Bool.random(using: &random))
            case 7, 8:
                guard let clip = list.table.superview as? NSClipView else { continue }
                let end = max(0, list.table.frame.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: 0, y: CGFloat.random(in: 0...end, using: &random).rounded()))
            default:
                // As with a panel over the list that needs more room, and through a grid and back.
                list.frame.size.height = CGFloat(Int.random(in: 0...500, using: &random))
                if Bool.random(using: &random) {
                    list.showsGrid = true
                    let emoji = items(Int.random(in: 0...60, using: &random), name: "Emoji")
                    list.show(emoji, selection: 0, message: nil, scroll: true)
                    resize(for: emoji, inGrid: true)
                    for row in list.grid.table.rows(in: list.grid.table.visibleRect).toRange {
                        #expect(list.grid.shown(row: row) == emoji.dropFirst(row * 8).prefix(8).map(\.id))
                    }
                    list.showsGrid = false
                    list.show(shown, selection: selection, message: nil, scroll: true)
                }
            }
            expectModel(shown, selection: selection, "seed \(seed), step \(step)")
        }
    }

    /// Compares the views with rows that are worked out here from the list alone.
    private func expectModel(_ items: [ResultItem], selection: Int, _ comment: String) {
        guard let clip = list.table.superview as? NSClipView else { return }
        if let scroll = clip.enclosingScrollView, scroll.scrollerStyle == .overlay {
            #expect(clip.bounds.width == scroll.frame.width)
        }
        var (y, expected, frames) = (CGFloat(0), [String](), [NSRect]())
        var (selectedFrame, content) = (NSRect?.none, CGFloat(0))
        for (index, item) in items.enumerated() {
            let height = item.answer == nil ? ResultList.rowHeight : AnswerText.rowHeight
            let frame = NSRect(x: 0, y: y, width: clip.bounds.width, height: height)
            if frame.minY < clip.bounds.maxY, frame.maxY > clip.bounds.minY {
                expected.append(item.answer == nil ? "\(item.title), Kind" : "5 + 5, 10, Kind")
                frames.append(frame)
            }
            if index == selection { selectedFrame = frame }
            y += height
        }
        content = y
        let views = list.table.subviews.filter { !($0 is HighlightView) && !$0.isHidden }
            .sorted { $0.frame.minY < $1.frame.minY }
        let texts = views.map { view in
            view.subviews.first { !$0.isHidden && ($0 is RowText || $0 is AnswerText) }?.accessibilityLabel() ?? "none"
        }
        #expect(texts == expected, "\(comment)")
        #expect(views.map(\.frame) == frames, "\(comment)")
        let marked = views.filter { ($0 as? RowView)?.isSelected == true }.map(\.frame)
        #expect(marked == frames.filter { $0 == selectedFrame }, "\(comment)")
        let highlight = list.table.subviews.first { $0 is HighlightView }
        #expect(highlight?.isHidden == (selectedFrame == nil), "\(comment)")
        if let selectedFrame { #expect(highlight?.frame == selectedFrame.insetBy(dx: 8, dy: 1), "\(comment)") }
        #expect(clip.bounds.minY >= 0 && clip.bounds.minY <= max(0, content - clip.bounds.height), "\(comment)")
    }
}

@MainActor private struct FixedSource: ResultSource {
    let lists: [String: [ResultItem]]

    func results(for query: String) -> [ResultItem] { lists[query] ?? [] }
    func item(id: String) -> ResultItem? { nil }
}

private extension NSRange {
    var toRange: Range<Int> { location..<(location + length) }
}

/// The same numbers every time.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
