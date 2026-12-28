import AppKit
import QuickbarCore

/// The rows below the input, and the footer. Laid out by hand, because this runs on every keystroke.
///
/// The table always has the full height, below the edge of the bar if need be, so its size does not change with
/// the results.
@MainActor final class ResultList: NSView {
    static let rowHeight: CGFloat = 44
    static let maxRows = 8
    private static let padding: CGFloat = 6
    static let footerHeight: CGFloat = 36

    let table = RowTable(rowHeight: ResultList.rowHeight) { ResultCell() }
    let grid = EmojiGrid()
    /// Shows the items in the grid instead of the table.
    var showsGrid = false {
        didSet {
            scroll.isHidden = showsGrid
            grid.isHidden = !showsGrid
        }
    }
    var onClick: (Int) -> Void = { _ in }

    private let scroll: NSScrollView
    private let topLine = NSBox()
    private let footerLine = NSBox()
    private let messageLabel = NSTextField(labelWithString: "")
    private let actionLabel = NSTextField(labelWithString: "")
    private var items: [ResultItem] = []
    private var message: String?
    /// The taller row in the table, if any.
    private var answerRow: Int?

    static func height(rows: Int, hasMessage: Bool, inGrid: Bool = false, answerRow: Int? = nil) -> CGFloat {
        if rows == 0 { return hasMessage ? footerHeight : 0 }
        if inGrid {
            return CGFloat(min(EmojiGrid.rows(rows), EmojiGrid.maxRows)) * EmojiGrid.rowHeight + 2 * padding + footerHeight
        }
        return CGFloat(min(rows, maxRows)) * rowHeight + extraHeight(answerRow) + 2 * padding + footerHeight
    }

    static func answerRow(in items: [ResultItem]) -> Int? { items.firstIndex { $0.answer != nil } }

    /// What an answer adds to the height, unless it is only reached by scrolling.
    private static func extraHeight(_ answerRow: Int?) -> CGFloat {
        answerRow.map { $0 < maxRows ? AnswerText.rowHeight - rowHeight : 0 } ?? 0
    }

    init() {
        scroll = table.makeScrollView()
        super.init(frame: .zero)
        table.fill = { [weak self] view, row in
            guard let self, let row, items.indices.contains(row) else { return }
            (view as? ResultCell)?.show(items[row])
        }
        table.label = { [weak self] row in
            guard let self, items.indices.contains(row) else { return "" }
            return items[row].spoken
        }
        table.onClick = { [weak self] in self?.onClick($0) }
        grid.onClick = { [weak self] in self?.onClick($0) }
        grid.isHidden = true

        for line in [topLine, footerLine] { line.boxType = .separator }
        for label in [messageLabel, actionLabel] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
        }
        actionLabel.textColor = .secondaryLabelColor
        for view in [scroll, grid, topLine, footerLine, messageLabel, actionLabel] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    /// `scroll` brings the selected row into view.
    func show(_ items: [ResultItem], selection: Int, message: String?, scroll: Bool) {
        self.items = items
        self.message = message
        footerLine.isHidden = items.isEmpty
        if showsGrid {
            grid.show(items)
        } else {
            answerRow = Self.answerRow(in: items)
            table.show(items.count, tallRow: answerRow.map { ($0, AnswerText.rowHeight) }, frame: tableFrame)
        }
        select(selection, scroll: scroll)
    }

    private var tableFrame: NSRect {
        NSRect(
            x: 0, y: Self.padding, width: bounds.width,
            height: CGFloat(Self.maxRows) * Self.rowHeight + Self.extraHeight(answerRow))
    }

    func select(_ row: Int, scroll: Bool = true) {
        // An emoji has no title of its own.
        set(messageLabel, message ?? (showsGrid && items.indices.contains(row) ? items[row].title : ""))
        messageLabel.textColor = message == nil ? .secondaryLabelColor : .systemRed
        guard items.indices.contains(row) else {
            table.select(-1)
            set(actionLabel, "")
            return
        }
        if showsGrid {
            grid.select(row, scroll: scroll)
        } else {
            table.select(row)
            if scroll { table.scrollRowToVisible(row) }
        }
        set(actionLabel, "\(items[row].mainAction.title)  ↵     Actions  ⌘K")
    }

    private func set(_ label: NSTextField, _ text: String) {
        guard label.stringValue != text else { return }
        label.stringValue = text
        needsLayout = true
    }

    /// Right away and not in `layout`, because scrolling to a row needs the final size.
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        let footer = size.height - Self.footerHeight
        topLine.frame = NSRect(x: 0, y: 0, width: size.width, height: 1)
        footerLine.frame = NSRect(x: 0, y: footer, width: size.width, height: 1)
        if scroll.frame != tableFrame { scroll.frame = tableFrame }
        grid.frame = NSRect(
            x: 0, y: Self.padding, width: size.width, height: CGFloat(EmojiGrid.maxRows) * EmojiGrid.rowHeight)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let footer = bounds.maxY - Self.footerHeight
        let action = actionLabel.frameSize
        let y = footer + (Self.footerHeight - action.height) / 2
        actionLabel.frame = NSRect(x: width - 18 - action.width, y: y, width: action.width, height: action.height)
        messageLabel.frame = NSRect(
            x: 18, y: y, width: max(0, actionLabel.frame.minX - 30), height: messageLabel.frameSize.height)
    }
}

private extension ResultItem {
    /// What its row says.
    var spoken: String {
        let texts = answer.map { [$0.readAs, $0.display, $0.note ?? "", kind] } ?? [title, detail ?? "", kind]
        return texts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private final class ResultCell: RowView {
    private static let iconSize: CGFloat = 32

    /// Stands in until the icon is loaded.
    private static let placeholder = NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { rect in
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: 3, dy: 3), xRadius: 6, yRadius: 6).fill()
        return true
    }

    private let icon = NSImageView()
    private let text = RowText()
    private let answerText = AnswerText()

    init() {
        super.init(frame: .zero)
        answerText.isHidden = true
        for view in [icon, text, answerText] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Only what differs is drawn again.
    func show(_ item: ResultItem) {
        let image = item.icon ?? Self.placeholder
        if icon.image !== image { icon.image = image }
        text.isHidden = item.answer != nil
        answerText.isHidden = item.answer == nil
        if let answer = item.answer { return answerText.show(answer, kind: item.kind) }
        text.show(title: item.title, detail: item.detail ?? "", kind: item.kind)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        icon.frame = NSRect(x: 18, y: (size.height - Self.iconSize) / 2, width: Self.iconSize, height: Self.iconSize)
        let left = icon.frame.maxX + 12
        text.frame = NSRect(x: left, y: 0, width: max(0, size.width - 20 - left), height: size.height)
        answerText.frame = text.frame
    }
}

/// Title, grey detail and the kind on the right. One view that draws all three,
/// because a label for each costs most of the time a keystroke has.
final class RowText: NSView {
    var titleSize: CGFloat = 15
    private var texts = ["", "", ""]
    private var titleColor = NSColor.labelColor
    private var lines: [TextLine] = []

    /// Blends with the bar's background like a label does.
    override var allowsVibrancy: Bool { true }

    func show(title: String, detail: String, kind: String, titleColor: NSColor = .labelColor) {
        guard texts != [title, detail, kind] || self.titleColor != titleColor else { return }
        texts = [title, detail, kind]
        self.titleColor = titleColor
        lines = [
            TextLine(title, .systemFont(ofSize: titleSize, weight: .medium), titleColor),
            TextLine(detail, .systemFont(ofSize: 13), .secondaryLabelColor),
            TextLine(kind, .systemFont(ofSize: 13), .secondaryLabelColor),
        ]
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(texts.filter { !$0.isEmpty }.joined(separator: ", "))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, (line, frame)) in zip(lines, frames()).enumerated() {
            if index == 0, let row = superview as? RowView {
                row.drawLabel { line.draw(in: frame, flipped: false) }
            } else {
                line.draw(in: frame, flipped: false)
            }
        }
    }

    /// Where title, detail and kind go. The kind gets up to 200 points, then the title, and the detail what is left.
    func frames() -> [NSRect] {
        guard lines.count == 3 else { return [] }
        func frame(_ index: Int, x: CGFloat, room: CGFloat) -> NSRect {
            let size = lines[index].size
            return NSRect(
                x: x, y: ((bounds.height - size.height) / 2).rounded(),
                width: min(size.width, max(0, room)), height: size.height)
        }
        var kind = frame(2, x: 0, room: 200)
        kind.origin.x = bounds.width - kind.width
        let title = frame(0, x: 0, room: kind.minX - 12)
        let detail = frame(1, x: title.maxX + 10, room: kind.minX - 12 - title.maxX - 10)
        return [title, detail, kind]
    }

    static func string(_ text: String, _ font: NSFont, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: oneLine])
    }

    private static let oneLine: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
}

/// One line of text, cut with "..." where it does not fit. Laid out once, because drawing an `NSAttributedString`
/// lays it out every time, which costs more than the drawing.
@MainActor struct TextLine {
    let size: NSSize
    /// Nil for an empty text.
    private let line: CTLine?
    private let descent: CGFloat
    private let font: NSFont
    private let color: NSColor

    init(_ text: String, _ font: NSFont, _ color: NSColor) {
        (self.font, self.color) = (font, color)
        guard !text.isEmpty else {
            (size, line, descent) = (.zero, nil, 0)
            return
        }
        let line = Self.line(text, font)
        var (up, down, gap): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        let width = CTLineGetTypographicBounds(line, &up, &down, &gap)
        size = NSSize(width: ceil(width), height: ceil(up + down + gap))
        self.line = line
        descent = down
    }

    /// In the current view. `frame` is as high as `size`.
    func draw(in frame: NSRect, flipped: Bool) {
        guard let line, frame.width > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let shown = size.width <= frame.width
            ? line : CTLineCreateTruncatedLine(line, frame.width, .end, Self.line("\u{2026}", font))
        guard let shown else { return }
        context.saveGState()
        // The color is looked up here, because it depends on light or dark.
        color.setFill()
        context.textMatrix = flipped ? CGAffineTransform(scaleX: 1, y: -1) : .identity
        let down = ceil(descent)
        context.textPosition = CGPoint(x: frame.minX, y: flipped ? frame.maxY - down : frame.minY + down)
        CTLineDraw(shown, context)
        context.restoreGState()
    }

    private static func line(_ text: String, _ font: NSFont) -> CTLine {
        let color = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let string = NSAttributedString(string: text, attributes: [.font: font, color: true])
        return CTLineCreateWithAttributedString(string)
    }
}

extension NSTextField {
    /// The size at which nothing is cut. `intrinsicContentSize` leaves out the margin around the text.
    var frameSize: NSSize {
        let size = cell?.cellSize ?? .zero
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }
}
