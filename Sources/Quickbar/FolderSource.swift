import AppKit
import QuickbarCore
import UniformTypeIdentifiers

/// Folders as results.
@MainActor final class FolderSource: CandidateSource {
    var folders: [URL] = [] {
        didSet {
            byID = Dictionary(folders.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            candidates = folders.map { Candidate(id: $0.path, key: SearchKey(name($0)), rank: 1) }
        }
    }
    private(set) var candidates: [Candidate] = []
    let usage: UsageStore
    /// Runs when the list is a different one.
    var onChange: () -> Void = {}
    var isLoading: Bool { loads > 0 }

    private var byID: [String: URL] = [:]
    private var loads = 0
    private var latest = 0
    /// Used from the next `reload` on.
    var index: FolderIndex
    private let actions: FinderActions
    private let home: URL
    /// The same for all: reading a folder's own icon would look inside it.
    private let icon = FolderSource.makeIcon()

    init(index: FolderIndex, usage: UsageStore, actions: FinderActions, home: URL = .homeDirectory) {
        self.index = index
        self.usage = usage
        self.actions = actions
        self.home = home
    }

    /// Reads the folders in the background. Only the latest call counts.
    func reload() async {
        loads += 1
        latest += 1
        let load = latest
        let found = await Task.detached(priority: .utility) { [index] in index.scan() }.value
        loads -= 1
        guard load == latest, found.map(\.path) != folders.map(\.path) else { return }
        folders = found
        onChange()
    }

    func item(id: String) -> ResultItem? {
        guard let folder = byID[id] else { return nil }
        let name = name(folder)
        return ResultItem(
            id: id, title: name, detail: shortPath(id), kind: "Folder", icon: icon,
            mainAction: actions.mainAction(forFolder: folder, name: name),
            otherActions: self.actions.otherActions(forFolder: folder, name: name, usage: self.usage))
    }

    private func name(_ folder: URL) -> String { folder.path == home.path ? "Home" : folder.lastPathComponent }

    private func shortPath(_ path: String) -> String {
        if path == home.path { return "~" }
        return path.hasPrefix(home.path + "/") ? "~" + path.dropFirst(home.path.count) : path
    }

    /// Drawn once, so that showing it costs nothing.
    private static func makeIcon() -> NSImage {
        let icon = NSWorkspace.shared.icon(for: .folder)
        var rect = NSRect(x: 0, y: 0, width: 64, height: 64)
        guard let image = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return icon }
        return NSImage(cgImage: image, size: NSSize(width: 32, height: 32))
    }
}

extension FolderIndex {
    /// The owner's folders, and the ones added in settings.
    static func standard(added: [URL]) -> FolderIndex {
        let home = URL.homeDirectory
        return FolderIndex(
            fixed: [home] + ["Desktop", "Documents", "Downloads"].map { home.appending(path: $0) },
            parents: [home.appending(path: "dev")], added: added)
    }
}

extension FinderActions {
    /// What Enter does. Looks at nothing, like the one for apps.
    func mainAction(forFolder folder: URL, name: String) -> Action {
        Action(id: "open", title: "Open", symbol: "folder", shortcut: Shortcut(key: "\r", modifiers: []), confirm: nil) {
            open(folder, with: nil, "Could not open \(name).")
        }
    }

    func otherActions(forFolder folder: URL, name: String, usage: UsageStore) -> [Action] {
        var actions = [
            Action(
                id: "show", title: "Show in Finder", symbol: "macwindow",
                shortcut: Shortcut(key: "\r", modifiers: .command), confirm: nil
            ) {
                guard Self.exists(folder) else { return onFailure("Could not show \(name) in Finder.") }
                reveal(folder)
            },
        ]
        if let ghostty = ghostty() {
            actions.append(Action(
                id: "ghostty", title: "Open in Ghostty", symbol: "terminal", shortcut: nil, confirm: nil
            ) { open(folder, with: ghostty, "Could not open \(name) in Ghostty.") })
        }
        return actions + [
            Action(
                id: "info", title: "Show Info", symbol: "info.circle",
                shortcut: Shortcut(key: "i", modifiers: .command), confirm: nil
            ) {
                let message = "Could not show info for \(name)."
                guard Self.exists(folder) else { return onFailure(message) }
                showInfo(folder, reporting(message))
            },
            favoriting(folder.path, usage),
            copying("copyPath", "Copy Path", folder.path),
            resetting(folder.path, usage),
        ]
    }

    /// Checked first, because macOS shows its own alert for a missing folder.
    private func open(_ folder: URL, with app: URL?, _ failure: String) {
        guard Self.exists(folder) else { return onFailure(failure) }
        openFolder(folder, app, reporting(failure))
    }
}
