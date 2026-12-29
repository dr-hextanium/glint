import Foundation

/// The points at which setting a history aside, rebuilding it or undoing that can be interrupted, each after it
/// is done. Tests stop there.
enum ClipboardStep: CaseIterable {
    case createdKey, marked, movedImages, movedLog, movedDatabase, opened, filled, saved
    case returnedDatabase, returnedLog, returnedImages
}

/// Where the clipboard history is on disk, and how it is moved aside.
///
/// A group is a folder with a history that was moved aside: the database, its -wal and -shm files, and its
/// images. Before anything moves, a marker file with the group's name is written. It goes only when the new
/// database is complete, so the next launch can undo an interrupted move and start over.
///
/// Links are never followed. Where one is in the place of a file or folder, everything here throws.
struct ClipboardFiles {
    enum Reason: String {
        case damaged
        case noKey = "no-key"
        /// Damaged while running. Everything in memory goes to the new database, so only the images of
        /// unreadable rows are kept.
        case replaced
    }

    private static let keptFor: TimeInterval = 7 * 86_400
    private static let base = "clipboard.sqlite"
    private static let imageFolder = "clipboard-images"
    private static let partial = ".partial"

    let directory: URL
    let onStep: (ClipboardStep) throws -> Void

    var database: String { path(Self.base) }
    var images: URL { directory.appending(path: Self.imageFolder, directoryHint: .isDirectory) }
    var lock: String { path("clipboard.lock") }
    private var marker: String { path(Self.base + ".reset") }

    private func path(_ name: String) -> String { directory.appending(path: name).path }
    private func database(in group: String) -> String { "\(path(group))/\(Self.base)" }
    private func images(in group: String) -> String { "\(path(group))/\(Self.imageFolder)" }

    /// Nil when nothing has this name. A link counts itself, not what it points to.
    private func type(_ path: String) throws -> mode_t? {
        var info = stat()
        if lstat(path, &info) == 0 { return info.st_mode & S_IFMT }
        // Any other error says nothing about whether it is there.
        guard errno == ENOENT else { throw posixError() }
        return nil
    }

    private func isThere(_ path: String, as expected: mode_t) throws -> Bool {
        guard let type = try type(path) else { return false }
        guard type == expected else { throw ClipboardStoreError.unexpectedFile }
        return true
    }

    private func hasFile(_ path: String) throws -> Bool { try isThere(path, as: S_IFREG) }
    private func hasFolder(_ path: String) throws -> Bool { try isThere(path, as: S_IFDIR) }

    private func makeFolder(_ path: String) throws {
        // Making an existing one private would follow a link.
        _ = try hasFolder(path)
        try Database.makePrivateFolder(path)
    }

    /// Throws if a link, or something else that does not belong there, has the name of a file or folder in use.
    func check() throws {
        for file in [lock, marker] { _ = try hasFile(file) }
        try check(directory.path)
    }

    private func check(_ folder: String) throws {
        for suffix in ["", "-wal", "-shm"] { _ = try hasFile("\(folder)/\(Self.base)\(suffix)") }
        _ = try hasFolder("\(folder)/\(Self.imageFolder)")
    }

    static func hasHistory(in directory: URL) -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(base) }
        } catch CocoaError.fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    func hasDatabase() throws -> Bool { try hasFile(database) }
    func hasDatabase(in group: String) throws -> Bool {
        try hasFolder(path(group)) && hasFile(database(in: group))
    }

    // MARK: Images

    /// Whether the store gives images such names. Others are never moved or deleted.
    static func isImage(_ name: String) -> Bool {
        name.hasSuffix(".png") && UUID(uuidString: String(name.dropLast(4)))?.uuidString == String(name.dropLast(4))
    }

    /// Includes those that were not completely written.
    func imageNames() throws -> Set<String> {
        guard try hasFolder(images.path) else { return [] }
        return Set(try FileManager.default.contentsOfDirectory(atPath: images.path).filter {
            Self.isImage($0.hasSuffix(Self.partial) ? String($0.dropLast(Self.partial.count)) : $0)
        })
    }

    func makeImageFolder() throws { try makeFolder(images.path) }

    /// Leaves an existing file alone.
    func saveImage(_ data: Data, as name: String) throws {
        guard try hasFolder(images.path) else { throw POSIXError(.ENOENT) }
        let target = "\(images.path)/\(name)"
        if try !hasFile(target) { try Self.write(data, to: target) }
    }

    func removeImage(_ name: String) throws {
        guard try hasFolder(images.path) else { return }
        // Unlike FileManager, it never removes a folder.
        guard unlink("\(images.path)/\(name)") == 0 || errno == ENOENT else { throw posixError() }
    }

    // MARK: Groups

    /// A name that no group has. The date in it decides when the group is removed.
    func newGroup(_ reason: Reason, at date: Date) throws -> String {
        let name = "\(Self.base).\(reason.rawValue)-\(Self.dateFormatter().string(from: date))"
        var group = name
        var copy = 2
        while try type(path(group)) != nil {
            group = "\(name)-\(copy)"
            copy += 1
        }
        return group
    }

    func groups() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { Self.parse($0) != nil })
    }

    static func isReplaced(_ group: String) -> Bool { parse(group)?.reason == .replaced }

    /// Lets its time start again, and returns its new name. It never ends earlier, whatever the clock says now.
    func redate(_ group: String, to date: Date) throws -> String {
        guard let (reason, moved) = Self.parse(group) else { return group }
        let name = try newGroup(reason, at: max(moved, date))
        try Self.rename(path(group), path(name))
        return name
    }

    /// One that fails does not keep the others.
    func removeGroups(where isUnwanted: (String) -> Bool) throws {
        var failure: (any Error)?
        for group in try groups() where isUnwanted(group) {
            // Does not follow links.
            do { try FileManager.default.removeItem(atPath: path(group)) } catch { failure = error }
        }
        if let failure { throw failure }
    }

    /// Whether something is left in a group besides images of unreadable rows, which a rebuild put aside. They may
    /// be of pinned items.
    func isRemovable(_ group: String) throws -> Bool {
        guard try holdsKeptImages(group) else { return true }
        return try ["", "-wal", "-shm"].contains { try hasFile(database(in: group) + $0) }
    }

    /// Like `removeGroups`, but keeps those images.
    func removeGroups(_ groups: Set<String>) throws {
        var failure: (any Error)?
        for group in groups {
            do {
                if try holdsKeptImages(group) {
                    try removeDatabase(in: group)
                } else {
                    try FileManager.default.removeItem(atPath: path(group))
                }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }

    private func holdsKeptImages(_ group: String) throws -> Bool {
        guard Self.isReplaced(group) else { return false }
        do {
            return try hasFolder(path(group)) && hasFolder(images(in: group))
                && !FileManager.default.contentsOfDirectory(atPath: images(in: group)).isEmpty
        } catch ClipboardStoreError.unexpectedFile {
            return false
        }
    }

    static func isExpired(_ group: String, at date: Date) -> Bool {
        parse(group).map { date.timeIntervalSince($0.date) >= keptFor } ?? false
    }

    /// For a group whose rebuild is done: everything readable in it is in the new database.
    func removeDatabase(in group: String) throws {
        guard try hasFolder(path(group)) else { return }
        try removeDatabase(database(in: group))
        // Fails when there are images.
        rmdir(path(group))
    }

    /// Nil for any other name.
    private static func parse(_ name: String) -> (reason: Reason, date: Date)? {
        let pattern = #/clipboard\.sqlite\.(damaged|no-key|replaced)-([0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6})(?:-[0-9]+)?/#
        guard let match = name.wholeMatch(of: pattern), let reason = Reason(rawValue: String(match.1)),
              let date = dateFormatter().date(from: String(match.2)) else { return nil }
        return (reason, date)
    }

    /// In UTC, so that every written date can be read again after a change of time zone.
    private static func dateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.isLenient = false
        return formatter
    }

    // MARK: Marker

    /// The group that a move was going to. Nil also when the content makes no sense.
    func readMarker() throws -> String? {
        guard try hasFile(marker) else { return nil }
        let group = String(decoding: try Data(contentsOf: URL(fileURLWithPath: marker)), as: UTF8.self)
        return Self.parse(group) == nil ? nil : group
    }

    func writeMarker(_ group: String) throws {
        try Self.write(Data(group.utf8), to: marker)
        try onStep(.marked)
    }

    func removeMarker() throws { try remove(marker) }

    // MARK: Moving

    /// The database goes last: while it is in place, the move is not finished.
    func moveAside(to group: String) throws {
        try moveImages(to: group)
        try moveDatabase(to: group)
    }

    func moveDatabase(to group: String) throws {
        try makeFolder(path(group))
        for suffix in ["-wal", "-shm", ""] {
            if try hasFile(database + suffix) {
                lchmod(database + suffix, 0o600)
                try Self.rename(database + suffix, database(in: group) + suffix)
            }
            if suffix == "-shm" { try onStep(.movedLog) }
        }
        try onStep(.movedDatabase)
    }

    /// All images, or only the named ones.
    func moveImages(_ names: Set<String>? = nil, to group: String) throws {
        try makeFolder(path(group))
        try moveImages(names, from: images.path, to: images(in: group))
        try onStep(.movedImages)
    }

    /// Undoes a move, however far it got. The current database must be empty if the group has one.
    func moveBack(from group: String) throws {
        guard try hasFolder(path(group)) else { return }
        try check(path(group))
        if try hasDatabase(in: group) {
            try removeDatabase(database)
            // First: from here on, the group has none, and nothing that is in place gets removed.
            try Self.rename(database(in: group), database)
        }
        try onStep(.returnedDatabase)
        // A log that is in place belongs to the database there.
        if try !hasFile(database + "-wal") {
            for suffix in ["-wal", "-shm"] where try hasFile(database(in: group) + suffix) {
                try Self.rename(database(in: group) + suffix, database + suffix)
            }
        }
        try onStep(.returnedLog)
        try moveImages(from: images(in: group), to: images.path)
        try onStep(.returnedImages)
        // Fails when something is left. Then it is removed like any other group.
        rmdir(images(in: group))
        rmdir(path(group))
    }

    private func moveImages(_ names: Set<String>? = nil, from source: String, to target: String) throws {
        guard try hasFolder(source) else { return }
        let files = try FileManager.default.contentsOfDirectory(atPath: source)
            .filter { Self.isImage($0) && names?.contains($0) ?? true }
        guard !files.isEmpty else { return }
        try makeFolder(target)
        for file in files { try Self.rename("\(source)/\(file)", "\(target)/\(file)") }
    }

    func removeDatabase() throws { try removeDatabase(database) }

    private func removeDatabase(_ path: String) throws {
        // The main file last: a log on its own means nothing.
        for suffix in ["-wal", "-shm", ""] { try remove(path + suffix) }
    }

    /// Nothing there is fine.
    private func remove(_ path: String) throws {
        guard unlink(path) == 0 || errno == ENOENT else { throw posixError() }
    }

    // MARK: Files

    /// The file is readable by the owner only, and appears under its name only when it is complete.
    static func write(_ data: Data, to target: String) throws {
        let partial = target + Self.partial
        do {
            // A new file, never one that is there: that could be a second name of someone else's file.
            unlink(partial)
            let descriptor = Darwin.open(partial, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw posixError() }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            // Otherwise a power cut could leave an empty file under the final name.
            try handle.synchronize()
            try handle.close()
            try rename(partial, target)
        } catch {
            unlink(partial)
            throw error
        }
    }

    private static func rename(_ source: String, _ target: String) throws {
        guard Darwin.rename(source, target) == 0 else { throw posixError() }
    }
}

func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

/// Held by the one store that uses a folder. The system lets go of it when the app ends in any way.
final class FolderLock {
    private let descriptor: Int32

    init(path: String) throws {
        descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? ClipboardStoreError.inUse : posixError()
        }
    }

    deinit {
        guard descriptor >= 0 else { return }
        // Closing alone is not enough while a process that is just being started has a copy of the descriptor.
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
    }
}

public enum ClipboardStoreError: Error {
    /// Another store, in this app or another copy of it, uses the same folder.
    case inUse
    /// A link, or something else that the store did not make, has the name of one of its files or folders.
    case unexpectedFile
}
