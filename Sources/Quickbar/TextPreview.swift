import AppKit

/// Plain text in a scroll view, only to be looked at. A click on it leaves the keyboard in the input.
///
/// Takes the place of `NSTextView`, which gives each line a view of its own and lays all of them out again when the bar
/// changes its size. Here the lines are laid out once, and those in view are drawn in one go. They break as
/// they do in `NSTextView`.
@MainActor final class TextPreview: NSView {
    struct Line {
        /// Nil for an empty one.
        fileprivate let line: CTLine?
        let (x, y, width): (CGFloat, CGFloat, CGFloat)
        /// In UTF-16 units, with the line break.
        let characters: Int
    }

    private static let font = NSFont.systemFont(ofSize: 13)
    private static let lineHeight: CGFloat = 16
    private static let baseline: CGFloat = 13
    private static let inset = NSSize(width: 15, height: 12)

    private(set) var text = ""
    private(set) var lines: [Line] = []
    /// Where the last paragraph begins, because the next part goes on with it.
    private var lastParagraph: (text: Int, line: Int) = (0, 0)
    /// Covers only what is in view, so a long text needs no large picture.
    private let canvas = Canvas()

    init() {
        super.init(frame: .zero)
        canvas.drawLines = { [weak self] in self?.draw(linesIn: $0) }
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// Otherwise the system scrolls ahead of the canvas.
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
        center.addObserver(self, selector: #selector(place), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: clip)
        return scroll
    }

    // MARK: Contents

    func show(_ text: String) {
        guard text != self.text else { return }
        self.text = ""
        lines = []
        lastParagraph = (0, 0)
        append(text)
    }

    func append(_ more: String) {
        text += more
        let firstChanged = Self.inset.height + CGFloat(lastParagraph.line - 1) * Self.lineHeight
        layOut()
        resize()
        // The rest of a long text mostly comes below what is in view.
        if firstChanged < canvas.frame.maxY { canvas.needsDisplay = true }
    }

    // MARK: Layout

    private var lineWidth: CGFloat { max(1, bounds.width - 2 * Self.inset.width) }

    /// From the last paragraph on.
    private func layOut() {
        lines.removeSubrange(lastParagraph.line...)
        let all = text as NSString
        guard all.length > 0 else { return }
        var start = lastParagraph.text
        while true {
            var (end, contentsEnd) = (0, 0)
            all.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            lastParagraph = (start, lines.count)
            addLines(all.substring(with: NSRange(location: start, length: end - start)), breakLength: end - contentsEnd)
            // Without a line break at its end, this was the last one. With one, an empty line follows.
            guard end > contentsEnd else { return }
            start = end
        }
    }

    private func addLines(_ paragraph: String, breakLength: Int) {
        let length = paragraph.utf16.count
        guard length > breakLength else { return add(nil, gap: 0, width: 0, characters: length) }
        let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(
            string: paragraph, attributes: [.font: Self.font, Self.usesContextColor: true]))
        let isRightToLeft = Self.isRightToLeft(paragraph)
        var start = 0
        while start < length {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, start, Double(lineWidth)))
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            var gap: CGFloat = 0
            if isRightToLeft {
                // Spaces at the end hang over the edge. A tab does not.
                let text = (paragraph as NSString).substring(with: NSRange(location: start, length: count))
                let endsInTab = text.reversed().prefix(while: \.isWhitespace).contains("\t")
                gap = lineWidth - width + (endsInTab ? 0 : CTLineGetTrailingWhitespaceWidth(line))
            }
            add(line, gap: gap, width: width, characters: count)
            start += count
        }
    }

    /// The first letter decides, as in `NSTextView`. These are the blocks of all scripts written from the right.
    private static func isRightToLeft(_ text: String) -> Bool {
        guard let letter = text.unicodeScalars.first(where: \.properties.isAlphabetic)?.value else { return false }
        return [0x590...0x8FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF]
            .contains { $0.contains(letter) }
    }

    private static let usesContextColor = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    private func add(_ line: CTLine?, gap: CGFloat, width: CGFloat, characters: Int) {
        lines.append(Line(
            line: line, x: Self.inset.width + gap,
            y: Self.inset.height + CGFloat(lines.count) * Self.lineHeight, width: width, characters: characters))
    }

    @objc private func clipResized() {
        let oldWidth = lineWidth
        resize()
        if lineWidth != oldWidth {
            (lines, lastParagraph) = ([], (0, 0))
            layOut()
            resize()
            canvas.needsDisplay = true
        }
    }

    private func resize() {
        guard let clip = superview as? NSClipView else { return }
        // Never made to fill the view, or a view that gets smaller would show a scroller for a moment too long.
        let size = NSSize(
            width: clip.bounds.width, height: 2 * Self.inset.height + CGFloat(lines.count) * Self.lineHeight)
        if size != frame.size { setFrameSize(size) }
        let end = max(0, size.height - clip.bounds.height)
        if clip.bounds.minY > end { scroll(NSPoint(x: 0, y: end)) }
        place()
    }

    @objc private func place() {
        guard let clip = superview as? NSClipView, canvas.frame != clip.bounds else { return }
        canvas.frame = clip.bounds
        canvas.needsDisplay = true
    }

    // MARK: Drawing

    /// In the canvas. The color is looked up here, because it depends on light or dark.
    private func draw(linesIn rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let top = canvas.frame.minY
        let first = max(0, Int((rect.minY + top - Self.inset.height) / Self.lineHeight) - 1)
        NSColor.labelColor.setFill()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        // One more on each side, for what is higher than its line.
        for line in lines.dropFirst(first).prefix(while: { $0.y - top - Self.lineHeight < rect.maxY }) {
            guard let shown = line.line else { continue }
            context.textPosition = CGPoint(x: line.x, y: line.y - top + Self.baseline)
            CTLineDraw(shown, context)
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text }
}

/// Does not blend with the bar's background, so that emoji keep their colors.
private final class Canvas: NSView {
    var drawLines: (NSRect) -> Void = { _ in }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) { drawLines(dirtyRect) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
