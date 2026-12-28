import AppKit
import QuickbarCore

/// The emoji below the input, eight in a row. Part of `ResultList`, which has the footer.
///
/// A table of rows like the list: its views are made once and changed in place.
@MainActor final class EmojiGrid: NSView {
    static let columns = 8
    static let rowHeight: CGFloat = 58
    static let maxRows = 6
    static let margin: CGFloat = 12
    static let cellWidth = (BarPanel.width - 2 * margin) / CGFloat(columns)

    let table = RowTable(rowHeight: EmojiGrid.rowHeight) { EmojiRow() }
    var onClick: (Int) -> Void = { _ in }

    private let scroll: NSScrollView
    private var items: [ResultItem] = []
    private var selection = 0

    static func rows(_ count: Int) -> Int { (count + columns - 1) / columns }

    /// Where an arrow key leads, or nil if the command is none. Left and right go on in the next row.
    /// Down from above a short last row goes to its end.
    static func target(of command: Selector, from selection: Int, count: Int) -> Int? {
        switch command {
        case #selector(NSResponder.moveLeft): max(selection - 1, 0)
        case #selector(NSResponder.moveRight): min(selection + 1, count - 1)
        case #selector(NSResponder.moveUp): selection < columns ? selection : selection - columns
        case #selector(NSResponder.moveDown):
            selection / columns == (count - 1) / columns ? selection : min(selection + columns, count - 1)
        default: nil
        }
    }

    init() {
        scroll = table.makeScrollView()
        super.init(frame: .zero)
        table.fill = { [weak self] view, row in
            if let row, let view = view as? EmojiRow { self?.show(row, in: view) }
        }
        table.highlightsSelection = false
        table.label = { [weak self] in self?.items(inRow: $0).map(\.title).joined(separator: ", ") ?? "" }
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        scroll.frame = bounds
    }

    func show(_ items: [ResultItem]) {
        self.items = items
        table.show(Self.rows(items.count))
    }

    func select(_ index: Int, scroll: Bool) {
        if scroll, items.indices.contains(index) { table.scrollRowToVisible(index / Self.columns) }
        let changed = index != selection
        selection = index
        if changed { table.update() }
        table.select(index / Self.columns)
        if changed { table.post(.selectedCellsChanged) }
    }

    /// The IDs a row shows, from the views themselves.
    func shown(row: Int) -> [String] {
        (table.view(ofRow: row) as? EmojiRow)?.items.map(\.id) ?? []
    }

    private func items(inRow row: Int) -> ArraySlice<ResultItem> {
        items.dropFirst(row * Self.columns).prefix(Self.columns)
    }

    private func show(_ row: Int, in view: EmojiRow) {
        let start = row * Self.columns
        view.onClick = { [weak self] in self?.onClick(start + $0) }
        view.show(items(inRow: row), selected: selection - start)
    }
}

/// One row of the grid. A click counts when it ends on the emoji where it began.
private final class EmojiRow: TableCell {
    private(set) var items: ArraySlice<ResultItem> = []
    var onClick: (Int) -> Void = { _ in }
    private let highlight = HighlightView()
    private let symbols = (0..<EmojiGrid.columns).map { _ in EmojiSymbol() }
    private var pressed: Int?

    init() {
        super.init(frame: .zero)
        addSubview(highlight)
        let (width, size) = (EmojiGrid.cellWidth, EmojiImages.points)
        for (column, symbol) in symbols.enumerated() {
            let left = EmojiGrid.margin + CGFloat(column) * width
            symbol.frame = NSRect(
                x: (left + (width - size) / 2).rounded(), y: (EmojiGrid.rowHeight - size) / 2, width: size, height: size)
            addSubview(symbol)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ items: ArraySlice<ResultItem>, selected: Int) {
        self.items = items
        for (column, symbol) in symbols.enumerated() {
            symbol.show(column < items.count ? items[items.startIndex + column] : nil)
            symbol.isSelected = column == selected
        }
        highlight.isHidden = !(0..<items.count).contains(selected)
        guard !highlight.isHidden else { return }
        let width = EmojiGrid.cellWidth
        highlight.frame = NSRect(
            x: EmojiGrid.margin + CGFloat(selected) * width, y: 0, width: width, height: EmojiGrid.rowHeight
        ).insetBy(dx: 3, dy: 2)
    }

    /// The emoji themselves take no clicks.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func mouseDown(with event: NSEvent) { pressed = column(at: event) }

    override func mouseUp(with event: NSEvent) {
        if let column = column(at: event), column == pressed { onClick(column) }
        pressed = nil
    }

    private func column(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), point.x >= EmojiGrid.margin else { return nil }
        let column = Int((point.x - EmojiGrid.margin) / EmojiGrid.cellWidth)
        return column < items.count ? column : nil
    }
}

/// Hands its finished image to the system, so showing another one draws nothing.
private final class EmojiSymbol: NSView {
    private var image: NSImage?
    var isSelected = false

    override func isAccessibilitySelected() -> Bool { isSelected }

    override var wantsUpdateLayer: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ item: ResultItem?) {
        isHidden = item == nil
        guard let item else { return }
        setAccessibilityLabel(item.title)
        guard image !== item.icon else { return }
        image = item.icon
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
