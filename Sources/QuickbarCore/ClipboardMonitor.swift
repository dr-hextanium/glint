import AppKit

/// Saves everything that is copied, except what must not be saved.
///
/// Only looking at the change count happens on the main thread. It never waits for another app.
@MainActor public final class ClipboardMonitor {
    /// In seconds.
    struct Timing {
        var interval = 0.25
        /// From noticing a change to reading it. Apps clear the pasteboard, fill it and mark it in separate steps.
        var settle = 0.05
        /// How long an app can take to deliver what it promised, from when reading starts. What comes later is dropped.
        var deadline = 5.0
        var ignoreFor = 1.0
        /// How long to wait for content after the pasteboard was cleared.
        var emptyFor = 2.0
        /// From saving to looking for a marker again, which some apps add late.
        var recheck = 1.5
    }

    private struct Change {
        let count: Int
        let source: String?
        let noticed: SuspendingClock.Instant
        var readAt: SuspendingClock.Instant
        var wasEmpty = false
        /// The content came after it was empty, and got its time to be marked.
        var hasSettled = false
    }

    /// Bundle identifiers of apps whose copies are not saved. A second line of defense: the source is the app
    /// that is in front when the change is noticed, which can be the one after it.
    public var ignoredApps: Set<String> = ["com.apple.Passwords", "com.apple.Passwords.MenuBarExtra"]

    /// Unless it is `.allowed`, nothing is read, since macOS would ask at every copy. It can change at any time
    /// in System Settings, and is followed without a restart.
    public var access: PasteboardAccess { currentAccess() }

    private let store: ClipboardStore
    private let pasteboard: NSPasteboard
    private let timing: Timing
    private let currentAccess: () -> PasteboardAccess
    private let readingQueue: DispatchQueue
    private let beforeReading: @Sendable () -> Void
    private let sourceApp: () -> String?
    private let imageText: ImageTextFinder
    /// Encodes images and saves, in the order of copying.
    private let saving = DispatchQueue(
        label: "quickbar.clipboard-saving", qos: .utility, autoreleaseFrequency: .workItem)

    private var timer: Timer?
    private var activity: (any NSObjectProtocol)?
    /// The last change count that was looked at.
    private var seen = 0
    private var ownChange: (count: Int, until: SuspendingClock.Instant)?
    /// Noticed, and still to be read.
    private var pending: Change?
    /// Only one at a time. When an app hangs, the next one waits, for a minute at most, and reads what is on
    /// the pasteboard then.
    private var reading: Change?
    /// Read, and still to be saved.
    private var unsaved = 0
    /// Items that this monitor added, and that were not seen without a marker since. Until the given time, copying
    /// one again does not make it an item that existed before.
    private var doubtful: [Int64: SuspendingClock.Instant] = [:]

    public convenience init(store: ClipboardStore, pasteboard: NSPasteboard) {
        self.init(
            store: store, pasteboard: pasteboard, sourceApp: Self.frontmostApp,
            imageText: ImageTextFinder(store: store))
    }

    init(
        store: ClipboardStore, pasteboard: NSPasteboard, timing: Timing = Timing(),
        access: (() -> PasteboardAccess)? = nil, sourceApp: @escaping () -> String?,
        readingQueue: DispatchQueue = .global(qos: .utility),
        beforeReading: @escaping @Sendable () -> Void = {}, imageText: ImageTextFinder
    ) {
        self.store = store
        self.pasteboard = pasteboard
        self.timing = timing
        currentAccess = access ?? { PasteboardAccess(pasteboard.accessBehavior) }
        self.sourceApp = sourceApp
        self.readingQueue = readingQueue
        self.beforeReading = beforeReading
        self.imageText = imageText
    }

    /// What is on the pasteboard already is not saved: it is unknown where it came from.
    public func start() {
        guard timer == nil else { return }
        seen = pasteboard.changeCount
        let timer = Timer(timeInterval: timing.interval, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.poll() }
        }
        timer.tolerance = timing.interval / 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        // Without it, macOS slows the timers of an app that has no window open.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Recording the clipboard")
        imageText.start()
    }

    /// Call it right before Quickbar changes the pasteboard. That one change is not saved.
    /// It covers one `clearContents()`, followed by `setData`, `setString` or `writeObjects`. Not with
    /// `declareTypes`, which counts as a second change.
    public func ignoreNextChange() {
        ownChange = (pasteboard.changeCount + 1, .now + .seconds(timing.ignoreFor))
    }

    /// True from a copy until it is in the store, or is known not to be saved. Looks at the pasteboard right away.
    public func isRecording() -> Bool {
        poll()
        return pending != nil || reading != nil || unsaved > 0
    }

    /// Ends it for good, and saves what was read so far. Blocks up to `limit` seconds. False when that was not
    /// enough.
    @discardableResult
    public func stop(within limit: TimeInterval) -> Bool {
        timer?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        (activity, pending, reading) = (nil, nil, nil)
        imageText.stop()
        let isDone = DispatchSemaphore(value: 0)
        saving.async { [store] in
            store.flush()
            isDone.signal()
        }
        return isDone.wait(timeout: .now() + limit) == .success
    }

    /// Quickbar itself is never a source.
    private static func frontmostApp() -> String? {
        let app = NSWorkspace.shared.frontmostApplication
        return app?.processIdentifier == getpid() ? nil : app?.bundleIdentifier
    }

    // MARK: Watching

    private func poll() {
        guard timer?.isValid == true else { return }
        let now = SuspendingClock.now
        let count = pasteboard.changeCount
        if count != seen { notice(count, at: now) }
        if let pending, reading == nil, now >= pending.readAt { read(pending) }
    }

    private func poll(after seconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.poll() }
    }

    private func notice(_ count: Int, at now: SuspendingClock.Instant) {
        seen = count
        let isOwn = ownChange.map { $0.count == count && now < $0.until } ?? false
        ownChange = nil
        // Also drops an earlier change, whose content is gone.
        pending = isOwn ? nil : Change(
            count: count, source: sourceApp(), noticed: now, readAt: now + .seconds(timing.settle))
        if !isOwn { poll(after: timing.settle) }
    }

    // MARK: Reading

    private func read(_ change: Change) {
        pending = nil
        guard access == .allowed else { return }
        reading = change
        let (name, seconds, ignored) = (pasteboard.name, timing.deadline, ignoredApps)
        readingQueue.async { [weak self, beforeReading] in
            // Not earlier: a busy Mac can take long to get here.
            let deadline = SuspendingClock.now + .seconds(seconds)
            let reader = PasteboardReader(name: name, isLate: { SuspendingClock.now > deadline })
            beforeReading()
            let outcome = autoreleasepool { reader.read(source: change.source, ignored: ignored) }
            DispatchQueue.main.async { self?.finish(change, outcome) }
        }
    }

    private func finish(_ change: Change, _ outcome: PasteboardReader.Outcome) {
        // Nil when it was stopped.
        guard reading != nil else { return }
        reading = nil
        // After another change, it may be the content of that one, which has its own source and may be ignored.
        if pasteboard.changeCount == change.count {
            switch outcome {
            case .read(let content):
                if change.wasEmpty, !change.hasSettled {
                    // Filling it is not counted, so when that was is unknown, and a marker may be on its way.
                    pending = change
                    pending?.hasSettled = true
                    pending?.readAt = .now + .seconds(timing.settle)
                    poll(after: timing.settle)
                } else {
                    save(content, of: change)
                }
            case .empty:
                let now = SuspendingClock.now
                if now < change.noticed + .seconds(timing.emptyFor) {
                    pending = change
                    pending?.wasEmpty = true
                    pending?.hasSettled = false
                    pending?.readAt = now + .seconds(timing.interval)
                }
            case .nothing, .changed, .late: break
            }
        }
        // Another change may have been waiting for this one.
        poll()
    }

    private func save(_ content: PasteboardReader.Content, of change: Change) {
        unsaved += 1
        saving.async { [weak self, store, imageText] in
            defer { DispatchQueue.main.async { [weak self] in self?.unsaved -= 1 } }
            guard let capture = content.makeCapture() else { return }
            let saved = store.record(capture)
            if capture.imagePNG != nil { imageText.look() }
            guard let saved else { return }
            DispatchQueue.main.async { [weak self] in self?.planRecheck(saved.id, isNew: saved.isNew, of: change) }
        }
    }

    private func planRecheck(_ id: Int64, isNew: Bool, of change: Change) {
        let now = SuspendingClock.now
        // Reading a change can take a minute after it was noticed.
        doubtful = doubtful.filter { $0.value + .seconds(120) > now }
        // What was there before was not marked then, and stays.
        guard isNew || doubtful[id].map({ change.noticed <= $0 }) == true else { return }
        doubtful[id] = now + .seconds(timing.recheck)
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.recheck) { [weak self] in
            self?.recheck(id, of: change)
        }
    }

    /// Deletes the item if its content was marked after it was saved. After another change, that is not known.
    private func recheck(_ id: Int64, of change: Change) {
        // Notices a copy from just before, which may be of the same item.
        poll()
        if let until = doubtful[id] { doubtful[id] = max(until, .now) }
        guard isCurrent(change) else { return }
        let reader = PasteboardReader(name: pasteboard.name)
        readingQueue.async { [weak self] in
            let isMarked = reader.isMarked()
            DispatchQueue.main.async {
                guard let self, self.isCurrent(change) else { return }
                self.doubtful[id] = nil
                if isMarked { self.saving.async { [store = self.store] in store.delete(id) } }
            }
        }
    }

    private func isCurrent(_ change: Change) -> Bool {
        timer?.isValid == true && access == .allowed && pasteboard.changeCount == change.count
    }
}
