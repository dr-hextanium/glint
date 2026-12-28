import Foundation
import Vision
import os

/// Looks for text in the images of the clipboard history, one at a time, so they can be searched.
///
/// It pauses in Low Power Mode. The store knows which images were not looked at yet, so those from before a
/// restart are caught up too, slowly.
final class ImageTextFinder: @unchecked Sendable {
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "clipboard")
    private let store: ClipboardStore
    private let startDelay: Double
    private let pause: Double
    private let isLowPower: @Sendable () -> Bool
    private let recognize: @Sendable (Data) throws -> String
    private let powerObserver = OSAllocatedUnfairLock<(any NSObjectProtocol)?>(uncheckedState: nil)

    private let queue: DispatchQueue
    // Used only on `queue`.
    private var started: Date?
    private var next: DispatchWorkItem?
    /// Tried again after the next launch.
    private var failed: Set<Int64> = []

    /// - Parameters:
    ///   - startDelay: In seconds, before the first older image.
    ///   - pause: In seconds, before each other older image.
    init(
        store: ClipboardStore, startDelay: Double = 30, pause: Double = 5,
        queue: DispatchQueue = DispatchQueue(
            label: "quickbar.image-text", qos: .background, autoreleaseFrequency: .workItem),
        isLowPower: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        recognize: @escaping @Sendable (Data) throws -> String = ImageTextFinder.recognizeText
    ) {
        self.store = store
        self.startDelay = startDelay
        self.pause = pause
        self.isLowPower = isLowPower
        self.recognize = recognize
        self.queue = queue
    }

    deinit { stopObserving() }

    func start() {
        let observer = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil
        ) { [weak self] _ in self?.look() }
        powerObserver.withLockUnchecked { $0 = observer }
        // Not on the queue, which can be late: what is copied from now on is new.
        let now = Date()
        queue.async { [self] in
            started = now
            schedule(after: startDelay)
        }
    }

    /// The image being looked at is still finished.
    func stop() {
        stopObserving()
        queue.async { [self] in
            started = nil
            next?.cancel()
        }
    }

    private func stopObserving() {
        let observer = powerObserver.withLockUnchecked { observer in
            defer { observer = nil }
            return observer
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Call it when there may be a new image.
    func look() {
        queue.async { [self] in scheduleNext() }
    }

    // MARK: On the queue

    private func schedule(after seconds: Double) {
        next?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.lookAtNewest() }
        next = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func scheduleNext() {
        guard let started, !isLowPower(), let item = newest() else { return }
        schedule(after: item.lastCopied >= started ? 0 : pause)
    }

    private func newest() -> ClipboardItem? {
        store.search("", kind: .image)
            .filter { $0.imageFile != nil && $0.imageText == nil && !failed.contains($0.id) }
            .max { ($0.lastCopied, $0.id) < ($1.lastCopied, $1.id) }
    }

    private func lookAtNewest() {
        guard started != nil, !isLowPower(), let item = newest(), let file = item.imageFile else { return }
        do {
            store.setImageText(item.id, try recognize(try read(file)))
        } catch {
            failed.insert(item.id)
            Self.log.error("Looking for text in a copied image failed: \((error as NSError).code, privacy: .public)")
        }
        scheduleNext()
    }

    private func read(_ file: String) throws -> Data {
        let url = store.imageFolder.appending(path: file)
        if let data = try? Data(contentsOf: url) { return data }
        // It may not have been written yet.
        store.flush()
        return try Data(contentsOf: url)
    }

    static func recognizeText(in image: Data) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.preferBackgroundProcessing = true
        try VNImageRequestHandler(data: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
