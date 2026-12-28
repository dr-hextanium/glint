import AppKit

/// The bar. Built once at launch, then only ordered in and out. Tests subclass it to stay off the screen.
@MainActor class BarPanel: NSPanel {
    static let width: CGFloat = 750
    /// Height of the input row, and of the whole panel while there is nothing below it.
    static let inputHeight: CGFloat = 56

    /// Pinned to the top. Content goes into `contentView` below the first `inputHeight` points.
    let input = NSTextField()
    /// Runs when the input is emptied by the bar itself, which the input does not report as a change.
    var onReset: () -> Void = {}
    /// Runs after the bar has closed.
    var onHide: () -> Void = {}
    /// Runs on Esc in an empty input. True means it is dealt with, otherwise the bar closes.
    var onCancel: () -> Bool = { false }
    /// These see a key or a click before anything else. True means it is dealt with.
    var onKey: (NSEvent) -> Bool = { _ in false }
    var onMouseDown: (NSEvent) -> Bool = { _ in false }

    /// Free space to the right of the input.
    var inputMargin: CGFloat {
        get { -inputTrailing.constant }
        set { if newValue != inputMargin { inputTrailing.constant = -newValue } }
    }
    private var inputTrailing = NSLayoutConstraint()

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.inputHeight),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        animationBehavior = .none
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        let background = NSVisualEffectView()
        background.material = .popover
        background.blendingMode = .behindWindow
        background.state = .active
        background.maskImage = Self.roundedMask(radius: 14)
        contentView = background

        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.font = .systemFont(ofSize: 22)
        input.placeholderString = "Search..."
        input.usesSingleLineMode = true
        input.cell?.isScrollable = true
        input.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(input)
        inputTrailing = input.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -18)
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 18),
            inputTrailing,
            input.centerYAnchor.constraint(equalTo: background.topAnchor, constant: Self.inputHeight / 2),
        ])
    }

    private lazy var editor = InputEditor()

    /// Both inputs are edited in it.
    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? { editor }

    /// A borderless window refuses the keyboard unless told otherwise.
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown where onKey(event): return
        case .leftMouseDown where onMouseDown(event), .rightMouseDown where onMouseDown(event),
            .otherMouseDown where onMouseDown(event): return
        default: super.sendEvent(event)
        }
    }

    /// Keys with Command come here first, and only then go to the menu or `sendEvent`.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        (event.type == .keyDown && onKey(event)) || super.performKeyEquivalent(with: event)
    }

    /// Always opens empty. `hide` has normally emptied it, because doing it here would delay the first frame.
    /// The previous app stays active, only the keyboard comes here.
    func show(in visible: NSRect) {
        if !input.stringValue.isEmpty { reset() }
        // The height is right already: favorites may be listed.
        setFrame(Self.frame(in: visible, contentHeight: frame.height), display: false)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(input)
    }

    func reset() {
        input.stringValue = ""
        onReset()
    }

    /// Makes room below the input. The top edge stays where it is.
    func setContentHeight(_ height: CGFloat) {
        guard height != frame.height else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height), display: false)
    }

    /// Draws the panel once, fully transparent and without the keyboard, so the first open is not a cold one.
    /// `fill` adds what should be drawn below the input.
    func warmUp(in visible: NSRect, fill: () -> Void = {}) {
        alphaValue = 0
        setFrame(Self.frame(in: visible, contentHeight: Self.inputHeight), display: false)
        orderFrontRegardless()
        makeFirstResponder(input)
        fill()
        displayIfNeeded()
        CATransaction.flush()
        orderOut(nil)
        alphaValue = 1
    }

    func hide() {
        // Ordering out resigns key, which lands here again.
        guard isVisible else { return }
        orderOut(nil)
        reset()
        onHide()
    }

    override func resignKey() {
        super.resignKey()
        hide()
    }

    /// Esc clears, then closes.
    override func cancelOperation(_ sender: Any?) {
        if input.stringValue.isEmpty {
            if !onCancel() { hide() }
        } else {
            reset()
        }
    }

    /// The top edge depends only on the screen, so the bar grows downward.
    static func frame(in visible: NSRect, contentHeight: CGFloat) -> NSRect {
        let top = visible.maxY - (visible.height * 0.22).rounded()
        return NSRect(x: visible.midX - width / 2, y: top - contentHeight, width: width, height: contentHeight)
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        return mask
    }
}
