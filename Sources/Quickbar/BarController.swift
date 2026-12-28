import AppKit
import QuickbarCore

/// Connects the input, the sources, the list and the action panel.
@MainActor final class BarController: NSObject, NSTextFieldDelegate {
    let panel: BarPanel
    let list = ResultList()
    let actions = ActionPanel()
    let usage: UsageStore
    private(set) var items: [ResultItem] = []
    private(set) var selection = 0
    /// Shown below the results until the next query.
    private(set) var message: String?
    /// The app that was in use when the bar opened. Things are pasted into it.
    var previousApp: NSRunningApplication?
    /// True while the clipboard history is shown instead of the results.
    private(set) var isInClipboard = false
    /// Runs after the bar has closed.
    var onHide: () -> Void = {}
    /// Opens the bar. Used to show an error that arrives after it closed.
    var reopen: () -> Void = {}
    /// Runs on Cmd+comma, after the bar has closed.
    var openSettings: () -> Void = {}
    /// The Latin letter of a key, whatever it types now.
    var latinCharacter: (UInt16) -> String? = { KeyboardLayout.latinCharacter(of: $0) }

    private let sources: [any ResultSource]
    /// Answers alone, and in the grid, while the query starts with a colon.
    private let grid: (any ResultSource)?
    private let clipboard: ClipboardPage?
    /// Esc in the clipboard history goes back to the bar instead of closing.
    private var returnsToBar = false
    /// Its answers arrive later than the results of the sources.
    private let calculator: CalculatorSource?
    private var query = ""
    /// The results without the answer.
    private var found: [ResultItem] = []
    /// The owner chose the selected item, so an answer must not take the selection away.
    private var keepsSelection = false
    /// Finds the question of an action, or waits for an answer. Cancelled by anything the owner does meanwhile.
    private var finding: Task<Void, Never>?
    /// The one in `finding` that waits for a copy to be recorded.
    private var waiting: Task<Void, Never>?
    /// Where the cursor in the input was when the action panel took the keyboard.
    private var inputSelection = NSRange()

    private static let actionsShortcut = Shortcut(key: "k", modifiers: .command)
    private static let filterShortcut = Shortcut(key: "p", modifiers: .command)
    private static let settingsShortcut = Shortcut(key: ",", modifiers: .command)
    static let stillReading = "Still reading the last copy. Try again."

    init(
        sources: [any ResultSource], usage: UsageStore, grid: (any ResultSource)? = nil,
        calculator: CalculatorSource? = nil, clipboard: ClipboardPage? = nil, panel: BarPanel = BarPanel()
    ) {
        self.panel = panel
        self.sources = sources
        self.grid = grid
        self.calculator = calculator
        self.clipboard = clipboard
        self.usage = usage
        super.init()
        list.onClick = { [weak self] in self?.run($0) }
        actions.onRun = { [weak self] in self?.perform($0, of: $1) }
        panel.contentView?.addSubview(list)
        if let clipboard { connect(clipboard) }
        panel.contentView?.addSubview(actions)
        panel.input.delegate = self
        actions.search.delegate = self
        panel.onKey = { [weak self] in self?.handleKey($0) ?? false }
        panel.onMouseDown = { [weak self] in self?.handleMouseDown($0) ?? false }
        panel.onReset = { [weak self] in self?.inputWasReset() }
        panel.onCancel = { [weak self] in self?.goBack() ?? false }
        panel.onHide = { [weak self] in self?.onHide() }
        calculator?.onAnswer = { [weak self] in self?.answerArrived() }
    }

    func queryChanged(_ q: String) {
        finding?.cancel()
        leaveActions()
        query = q
        message = nil
        if isInClipboard {
            clipboard?.search(q)
            return render(scroll: false)
        }
        calculator?.ask(q)
        found = results()
        items = withAnswer(found)
        selection = 0
        keepsSelection = false
        render(scroll: true)
    }

    /// Asks the sources again after their contents changed. The selected item stays selected if it is still there.
    func refresh() {
        if isInClipboard, let clipboard {
            clipboard.refresh()
            message = message ?? clipboard.takeNotice()
            if let item = actions.item, item.id != ClipboardPage.filterID, item.id != selectedItem?.id {
                leaveActions()
            }
            return render(scroll: false)
        }
        found = results()
        keepSelectedItem()
    }

    private func answerArrived() {
        if keepsSelection { return keepSelectedItem() }
        items = withAnswer(found)
        selection = 0
        render(scroll: true)
    }

    private func keepSelectedItem() {
        let selected = selectedItem?.id
        let previous = selection
        items = withAnswer(found)
        selection = items.firstIndex { $0.id == selected } ?? 0
        if let item = actions.item, item.id != selectedItem?.id { leaveActions() }
        render(scroll: selection != previous)
    }

    /// Stops at both ends.
    func move(_ delta: Int) {
        finding?.cancel()
        if isInClipboard {
            clipboard?.move(delta)
            return render(scroll: false)
        }
        guard !items.isEmpty else { return }
        selection = min(max(selection + delta, 0), items.count - 1)
        keepsSelection = true
        list.select(selection)
    }

    /// Waits for an answer that is about to come, unless something else was meant.
    func runSelected() {
        if runNewestClip(Shortcut(key: "\r", modifiers: [])) { return }
        if isInClipboard {
            if let item = selectedItem { start(item.mainAction, of: item) }
            return
        }
        guard shouldWait else { return run(selection) }
        whenAnswered { $0.run($0.selection) }
    }

    /// Call it right before the bar opens. Says what could not be said when it closed.
    func willOpen() {
        guard !panel.isVisible, message == nil, let notice = clipboard?.takePasteNotice() else { return }
        message = notice
        render(scroll: false)
    }

    private var shouldWait: Bool {
        guard calculator?.isPending == true else { return false }
        guard let item = selectedItem, !isOutdated(item) else { return true }
        return !keepsSelection && !CalculatorSource.isStrong(item, for: query)
    }

    /// The answer to an older query. It is shown to avoid flicker, but must not be used.
    private func isOutdated(_ item: ResultItem) -> Bool { item.answer != nil && calculator?.isPending == true }

    private func whenAnswered(_ go: @escaping @MainActor (BarController) -> Void) {
        finding?.cancel()
        finding = Task { [weak self, calculator] in
            await calculator?.finish(within: .milliseconds(100))
            guard let self, !Task.isCancelled else { return }
            go(self)
        }
    }

    /// Opens the bar for it if needed.
    func showError(_ text: String) {
        // Before opening too, since this matters more than anything else there is to say.
        message = text
        if !panel.isVisible { reopen() }
        message = text
        render(scroll: false)
    }

    /// Draws the bar with a full list once, unseen, so neither the first open nor the first letter is a cold one.
    func warmUp(in visible: NSRect) {
        panel.warmUp(in: visible) {
            let rows = (0..<ResultList.maxRows).map {
                Action(id: "\($0)", title: "Quickbar", symbol: "folder", shortcut: nil, confirm: nil) {}
            }
            items = (0..<ResultList.maxRows).map {
                ResultItem(
                    id: "\($0)", title: "Quickbar", detail: "Quickbar", kind: "Quickbar", icon: nil,
                    mainAction: rows[0], otherActions: Array(rows.dropFirst()))
            }
            if grid != nil {
                query = ":"
                items = Array(repeating: items[0], count: EmojiGrid.columns * EmojiGrid.maxRows)
                render(scroll: true)
                panel.displayIfNeeded()
                query = ""
                items = Array(items.prefix(ResultList.maxRows))
            }
            if calculator != nil, let item = items.first {
                let answer = Answer(display: "120", plain: "120", readAs: "5!", note: "120")
                items[0] = ResultItem(
                    id: "answer", title: "5!", detail: nil, kind: "Calculator", icon: nil, answer: answer,
                    mainAction: item.mainAction, otherActions: [])
                render(scroll: true)
                panel.displayIfNeeded()
                items[0] = item
            }
            if let clipboard {
                setClipboard(true)
                clipboard.warmUp {
                    panel.setContentHeight(BarPanel.inputHeight + ClipboardView.height)
                    panel.displayIfNeeded()
                }
                setClipboard(false)
            }
            if let item = items.first { actions.open(for: item) }
            render(scroll: true)
            panel.displayIfNeeded()
            typeOnce()
        }
        queryChanged("")
    }

    /// The first letter of all makes AppKit load what it needs for typing. The sources and the calculator are asked
    /// about it too, so that they are warm as well.
    private func typeOnce() {
        guard let editor = panel.input.currentEditor() as? NSTextView else { return }
        editor.insertText("a", replacementRange: NSRange(location: 0, length: 0))
        panel.displayIfNeeded()
        panel.input.stringValue = ""
        editor.undoManager?.removeAllActions()
    }

    /// Hands the first page of emoji to the system ahead of the first colon. The bar stays hidden.
    func warmUpGrid() {
        guard grid != nil, !panel.isVisible else { return }
        queryChanged(":")
        panel.displayIfNeeded()
        CATransaction.flush()
        queryChanged("")
    }

    private var inGrid: Bool { grid != nil && !isInClipboard && query.hasPrefix(":") }

    private func results() -> [ResultItem] {
        if inGrid, let grid { return grid.results(for: query) }
        guard query.isEmpty else { return sources.flatMap { $0.results(for: query) } }
        return usage.favorites.compactMap { id in sources.lazy.compactMap { $0.item(id: id) }.first }
    }

    private func withAnswer(_ items: [ResultItem]) -> [ResultItem] {
        guard let answer = calculator?.item else { return items }
        var items = items
        items.insert(answer, at: CalculatorSource.place(in: items, for: query))
        return items
    }

    var selectedItem: ResultItem? {
        if isInClipboard { return clipboard?.current }
        return items.indices.contains(selection) ? items[selection] : nil
    }

    private func run(_ row: Int) {
        guard items.indices.contains(row) else { return }
        selection = row
        start(items[row].mainAction, of: items[row])
    }

    /// Runs the action, or opens the panel to ask first.
    private func start(_ action: Action, of item: ResultItem) {
        guard !isOutdated(item) else { return }
        guard action.confirm != nil else { return perform(action, of: item) }
        if !actions.isOpen { openActions(for: item) }
        // The search may have left it out.
        if !actions.visible.contains(where: { $0.id == action.id }) { actions.open(for: item) }
        actions.ask(action.id)
    }

    /// Asks the question that an action has to find first, unless the owner went on meanwhile.
    private func ask(_ find: @escaping @MainActor () async -> Finding, for action: Action, of item: ResultItem) {
        message = nil
        keepsSelection = true
        closeActions()
        finding = Task { [weak self] in
            let found = await find()
            guard let self, !Task.isCancelled, selectedItem?.id == item.id else { return }
            switch found {
            case .ask(let question, let perform):
                let asking = action.asking(question, then: perform)
                let isMain = action.id == item.mainAction.id
                let others = item.actions.dropFirst().map { $0.id == action.id ? asking : $0 }
                start(asking, of: ResultItem(
                    id: item.id, title: item.title, detail: item.detail, kind: item.kind, icon: item.icon,
                    mainAction: isMain ? asking : item.mainAction, otherActions: others))
            case .say(let text): showError(text)
            case .failed: break
            }
        }
    }

    private func perform(_ action: Action, of item: ResultItem) {
        finding?.cancel()
        if let find = action.find { return ask(find, for: action, of: item) }
        // Closing empties the query, and leaves the clipboard history.
        let (query, wasInClipboard) = (query, isInClipboard)
        let isMain = action.id == item.mainAction.id
        if action.keepsOpen {
            message = nil
            leaveActions()
        } else {
            panel.hide()
        }
        // The others, such as copying a name, do not make it an item in use. What was looked for in the clipboard
        // history must not get into the usage database, which is not encrypted.
        if isMain, !wasInClipboard, item.answer == nil { usage.recordUse(id: item.id, query: query) }
        action.perform()
        // Opening the clipboard history has shown everything already.
        if action.keepsOpen, isInClipboard == wasInClipboard { refresh() }
    }

    private func render(scroll: Bool) {
        if isInClipboard, let clipboard {
            panel.setContentHeight(BarPanel.inputHeight + ClipboardView.height)
            clipboard.showFooter(message)
            layOutFilter(clipboard.view.filter)
            return
        }
        let hasMessage = message != nil
        let height = max(
            ResultList.height(
                rows: items.count, hasMessage: hasMessage, inGrid: inGrid,
                answerRow: inGrid ? nil : ResultList.answerRow(in: items)),
            actions.roomNeeded)
        panel.setContentHeight(BarPanel.inputHeight + height)
        list.frame = NSRect(x: 0, y: 0, width: BarPanel.width, height: height)
        if list.showsGrid != inGrid { list.showsGrid = inGrid }
        list.show(items, selection: selection, message: message, scroll: scroll)
    }

    // MARK: Clipboard history

    /// - Parameter returnsToBar: Esc goes back to the bar instead of closing.
    func openClipboard(returnsToBar: Bool) {
        guard let clipboard else { return }
        finding?.cancel()
        leaveActions()
        self.returnsToBar = returnsToBar
        query = ""
        // An answer that is still on its way belongs to the results.
        calculator?.ask("")
        if !panel.input.stringValue.isEmpty { panel.input.stringValue = "" }
        setClipboard(true)
        clipboard.open()
        message = clipboard.takeNotice()
        render(scroll: false)
    }

    private func connect(_ clipboard: ClipboardPage) {
        guard let content = panel.contentView else { return }
        content.addSubview(clipboard.view)
        content.addSubview(clipboard.view.filter)
        clipboard.view.isHidden = true
        clipboard.view.filter.isHidden = true
        clipboard.view.onFilter = { [weak self] in self?.toggleFilter() }
        clipboard.view.table.onClick = { [weak self] in self?.selectClip($0) }
        clipboard.view.table.onDoubleClick = { [weak self] row in
            guard let self, clipboard.isSelected(row) else { return }
            runSelected()
        }
        clipboard.previousApp = { [weak self] in self?.previousApp }
        clipboard.onChange = { [weak self] in
            if let self, isInClipboard { refresh() }
        }
        clipboard.onMessage = { [weak self] in self?.showError($0) }
    }

    /// Enter in the history before the owner chose an item is about the last copy. That can be too new to be
    /// listed, so this looks again, and waits for up to half a second while it is being recorded. After that it
    /// says so, because the item before it is not what was meant.
    /// False if the key is about something else.
    private func runNewestClip(_ shortcut: Shortcut) -> Bool {
        guard isInClipboard, let clipboard, !clipboard.isChosen, !actions.isOpen else { return false }
        if let waiting, !waiting.isCancelled { return true }
        guard clipboard.isRecording() else {
            refresh()
            runClip(shortcut)
            return true
        }
        finding?.cancel()
        let task = Task { [weak self] in
            let end = ContinuousClock.now + .milliseconds(500)
            repeat {
                try? await Task.sleep(for: .milliseconds(10))
                guard !Task.isCancelled else { return }
            } while clipboard.isRecording() && ContinuousClock.now < end
            guard let self else { return }
            waiting = nil
            guard !clipboard.isRecording() else { return showError(Self.stillReading) }
            refresh()
            runClip(shortcut)
        }
        (finding, waiting) = (task, task)
        return true
    }

    private func runClip(_ shortcut: Shortcut) {
        guard let item = selectedItem else { return }
        // An image has no plain text.
        let other = shortcut.modifiers == .command ? nil : item.mainAction
        if let action = item.actions.first(where: { $0.shortcut == shortcut }) ?? other { start(action, of: item) }
    }

    private func selectClip(_ row: Int) {
        guard isInClipboard, let clipboard else { return }
        finding?.cancel()
        clipboard.select(row)
        render(scroll: false)
    }

    /// Shows the clipboard history or the results. Everything else is up to the caller.
    private func setClipboard(_ on: Bool) {
        guard let clipboard, on != isInClipboard else { return }
        isInClipboard = on
        list.isHidden = on
        clipboard.view.isHidden = !on
        clipboard.view.filter.isHidden = !on
        panel.input.placeholderString = on ? "Search clipboard..." : "Search..."
        if !on {
            panel.inputMargin = 18
            clipboard.close()
        }
    }

    private func inputWasReset() {
        // Closing ends it. Esc only empties the search.
        if !panel.isVisible { setClipboard(false) }
        queryChanged("")
    }

    /// False if there is nothing to go back to.
    private func goBack() -> Bool {
        guard isInClipboard, returnsToBar else { return false }
        leaveActions()
        setClipboard(false)
        queryChanged("")
        return true
    }

    private func toggleFilter() {
        guard isInClipboard, let clipboard else { return }
        if actions.item?.id == ClipboardPage.filterID { return closeActions() }
        finding?.cancel()
        leaveActions()
        actions.open(for: clipboard.filterItem, top: ClipboardView.height - 4, placeholder: "Search types...")
        actions.move(clipboard.filterIndex)
        focusActions()
    }

    /// At the right end of the input.
    private func layOutFilter(_ filter: NSButton) {
        let size = filter.intrinsicContentSize
        filter.frame = NSRect(
            x: BarPanel.width - 18 - size.width,
            y: ClipboardView.height + ((BarPanel.inputHeight - size.height) / 2).rounded(), width: size.width,
            height: size.height)
        panel.inputMargin = 18 + size.width + 12
    }

    // MARK: Action panel

    private func openActions(for item: ResultItem? = nil) {
        finding?.cancel()
        guard let item = item ?? selectedItem else { return }
        guard !isOutdated(item) else { return whenAnswered { $0.openActions() } }
        keepsSelection = true
        actions.open(for: item)
        guard !actions.visible.isEmpty else { return actions.close() }
        // The panel is about this item, so a new copy must not take its place.
        if isInClipboard { clipboard?.choose() }
        focusActions()
    }

    private func focusActions() {
        inputSelection = panel.input.currentEditor()?.selectedRange ?? NSRange()
        render(scroll: false)
        panel.makeFirstResponder(actions.search)
    }

    private func closeActions() {
        leaveActions()
        render(scroll: false)
    }

    /// Without drawing the bar again.
    private func leaveActions() {
        guard actions.isOpen else { return }
        actions.close()
        panel.makeFirstResponder(panel.input)
        // Taking the keyboard back selects all of the text.
        if let editor = panel.input.currentEditor(), inputSelection.upperBound <= editor.string.utf16.count {
            editor.selectedRange = inputSelection
        }
    }

    /// A click beside the open action panel only closes it.
    private func handleMouseDown(_ event: NSEvent) -> Bool {
        guard actions.isOpen, let content = panel.contentView,
              !actions.frame.contains(content.convert(event.locationInWindow, from: nil)) else { return false }
        closeActions()
        return true
    }

    /// Cmd+K, and the shortcuts of the selected row's actions.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard var key = event.charactersIgnoringModifiers?.lowercased() else { return false }
        // Holding Enter must not answer the question it just raised.
        if event.isARepeat, key == "\r" || key == "\u{3}" { return true }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let isEnter = key == "\r" || key == "\u{3}"
        // An input method may need it to finish a word.
        let isShiftEnter = isInClipboard && isEnter && modifiers == .shift
            && (panel.firstResponder as? NSTextView)?.hasMarkedText() != true
        // Anything else is typing. Plain Enter arrives as a command, after an input method had its turn.
        guard isShiftEnter || !modifiers.isSubset(of: .shift) else { return false }

        // Shortcuts are Latin letters, which a Russian or Greek layout does not type.
        if key.isEmpty || !key.allSatisfy(\.isASCII) { key = latinCharacter(event.keyCode) ?? key }
        let pressed = Shortcut(key: isInClipboard && isEnter ? "\r" : key, modifiers: modifiers)
        if isInClipboard, pressed == Self.filterShortcut {
            if !event.isARepeat { toggleFilter() }
            return true
        }
        if pressed == Self.settingsShortcut {
            panel.hide()
            openSettings()
            return true
        }
        if pressed == Self.actionsShortcut {
            if !event.isARepeat { actions.isOpen ? closeActions() : openActions() }
            return true
        }
        if let editor = panel.firstResponder as? NSText, editor.selectedRange.length > 0, MainMenu.isEditing(pressed) {
            return false
        }
        // The filter is not about the selected item.
        guard actions.item?.id != ClipboardPage.filterID else { return false }
        if isInClipboard, isEnter, [.shift, .command].contains(modifiers), runNewestClip(pressed) { return true }
        if pressed == Shortcut(key: "\r", modifiers: .command), !actions.isOpen, shouldWait {
            if !event.isARepeat { whenAnswered { $0.runShortcut(pressed) } }
            return true
        }
        guard let item = selectedItem, let action = item.actions.first(where: { $0.shortcut == pressed }) else {
            return false
        }
        if !event.isARepeat { start(action, of: item) }
        return true
    }

    private func runShortcut(_ pressed: Shortcut) {
        guard let item = selectedItem, let action = item.actions.first(where: { $0.shortcut == pressed }) else { return }
        start(action, of: item)
    }

    // MARK: Input

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === actions.search {
            return actions.filter(actions.search.currentEditor()?.string ?? actions.search.stringValue)
        }
        // The editor's own text, because reading the field's would disturb a composition.
        queryChanged(panel.input.currentEditor()?.string ?? panel.input.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        if textView.hasMarkedText() {
            guard command == #selector(NSResponder.insertNewline) else { return false }
            textView.unmarkText()
            return true
        }
        if control === actions.search {
            switch command {
            case #selector(NSResponder.moveUp): actions.move(-1)
            case #selector(NSResponder.moveDown): actions.move(1)
            case #selector(NSResponder.insertNewline): actions.runSelected()
            case #selector(NSResponder.cancelOperation): closeActions()
            default: return false
            }
            return true
        }
        if inGrid, !items.isEmpty,
           let target = EmojiGrid.target(of: command, from: selection, count: items.count) {
            move(target - selection)
            return true
        }
        switch command {
        case #selector(NSResponder.moveUp): move(-1)
        case #selector(NSResponder.moveDown): move(1)
        case #selector(NSResponder.insertNewline): runSelected()
        default: return false
        }
        return true
    }
}
