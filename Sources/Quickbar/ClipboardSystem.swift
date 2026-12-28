import AppKit
import ImageIO
import QuickbarCore
import UniformTypeIdentifiers

/// Everything the clipboard view does outside Quickbar, except pasting. Tests replace it.
@MainActor struct ClipboardSystem {
    /// Gets nil when it worked. May run on any thread.
    typealias Done = @Sendable ((any Error)?) -> Void

    /// Opens links and files with their usual apps.
    var open: @MainActor ([URL], @escaping Done) -> Void
    /// Shows files in Finder.
    var reveal: @MainActor ([URL]) -> Void
    /// Opens the page of System Settings where clipboard access is allowed.
    var openSettings: @MainActor () -> Void
    /// Makes macOS ask for clipboard access, and waits for the answer. False when there was nothing to read.
    var askForAccess: @Sendable () -> Bool
    /// The name of the app with this bundle identifier, or nil if it is gone. Asks the disk.
    var appName: @Sendable (String) -> String?
    var downloads: URL

    static let live = ClipboardSystem(
        open: { urls, done in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.promptsUserIfNeeded = false
            for url in urls { NSWorkspace.shared.open(url, configuration: configuration) { done($1) } }
        },
        reveal: { NSWorkspace.shared.activateFileViewerSelecting($0) },
        openSettings: {
            let page = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Pasteboard"
            if let url = URL(string: page) { NSWorkspace.shared.open(url) }
        },
        askForAccess: { askForPasteboardAccess(.general) },
        appName: { id in
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
            let name = FileManager.default.displayName(atPath: app.path)
            return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
        },
        downloads: .downloadsDirectory)
}

/// Work that waits for the disk. On a queue, because waiting would block one of the few threads that tasks share.
enum ClipboardWork {
    private static let images = DispatchQueue(
        label: "quickbar.clipboard-images", qos: .userInitiated, autoreleaseFrequency: .workItem)

    static func run<T: Sendable>(
        on queue: DispatchQueue = .global(qos: .userInitiated), _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: work()) } }
    }

    /// The file is written a moment after the item appears in the store, so this may have to wait for it.
    private static func whenSaved<T>(_ store: ClipboardStore, _ read: () -> T?) -> T? {
        if let result = read() { return result }
        store.flush()
        return read()
    }

    static func png(_ file: String, of store: ClipboardStore) async -> Data? {
        let url = store.imageFolder.appending(path: file)
        return await run { whenSaved(store) { try? Data(contentsOf: url) } }
    }

    /// The image, decoded, with at most `pixels` on its longer side.
    static func image(_ file: String, of store: ClipboardStore, pixels: Int) async -> CGImage? {
        let url = store.imageFolder.appending(path: file)
        let isCancelled = CancelFlag()
        return await withTaskCancellationHandler {
            await run(on: images) {
                guard !isCancelled.isSet else { return nil }
                return whenSaved(store) { thumbnail(url, pixels) }
            }
        } onCancel: {
            isCancelled.set()
        }
    }

    /// The icon of files with this extension. Goes by the name alone, so it never touches the file.
    static func icon(ofType type: String) async -> CGImage? {
        await run(on: images) {
            let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: type) ?? .data)
            var frame = NSRect(x: 0, y: 0, width: 256, height: 256)
            return icon.cgImage(forProposedRect: &frame, context: nil, hints: nil)
        }
    }

    private static func thumbnail(_ url: URL, _ pixels: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    /// Copies the image under a name with the date in it, and returns that. Never replaces a file.
    static func save(_ file: String, of store: ClipboardStore, to folder: URL, at date: Date) async -> String? {
        let source = store.imageFolder.appending(path: file)
        return await run {
            _ = whenSaved(store) { FileManager.default.fileExists(atPath: source.path) ? true : nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let base = "Clipboard " + formatter.string(from: date)
            for copy in 1...1000 {
                let name = copy == 1 ? "\(base).png" : "\(base) \(copy).png"
                do {
                    // Fails when there is a file with this name.
                    try FileManager.default.copyItem(at: source, to: folder.appending(path: name))
                    return name
                } catch CocoaError.fileWriteFileExists {
                    continue
                } catch {
                    return nil
                }
            }
            return nil
        }
    }

    /// Of these paths, the files that are there.
    static func existing(_ paths: [String]) async -> [URL] {
        await run { paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(filePath: $0) } }
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

extension ClipboardItem {
    /// Of a file item.
    var paths: [String] { text.components(separatedBy: "\n").filter { !$0.isEmpty } }

    /// Puts the item on the pasteboard, in a single change. An image needs its PNG data.
    /// - Parameter plain: Only the text, without its format.
    func write(to pasteboard: NSPasteboard, png: Data? = nil, plain: Bool = false) {
        pasteboard.clearContents()
        if kind == .image {
            if let png { pasteboard.setData(png, forType: .png) }
            return
        }
        if kind == .file, !plain {
            pasteboard.writeObjects(paths.map { URL(filePath: $0) as NSURL })
            return
        }
        if !plain, let richText {
            // The store keeps either of the two.
            pasteboard.setData(richText, forType: richText.starts(with: Data(#"{\rtf"#.utf8)) ? .rtf : .html)
        }
        pasteboard.setString(text, forType: .string)
    }
}
