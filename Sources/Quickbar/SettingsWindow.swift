import AppKit
import QuickbarCore
import ServiceManagement
import UniformTypeIdentifiers
import os

enum LoginStatus {
    case off, on
    /// Turned on, but macOS waits for the owner to allow it.
    case needsApproval
}

/// Everything the settings window does outside Quickbar. Tests replace it.
@MainActor struct SettingsSystem {
    /// Shows the window and gives it the keyboard.
    var present: (NSWindow) -> Void
    /// Gets the bundle identifiers of the chosen apps, none if the owner cancelled.
    var chooseApps: (NSWindow, @escaping @MainActor ([String]) -> Void) -> Void
    var chooseFolders: (NSWindow, @escaping @MainActor ([URL]) -> Void) -> Void
    /// The name of the app with this bundle identifier, or nil if it is gone.
    var appName: @MainActor (String) -> String?
    /// Whether this copy of Quickbar is the one in the Applications folder.
    var isInstalled: () -> Bool
    var loginStatus: () -> LoginStatus
    var setLogin: (Bool) throws -> Void
    var quit: () -> Void

    static let live = SettingsSystem(
        present: { window in
            if !window.isVisible { window.center() }
            window.orderFrontRegardless()
            window.makeKey()
        },
        chooseApps: { window, done in
            choose(in: window, prompt: "Ignore", { panel in
                panel.canChooseFiles = true
                panel.allowedContentTypes = [.application]
                panel.directoryURL = URL(filePath: "/Applications")
            }) { urls in done(urls.compactMap { Bundle(url: $0)?.bundleIdentifier }) }
        },
        chooseFolders: { window, done in
            choose(in: window, prompt: "Add", { panel in
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
            }, then: done)
        },
        appName: ClipboardSystem.live.appName,
        isInstalled: { isInstalled(Bundle.main.bundleURL) },
        loginStatus: {
            switch SMAppService.mainApp.status {
            case .enabled: .on
            case .requiresApproval: .needsApproval
            default: .off
            }
        },
        setLogin: { on in
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        },
        quit: { NSApp.terminate(nil) })

    /// A link in the Applications folder does not count, since what it leads to can go away.
    static func isInstalled(_ app: URL) -> Bool {
        app.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix("/Applications/")
    }

    private static func choose(
        in window: NSWindow, prompt: String, _ setUp: (NSOpenPanel) -> Void,
        then done: @escaping @MainActor ([URL]) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.prompt = prompt
        setUp(panel)
        panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.urls : []) }
    }
}

/// The small window with everything that can be set. Built the first time it is needed.
@MainActor final class SettingsController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let inUse = "That shortcut is in use."
    static let wasReset = """
        Settings could not be read and were reset. Clipboard history is kept until you choose a time.
        """
    static let wasMissing = "The settings file was missing. Clipboard history is kept until you choose a time."
    static let needsHistory = "Clipboard history is not open, so the time cannot be shortened now."
    static let needsInstalling = "Move Quickbar to Applications first."
    static let needsModifier = "Use Command, Option or Control."
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "settings")
    private static let width: CGFloat = 520

    /// Runs after a change to anything but the hotkeys and the start at login, which take effect here.
    var onChange: (Settings) -> Void = { _ in }

    /// How many copies are older than this many days. Nil while there is no history to look at.
    var countOlder: (Int) -> Int? = { _ in nil }

    private(set) lazy var window = makeWindow()
    private var isBuilt = false
    let hotKeyFields: [HotKeys.Name: HotKeyField] = [.bar: HotKeyField(), .clipboard: HotKeyField()]
    let hotKeyMessages = [HotKeys.Name.bar: SettingsController.note(), .clipboard: SettingsController.note()]
    let daysField = NSTextField()
    let saveDaysButton = NSButton(title: "Save", target: nil, action: nil)
    /// About the days, and the question before a shorter time deletes something.
    let daysMessage = SettingsController.note()
    let deleteButton = NSButton(title: "Delete", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let appsList = SettingsList(name: "Ignored apps")
    let foldersList = SettingsList(name: "Added folders")
    let rpnBox = NSButton(checkboxWithTitle: "RPN mode", target: nil, action: nil)
    let loginBox = NSButton(checkboxWithTitle: "Start at login", target: nil, action: nil)
    /// Why it cannot be turned on.
    let loginNote = SettingsController.caption("")
    let quitButton = NSButton(title: "Quit Quickbar", target: nil, action: nil)
    /// About everything but the hotkeys.
    let message = SettingsController.note()

    /// The shorter time that waits for an answer, and how many copies the question names.
    private var asked: (days: Int, count: Int)?
    private lazy var question = NSStackView(views: [deleteButton, cancelButton])

    private let store: SettingsStore
    private let hotKeys: HotKeys
    private let system: SettingsSystem

    init(store: SettingsStore, hotKeys: HotKeys, system: SettingsSystem) {
        self.store = store
        self.hotKeys = hotKeys
        self.system = system
        super.init()
        for (name, field) in hotKeyFields {
            field.setAccessibilityLabel(Self.title(of: name))
            field.onKeys = { [weak self] in self?.record($0, for: name) ?? true }
            field.onRecording = { [weak self] in self?.recordingChanged($0, for: name) }
        }
        daysField.alignment = .right
        daysField.target = self
        daysField.action = #selector(daysChanged)
        // Only Enter and Save count. Leaving the field takes the number back.
        daysField.cell?.sendsActionOnEndEditing = false
        daysField.delegate = self
        daysField.placeholderString = "All"
        daysField.setAccessibilityLabel("Days to keep the clipboard history")
        (saveDaysButton.target, saveDaysButton.action) = (self, #selector(daysChanged))
        // Going to it would leave the field.
        saveDaysButton.refusesFirstResponder = true
        (deleteButton.target, deleteButton.action) = (self, #selector(deleteOlder))
        (cancelButton.target, cancelButton.action) = (self, #selector(cancelDeleting))
        deleteButton.hasDestructiveAction = true
        daysMessage.lineBreakMode = .byWordWrapping
        daysMessage.maximumNumberOfLines = 0
        daysMessage.preferredMaxLayoutWidth = Self.width - 40
        daysMessage.isHidden = true
        question.isHidden = true
        appsList.onAdd = { [weak self] in self?.addApps() }
        appsList.onRemove = { [weak self] row in self?.change { $0.ignoredApps.remove(at: row) } }
        foldersList.onAdd = { [weak self] in self?.addFolders() }
        foldersList.onRemove = { [weak self] row in self?.change { $0.folders.remove(at: row) } }
        (rpnBox.target, rpnBox.action) = (self, #selector(rpnChanged))
        (loginBox.target, loginBox.action) = (self, #selector(loginChanged))
        (quitButton.target, quitButton.action) = (self, #selector(quit))
        if let reset = store.reset { say(reset == .missing ? Self.wasMissing : Self.wasReset) }
    }

    /// Also when it is open already, to bring it to the front.
    func open() {
        followLogin()
        show()
        for name in HotKeys.Name.allCases {
            hotKeyMessages[name]?.stringValue = hotKeys[name] == nil ? Self.inUse : ""
        }
        system.present(window)
    }

    /// The usual time applies again, so there is nothing to choose.
    func resetWasSettled() {
        if asked == nil { say("") }
        if daysField.stringValue.isEmpty { showDays() }
    }

    func windowDidResignKey(_ notification: Notification) { endRecording() }

    func windowWillClose(_ notification: Notification) {
        discard()
        say("")
    }

    private func show() {
        let settings = store.settings
        for (name, field) in hotKeyFields { field.combo = settings[name] }
        endQuestion()
        showDays()
        appsList.rows = settings.ignoredApps.map { system.appName($0) ?? $0 }
        let home = URL.homeDirectory.path
        foldersList.rows = settings.folders.map { $0.hasPrefix(home + "/") ? "~" + $0.dropFirst(home.count) : $0 }
        rpnBox.state = settings.usesRPN ? .on : .off
        showLogin()
    }

    private func showDays() { daysField.stringValue = store.settings.retentionDays.map(String.init) ?? "" }

    private func showLogin() {
        let isInstalled = system.isInstalled()
        loginBox.isEnabled = isInstalled
        loginBox.state = isInstalled && store.settings.startsAtLogin ? .on : .off
        loginNote.stringValue = isInstalled ? "" : Self.needsInstalling
    }

    /// Saves, applies and shows it. Does nothing when it changes nothing.
    private func change(_ body: (inout Settings) -> Void) {
        let old = store.settings
        message.stringValue = ""
        save(body)
        show()
        if store.settings != old { onChange(store.settings) }
    }

    private func save(_ body: (inout Settings) -> Void) {
        var new = store.settings
        body(&new)
        guard new != store.settings else { return }
        do {
            try store.change { $0 = new }
        } catch {
            Self.log.error("Saving the settings failed: \(error)")
            message.stringValue = "Could not save the settings. They last until you quit."
        }
    }

    // MARK: Hotkeys

    private static func title(of name: HotKeys.Name) -> String { name == .bar ? "Open Quickbar" : "Clipboard history" }

    /// False if other keys are needed.
    private func record(_ combo: KeyCombo, for name: HotKeys.Name) -> Bool {
        guard combo.isAllowed else {
            hotKeyMessages[name]?.stringValue = Self.needsModifier
            return false
        }
        // Unless it was taken so far, there is nothing to do for the same one.
        let isNew = combo != store.settings[name] || hotKeys[name] == nil
        guard !isNew || hotKeys.set(combo, for: name) else {
            hotKeyMessages[name]?.stringValue = Self.inUse
            return true
        }
        hotKeyMessages[name]?.stringValue = ""
        message.stringValue = ""
        save { $0[name] = combo }
        hotKeyFields[name]?.combo = combo
        return true
    }

    /// macOS keeps the keys of a hotkey in use to itself, so its press is taken as the choice.
    private func recordingChanged(_ isRecording: Bool, for name: HotKeys.Name) {
        guard isRecording else { return hotKeys.intercept = nil }
        for (other, field) in hotKeyFields where other != name { field.endRecording() }
        hotKeyMessages[name]?.stringValue = ""
        hotKeys.intercept = { [weak self] pressed in
            guard let self else { return }
            hotKeyFields[name]?.take(store.settings[pressed])
        }
    }

    private func endRecording() { hotKeyFields.values.forEach { $0.endRecording() } }

    // MARK: The rest

    /// Zero and less are one day, but anything that is not a number changes nothing.
    @objc private func daysChanged() {
        guard asked == nil else { return }
        guard let typed = Int(daysField.stringValue.trimmingCharacters(in: .whitespaces)) else { return showDays() }
        let days = Settings.clamp(typed)
        guard days < store.settings.retentionDays ?? .max else { return saveDays(days) }
        guard let count = countOlder(days) else {
            // It would delete at the next launch, without a question.
            showDays()
            return say(Self.needsHistory)
        }
        if count > 0 { ask(days, count) } else { saveDays(days) }
    }

    private func saveDays(_ days: Int) {
        say("")
        change { $0.retentionDays = days }
    }

    private func ask(_ days: Int, _ count: Int) {
        asked = (days, count)
        daysField.stringValue = "\(days)"
        // Enter has to reach Cancel, not the field.
        window.makeFirstResponder(nil)
        (daysField.isEnabled, saveDaysButton.isEnabled) = (false, false)
        cancelButton.keyEquivalent = "\r"
        question.isHidden = false
        say(count == 1
            ? "This deletes 1 older item. Delete it?" : "This deletes \(count) older items. Delete them?")
    }

    @objc private func deleteOlder() {
        guard let asked else { return }
        // More can have become old since the question.
        guard let count = countOlder(asked.days), count <= asked.count else {
            endQuestion()
            daysField.stringValue = "\(asked.days)"
            return daysChanged()
        }
        endQuestion()
        saveDays(asked.days)
    }

    @objc private func cancelDeleting() {
        endQuestion()
        showDays()
    }

    private func endQuestion() {
        guard asked != nil else { return }
        asked = nil
        (daysField.isEnabled, saveDaysButton.isEnabled) = (true, true)
        cancelButton.keyEquivalent = ""
        question.isHidden = true
        say("")
    }

    /// Next to the days.
    private func say(_ text: String) {
        daysMessage.stringValue = text
        daysMessage.isHidden = text.isEmpty
        fitWindow()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // Enter saves right after this.
        let movement = notification.userInfo?["NSTextMovement"] as? Int
        if movement != NSTextMovement.return.rawValue, asked == nil { showDays() }
    }

    private func addApps() {
        system.chooseApps(window) { [weak self] ids in
            self?.change { $0.ignoredApps = Settings.unique($0.ignoredApps + ids) }
        }
    }

    private func addFolders() {
        system.chooseFolders(window) { [weak self] folders in
            self?.change { $0.folders = Settings.unique($0.folders + folders.map(\.standardizedFileURL.path)) }
        }
    }

    @objc private func rpnChanged() { setRPN(rpnBox.state == .on) }

    /// Also for the command in the bar. False when it could not be saved, and lasts until the app quits.
    @discardableResult func setRPN(_ on: Bool) -> Bool {
        change { $0.usesRPN = on }
        return message.stringValue.isEmpty
    }

    @objc private func loginChanged() {
        guard system.isInstalled() else { return showLogin() }
        let on = loginBox.state == .on
        message.stringValue = ""
        do {
            if on != (system.loginStatus() != .off) { try system.setLogin(on) }
        } catch {
            Self.log.error("Changing the login item failed: \(error)")
            message.stringValue = "Could not change Start at login."
        }
        followLogin()
        showLogin()
    }

    /// It can be turned off in System Settings too.
    private func followLogin() {
        // Another copy knows nothing of the installed one's login item.
        guard system.isInstalled() else { return }
        let status = system.loginStatus()
        save { $0.startsAtLogin = status != .off }
        if status == .needsApproval {
            message.stringValue = "Allow Quickbar in System Settings, General, Login Items."
        }
    }

    @objc private func quit() {
        discard()
        system.quit()
    }

    /// Saves nothing of what is still being typed or asked.
    private func discard() {
        endRecording()
        endQuestion()
        window.makeFirstResponder(nil)
        showDays()
    }

    // MARK: Layout

    private func makeWindow() -> NSWindow {
        let window = SettingsPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 100),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        window.title = "Quickbar Settings"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.animationBehavior = .none
        window.collectionBehavior = .moveToActiveSpace
        window.delegate = self

        let stack = NSStackView(views: [
            Self.heading("Hotkeys"), hotKeyRow(.bar), hotKeyRow(.clipboard),
            Self.heading("Clipboard"), daysRow(), daysMessage, question,
            Self.caption("Copies made in these apps are not saved:"), appsList,
            Self.heading("Folders"), Self.caption("Found in the bar besides the usual ones:"), foldersList,
            Self.heading("Calculator"),
            NSStackView(views: [rpnBox, Self.caption("Reads 3 4 + as 3 + 4, and shows the stack.")]),
            Self.heading("General"), NSStackView(views: [loginBox, loginNote]), message, quitButton,
            Self.caption("Places: GeoNames, CC BY 4.0. Emoji names: Unicode CLDR."),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 20, right: 20)
        for (before, _) in zip(stack.views, stack.views.dropFirst()).filter({ $1.identifier == Self.headingID }) {
            stack.setCustomSpacing(18, after: before)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            appsList.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            foldersList.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
        ])
        window.contentView = content
        window.setContentSize(content.fittingSize)
        isBuilt = true
        return window
    }

    /// Grows and shrinks at the bottom, so that nothing above moves.
    private func fitWindow() {
        guard isBuilt, let content = window.contentView else { return }
        let top = window.frame.maxY
        window.setContentSize(content.fittingSize)
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }

    private func hotKeyRow(_ name: HotKeys.Name) -> NSView {
        guard let field = hotKeyFields[name], let message = hotKeyMessages[name] else { return NSView() }
        let label = NSTextField(labelWithString: Self.title(of: name))
        label.widthAnchor.constraint(equalToConstant: 120).isActive = true
        field.widthAnchor.constraint(equalToConstant: 140).isActive = true
        return NSStackView(views: [label, field, message])
    }

    private func daysRow() -> NSView {
        daysField.widthAnchor.constraint(equalToConstant: 48).isActive = true
        let range = Settings.retentionRange
        return NSStackView(views: [
            NSTextField(labelWithString: "Keep for"), daysField, NSTextField(labelWithString: "days"), saveDaysButton,
            Self.caption("\(range.lowerBound) to \(range.upperBound). Pinned items stay."),
        ])
    }

    private static let headingID = NSUserInterfaceItemIdentifier("heading")

    private static func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        label.identifier = headingID
        return label
    }

    private static func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }

    private static func note() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .systemRed
        return label
    }
}

/// Takes the keyboard without making Quickbar the app in front, like the bar.
private final class SettingsPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    /// There is no menu to close it with.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else { return false }
        close()
        return true
    }

    override func cancelOperation(_ sender: Any?) { close() }
}

/// Shows a shortcut. After a click, the next keys become the new one.
final class HotKeyField: NSButton {
    /// Gets the keys. False if others are needed.
    var onKeys: (KeyCombo) -> Bool = { _ in true }
    var onRecording: (Bool) -> Void = { _ in }
    var combo: KeyCombo? {
        didSet { updateTitle() }
    }
    private(set) var isRecording = false

    init() {
        super.init(frame: .zero)
        setButtonType(.momentaryPushIn)
        bezelStyle = .push
        target = self
        action = #selector(clicked)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }

    func endRecording() {
        guard isRecording else { return }
        isRecording = false
        updateTitle()
        onRecording(false)
    }

    func take(_ combo: KeyCombo) {
        if onKeys(combo) { endRecording() }
    }

    @objc private func clicked() {
        guard !isRecording else { return endRecording() }
        window?.makeFirstResponder(self)
        isRecording = true
        updateTitle()
        onRecording(true)
    }

    override func resignFirstResponder() -> Bool {
        endRecording()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        if !record(event) { super.keyDown(with: event) }
    }

    /// Keys with Command or Control arrive here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        (event.type == .keyDown && record(event)) || super.performKeyEquivalent(with: event)
    }

    private func record(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }
        let combo = KeyCombo(keyCode: event.keyCode, flags: event.modifierFlags)
        if event.keyCode == 53, combo.modifiers == 0 {
            endRecording()
        } else if !event.isARepeat {
            take(combo)
        }
        return true
    }

    private func updateTitle() { title = isRecording ? "Press a shortcut" : combo?.title ?? "" }
}

/// A short list with buttons to add and remove.
final class SettingsList: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var rows: [String] = [] {
        didSet {
            guard rows != oldValue else { return }
            table.reloadData()
            table.deselectAll(nil)
            updateButtons()
        }
    }
    var onAdd: () -> Void = {}
    var onRemove: (Int) -> Void = { _ in }
    let table = NSTableView()
    let addButton = NSButton(title: "Add...", target: nil, action: nil)
    let removeButton = NSButton(title: "Remove", target: nil, action: nil)

    init(name: String) {
        super.init(frame: .zero)
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.headerView = nil
        table.rowHeight = 20
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(name)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        (addButton.target, addButton.action) = (self, #selector(add))
        (removeButton.target, removeButton.action) = (self, #selector(remove))
        let buttons = NSStackView(views: [addButton, removeButton])
        for view in [scroll, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 72),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            buttons.leadingAnchor.constraint(equalTo: leadingAnchor),
            buttons.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        updateButtons()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: rows[row])
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    @objc private func add() { onAdd() }

    @objc private func remove() {
        if rows.indices.contains(table.selectedRow) { onRemove(table.selectedRow) }
    }

    private func updateButtons() { removeButton.isEnabled = rows.indices.contains(table.selectedRow) }
}

/// The result that opens the settings.
@MainActor final class SettingsCommand: CandidateSource {
    private static let id = "command:settings"

    let candidates = [Candidate(id: SettingsCommand.id, key: SearchKey("Settings"), rank: 1)]
    let usage: UsageStore

    private let open: @MainActor () -> Void
    private let icon = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))

    init(usage: UsageStore, open: @escaping @MainActor () -> Void) {
        self.usage = usage
        self.open = open
    }

    func item(id: String) -> ResultItem? {
        guard id == Self.id else { return nil }
        return ResultItem(
            id: id, title: "Settings", detail: "Quickbar", kind: "Command", icon: icon,
            mainAction: Action(
                id: "open", title: "Open Settings", symbol: "gearshape", shortcut: Shortcut(key: "\r", modifiers: []),
                confirm: nil, perform: open),
            otherActions: [])
    }
}
