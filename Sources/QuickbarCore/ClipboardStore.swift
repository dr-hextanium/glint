import Foundation
import SQLite3
import os

/// Everything that was copied, newest first, with pinned items before the rest.
///
/// All of it lives in memory, decrypted once at init. Text is sealed before it reaches the disk. Images are
/// plain PNG files. Writing, pruning and deleting files happen on a background queue.
///
/// Any thread can use it. `init` reads the whole history, and `add` takes longer the more was copied.
public final class ClipboardStore: @unchecked Sendable {
    private struct Record {
        var item: ClipboardItem
        let digest: Data
        /// Folded once, so a search only compares bytes.
        var foldedText: [UInt8]
        var foldedImageText: [UInt8]

        init(_ item: ClipboardItem, digest: Data) {
            self.item = item
            self.digest = digest
            foldedText = foldForSearch(item.text)
            foldedImageText = foldForSearch(item.imageText ?? "")
        }

        func comes(before other: Record) -> Bool {
            if item.pinned != other.item.pinned { return item.pinned }
            if item.lastCopied != other.item.lastCopied { return item.lastCopied > other.item.lastCopied }
            return item.id > other.item.id
        }
    }

    /// Holds the files that `ClipboardItem.imageFile` names.
    public let imageFolder: URL
    /// True when an earlier history was damaged or its key was gone, so it was moved aside at init.
    /// It is kept there for a week, or until `deleteAllUnpinned`.
    public let historyWasReset: Bool

    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "clipboard")
    private let database: Database
    private let cipher: TextCipher
    private let now: () -> Date
    private let imageLimit: Int
    private let files: ClipboardFiles
    /// Rows that did not decrypt. They stay on disk until they expire.
    private let unreadable: Set<Int64>
    private let unreadableImages: Set<String>

    private let lock = NSLock()
    // Guarded by `lock`. Changes are queued while it is held, so the disk sees them in the same order.
    private var records: [Record]
    private var nextID: Int64
    private var days: Int
    /// Images without a file yet, because it is still to be written or could not be.
    private var unsavedImages: Set<String> = []

    private let disk = DispatchQueue(label: "quickbar.clipboard-writes", qos: .utility)
    // Used only on `disk`.
    /// Nil after `close`.
    private var folderLock: FolderLock?
    private var unsavedRows: Set<Int64> = []
    /// Rows of deleted items may still be in the file.
    private var deletesPending = false
    /// Set from the moment damage is found until everything in memory is in a new database. Names the group
    /// that the damaged one goes to.
    private var rebuildGroup: String?
    /// Old text may still be in the -wal file. True at first, since the last run may have ended early.
    private var walNeedsClearing = true

    /// Throws without touching anything on disk when the key cannot be read, when another store uses the folder,
    /// or when a link has the name of one of its files. An error that says nothing about the history, such as
    /// too many open files, also throws, and moves nothing aside. When a missing key cannot be created, the
    /// history is not touched either, but the folder and an empty lock file can be left behind.
    ///
    /// - Parameters:
    ///   - directory: Shared with other data. Becomes readable by the owner only.
    ///   - imageLimit: In bytes, for all unpinned images together.
    public convenience init(
        directory: URL, keys: any KeyProvider, now: @escaping () -> Date,
        retentionDays: Int = 90, imageLimit: Int = 1_000_000_000
    ) throws {
        try self.init(
            directory: directory, keys: keys, now: now, retentionDays: retentionDays, imageLimit: imageLimit,
            onStep: { _ in })
    }

    init(
        directory: URL, keys: any KeyProvider, now: @escaping () -> Date, retentionDays: Int, imageLimit: Int,
        onStep: @escaping (ClipboardStep) throws -> Void
    ) throws {
        let files = ClipboardFiles(directory: directory, onStep: onStep)
        let storedKey = try keys.key()
        try files.check()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try Database.makePrivateFolder(directory.path)
        }
        folderLock = try FolderLock(path: files.lock)
        // Before anything moves: if this fails, the old history has not changed.
        let key = try storedKey ?? keys.create()
        if storedKey == nil { try onStep(.createdKey) }
        cipher = TextCipher(key: key)

        let opened = try Self.open(files, cipher, keyIsNew: storedKey == nil, at: now())
        try files.makeImageFolder()
        database = opened.database
        historyWasReset = opened.wasReset
        records = opened.loaded.records
        unreadable = opened.loaded.unreadable
        unreadableImages = opened.loaded.unreadableImages
        nextID = opened.loaded.lastID + 1
        imageFolder = files.images
        self.files = files
        days = retentionDays
        self.imageLimit = imageLimit
        self.now = now
        prune()
    }

    // MARK: Opening

    private struct Opened {
        var database: Database
        var loaded = Loaded()
        var wasReset = false
    }

    /// Reads the history. One that is damaged or was sealed with another key is moved aside first.
    private static func open(
        _ files: ClipboardFiles, _ cipher: TextCipher, keyIsNew: Bool, at date: Date
    ) throws -> Opened {
        let marked = try files.readMarker()
        /// The group of a move that was done, up to removing the marker.
        var finished: String?
        if let marked {
            // The current database is not opened before its log is back.
            if try files.hasDatabase(in: marked), try !isBlank(files) {
                finished = marked
            } else {
                log.error("Undoing an interrupted move of the clipboard history")
                try files.moveBack(from: marked)
            }
        }

        // Nothing is moved aside before it is known what the current database is.
        var history: (database: Database, loaded: Loaded)?
        var reason: ClipboardFiles.Reason?
        let isBlank = try isBlank(files)
        if keyIsNew {
            reason = isBlank ? nil : .noKey
        } else if !isBlank {
            do {
                history = try read(files, cipher)
                if history == nil { reason = .noKey }
            } catch let error as DatabaseError where error.isDamage {
                reason = .damaged
            }
        }

        var wasReset = false
        if let group = finished {
            wasReset = !ClipboardFiles.isReplaced(group)
            finished = try files.redate(group, to: date)
        }
        if let reason {
            log.error("Moving the clipboard history aside: \(reason.rawValue, privacy: .public)")
            let group = try files.newGroup(reason, at: date)
            try files.writeMarker(group)
            try files.moveAside(to: group)
            wasReset = true
        } else if isBlank {
            // A move whose marker was lost. Its time starts now.
            for group in try files.groups() {
                _ = try files.redate(group, to: date)
                wasReset = true
            }
            // Nothing refers to these images, so they would be pruned. Can be repeated, so it needs no marker.
            if try !files.imageNames().isEmpty {
                try files.moveImages(to: files.newGroup(keyIsNew ? .noKey : .damaged, at: date))
                wasReset = true
            }
        }
        if let history {
            // If this fails, the marker names a group that is gone, or one that was just moved.
            try? files.removeMarker()
            if let finished, ClipboardFiles.isReplaced(finished) { try? files.removeDatabase(in: finished) }
            return Opened(database: history.database, loaded: history.loaded, wasReset: wasReset)
        }
        let database = try Database(path: files.database, replacingDamaged: false)
        try files.onStep(.opened)
        try fill(database, with: [], cipher, files)
        try? files.removeMarker()
        return Opened(database: database, wasReset: wasReset)
    }

    /// Nil when it was sealed with another key.
    private static func read(_ files: ClipboardFiles, _ cipher: TextCipher) throws -> (Database, Loaded)? {
        let database = try Database(path: files.database, replacingDamaged: false)
        let check = try keyCheck(database)
        let loaded = try load(database, cipher)
        let checkFits = if case .blob(let sealed) = check {
            (try? cipher.open(sealed, for: .keyCheck)) != nil
        } else { false }
        // A row that opens proves the key too, so a broken check value alone does not cost the history.
        let isBlank = check == nil && loaded.unreadable.isEmpty
        guard checkFits || !loaded.records.isEmpty || isBlank else { return nil }
        for id in loaded.unreadable {
            log.error("Clipboard row \(id, privacy: .public) cannot be read, skipped")
        }
        try prepare(database)
        if !checkFits { try insertKeyCheck(into: database, cipher) }
        return (database, loaded)
    }

    /// Whether there is no database, or one that nothing was ever written to.
    private static func isBlank(_ files: ClipboardFiles) throws -> Bool {
        guard try files.hasDatabase() else { return true }
        do {
            let database = try Database(path: files.database, replacingDamaged: false)
            guard try keyCheck(database) == nil else { return false }
            return try !hasTable("clips", database) || database.rows("SELECT id FROM clips LIMIT 1", []).isEmpty
        } catch let error as DatabaseError where error.isDamage {
            return false
        }
    }

    /// Sets up a new file. The check value comes with the rows, so a file that has it is complete.
    private static func fill(
        _ database: Database, with records: [Record], _ cipher: TextCipher, _ files: ClipboardFiles
    ) throws {
        try prepare(database)
        try transaction(database) {
            for record in records { try insert(record, into: database, cipher) }
            try insertKeyCheck(into: database, cipher)
            try files.onStep(.filled)
        }
        try files.onStep(.saved)
    }

    /// A `retentionDays` that removes nothing for its age.
    public static let forever = Int.max

    /// Whether the folder has a history, also one that was moved aside. True when that cannot be told.
    public static func hasHistory(in directory: URL) -> Bool { ClipboardFiles.hasHistory(in: directory) }

    /// How many items `prune` would remove for their age with this `retentionDays`.
    public func count(olderThan days: Int) -> Int {
        lock.withLock {
            let cutoff = Self.cutoff(days, at: now())
            return records.count { !$0.item.pinned && $0.item.lastCopied < cutoff }
        }
    }

    private static func cutoff(_ days: Int, at date: Date) -> Date {
        date.addingTimeInterval(-Double(max(0, days)) * 86_400)
    }

    /// Unpinned items not copied for this long are removed at the next `prune`.
    public var retentionDays: Int {
        get { lock.withLock { days } }
        set { lock.withLock { days = newValue } }
    }

    // MARK: Reading

    /// The items containing `q` in their text or in their image's text, ignoring case and accents.
    /// An empty query returns all of them. Reads only memory.
    public func search(_ q: String, kind: ClipKind?) -> [ClipboardItem] {
        let query = Array(fold(q).utf8)
        let records = lock.withLock { self.records }
        return records.compactMap { record in
            guard kind == nil || record.item.kind == kind,
                  contains(record.foldedText, query) || contains(record.foldedImageText, query)
            else { return nil }
            return record.item
        }
    }

    // MARK: Changing

    /// Adds an item. If the same content is there already, updates that one: its date, count, source app and
    /// rich text. A capture with neither text nor an image is ignored.
    ///
    /// - Returns: The new item's id, or nil when none was added.
    @discardableResult
    public func add(_ capture: Capture) -> Int64? {
        guard let added = record(capture), added.isNew else { return nil }
        return added.id
    }

    /// Like `add`, but also tells which item was there already. Nil when the capture was ignored.
    func record(_ capture: Capture) -> (id: Int64, isNew: Bool)? {
        let image = capture.imagePNG.flatMap { $0.isEmpty ? nil : $0 }
        guard !capture.text.isEmpty || image != nil else { return nil }
        let digest = cipher.digest(capture)
        // Unused when the content turns out to be there already.
        let id = lock.withLock {
            defer { nextID += 1 }
            return nextID
        }
        var record = Record(
            ClipboardItem(
                id: id, kind: capture.kind, text: capture.text, richText: capture.richText,
                // Random, because a name made from the content would tell what was copied.
                imageFile: image.map { _ in UUID().uuidString + ".png" }, imageSize: image.flatMap(Self.pngSize),
                byteCount: image?.count ?? capture.text.utf8.count, sourceBundleID: capture.sourceBundleID,
                firstCopied: .distantPast, lastCopied: .distantPast, copyCount: 1, pinned: false, imageText: nil),
            digest: digest)

        return lock.withLock {
            let date = now()
            var replacesText = false
            if let index = records.firstIndex(where: { $0.digest == digest }) {
                record = records.remove(at: index)
                record.item.copyCount += 1
                record.item.sourceBundleID = capture.sourceBundleID
                replacesText = record.item.richText != nil && record.item.richText != capture.richText
                record.item.richText = capture.richText
            } else {
                record.item.firstCopied = date
            }
            record.item.lastCopied = date
            insert(record)
            if let file = record.item.imageFile { unsavedImages.insert(file) }
            save(record.item.id, image: image, replacesText: replacesText)
            queuePrune(at: date)
            return (record.item.id, record.item.id == id)
        }
    }

    public func setPinned(_ id: Int64, _ on: Bool) {
        change(id) {
            $0.item.pinned = on
            return false
        }
    }

    /// Text found in the image. It is encrypted and searched like any other text.
    public func setImageText(_ id: Int64, _ text: String) {
        let folded = foldForSearch(text)
        change(id) {
            let replacesText = $0.item.imageText != nil && $0.item.imageText != text
            $0.item.imageText = text
            $0.foldedImageText = folded
            return replacesText
        }
    }

    public func delete(_ id: Int64) {
        lock.withLock {
            guard let removed = remove(where: { $0.item.id == id }).first else { return }
            onDisk { [self] in
                walNeedsClearing = true
                let deleted = attempt("Deleting from the clipboard history") {
                    try database.run("DELETE FROM clips WHERE id = ?", [.integer(Int(id))])
                }
                if !deleted { deletesPending = true }
                if let file = removed.item.imageFile { removeImage(file) }
                clearWAL()
            }
        }
    }

    /// Also deletes unpinned rows that could not be read, and at once every history that was moved aside, except
    /// one that an unfinished rebuild still needs. Pinned items stay. So do the images of unreadable rows that a
    /// rebuild put aside, for their week, since it is no longer known which of them were pinned.
    ///
    /// Waits for the disk. False if something is left there. The next launch does not know about it: groups go
    /// after their week, and rows that are still in the file are back.
    @discardableResult
    public func deleteAllUnpinned() -> Bool {
        lock.withLock { _ = remove { !$0.item.pinned } }
        return disk.sync {
            // Without the lock, the files may belong to another store.
            guard folderLock != nil else { return false }
            // Not one that a rebuild makes only now: it can have the images of pinned rows that were unreadable.
            guard var groups = try? files.groups() else { return false }
            if let rebuildGroup { groups.remove(rebuildGroup) }
            // Removes the rows of all items that are gone, and then their images.
            let isPruned = prune(at: lock.withLock { now() }, unreadableToo: true)
            do {
                // Pruning can have removed or renamed some.
                try files.removeGroups(groups.intersection(files.groups()))
                return try isPruned && rebuildGroup == nil && !files.groups().contains(where: files.isRemovable)
            } catch {
                Self.log.error("Removing what was moved aside failed: \(error)")
                return false
            }
        }
    }

    /// Removes expired items, the oldest images past the limit, and images and rows that lack each other.
    /// Runs in the background, also at init and after every `add`.
    public func prune() {
        lock.withLock { queuePrune(at: now()) }
    }

    /// Waits until everything so far has been written, and tries again what failed. Call it before quitting:
    /// an item whose deletion still fails then is back at the next launch.
    public func flush() {
        disk.sync {
            guard folderLock != nil,
                  deletesPending || rebuildGroup != nil || !unsavedRows.isEmpty else { return }
            prune(at: lock.withLock { now() })
        }
    }

    /// Lets another store use the folder. This one can still be read, but writes nothing any more.
    func close() {
        flush()
        disk.sync {
            // First, so that no other store finds the file still open.
            database.close()
            folderLock = nil
        }
    }

    // MARK: Memory, with the lock held

    private func insert(_ record: Record) {
        records.insert(record, at: records.firstIndex { record.comes(before: $0) } ?? records.endIndex)
    }

    private func remove(where condition: (Record) -> Bool) -> [Record] {
        let removed = records.filter(condition)
        guard !removed.isEmpty else { return [] }
        records.removeAll(where: condition)
        unsavedImages.subtract(removed.compactMap(\.item.imageFile))
        return removed
    }

    /// `body` returns whether it replaced text that is on disk.
    private func change(_ id: Int64, _ body: (inout Record) -> Bool) {
        lock.withLock {
            guard let index = records.firstIndex(where: { $0.item.id == id }) else { return }
            var record = records.remove(at: index)
            let replacesText = body(&record)
            insert(record)
            save(id, image: nil, replacesText: replacesText)
        }
    }

    private func save(_ id: Int64, image: Data?, replacesText: Bool) {
        onDisk { [self] in
            if replacesText { walNeedsClearing = true }
            write(id, image: image)
            if replacesText { clearWAL() }
        }
    }

    private func queuePrune(at date: Date) {
        onDisk { [self] in prune(at: date) }
    }

    private func onDisk(_ work: @escaping @Sendable () -> Void) {
        disk.async { [self] in
            // Without the lock, the files may belong to another store.
            if folderLock != nil { work() }
        }
    }

    // MARK: Disk, on the queue

    /// Writes the item as it is now. If it was removed meanwhile, there is nothing to write.
    private func write(_ id: Int64, image: Data?) {
        guard let record = record(id) else { return }
        if let file = record.item.imageFile, lock.withLock({ unsavedImages.contains(file) }) {
            guard let image, saveImage(image, as: file) else {
                // A row without its image would only be removed at the next launch.
                unsavedRows.insert(id)
                return
            }
            lock.withLock { _ = unsavedImages.remove(file) }
        }
        let saved = attempt("Writing the clipboard history") { try Self.insert(record, into: database, cipher) }
        if saved { unsavedRows.remove(id) } else { unsavedRows.insert(id) }
    }

    private func record(_ id: Int64) -> Record? {
        lock.withLock { records.first { $0.item.id == id } }
    }

    /// False if something that should go is still there.
    @discardableResult
    private func prune(at date: Date, unreadableToo: Bool = false) -> Bool {
        // Nil when they cannot be listed. Then none is taken for missing.
        let images = try? files.imageNames()
        let (cutoff, kept, keptFiles) = lock.withLock {
            let cutoff = Self.cutoff(days, at: date)
            var imageBytes = 0
            _ = remove { record in
                let item = record.item
                // Files are written on this queue only, so none appeared since the folder was read.
                if let file = item.imageFile, let images, !images.contains(file), !unsavedImages.contains(file) {
                    return true
                }
                return !item.pinned && item.lastCopied < cutoff
            }
            // Newest first, so what is past the limit is the oldest.
            var tooMany: Set<Int64> = []
            for item in records.map(\.item) where !item.pinned && item.imageFile != nil {
                imageBytes += item.byteCount
                if imageBytes > imageLimit { tooMany.insert(item.id) }
            }
            _ = remove { tooMany.contains($0.item.id) }
            return (cutoff, Set(records.map(\.item.id)), Set(records.compactMap(\.item.imageFile)))
        }

        var referenced: Set<String>?
        let pruned = attempt("Pruning the clipboard history") {
            var stale: [Int] = []
            var used = keptFiles
            for row in try database.rows("SELECT id, image_file, pinned, last_copied FROM clips", []) {
                guard case .integer(let id) = row[0] else { continue }
                let isExpired = if case .double(let last) = row[3] {
                    last < cutoff.timeIntervalSince1970
                } else { false }
                let isUnwanted = row[2] == .integer(0) && (isExpired || unreadableToo)
                if !kept.contains(Int64(id)), isUnwanted || !unreadable.contains(Int64(id)) {
                    // Also a row that an earlier, failed delete left behind.
                    stale.append(id)
                } else if case .text(let file) = row[1] {
                    used.insert(file)
                }
            }
            if !stale.isEmpty {
                walNeedsClearing = true
                try Self.transaction(database) {
                    for id in stale { try database.run("DELETE FROM clips WHERE id = ?", [.integer(id)]) }
                }
            }
            referenced = used
        }
        deletesPending = !pruned
        // A database written again has only the rows in memory.
        if pruned, referenced == nil { referenced = keptFiles }
        // Without the rows it is unknown which files are still needed. That includes a database being rebuilt.
        var isDone = false
        if let images, let referenced, rebuildGroup == nil {
            isDone = true
            for file in images.subtracting(referenced) where !removeImage(file) { isDone = false }
        }
        for id in unsavedRows {
            if kept.contains(id) { write(id, image: nil) } else { unsavedRows.remove(id) }
        }
        cleanUp(at: date)
        return clearWAL() && isDone
    }

    /// Runs a change to the file. If that turns out to be damaged, a new one gets everything in memory instead,
    /// which includes the change. A failure loses nothing in memory, and the next prune tries again.
    @discardableResult
    private func attempt(_ what: String, _ body: () throws -> Void) -> Bool {
        do {
            if rebuildGroup == nil {
                do {
                    try body()
                    return true
                } catch let error as DatabaseError where error.isDamage {
                    Self.log.error("The clipboard database is damaged, writing it again: \(error)")
                }
            }
            try rebuild()
            return true
        } catch {
            Self.log.error("\(what, privacy: .public) failed: \(error)")
            return false
        }
    }

    /// Can start again after failing at any point.
    private func rebuild() throws {
        try files.check()
        let group = try rebuildGroup ?? files.newGroup(.replaced, at: lock.withLock { now() })
        rebuildGroup = group
        try files.writeMarker(group)
        // The new database will not mention them, so they would be taken for leftovers.
        try files.moveImages(unreadableImages, to: group)
        try database.reopen {
            // If the damaged one has moved already, this is a new one that was not finished.
            if try files.hasDatabase(in: group) {
                try files.removeDatabase()
            } else {
                try files.moveDatabase(to: group)
            }
        }
        try files.onStep(.opened)
        let (saved, unsaved) = lock.withLock {
            let isUnsaved = { [unsavedImages] (record: Record) in
                unsavedImages.contains(record.item.imageFile ?? "")
            }
            return (records.filter { !isUnsaved($0) }, records.filter(isUnsaved))
        }
        try Self.fill(database, with: saved, cipher, files)
        // Moves everything into the main file, before the damaged one is removed.
        _ = try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
        unsavedRows = Set(unsaved.map(\.item.id))
        // It can have taken days.
        let finished = try files.redate(group, to: lock.withLock { now() })
        rebuildGroup = nil
        deletesPending = false
        // If this fails, the group goes after its week.
        try? files.removeDatabase(in: finished)
        try? files.removeMarker()
    }

    /// Removes what was moved aside long enough ago.
    private func cleanUp(at date: Date) {
        do {
            if rebuildGroup == nil { try files.removeMarker() }
            try files.removeGroups { $0 != rebuildGroup && ClipboardFiles.isExpired($0, at: date) }
        } catch {
            Self.log.error("Removing old clipboard files failed: \(error)")
        }
    }

    /// Deleted text stays in the -wal file until that is emptied. The main file is wiped by `secure_delete`.
    /// False if there may be some left.
    @discardableResult
    private func clearWAL() -> Bool {
        guard walNeedsClearing else { return true }
        var isEmpty = false
        return attempt("Clearing deleted clipboard text") {
            // The first value is 1 when another connection was in the way. Then the next prune tries again.
            isEmpty = try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", []).first?.first == .integer(0)
            // A write still to be repeated may replace text only then.
            walNeedsClearing = !isEmpty || !unsavedRows.isEmpty
        } && isEmpty
    }

    // MARK: Images

    private func saveImage(_ data: Data, as file: String) -> Bool {
        do {
            try files.saveImage(data, as: file)
            return true
        } catch {
            Self.log.error("Writing a copied image failed: \(error)")
            return false
        }
    }

    /// If it fails, the next prune finds a file without a row and tries again.
    @discardableResult
    private func removeImage(_ file: String) -> Bool {
        do {
            try files.removeImage(file)
            return true
        } catch {
            Self.log.error("Deleting a copied image failed: \(error)")
            return false
        }
    }

    /// Read from the header, which a PNG always starts with.
    private static func pngSize(_ png: Data) -> CGSize? {
        let header = [UInt8](png.prefix(24))
        guard header.count == 24, header.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else {
            return nil
        }
        func number(_ bytes: ArraySlice<UInt8>) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
        return CGSize(width: number(header[16..<20]), height: number(header[20..<24]))
    }

    // MARK: Rows

    private struct Loaded {
        var records: [Record] = []
        var unreadable: Set<Int64> = []
        var unreadableImages: Set<String> = []
        var lastID: Int64 = 0
    }

    /// Needed for every new file.
    private static func prepare(_ database: Database) throws {
        // Overwrites deleted content with zeros. A setting of the connection, not of the file.
        try database.run("PRAGMA secure_delete = ON", [])
        // Small values first: reading them does not touch the pages of long text behind them.
        try database.run("""
            CREATE TABLE IF NOT EXISTS clips (
                id INTEGER PRIMARY KEY, kind TEXT NOT NULL, digest BLOB NOT NULL, image_file TEXT,
                image_width REAL, image_height REAL, byte_count INTEGER NOT NULL, source TEXT,
                first_copied REAL NOT NULL, last_copied REAL NOT NULL, copy_count INTEGER NOT NULL,
                pinned INTEGER NOT NULL, text BLOB NOT NULL, rich_text BLOB, image_text BLOB)
            """, [])
        try database.run(
            "CREATE TABLE IF NOT EXISTS clip_key (id INTEGER PRIMARY KEY CHECK (id = 1), sealed BLOB NOT NULL)", [])
    }

    private static func hasTable(_ name: String, _ database: Database) throws -> Bool {
        try !database.rows("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", [.text(name)]).isEmpty
    }

    /// A sealed value that tells whether the key fits, even without any rows.
    private static func keyCheck(_ database: Database) throws -> SQLValue? {
        guard try hasTable("clip_key", database) else { return nil }
        return try database.rows("SELECT sealed FROM clip_key", []).first?.first
    }

    private static func insertKeyCheck(into database: Database, _ cipher: TextCipher) throws {
        try database.run(
            "INSERT OR REPLACE INTO clip_key (id, sealed) VALUES (1, ?)",
            [.blob(try cipher.seal(Data("quickbar".utf8), for: .keyCheck))])
    }

    private static let columns = """
        id, kind, digest, image_file, image_width, image_height, byte_count, source, first_copied, last_copied, \
        copy_count, pinned, text, rich_text, image_text
        """

    private static func insert(_ record: Record, into database: Database, _ cipher: TextCipher) throws {
        let item = record.item
        func sealed(_ data: Data?, _ column: TextCipher.Column) throws -> SQLValue {
            try data.map { .blob(try cipher.seal($0, for: column)) } ?? .null
        }
        try database.run("""
            INSERT OR REPLACE INTO clips (\(columns)) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .integer(Int(item.id)), .text(item.kind.rawValue), .blob(record.digest),
                item.imageFile.map { .text($0) } ?? .null,
                item.imageSize.map { .double($0.width) } ?? .null, item.imageSize.map { .double($0.height) } ?? .null,
                .integer(item.byteCount), item.sourceBundleID.map { .text($0) } ?? .null,
                .double(item.firstCopied.timeIntervalSince1970), .double(item.lastCopied.timeIntervalSince1970),
                .integer(item.copyCount), .integer(item.pinned ? 1 : 0),
                try sealed(Data(item.text.utf8), .text), try sealed(item.richText, .richText),
                try sealed(item.imageText.map { Data($0.utf8) }, .imageText),
            ])
    }

    /// The plain columns can hold anything if the file was changed from outside. Without a limit, adding to
    /// a huge number would crash at every launch.
    private static let plausible = 0...(1 << 40)

    private static func load(_ database: Database, _ cipher: TextCipher) throws -> Loaded {
        var loaded = Loaded()
        guard try hasTable("clips", database) else { return loaded }
        for row in try database.rows("SELECT \(columns) FROM clips", []) {
            guard case .integer(let number) = row[0] else { continue }
            let id = Int64(number)
            if plausible.contains(number) { loaded.lastID = max(loaded.lastID, id) }
            if plausible.contains(number), let record = record(row, id: id, cipher) {
                loaded.records.append(record)
            } else {
                loaded.unreadable.insert(id)
                if case .text(let file) = row[3], ClipboardFiles.isImage(file) { loaded.unreadableImages.insert(file) }
            }
        }
        loaded.records.sort { $0.comes(before: $1) }
        return loaded
    }

    private static func record(_ row: [SQLValue], id: Int64, _ cipher: TextCipher) -> Record? {
        func string(_ value: SQLValue) -> String? { if case .text(let text) = value { text } else { nil } }
        func double(_ value: SQLValue) -> Double? { if case .double(let double) = value { double } else { nil } }
        /// Nil when the value is broken, and a nil inside when there is none.
        func opened(_ value: SQLValue, _ column: TextCipher.Column) -> Data?? {
            switch value {
            case .null: .some(nil)
            case .blob(let data): (try? cipher.open(data, for: column)).map { .some($0) }
            default: nil
            }
        }
        guard let kind = string(row[1]).flatMap(ClipKind.init), case .blob(let digest) = row[2],
              case .integer(let byteCount) = row[6], plausible.contains(byteCount),
              let first = double(row[8]), let last = double(row[9]),
              case .integer(let copyCount) = row[10], plausible.contains(copyCount),
              case .integer(let pinned) = row[11],
              case .some(.some(let text)) = opened(row[12], .text),
              let richText = opened(row[13], .richText), let imageText = opened(row[14], .imageText)
        else { return nil }
        let imageFile = string(row[3])
        if let imageFile, !ClipboardFiles.isImage(imageFile) { return nil }
        let size = double(row[4]).flatMap { width in double(row[5]).map { CGSize(width: width, height: $0) } }
        return Record(
            ClipboardItem(
                id: id, kind: kind, text: String(decoding: text, as: UTF8.self), richText: richText,
                imageFile: imageFile, imageSize: size, byteCount: byteCount, sourceBundleID: string(row[7]),
                firstCopied: Date(timeIntervalSince1970: first), lastCopied: Date(timeIntervalSince1970: last),
                copyCount: copyCount, pinned: pinned != 0,
                imageText: imageText.map { String(decoding: $0, as: UTF8.self) }),
            digest: digest)
    }

    private static func transaction(_ database: Database, _ body: () throws -> Void) throws {
        try database.run("BEGIN", [])
        do {
            try body()
            try database.run("COMMIT", [])
        } catch {
            try? database.run("ROLLBACK", [])
            throw error
        }
    }
}
