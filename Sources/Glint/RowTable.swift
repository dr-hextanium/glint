import AppKit

/// One column of rows below each other, in a scroll view. It never takes the keyboard, and reports clicks instead of
/// selecting. A click counts when it ends on the row where it began.
///
/// Takes the place of `NSTableView`, which animates its rows and lays them out again for several frames after every
/// change. Here only as many views as fit exist, and each stays where it is while the contents change.
@MainActor final class RowTable: NSView {
    var onClick: (Int) -> Void = { _ in }
    /// Runs after `onClick`, which each of the two clicks calls.
    var onDoubleClick: (Int) -> Void = { _ in }
    /// Fills a view with a row. Nil when it is not in use, so that it keeps nothing it should not.
    var fill: (NSView, Int?) -> Void = { _, _ in }
    /// What VoiceOver reads for a row, also for one out of view.
    var label: (Int) -> String = { _ in "" }
    /// Off when a row marks its own selected part.
    var highlightsSelection = true
    /// Tells apps such as VoiceOver. Replaced in tests.
    var post: (NSAccessibility.Notification) -> Void = { _ in }

    let rowHeight: CGFloat
    private(set) var numberOfRows = 0
    /// -1 for none.
    private(set) var selectedRow = -1
    /// A row with a height of its own.
    private(set) var tallRow: (row: Int, height: CGFloat)?

    @MainActor private final class Slot {
        let view: TableCell
        var row: Int? {
            didSet { view.row = row }
        }
        init(_ view: TableCell) { self.view = view }
    }

    private let makeRow: () -> TableCell
    private var slots: [Slot] = []
    private let highlight = HighlightView()
    private var pressedRow = -1
    /// While the contents and the size change together.
    private var isChanging = false
    /// What was last told to apps such as VoiceOver.
    private var (toldRows, toldSelection) = (0, -1)
    /// Made when they are asked for. The same row stays the same element, or VoiceOver would lose its place.
    private var elements: [Int: RowElement] = [:]
    private lazy var column = ColumnElement(self)

    init(rowHeight: CGFloat, makeRow: @escaping () -> TableCell) {
        self.rowHeight = rowHeight
        self.makeRow = makeRow
        super.init(frame: .zero)
        highlight.isHidden = true
        addSubview(highlight)
        post = { [weak self] in if let self { NSAccessibility.post(element: self, notification: $0) } }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// Otherwise the system scrolls ahead of the rows.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    func makeScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none
        scroll.automaticallyAdjustsContentInsets = false
        let clip = scroll.contentView
        (clip.postsBoundsChangedNotifications, clip.postsFrameChangedNotifications) = (true, true)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(clipMoved), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: clip)
        return scroll
    }

    // MARK: Contents

    /// Shows this many rows, all of them anew.
    /// - Parameter frame: The new one of the scroll view. Set here, because on its own it would already place rows,
    ///   by the old number of them.
    func show(_ count: Int, tallRow: (row: Int, height: CGFloat)? = nil, frame: NSRect? = nil) {
        isChanging = true
        numberOfRows = count
        self.tallRow = tallRow
        if let frame, let scroll = enclosingScrollView, scroll.frame != frame { scroll.frame = frame }
        resize()
        isChanging = false
        place(anew: true)
        placeHighlight()
        tell()
    }

    /// Fills the rows in view again.
    func update() { place(anew: true) }

    /// -1 for none.
    func select(_ row: Int) {
        guard row != selectedRow else { return }
        selectedRow = row
        placeHighlight()
        for slot in slots { (slot.view as? RowView)?.isSelected = slot.row == row }
        tell()
    }

    func scrollRowToVisible(_ row: Int) {
        guard let clip = superview as? NSClipView, row >= 0, row < numberOfRows else { return }
        let (rect, shown) = (rect(ofRow: row), clip.bounds)
        if rect.minY < shown.minY {
            scroll(clip, to: rect.minY)
        } else if rect.maxY > shown.maxY {
            scroll(clip, to: rect.maxY - shown.height)
        }
    }

    private func scroll(_ clip: NSClipView, to y: CGFloat) {
        clip.scroll(to: NSPoint(x: 0, y: y))
        clip.enclosingScrollView?.reflectScrolledClipView(clip)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for slot in slots { (slot.view as? RowView)?.updateAppearance() }
    }

    // MARK: Geometry

    /// Also past the last row.
    func rect(ofRow row: Int) -> NSRect {
        var y = CGFloat(row) * rowHeight
        guard let tallRow else { return NSRect(x: 0, y: y, width: bounds.width, height: rowHeight) }
        if row > tallRow.row { y += tallRow.height - rowHeight }
        return NSRect(x: 0, y: y, width: bounds.width, height: row == tallRow.row ? tallRow.height : rowHeight)
    }

    /// -1 for none.
    func row(at point: NSPoint) -> Int {
        guard bounds.contains(point) else { return -1 }
        var y = point.y
        if let tallRow, y >= CGFloat(tallRow.row) * rowHeight {
            y = max(CGFloat(tallRow.row) * rowHeight, y - (tallRow.height - rowHeight))
        }
        let row = Int(y / rowHeight)
        return row < numberOfRows ? row : -1
    }

    /// The rows that are at least partly in there.
    func rows(in rect: NSRect) -> NSRange {
        guard numberOfRows > 0, rect.height > 0 else { return NSRange(location: 0, length: 0) }
        var first = min(max(0, Int(rect.minY / rowHeight)), numberOfRows - 1)
        // A taller row above moves the others down.
        while first > 0, self.rect(ofRow: first).minY > rect.minY { first -= 1 }
        var end = first
        while end < numberOfRows, self.rect(ofRow: end).minY < rect.maxY { end += 1 }
        return NSRange(location: first, length: end - first)
    }

    /// Nil while it is out of view.
    func view(ofRow row: Int) -> TableCell? { slots.first { $0.row == row }?.view }

    @objc private func clipMoved() {
        if !isChanging { place(anew: false) }
    }

    @objc private func clipResized() {
        guard !isChanging else { return }
        resize()
        place(anew: false)
        placeHighlight()
    }

    private func resize() {
        guard let clip = superview as? NSClipView else { return }
        let content = numberOfRows == 0 ? 0 : rect(ofRow: numberOfRows - 1).maxY
        // A scroller that takes room comes and goes with the height, which changes the width there is.
        for _ in 0..<3 {
            let size = NSSize(width: clip.bounds.width, height: max(content, clip.bounds.height))
            guard size != frame.size else { break }
            setFrameSize(size)
        }
        let end = frame.height - clip.bounds.height
        if clip.bounds.minY > end { scroll(clip, to: end) }
    }

    private func place(anew: Bool) {
        guard let clip = superview as? NSClipView else { return }
        let shown = rows(in: clip.bounds)
        // One more than fit, for when the first and the last are cut.
        let needed = Int((clip.bounds.height / rowHeight).rounded(.up)) + 1
        while slots.count < needed {
            let view = makeRow()
            view.isHidden = true
            addSubview(view)
            slots.append(Slot(view))
        }
        var missing = IndexSet(integersIn: shown.location..<(shown.location + shown.length))
        var free: [Slot] = []
        for slot in slots {
            guard let row = slot.row, missing.remove(row) != nil else {
                free.append(slot)
                continue
            }
            put(slot, at: row, anew: anew)
        }
        for (slot, row) in zip(free, missing) { put(slot, at: row, anew: true) }
        for slot in free.dropFirst(missing.count) where slot.row != nil {
            slot.row = nil
            slot.view.isHidden = true
            fill(slot.view, nil)
        }
    }

    private func put(_ slot: Slot, at row: Int, anew: Bool) {
        let frame = rect(ofRow: row)
        if slot.view.frame != frame { slot.view.frame = frame }
        guard anew else { return }
        slot.row = row
        (slot.view as? RowView)?.isSelected = row == selectedRow
        fill(slot.view, row)
        slot.view.isHidden = false
    }

    private func placeHighlight() {
        highlight.isHidden = !highlightsSelection || shownSelection < 0
        guard !highlight.isHidden else { return }
        let frame = rect(ofRow: selectedRow).insetBy(dx: 8, dy: 1)
        if highlight.frame != frame { highlight.frame = frame }
    }

    // MARK: Accessibility

    /// -1 also when the selected row does not exist.
    private var shownSelection: Int { (0..<numberOfRows).contains(selectedRow) ? selectedRow : -1 }

    /// As `NSTableView` does, but only when something changed.
    private func tell() {
        if toldRows != numberOfRows {
            toldRows = numberOfRows
            if !elements.isEmpty { elements = elements.filter { $0.key < numberOfRows } }
            post(.rowCountChanged)
        }
        guard toldSelection != shownSelection else { return }
        toldSelection = shownSelection
        post(.selectedRowsChanged)
    }

    private func elements(_ rows: some Sequence<Int>) -> [RowElement] { rows.compactMap(element) }

    /// Nil for a row that does not exist.
    fileprivate func element(_ row: Int) -> RowElement? {
        guard (0..<numberOfRows).contains(row) else { return nil }
        if let element = elements[row] { return element }
        let element = RowElement(self, row)
        elements[row] = element
        return element
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .table }
    override func accessibilityRowCount() -> Int { numberOfRows }
    override func accessibilityColumnCount() -> Int { 1 }
    override func accessibilityRows() -> [Any]? { elements(0..<numberOfRows) }
    override func accessibilityColumns() -> [Any]? { [column] }
    override func accessibilityVisibleColumns() -> [Any]? { [column] }
    override func accessibilityChildren() -> [Any]? { elements(0..<numberOfRows) + [column] }

    override func accessibilityVisibleRows() -> [Any]? {
        guard let clip = superview as? NSClipView, let shown = Range(rows(in: clip.bounds)) else { return [] }
        return elements(shown)
    }

    override func accessibilitySelectedRows() -> [Any]? { elements([shownSelection]) }

    override func accessibilitySelectedCells() -> [Any]? { view(ofRow: shownSelection).map { [$0] } ?? [] }

    // MARK: Clicks

    override func mouseDown(with event: NSEvent) { pressedRow = row(at: event) }

    override func mouseUp(with event: NSEvent) {
        let row = row(at: event)
        if row >= 0, row == pressedRow {
            onClick(row)
            if event.clickCount == 2 { onDoubleClick(row) }
        }
        pressedRow = -1
    }

    private func row(at event: NSEvent) -> Int { row(at: convert(event.locationInWindow, from: nil)) }
}

/// A part of the table that has no view of its own. AppKit asks on the main thread, but does not say so.
private class TableElement: NSAccessibilityElement {
    private struct Unchecked<Value>: @unchecked Sendable { let value: Value }
    private nonisolated(unsafe) weak var table: RowTable?

    init(_ table: RowTable) {
        self.table = table
        super.init()
    }

    final func ask<Value>(_ question: @MainActor (RowTable) -> Value?) -> Value? {
        let (table, question) = (table, question)
        return MainActor.assumeIsolated { Unchecked(value: table.flatMap(question)) }.value
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityParent() -> Any? { table }
    override func accessibilityWindow() -> Any? { ask { $0.window } }
    override func accessibilityTopLevelUIElement() -> Any? { ask { $0.window } }
}

/// A row for VoiceOver, also one that is out of view.
private final class RowElement: TableElement {
    private let row: Int

    init(_ table: RowTable, _ row: Int) {
        self.row = row
        super.init(table)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .row }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .tableRow }
    override func accessibilityIndex() -> Int { row }
    override func isAccessibilitySelected() -> Bool { ask { $0.selectedRow } == row }
    override func accessibilityLabel() -> String? { ask { [row] in $0.label(row) } }
    override func accessibilityChildren() -> [Any]? { ask { [row] in $0.view(ofRow: row).map { [$0] } } ?? [] }
    override func accessibilityVisibleChildren() -> [Any]? { accessibilityChildren() }

    override func accessibilityFrame() -> NSRect {
        ask { [row] in NSAccessibility.screenRect(fromView: $0, rect: $0.rect(ofRow: row)) } ?? .zero
    }
}

/// The only column.
private final class ColumnElement: TableElement {
    override func accessibilityRole() -> NSAccessibility.Role? { .column }
    override func accessibilityIndex() -> Int { 0 }
    override func accessibilityRows() -> [Any]? { ask { $0.accessibilityRows() } }
    override func accessibilityVisibleRows() -> [Any]? { ask { $0.accessibilityVisibleRows() } }

    override func accessibilityFrame() -> NSRect {
        ask { NSAccessibility.screenRect(fromView: $0, rect: $0.bounds) } ?? .zero
    }
}

/// What a table has a few of. To VoiceOver it is the only cell of its row.
class TableCell: NSView {
    /// The one it shows. Nil while it is out of use.
    fileprivate(set) var row: Int?

    private var table: RowTable? { superview as? RowTable }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .cell }
    override func accessibilityParent() -> Any? { row.flatMap { table?.element($0) } ?? table }
    override func isAccessibilitySelected() -> Bool { row != nil && table?.selectedRow == row }
    override func accessibilityRowIndexRange() -> NSRange { NSRange(location: row ?? 0, length: 1) }
    override func accessibilityColumnIndexRange() -> NSRange { NSRange(location: 0, length: 1) }
}

/// A row whose clicks go to the table.
class RowView: TableCell {
    /// What is in a selected row does not blend with the bar's background, or it would be hard to read.
    var isSelected = false {
        didSet { if isSelected != oldValue { updateAppearance() } }
    }

    /// Has to run again when the bar turns dark or light.
    func updateAppearance() {
        let plain: [NSAppearance.Name] = [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
        ]
        let name = isSelected ? superview?.effectiveAppearance.bestMatch(from: plain) : nil
        if appearance?.name != name { appearance = name.flatMap(NSAppearance.init(named:)) }
    }

    /// For text in `labelColor`, which would come out darker in the plain appearance than it is in the other rows.
    func drawLabel(_ draw: () -> Void) {
        guard isSelected, let superview else { return draw() }
        superview.effectiveAppearance.performAsCurrentDrawingAppearance(draw)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The rounded background of what is selected. The system draws it, so moving it costs nothing.
final class HighlightView: NSView {
    override var wantsUpdateLayer: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Runs again when the system turns dark or light.
    override func updateLayer() {
        layer?.cornerRadius = 8
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
    }
}
