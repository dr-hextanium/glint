import AppKit
import QuickbarCore

/// One row of the list on the left.
enum ClipRow {
    case header(String)
    case item(title: String, icon: NSImage?)

    var title: String {
        switch self {
        case .header(let title), .item(let title, _): title
        }
    }
}

/// What the right side shows of the selected item.
enum ClipPreview {
    case nothing
    case text(String)
    /// The caption is below the picture.
    case picture(NSImage?, caption: String)
}

/// The clipboard history below the input: a list grouped by day, a preview, its details, and the footer.
/// Laid out by hand and with rows changed in place, like `ResultList`. `ClipboardPage` decides what it shows.
@MainActor final class ClipboardView: NSView {
    static let rowHeight: CGFloat = 32
    static let maxRows = 13
    static let listWidth: CGFloat = 290
    private static let padding: CGFloat = 6
    private static let bodyHeight = CGFloat(maxRows) * rowHeight + 2 * padding
    static let height = bodyHeight + ResultList.footerHeight

    /// Shows which kinds are listed. Lies at the right end of the input, so `BarController` adds it to the panel.
    let filter = NSButton(title: "", target: nil, action: nil)
    let table = RowTable(rowHeight: ClipboardView.rowHeight) { ClipCell() }
    var onFilter: () -> Void = {}
    /// Makes a row when it comes into view.
    var row: (Int) -> ClipRow? = { _ in nil }
    /// Only its title, for which no picture is loaded.
    var title: (Int) -> String? = { _ in nil }

    private let list: NSScrollView
    private let preview = TextPreview()
    private let textScroll: NSScrollView
    private let picture = NSImageView()
    private let caption = NSTextField(wrappingLabelWithString: "")
    private let details = DetailsView()
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let messageLabel = NSTextField(labelWithString: "")
    private let actionLabel = NSTextField(labelWithString: "")
    private let (topLine, footerLine, listLine, detailsLine) = (NSBox(), NSBox(), NSBox(), NSBox())

    /// All of the text on show, of which the preview may still get the rest.
    private var shownText: String?
    private var filling: Task<Void, Never>?
    /// More than fits in view.
    private static let firstCharacters = 2000
    private static let nextCharacters = 2000

    // What is on show, for tests.
    /// Said in the middle instead of a list.
    var note: String? { noteLabel.isHidden ? nil : noteLabel.stringValue }
    var previewText: String? { textScroll.isHidden ? nil : preview.text }
    /// Also when it is hidden.
    var heldText: String { preview.text }
    var image: NSImage? { picture.isHidden ? nil : picture.image }
    /// Also when it is hidden.
    var heldImage: NSImage? { picture.image }

    init() {
        list = table.makeScrollView()
        textScroll = preview.makeScrollView()
        super.init(frame: NSRect(x: 0, y: 0, width: BarPanel.width, height: Self.height))
        // One that is out of view must not keep the text.
        table.fill = { [weak self] view, row in (view as? ClipCell)?.show(row.flatMap { self?.row($0) }) }
        table.label = { [weak self] in self?.title($0) ?? "" }

        filter.isBordered = false
        filter.refusesFirstResponder = true
        filter.font = .systemFont(ofSize: 13)
        filter.contentTintColor = .secondaryLabelColor
        filter.target = self
        filter.action = #selector(clickFilter)

        picture.imageScaling = .scaleProportionallyDown
        for label in [caption, noteLabel] {
            label.alignment = .center
            label.isSelectable = false
            label.textColor = .secondaryLabelColor
        }
        caption.maximumNumberOfLines = 3
        caption.lineBreakMode = .byTruncatingMiddle
        for label in [messageLabel, actionLabel] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.lineBreakMode = .byTruncatingTail
        }
        actionLabel.textColor = .secondaryLabelColor
        for line in [topLine, footerLine, listLine, detailsLine] { line.boxType = .separator }
        for view in [
            list, textScroll, picture, caption, details, noteLabel, topLine, footerLine, listLine, detailsLine,
            messageLabel, actionLabel,
        ] { addSubview(view) }
        layOut()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    @objc private func clickFilter() { onFilter() }

    // MARK: Contents

    func showRows(_ count: Int, note: String?) {
        table.show(count)
        noteLabel.stringValue = note ?? ""
        noteLabel.isHidden = note == nil
        for view in [list, listLine] { view.isHidden = note != nil }
        layOutNote()
    }

    /// Shows the rows in view again, for example with their pictures.
    func updateRows() { table.update() }

    func select(_ row: Int?, scroll: Bool) {
        guard let row else { return table.select(-1) }
        table.select(row)
        guard scroll else { return }
        // With the title above it. The row itself comes last, since it matters more.
        if row > 0, case .header = self.row(row - 1) { table.scrollRowToVisible(row - 1) }
        table.scrollRowToVisible(row)
    }

    /// Whatever is not on show is not kept either: it may have been deleted.
    /// - Parameter fromTop: Scrolls back to the top, for another item.
    func show(_ contents: ClipPreview, fromTop: Bool) {
        var text: String?
        var image: (NSImage?, String)?
        switch contents {
        case .nothing: break
        case .text(let shown): text = shown
        case .picture(let shown, let below): image = (shown, below)
        }
        textScroll.isHidden = text == nil
        for view in [picture, caption] { view.isHidden = image == nil }
        show(text: text)
        if fromTop, text != nil { preview.scroll(.zero) }
        let (shown, below) = image ?? (nil, "")
        if picture.image !== shown { picture.image = shown }
        if caption.stringValue != below { caption.stringValue = below }
        layOutPreview()
    }

    /// The first screenful right away, and the rest in small steps after the frame, because laying out a long text
    /// takes longer than a keystroke has.
    private func show(text: String?) {
        guard text != shownText else { return }
        filling?.cancel()
        (filling, shownText) = (nil, text)
        var breaker = LineBreaker()
        let first = (text ?? "").prefix(Self.firstCharacters)
        preview.show(breaker.add(first))
        guard let text, first.endIndex < text.endIndex else { return }
        let rest = text[first.endIndex...]
        filling = Task { [weak self, breaker] in
            try? await Task.sleep(for: .milliseconds(50))
            var (breaker, rest) = (breaker, rest)
            while !rest.isEmpty, !Task.isCancelled {
                let part = rest.prefix(Self.nextCharacters)
                rest = rest[part.endIndex...]
                self?.preview.append(breaker.add(part))
                // Lets a key in between.
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    /// Forgets everything that was shown.
    func clear() {
        updateRows()
        show(.nothing, fromTop: true)
        show(details: [])
        show(message: nil, action: nil)
    }

    func show(details rows: [(label: String, value: String)]) {
        details.show(rows)
        details.isHidden = rows.isEmpty
        detailsLine.isHidden = rows.isEmpty
        layOutPreview()
    }

    func show(message: String?, action: String?) {
        messageLabel.stringValue = message ?? ""
        actionLabel.stringValue = action.map { "\($0)  ↵     Actions  ⌘K" } ?? ""
        let size = actionLabel.frameSize
        let y = Self.bodyHeight + (ResultList.footerHeight - size.height) / 2
        actionLabel.frame = NSRect(x: bounds.width - 18 - size.width, y: y, width: size.width, height: size.height)
        messageLabel.frame = NSRect(
            x: 18, y: y, width: max(0, actionLabel.frame.minX - 30), height: messageLabel.frameSize.height)
    }

    // MARK: Layout

    /// The size never changes.
    private func layOut() {
        let width = bounds.width
        topLine.frame = NSRect(x: 0, y: 0, width: width, height: 1)
        footerLine.frame = NSRect(x: 0, y: Self.bodyHeight, width: width, height: 1)
        listLine.frame = NSRect(x: Self.listWidth, y: 0, width: 1, height: Self.bodyHeight)
        list.frame = NSRect(
            x: 0, y: Self.padding, width: Self.listWidth, height: CGFloat(Self.maxRows) * Self.rowHeight)
        layOutPreview()
        layOutNote()
    }

    private func layOutNote() {
        let size = noteLabel.sizeThatFits(NSSize(width: 460, height: 200))
        noteLabel.frame = NSRect(
            x: (bounds.width - 460) / 2, y: ((Self.bodyHeight - size.height) / 2).rounded(), width: 460,
            height: size.height)
    }

    /// The details take what they need, the preview gets the rest.
    private func layOutPreview() {
        let left = Self.listWidth + 1
        let width = bounds.width - left
        let detailsHeight = details.isHidden ? 0 : details.neededHeight
        let bottom = Self.bodyHeight - detailsHeight
        details.frame = NSRect(x: left, y: bottom, width: width, height: detailsHeight)
        detailsLine.frame = NSRect(x: left, y: bottom, width: width, height: 1)
        textScroll.frame = NSRect(x: left, y: 1, width: width, height: bottom - 1)
        let captionHeight = caption.stringValue.isEmpty
            ? 0 : ceil(caption.sizeThatFits(NSSize(width: width - 32, height: 80)).height) + 8
        picture.frame = NSRect(x: left + 16, y: 14, width: width - 32, height: max(0, bottom - 28 - captionHeight))
        caption.frame = NSRect(
            x: left + 16, y: picture.frame.maxY + 8, width: width - 32, height: max(0, captionHeight - 8))
    }
}

/// Breaks lines that are too long to be laid out quickly. Only for showing: it adds line breaks.
struct LineBreaker {
    /// In UTF-16 units, as `TextPreview` counts.
    private static let longest = 500
    /// From here on, a line ends after the next space.
    private static let longEnough = 400

    private var column = 0
    private var endsWord = false

    /// The next part of the text. A line can go on from one part to the next.
    mutating func add(_ text: Substring) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count + text.utf8.count / Self.longEnough + 1)
        for character in text {
            guard !character.isNewline else {
                result.append(character)
                (column, endsWord) = (0, false)
                continue
            }
            let length = character.utf16.count
            // Only now, because the text may have a line break here anyway.
            if column > 0, column + length > Self.longest || endsWord && column >= Self.longEnough {
                result.append("\n")
                column = 0
            }
            result.append(character)
            column += length
            endsWord = character.isWhitespace
        }
        return result
    }
}

/// Either an item or the title of a group. One class for both, so that a row can turn into the other.
private final class ClipCell: RowView {
    private static let iconSize: CGFloat = 20

    private let icon = NSImageView()
    private let title = RowText()
    private let header = RowText()

    init() {
        super.init(frame: .zero)
        title.titleSize = 13
        header.titleSize = 11
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        for view in [icon, title, header] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Nil leaves the row blank.
    func show(_ row: ClipRow?) {
        var (isHeader, text, image) = (false, "", NSImage?.none)
        switch row {
        case nil: break
        case .header(let shown): (isHeader, text) = (true, shown)
        case .item(let shown, let shownImage): (text, image) = (shown, shownImage)
        }
        // The other one is emptied, because what it says may have been deleted.
        header.show(title: isHeader ? text : "", detail: "", kind: "", titleColor: .secondaryLabelColor)
        title.show(title: isHeader ? "" : text, detail: "", kind: "")
        if icon.image !== image { icon.image = image }
        header.isHidden = !isHeader
        title.isHidden = isHeader
        icon.isHidden = isHeader
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        icon.frame = NSRect(x: 18, y: (size.height - Self.iconSize) / 2, width: Self.iconSize, height: Self.iconSize)
        let left = icon.frame.maxX + 10
        title.frame = NSRect(x: left, y: 0, width: max(0, size.width - 16 - left), height: size.height)
        // Closer to what it is the title of.
        header.frame = NSRect(x: 18, y: 0, width: max(0, size.width - 34), height: size.height - 8)
    }
}

/// Labels on the left, values on the right. One view that draws all of them.
private final class DetailsView: NSView {
    private static let rowHeight: CGFloat = 24
    private static let padding: CGFloat = 8
    private static let margin: CGFloat = 16
    private static let labelWidth: CGFloat = 110
    /// Lines of the longest value.
    private static let maxLines: CGFloat = 3
    private static let font = NSFont.systemFont(ofSize: 12)

    private struct Row {
        let label: String
        let value: String
        let height: CGFloat
        let labelLine: TextLine
        let valueLine: TextLine
        /// Set instead of `valueLine` when the value needs more than a line.
        let paragraph: NSAttributedString?
    }

    private var rows: [Row] = []

    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { true }

    var neededHeight: CGFloat { rows.reduce(2 * Self.padding) { $0 + $1.height } }

    /// Only the rows that differ are drawn again.
    func show(_ shown: [(label: String, value: String)]) {
        let old = rows
        guard !shown.elementsEqual(old, by: { $0.label == $1.label && $0.value == $1.value }) else { return }
        rows = shown.enumerated().map { index, row in
            guard old.indices.contains(index), old[index].label == row.label, old[index].value == row.value else {
                return Self.row(row.label, row.value)
            }
            return old[index]
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(rows.map { "\($0.label): \($0.value)" }.joined(separator: ", "))
        guard rows.map(\.height) == old.map(\.height) else { return needsDisplay = true }
        var y = Self.padding
        for (row, before) in zip(rows, old) {
            if row.label != before.label || row.value != before.value {
                setNeedsDisplay(NSRect(x: 0, y: y, width: bounds.width, height: row.height))
            }
            y += row.height
        }
    }

    private static func row(_ label: String, _ value: String) -> Row {
        let labelLine = TextLine(label, font, .secondaryLabelColor)
        let valueLine = TextLine(value, font, .labelColor)
        let width = BarPanel.width - ClipboardView.listWidth - 1 - 2 * margin - labelWidth
        guard valueLine.size.width > width else {
            return Row(
                label: label, value: value, height: rowHeight, labelLine: labelLine, valueLine: valueLine,
                paragraph: nil)
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        let text = NSAttributedString(
            string: value, attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        let size = text.boundingRect(with: NSSize(width: width, height: 1000), options: .usesLineFragmentOrigin)
        let height = rowHeight - valueLine.size.height + min(ceil(size.height), valueLine.size.height * maxLines)
        return Row(
            label: label, value: value, height: height, labelLine: labelLine, valueLine: valueLine, paragraph: text)
    }

    override func draw(_ dirtyRect: NSRect) {
        let valueX = Self.margin + Self.labelWidth
        let right = bounds.width - Self.margin
        var y = Self.padding
        for row in rows {
            defer { y += row.height }
            guard dirtyRect.minY < y + row.height, dirtyRect.maxY > y else { continue }
            let label = row.labelLine.size
            row.labelLine.draw(
                in: NSRect(x: Self.margin, y: y + 4, width: Self.labelWidth, height: label.height), flipped: true)
            if let paragraph = row.paragraph {
                paragraph.draw(
                    with: NSRect(x: valueX, y: y + 4, width: right - valueX, height: row.height - 4),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            } else {
                let size = row.valueLine.size
                row.valueLine.draw(
                    in: NSRect(x: right - size.width, y: y + 4, width: size.width, height: size.height), flipped: true)
            }
        }
    }
}
