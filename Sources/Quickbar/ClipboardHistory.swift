import AppKit
import QuickbarCore
import os

/// Whether there is a history to show.
enum ClipboardState {
    case starting
    /// Until the next launch.
    case off(any Error)
    case on(ClipboardStore, PasteboardAccess)
}

/// The clipboard history of the running app: the store, and the monitor that fills it.
@MainActor final class ClipboardHistory {
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "clipboard")

    /// Nil until it is open, and for good when `failure` is set.
    private(set) var store: ClipboardStore?
    /// Nil exactly when `store` is. Its `access` tells whether macOS lets it read.
    private(set) var monitor: ClipboardMonitor?
    /// Why there is no history until the next launch, for example `ClipboardStoreError.inUse` or
    /// `KeychainKeyProvider.Failure`.
    private(set) var failure: (any Error)?
    /// True when an earlier history could not be read, and was moved aside.
    var historyWasReset: Bool { store?.historyWasReset ?? false }

    var state: ClipboardState {
        if let failure { return .off(failure) }
        guard let store, let monitor else { return .starting }
        return .on(store, monitor.access)
    }

    private let open: @Sendable () throws -> ClipboardStore
    private let pasteboard: NSPasteboard
    private let records: Bool
    private var limits: (retentionDays: Int, ignoredApps: Set<String>)?
    private var isStarted = false
    private var isStopped = false

    /// - Parameters:
    ///   - records: False in the benchmark, which only shows a history. The monitor is not started then.
    ///   - open: Runs once, off the main thread, since the Keychain and a long history take time.
    init(pasteboard: NSPasteboard, records: Bool = true, open: @escaping @Sendable () throws -> ClipboardStore) {
        self.pasteboard = pasteboard
        self.records = records
        self.open = open
    }

    /// Returns when the store is open and the monitor runs, or the store could not be opened.
    func start() async {
        guard !isStarted, !isStopped else { return }
        isStarted = true
        let result = await Task.detached(priority: .utility) { [open] in Result { try open() } }.value
        // The app is quitting.
        guard !isStopped else { return }
        switch result {
        case .success(let store):
            let monitor = ClipboardMonitor(store: store, pasteboard: pasteboard)
            (self.store, self.monitor) = (store, monitor)
            applyLimits()
            if records { monitor.start() }
        case .failure(let error):
            Self.log.error("There is no clipboard history: \(error)")
            failure = error
        }
    }

    /// Takes effect at once, or as soon as the history is open.
    func limit(retentionDays: Int, ignoredApps: Set<String>) {
        limits = (retentionDays, ignoredApps)
        applyLimits()
    }

    private func applyLimits() {
        guard let limits, let store, let monitor else { return }
        monitor.ignoredApps = limits.ignoredApps
        guard store.retentionDays != limits.retentionDays else { return }
        store.retentionDays = limits.retentionDays
        store.prune()
    }

    /// For quitting. Blocks up to `limit` seconds to save what was copied.
    func stop(within limit: TimeInterval = 2) {
        guard !isStopped else { return }
        isStopped = true
        if monitor?.stop(within: limit) == false { Self.log.error("Quitting before all copies were saved") }
    }
}
