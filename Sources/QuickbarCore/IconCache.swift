import AppKit
import os

/// App icons at row size, drawn ahead of time so that showing one costs nothing.
@MainActor public final class IconCache {
    private static let points = 32
    private let loader = IconLoader(pixels: points * 2)
    /// By path, because equal places can have different URLs: with and without a trailing slash.
    private var icons: [String: NSImage] = [:]

    public init() {}

    /// What the latest `preload` asked for.
    private var listed: Set<String> = []

    /// The icon if it is already loaded. Never reads the disk.
    public func icon(for url: URL) -> NSImage? { icons[url.path] }

    /// Loads missing icons in the background, and again those of apps that were replaced.
    /// Icons of apps that are not in `urls` are dropped. True when an icon changed.
    /// Unchanged apps only cost a few file checks, and the main thread is needed once, at the end.
    /// Cancelling stops early and keeps what was loaded by then.
    /// An update that leaves the app list equal is not reported by `AppIndex`, so call this at other quiet
    /// moments too, not only when the list changes.
    @discardableResult public func preload(_ urls: [URL]) async -> Bool {
        let paths = urls.map(\.path)
        listed = Set(paths)
        icons = icons.filter { listed.contains($0.key) }
        // A newer call may have dropped some of these meanwhile.
        let changes = await loader.load(paths).filter { listed.contains($0.key) }
        for (path, image) in changes {
            let size = NSSize(width: Self.points, height: Self.points)
            icons[path] = image.map { NSImage(cgImage: $0, size: size) }
        }
        return !changes.isEmpty
    }
}

/// Draws icons on its own queue, and remembers there which version of each app it has drawn.
private final class IconLoader: @unchecked Sendable {
    private let pixels: Int
    private let queue = DispatchQueue(label: "quickbar.icons", qos: .utility)
    /// By path. Only used on `queue`.
    private var versions: [String: AppVersion] = [:]

    init(pixels: Int) { self.pixels = pixels }

    /// The icons that differ from the last call. Nil for an app that is gone.
    func load(_ paths: [String]) async -> [String: CGImage?] {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async { [self] in
                    let listed = Set(paths)
                    versions = versions.filter { listed.contains($0.key) }
                    var changes: [String: CGImage?] = [:]
                    for path in paths {
                        if cancelled.withLock({ $0 }) { break }
                        autoreleasepool { check(path, &changes) }
                    }
                    done.resume(returning: changes)
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func check(_ path: String, _ changes: inout [String: CGImage?]) {
        // Taken before drawing: if the app changes meanwhile, the next call draws it again.
        let version = AppVersion(ofApp: path)
        guard version != versions[path] else { return }
        let image = version == nil ? nil : draw(path)
        versions[path] = image == nil ? nil : version
        changes.updateValue(image, forKey: path)
    }

    private func draw(_ path: String) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSWorkspace.shared.icon(forFile: path).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        return context.makeImage()
    }
}

/// Differs once an app, or the files its icon comes from, have been replaced or finished copying.
private struct AppVersion: Equatable, Sendable {
    private struct File: Equatable {
        let id: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    private let files: [File?]

    /// Nil when there is no app.
    init?(ofApp path: String) {
        guard let app = Self.file(path) else { return nil }
        var parts = ["Contents", "Contents/Info.plist", "Contents/Resources", "Contents/Resources/Assets.car", "WrappedBundle"]
        if let icon = infoPlist(ofApp: path)?["CFBundleIconFile"] as? String {
            parts += ["Contents/Resources/\(icon)", "Contents/Resources/\(icon).icns"]
        }
        files = [app] + parts.map { Self.file("\(path)/\($0)") }
    }

    private static func file(_ path: String) -> File? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return File(
            id: info.st_ino, size: info.st_size,
            seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }
}
