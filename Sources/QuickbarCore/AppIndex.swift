import CoreServices
import Foundation
import Synchronization
import os

public struct AppEntry: Sendable, Equatable {
    /// Where the app was found. This can be a link to the app, as for Safari in /Applications.
    public let url: URL
    public let name: String
    public let bundleID: String?
    public let key: SearchKey
    /// Whether its place shows that it only serves another app.
    private let isHelper: Bool
    /// The name and the file name, which is never translated, as folded words.
    private let names: Set<String>
    /// What an uninstaller, updater or helper is named after. It is one only if there is such an app.
    private let owners: Set<String>

    public init(url: URL, name: String, bundleID: String?) {
        self.url = url
        self.name = name
        self.bundleID = bundleID
        key = SearchKey(name)
        let names = [name, url.deletingPathExtension().lastPathComponent].map(foldedWords)
        self.names = Set(names.map { $0.joined(separator: " ") })
        owners = Set(names.compactMap { words in
            let rest = words.filter { !Self.helperWords.contains($0) }
            return rest.isEmpty || rest.count == words.count ? nil : rest.joined(separator: " ")
        })
        let folders = url.deletingLastPathComponent().pathComponents.map(foldedWords)
        // As in "Application Support" or "Acme Support". A folder with only this word can be the owner's.
        isHelper = folders.contains { $0.count > 1 && $0.last == "support" }
            || owners.contains(folders.last?.joined(separator: " ") ?? "")
    }

    private static let helperWords: Set = ["uninstall", "uninstaller", "updater", "helper"]

    /// The places of those that only serve another app: an uninstaller, updater or helper named after another one
    /// in the list or after its folder, or anything in a support folder.
    public static func helpers(in apps: [AppEntry]) -> Set<URL> {
        var counts: [String: Int] = [:]
        for name in apps.lazy.flatMap(\.names) { counts[name, default: 0] += 1 }
        return Set(apps.lazy.filter { app in
            // Its own two names can differ by such a word.
            app.isHelper || app.owners.contains { counts[$0, default: 0] > (app.names.contains($0) ? 1 : 0) }
        }.map(\.url))
    }

    /// The rest only depends on the name and place.
    public static func == (a: AppEntry, b: AppEntry) -> Bool {
        a.url == b.url && a.name == b.name && a.bundleID == b.bundleID
    }
}

/// Finds the installed apps and notices when they change.
public final class AppIndex {
    private let folders: AppFolders
    private var watcher: AppWatcher?

    /// `roots` are searched including subfolders. They may be links, or missing. `extras` are single apps.
    public init(roots: [URL], extras: [URL]) {
        folders = AppFolders(roots: roots.map(\.path), extras: extras.map(\.path))
    }

    deinit { watcher?.stop() }

    /// Reads the disk, which takes tens of milliseconds. Not for the main thread.
    public func scan() -> [AppEntry] { folders.scan() }

    /// Scans in the background and reports the apps, then again whenever the list differs.
    /// Runs until the index is released. A second call replaces the first.
    public func start(onChange: @escaping @MainActor ([AppEntry]) -> Void) {
        watcher?.stop()
        let watcher = AppWatcher(folders: folders, onChange: onChange)
        self.watcher = watcher
        watcher.start()
    }
}

private struct AppFolders: Sendable {
    let roots: [String]
    let extras: [String]

    /// Sorted, so that two scans of the same apps are equal.
    func scan() -> [AppEntry] {
        var found: [String: (path: String, isLink: Bool)] = [:]
        // One app can be reached in several ways. Its own place wins over a link to it.
        func add(_ path: String, isLink: Bool) {
            guard let target = realPath(path), isAppName(target) else { return }
            if let known = found[target], !known.isLink || isLink { return }
            found[target] = (path, isLink)
        }
        for root in roots { walk(root, add) }
        for extra in extras { add(extra, isLink: false) }

        return found.values.compactMap { entry(at: $0.path) }.sorted {
            ($0.key.folded, $0.url.path) < ($1.key.folded, $1.url.path)
        }
    }

    /// Links to folders are not followed, so a link to a large disk cannot make a scan slow.
    private func walk(_ root: String, _ add: (_ path: String, _ isLink: Bool) -> Void) {
        guard let start = strdup(root) else { return }
        defer { free(start) }
        var paths: [UnsafeMutablePointer<CChar>?] = [start, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(tree) }

        while let item = fts_read(tree) {
            guard item.pointee.fts_level > 0 else { continue }
            let kind = Int32(item.pointee.fts_info)
            guard kind == FTS_D || kind == FTS_SL else { continue }
            let path = String(cString: item.pointee.fts_path)
            if (path as NSString).lastPathComponent.hasPrefix(".") {
                fts_set(tree, item, FTS_SKIP)
            } else if kind == FTS_SL {
                add(path, true)
            } else if isAppName(path) {
                fts_set(tree, item, FTS_SKIP)
                add(path, false)
            }
        }
    }

    /// Nil without a readable Info.plist: such an app cannot be opened, usually because it is still being copied.
    private func entry(at path: String) -> AppEntry? {
        guard let info = infoPlist(ofApp: path) else { return nil }
        return AppEntry(
            url: URL(fileURLWithPath: path, isDirectory: true), name: appName(at: path, info: info),
            bundleID: info["CFBundleIdentifier"] as? String)
    }
}

private func realPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Read from the file each time. `Bundle` would keep the contents of an app that was replaced.
func infoPlist(ofApp path: String) -> [String: Any]? {
    // iPhone apps keep theirs in the app they wrap.
    for place in ["Contents/Info.plist", "WrappedBundle/Info.plist"] {
        guard let data = FileManager.default.contents(atPath: "\(path)/\(place)") else { continue }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
    return nil
}

/// Follows file system events for the roots. Everything except `stopped` belongs to `queue`.
private final class AppWatcher: @unchecked Sendable {
    /// Events come throughout a long copy. Scanning for each batch would keep a core busy.
    private static let pauseBetweenScans = 0.7
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "apps")

    private let folders: AppFolders
    private let onChange: @MainActor ([AppEntry]) -> Void
    private let queue = DispatchQueue(label: "quickbar.app-index", qos: .utility)
    private let stopped = Mutex(false)
    private var stream: FSEventStreamRef?
    private var links: [any DispatchSourceFileSystemObject] = []
    private var apps: [AppEntry] = []
    private var nextScan = DispatchTime(uptimeNanoseconds: 0)
    private var isScanPlanned = false

    init(folders: AppFolders, onChange: @escaping @MainActor ([AppEntry]) -> Void) {
        self.folders = folders
        self.onChange = onChange
    }

    func start() {
        queue.async { [self] in
            // Watching starts before the first scan, so nothing falls in between.
            watch()
            scan()
        }
    }

    /// Nothing is reported after this when it is called on the main thread.
    func stop() {
        stopped.withLock { $0 = true }
        queue.async { [self] in unwatch() }
    }

    private var isStopped: Bool { stopped.withLock { $0 } }

    private func scan() {
        guard !isStopped else { return }
        let found = folders.scan()
        nextScan = .now() + Self.pauseBetweenScans
        guard found != apps else { return }
        apps = found
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                if !isStopped { onChange(found) }
            }
        }
    }

    private func planScan() {
        guard !isScanPlanned else { return }
        isScanPlanned = true
        queue.asyncAfter(deadline: max(.now(), nextScan)) { [self] in
            isScanPlanned = false
            scan()
        }
    }

    /// The stream follows real places, so it has to be made again when a root starts to lead elsewhere.
    private func watch() {
        unwatch()
        guard !isStopped, !folders.roots.isEmpty else { return }
        links = folders.roots.compactMap(watchLink)

        // The stream holds on to the watcher until it is released in `unwatch`.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                info.map { UnsafeRawPointer(Unmanaged<AppWatcher>.fromOpaque($0).retain().toOpaque()) }
            },
            release: { info in
                if let info { Unmanaged<AppWatcher>.fromOpaque(info).release() }
            },
            copyDescription: nil)
        stream = FSEventStreamCreate(
            nil,
            { _, info, count, _, flags, _ in
                guard let info else { return }
                let rootChanged = (0..<count).contains { flags[$0] & UInt32(kFSEventStreamEventFlagRootChanged) != 0 }
                Unmanaged<AppWatcher>.fromOpaque(info).takeUnretainedValue().filesChanged(rootChanged: rootChanged)
            },
            &context, folders.roots.map { finalPath($0) } as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
        guard let stream else { return Self.log.error("Creating the event stream failed") }
        FSEventStreamSetDispatchQueue(stream, queue)
        if !FSEventStreamStart(stream) { Self.log.error("Starting the event stream failed") }
    }

    private func unwatch() {
        for link in links { link.cancel() }
        links = []
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func filesChanged(rootChanged: Bool) {
        guard rootChanged else { return planScan() }
        // Later, because this can be the callback of the stream that `watch` releases.
        // The scan follows it, so nothing falls in between.
        queue.async { [self] in
            watch()
            planScan()
        }
    }

    /// The stream sees where a link leads, not the link itself. Nil when `path` is not a link.
    private func watchLink(_ path: String) -> (any DispatchSourceFileSystemObject)? {
        guard linkTarget(path) != nil else { return nil }
        let file = open(path, O_EVTONLY | O_SYMLINK)
        guard file >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: file, eventMask: [.delete, .rename], queue: queue)
        source.setEventHandler { [weak self] in self?.filesChanged(rootChanged: true) }
        source.setCancelHandler { close(file) }
        source.activate()
        return source
    }
}

private func linkTarget(_ path: String) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: path)
}

/// Where `path` leads, or would lead once it exists. Events are only reported for places without links.
private func finalPath(_ path: String, linksLeft: Int = 32) -> String {
    if let real = realPath(path) { return real }
    guard linksLeft > 0, path != "/", !path.isEmpty else { return path }
    let parent = (path as NSString).deletingLastPathComponent
    if let target = linkTarget(path) {
        let absolute = target.hasPrefix("/") ? target : "\(parent)/\(target)"
        return finalPath(absolute, linksLeft: linksLeft - 1)
    }
    let realParent = finalPath(parent, linksLeft: linksLeft)
    return (realParent as NSString).appendingPathComponent((path as NSString).lastPathComponent)
}
