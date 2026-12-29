import Foundation

/// Finds the folders the bar can open.
public final class FolderIndex: Sendable {
    private let fixed: [URL]
    private let parents: [URL]
    private let added: [URL]

    /// Only what is inside `parents` is listed. Of the others, only whether they are there is looked up, because
    /// listing Desktop, Documents or Downloads makes macOS ask the owner for permission.
    public init(fixed: [URL], parents: [URL], added: [URL]) {
        self.fixed = fixed
        self.parents = parents
        self.added = added
    }

    /// Reads the disk, so not for the main thread. Each folder comes once.
    public func scan() -> [URL] {
        var seen: Set<String> = []
        return ((fixed + added).filter(isFolder) + parents.flatMap(children)).filter { seen.insert($0.path).inserted }
    }

    /// Without hidden folders and apps.
    private func children(_ parent: URL) -> [URL] {
        let found = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        // Built from the parent's own path, since the listing resolves links in it.
        return (found ?? []).map(\.lastPathComponent).sorted()
            .map { parent.appending(path: $0, directoryHint: .isDirectory) }
            .filter { $0.pathExtension.lowercased() != "app" && isFolder($0) }
    }

    /// Also for a link to one.
    private func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
