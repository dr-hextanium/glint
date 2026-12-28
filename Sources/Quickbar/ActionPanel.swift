import AppKit
import QuickbarCore

/// What can be done with one result, with its own search field at the bottom. Lies over the list, above the footer.
/// Its views are made once. `BarController` moves the keyboard here and back.
@MainActor final class ActionPanel: NSVisualEffectView {
    /// Unless a question needs more.
    private static let width: CGFloat = 420
    private static let rowHeight: CGFloat = 32
    private static let maxRows = 9
    private static let padding: CGFloat = 6
    private static let searchHeight: CGFloat = 40
    private static let margin: CGFloat = 8

    let search = NSTextField()
    /// The actions that fit the search, in their own order.
    private(set) var visible: [Action] = []
    private(set) var selection = 0
    /// True while the selected action shows its question instead of its title.
    private(set) var isConfirming = false
    private(set) var item: ResultItem?
    /// Runs an action once nothing is left to ask.
    var onRun: (Action, ResultItem) -> Void = { _, _ in }

    let table = RowTable(rowHeight: ActionPanel.rowHeight) { ActionCell() }
    private let scroll: NSScrollView
    private let border = NSBox()
    private let line = NSBox()
    private var all: [(action: Action, key: SearchKey)] = []
    /// Where the top edge stays while the height changes. Nil keeps the bottom edge above the footer.
    private var top: CGFloat?

    var isOpen: Bool { item != nil }

    /// Height the list below the input needs, so that the panel fits with every action showing.
    var roomNeeded: CGFloat {
        isOpen ? Self.height(rows: all.count) + 2 * Self.margin + ResultList.footerHeight : 0
    }

    init() {
        scroll = table.makeScrollView()
        super.init(frame: NSRect(
            x: BarPanel.width - Self.width - Self.margin, y: ResultList.footerHeight + Self.margin,
            width: Self.width, height: Self.searchHeight))
        material = .menu
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        isHidden = true

        // A box, because a layer's border color does not follow dark and light.
        border.boxType = .custom
        border.cornerRadius = 10
        border.borderColor = .separatorColor
        // Opaque, so that the rows below never show through.
        border.fillColor = .windowBackgroundColor
        line.boxType = .separator
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 14)
        search.usesSingleLineMode = true
        search.cell?.isScrollable = true
        table.fill = { [weak self] view, row in
            if let row, let cell = view as? ActionCell { self?.show(row, in: cell) }
        }
        table.label = { [weak self] row in
            guard let self, visible.indices.contains(row) else { return "" }
            return [title(row), visible[row].shortcut?.label ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
        }
        table.onClick = { [weak self] in self?.click($0) }
        for view in [border, scroll, line, search] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    private static func height(rows: Int) -> CGFloat {
        let rows = CGFloat(min(rows, maxRows)) * rowHeight
        return searchHeight + (rows == 0 ? 0 : rows + 2 * padding)
    }

    // MARK: Contents

    /// - Parameter top: The top edge, in the parent. Normally the panel lies above the footer.
    func open(for item: ResultItem, top: CGFloat? = nil, placeholder: String = "Search for actions...") {
        if search.placeholderString != placeholder { search.placeholderString = placeholder }
        self.item = item
        self.top = top
        all = item.actions.map { ($0, SearchKey($0.title)) }
        let questions = all.compactMap { $0.action.confirm.map(ActionCell.width) }
        let width = min(max(Self.width, questions.max() ?? 0), BarPanel.width - 2 * Self.margin)
        if frame.width != width { setFrameSize(NSSize(width: width, height: frame.height)) }
        search.stringValue = ""
        filter("")
        isHidden = false
    }

    func close() {
        item = nil
        all = []
        visible = []
        isConfirming = false
        isHidden = true
    }

    func filter(_ text: String) {
        let isEmpty = text.allSatisfy(\.isWhitespace)
        visible = all.filter { isEmpty || match(text, $0.key) != nil }.map(\.action)
        selection = 0
        isConfirming = false
        let height = Self.height(rows: visible.count)
        frame = NSRect(
            x: BarPanel.width - frame.width - Self.margin,
            y: top.map { $0 - height } ?? ResultList.footerHeight + Self.margin, width: frame.width, height: height)
        table.show(visible.count)
        showSelection()
    }

    /// Stops at both ends.
    func move(_ delta: Int) {
        guard !visible.isEmpty else { return }
        select(min(max(selection + delta, 0), visible.count - 1))
    }

    /// Runs the selected action. One with a question asks it first, and runs on the next call.
    func runSelected() {
        guard let item, visible.indices.contains(selection) else { return }
        let action = visible[selection]
        if action.confirm != nil, !isConfirming { return ask() }
        onRun(action, item)
    }

    /// Selects the action and shows its question.
    func ask(_ id: String) {
        guard let row = visible.firstIndex(where: { $0.id == id }) else { return }
        select(row)
        ask()
    }

    /// Never answers a question, or a double click would.
    func click(_ row: Int) {
        guard visible.indices.contains(row), !(isConfirming && row == selection) else { return }
        select(row)
        runSelected()
    }

    private func title(_ row: Int) -> String {
        isConfirming && row == selection ? visible[row].confirm ?? visible[row].title : visible[row].title
    }

    private func ask() {
        isConfirming = true
        table.update()
    }

    private func select(_ row: Int) {
        selection = row
        isConfirming = false
        table.update()
        showSelection()
    }

    private func showSelection() {
        guard visible.indices.contains(selection) else { return }
        table.select(selection)
        table.scrollRowToVisible(selection)
    }

    private func show(_ row: Int, in cell: ActionCell) {
        guard visible.indices.contains(row) else { return }
        cell.show(visible[row], title: title(row), isAsking: isConfirming && row == selection)
    }

    /// Right away and not in `layout`, because scrolling to a row needs the final size.
    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        let bottom = size.height - Self.searchHeight
        border.frame = bounds
        scroll.frame = NSRect(x: 0, y: Self.padding, width: size.width, height: max(0, bottom - 2 * Self.padding))
        line.frame = NSRect(x: 0, y: bottom, width: size.width, height: 1)
        line.isHidden = bottom == 0
        let height = ceil(search.intrinsicContentSize.height)
        search.frame = NSRect(
            x: 16, y: bottom + ((Self.searchHeight - height) / 2).rounded(), width: size.width - 32, height: height)
    }
}

private final class ActionCell: RowView {
    private let icon = NSImageView()
    private let text = RowText()

    init() {
        super.init(frame: .zero)
        text.titleSize = 13
        for view in [icon, text] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Of a row where all of the question can be read.
    static func width(of question: String) -> CGFloat {
        ceil((question as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]).width)
            + 16 + 18 + 10 + 18 + 12
    }

    func show(_ action: Action, title: String, isAsking: Bool) {
        icon.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
        icon.contentTintColor = isAsking ? .systemRed : .secondaryLabelColor
        text.show(
            title: title, detail: "", kind: action.shortcut?.label ?? "", titleColor: isAsking ? .systemRed : .labelColor)
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        icon.frame = NSRect(x: 16, y: (size.height - 18) / 2, width: 18, height: 18)
        let left = icon.frame.maxX + 10
        text.frame = NSRect(x: left, y: 0, width: max(0, size.width - 18 - left), height: size.height)
    }
}

extension Shortcut {
    /// As menus show it, such as "⌥⌘I".
    var label: String {
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + (key == "\r" ? "↵" : key.uppercased())
    }
}
