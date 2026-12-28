import AppKit
import QuickbarCore
import os

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The Mac around the app: keys, screen, Keychain, and what is installed. Tests replace it.
    @MainActor struct System {
        var registerHotKey: HotKeys.Register
        var makeKeys: @Sendable () -> any KeyProvider
        var makePanel: () -> BarPanel
        /// The part of the screen with the mouse that is free for windows. Nil without a screen.
        var visibleFrame: () -> NSRect?
        /// Runs the function at every click in another app, for as long as the result is kept.
        var watchClicks: (@escaping @MainActor () -> Void) -> Any?
        var appIndex: () -> AppIndex
        /// Gets the folders added in the settings.
        var folderIndex: ([URL]) -> FolderIndex
        var trash: any TrashControl
        var settings: SettingsSystem
    }

    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "launch")

    let hotKeys: HotKeys
    let settings: SettingsController
    /// Nil until `start`.
    private(set) var bar: BarController?
    private(set) var apps: AppSource?
    private(set) var emoji: EmojiSource?
    private var folders: FolderSource?
    private(set) var calculator: CalculatorSource?
    private var engine: Calculator?
    /// Until the calculator is ready and the rates were looked at once.
    private var isPreparingCalculator = false
    /// Nil until the app has launched. The benchmark sets its own.
    private(set) var clipboard: ClipboardHistory?
    let icons = IconCache()

    private let system: System
    private let settingsStore: SettingsStore
    private let dataFolder: URL
    private var actions: FinderActions
    private let pasteboard: NSPasteboard
    private let pasting: Paster.System
    private let clipboardSystem: ClipboardSystem
    private let downloadRates: @Sendable () async throws -> Data
    private var usage: UsageStore?
    private var index: AppIndex?
    private var iconLoading: Task<Void, Never>?
    private var iconLoads = 0
    private var clickMonitor: Any?

    /// The benchmark passes a temporary folder, a pasteboard of its own, actions that open and press nothing, and
    /// rates from a file.
    init(
        dataFolder: URL = URL.applicationSupportDirectory.appending(path: "Quickbar"),
        actions: FinderActions = .live, pasteboard: NSPasteboard = .general, pasting: Paster.System = .live,
        clipboardSystem: ClipboardSystem = .live,
        downloadRates: @escaping @Sendable () async throws -> Data = RateStore.download,
        system: System = .live
    ) {
        self.system = system
        settingsStore = SettingsStore(file: dataFolder.appending(path: "settings.json"))
        hotKeys = HotKeys(register: system.registerHotKey)
        settings = SettingsController(store: settingsStore, hotKeys: hotKeys, system: system.settings)
        self.dataFolder = dataFolder
        self.actions = actions
        self.pasteboard = pasteboard
        self.pasting = pasting
        self.clipboardSystem = clipboardSystem
        self.downloadRates = downloadRates
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        start()
        startClipboard()
        // There is no icon, so without a hotkey the app would look dead. A reset has to be known too.
        if hotKeys[.bar] == nil || settingsStore.reset == .unreadable { settings.open() }
    }

    /// Opening Quickbar while it runs. The way in when no hotkey works.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settings.open()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        usage?.flush()
        clipboard?.stop()
    }

    /// Not part of `start`, which the benchmark runs too.
    private func startClipboard() {
        settingsStore.saveIfNew()
        let clipboard = ClipboardHistory(pasteboard: pasteboard, open: openStore())
        use(clipboard)
        limitClipboard()
        Task {
            await clipboard.start()
            settleMissingSettings()
        }
    }

    /// Without a settings file everything is kept, and the owner is told, unless the default time deletes nothing.
    private func settleMissingSettings() {
        guard settingsStore.reset == .missing, let clipboard else { return }
        // The app is quitting.
        if case .starting = clipboard.state { return }
        let isYoung = Settings().retentionDays.flatMap { clipboard.store?.count(olderThan: $0) } == 0
        settingsStore.settle(useDefault: isYoung)
        if settingsStore.reset == nil {
            limitClipboard()
            settings.resetWasSettled()
        } else if hotKeys[.bar] != nil {
            // It is open already without a hotkey.
            settings.open()
        }
    }

    /// The store removes old items as it opens, so it has to know the time by then.
    func openStore() -> @Sendable () throws -> ClipboardStore {
        let days = settingsStore.settings.retentionDays ?? ClipboardStore.forever
        return { [dataFolder, makeKeys = system.makeKeys] in
            try ClipboardStore(directory: dataFolder, keys: makeKeys(), now: { Date() }, retentionDays: days)
        }
    }

    func use(_ history: ClipboardHistory) { clipboard = history }

    private func limitClipboard() {
        let settings = settingsStore.settings
        clipboard?.limit(
            retentionDays: settings.retentionDays ?? ClipboardStore.forever, ignoredApps: Set(settings.ignoredApps))
    }

    private func folderIndex() -> FolderIndex {
        system.folderIndex(settingsStore.settings.folders.map { URL(filePath: $0, directoryHint: .isDirectory) })
    }

    private func settingsChanged() {
        engine?.usesRPN = settingsStore.settings.usesRPN
        limitClipboard()
        folders?.index = folderIndex()
        loadFolders()
    }

    /// Everything the running app needs, except the clipboard history. Goes on without a hotkey that is taken.
    ///
    /// The hotkeys come first, then the bar, drawn once unseen. The rest loads in the background.
    func start() {
        hotKeys.onPress = { [weak self] name in
            switch name {
            case .bar: self?.toggle()
            case .clipboard: self?.toggleClipboard()
            }
        }
        for name in HotKeys.Name.allCases where !hotKeys.set(settingsStore.settings[name], for: name) {
            Self.log.error("A hotkey is taken: \(String(describing: name), privacy: .public)")
        }
        settings.countOlder = { [weak self] in self?.clipboard?.store?.count(olderThan: $0) }
        settings.onChange = { [weak self] _ in self?.settingsChanged() }

        let usage = Self.makeUsage(in: dataFolder)
        actions.onFailure = { [weak self] in self?.bar?.showError($0) }
        let apps = AppSource(icons: icons, usage: usage, actions: actions)
        let paster = Paster(
            pasteboard: pasteboard, system: pasting,
            ignoreNextChange: { [weak self] in self?.clipboard?.monitor?.ignoreNextChange() },
            hide: { [weak self] in self?.bar?.panel.hide() })
        let page = ClipboardPage(
            state: { [weak self] in self?.clipboard?.state ?? .starting }, paster: paster, system: clipboardSystem,
            isRecording: { [weak self] in self?.clipboard?.monitor?.isRecording() ?? false }, now: { Date() })
        // Emoji and answers go through the page, so that the history does not record them.
        let emoji = EmojiSource(
            usage: usage, paste: { [weak page] in page?.paste(text: $0) },
            copy: { [weak page] in page?.copy(text: $0) })
        let folders = FolderSource(index: folderIndex(), usage: usage, actions: actions)
        let trash = TrashSource(control: system.trash, usage: usage, actions: actions)
        let history = ClipboardCommand(usage: usage) { [weak self] in self?.bar?.openClipboard(returnsToBar: true) }
        let command = SettingsCommand(usage: usage) { [weak self] in self?.settings.open() }
        let rpn = RPNCommand(usage: usage, isOn: { [settingsStore] in settingsStore.settings.usesRPN }) { [weak self] in
            guard let self, !settings.setRPN(!settingsStore.settings.usesRPN) else { return }
            bar?.showError(settings.message.stringValue)
        }
        let launch = LaunchSource([apps, folders, trash, history, command, rpn], usage: usage)
        let rates = RateStore(cache: dataFolder.appending(path: "rates.json"), fetch: downloadRates)
        let engine = Calculator(rates: rates, now: { Date() }, timeZone: .autoupdatingCurrent)
        engine.usesRPN = settingsStore.settings.usesRPN
        self.engine = engine
        let calculator = CalculatorSource(
            answer: { engine.answer($0) }, paste: { [weak page] in page?.paste(text: $0) },
            copy: { [weak page] in page?.copy(text: $0) })
        let refresher = RateRefresher(rates)
        let bar = BarController(
            sources: [launch], usage: usage, grid: emoji, calculator: calculator,
            clipboard: page, panel: system.makePanel())
        emoji.onChange = { [weak bar] in bar?.refresh() }
        folders.onChange = { [weak bar] in bar?.refresh() }
        // An app that was updated in place does not change the list, but may have a new icon.
        bar.onHide = { [weak self] in
            self?.loadIcons()
            self?.loadFolders()
            Task { await refresher.refresh() }
        }
        bar.reopen = { [weak self] in self?.show() }
        bar.openSettings = { [weak self] in self?.settings.open() }
        self.calculator = calculator
        (self.usage, self.apps, self.emoji, self.folders, self.bar) = (usage, apps, emoji, folders, bar)

        // Clicks on the menu bar or the desktop do not always take the keyboard from the panel.
        clickMonitor = system.watchClicks { [weak self] in self?.bar?.panel.hide() }

        if let visible = system.visibleFrame() { bar.warmUp(in: visible) }

        let index = system.appIndex()
        index.start { [weak self] in self?.appsChanged($0) }
        self.index = index
        Task {
            await emoji.load()
            bar.warmUpGrid()
        }
        loadFolders()
        isPreparingCalculator = true
        Task {
            await Task.detached(priority: .userInitiated) { engine.warmUp() }.value
            await refresher.refresh()
            isPreparingCalculator = false
        }
    }

    /// Without a usable database, ranking works from memory until the app quits.
    static func makeUsage(in folder: URL) -> UsageStore {
        do {
            let database = try Database(path: folder.appending(path: "usage.sqlite").path)
            return UsageStore(database: database, now: { Date() })
        } catch {
            log.error("Opening the usage database failed, ranking is not saved: \(error)")
            return UsageStore(database: nil, now: { Date() })
        }
    }

    /// True once the app list, the icons and the seeding are done, so nothing runs beside a measurement.
    var isIdle: Bool {
        guard let apps, let usage, let emoji, let folders else { return false }
        return !apps.apps.isEmpty && iconLoads == 0 && !usage.needsSeeding && !emoji.isLoading
            && !folders.isLoading && !isPreparingCalculator
    }

    private func appsChanged(_ list: [AppEntry]) {
        apps?.apps = list
        bar?.refresh()
        loadIcons()
        seedOnFirstRun(list.map(\.url.path))
    }

    private func loadIcons() {
        guard let apps else { return }
        iconLoading?.cancel()
        iconLoads += 1
        iconLoading = Task { [icons, weak self] in
            let changed = await icons.preload(apps.apps.map(\.url))
            self?.iconLoads -= 1
            if changed { self?.bar?.refresh() }
        }
    }

    private func loadFolders() {
        guard let folders else { return }
        // Immediate, so that `isIdle` knows of it at once.
        Task.immediate { await folders.reload() }
    }

    private func seedOnFirstRun(_ paths: [String]) {
        guard let usage, usage.needsSeeding else { return }
        Task { [weak self] in
            let dates = await Task.detached(priority: .utility) { AppSource.lastUsedDates(paths) }.value
            usage.seedOnce(dates)
            self?.bar?.refresh()
        }
    }

    /// What the hotkey runs.
    func toggle() {
        if let panel = bar?.panel, panel.isVisible {
            panel.hide()
        } else {
            show()
        }
    }

    /// What the clipboard hotkey runs.
    func toggleClipboard() {
        guard let bar else { return }
        if !bar.panel.isVisible {
            guard system.visibleFrame() != nil else { return }
            bar.openClipboard(returnsToBar: false)
            show()
        } else if bar.isInClipboard {
            bar.panel.hide()
        } else {
            bar.openClipboard(returnsToBar: true)
        }
    }

    private func show() {
        guard let bar, let visible = system.visibleFrame() else { return }
        if !bar.panel.isVisible {
            // The bar never becomes the app in front, so this is the one to paste into.
            let app = NSWorkspace.shared.frontmostApplication
            bar.previousApp = app == .current ? nil : app
            bar.willOpen()
        }
        bar.panel.show(in: visible)
    }
}

extension AppDelegate.System {
    static let live = AppDelegate.System(
        registerHotKey: { HotKey($0, handler: $1) }, makeKeys: { KeychainKeyProvider() }, makePanel: { BarPanel() },
        visibleFrame: {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
            return screen?.visibleFrame
        },
        watchClicks: { hide in
            NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
                MainActor.assumeIsolated { hide() }
            }
        },
        appIndex: {
            AppIndex(
                roots: [
                    URL(filePath: "/Applications"), URL(filePath: "/System/Applications"),
                    URL.homeDirectory.appending(path: "Applications"),
                ],
                extras: [URL(filePath: "/System/Library/CoreServices/Finder.app")])
        },
        folderIndex: { .standard(added: $0) }, trash: FinderTrash(), settings: .live)
}
