import CryptoKit
import Foundation
import Testing
@testable import QuickbarCore

private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(days: Double) { now += days * 86_400 }
}

private final class MemoryKeys: KeyProvider {
    struct Locked: Error {}
    var stored: SymmetricKey?
    var locked = false
    var cannotCreate = false
    var created = 0

    func key() throws -> SymmetricKey? {
        if locked { throw Locked() }
        return stored
    }

    func create() throws -> SymmetricKey {
        if locked || cannotCreate { throw Locked() }
        created += 1
        let key = SymmetricKey(size: .bits256)
        stored = key
        return key
    }
}

/// Makes the stores fail right after a step and at every later one, as if the app had been interrupted there.
/// With `once`, only the first time.
private final class Interruption {
    struct Interrupted: Error {}
    var step: ClipboardStep?
    var once = false
    var count = 0

    func after(_ step: ClipboardStep) throws {
        guard step == self.step || (count > 0 && self.step != nil) else { return }
        count += 1
        if once { self.step = nil }
        throw Interrupted()
    }
}

/// A folder has one store at a time, so the last one is closed before the next opens.
private final class Current {
    var store: ClipboardStore?
}

@Suite struct ClipboardStoreTests {
    private let directory: TemporaryDirectory
    private let clock = Clock()
    private let keys = MemoryKeys()
    private let interruption = Interruption()
    private let current = Current()
    private let store: ClipboardStore
    private var file: String { directory.path("clipboard.sqlite") }
    private var images: String { directory.path("clipboard-images") }

    init() throws {
        directory = try TemporaryDirectory()
        store = try ClipboardStore(
            directory: directory.url, keys: keys, now: { [clock] in clock.now }, retentionDays: 90,
            imageLimit: 1_000_000_000, onStep: { [interruption] in try interruption.after($0) })
        store.flush()
        current.store = store
    }

    private func open(retentionDays: Int = 90, imageLimit: Int = 1_000_000_000) throws -> ClipboardStore {
        current.store?.close()
        let store = try ClipboardStore(
            directory: directory.url, keys: keys, now: { [clock] in clock.now }, retentionDays: retentionDays,
            imageLimit: imageLimit, onStep: { [interruption] in try interruption.after($0) })
        store.flush()
        current.store = store
        return store
    }

    private func text(_ text: String, kind: ClipKind = .text, rich: String? = nil, from app: String? = nil) -> Capture {
        Capture(kind: kind, text: text, richText: rich.map { Data($0.utf8) }, imagePNG: nil, sourceBundleID: app)
    }

    /// The header of a PNG, then filler. The store reads no further than the header.
    private func png(_ fill: UInt8, width: UInt8 = 40, height: UInt8 = 30, bytes: Int = 1000) -> Data {
        let header: [UInt8] = [
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52,
            0, 0, 1, width, 0, 0, 0, height,
        ]
        return Data(header) + Data(repeating: fill, count: bytes - header.count)
    }

    private func image(_ data: Data?) -> Capture {
        Capture(kind: .image, text: "", richText: nil, imagePNG: data, sourceBundleID: nil)
    }

    private func texts(_ store: ClipboardStore, _ query: String = "", _ kind: ClipKind? = nil) -> [String] {
        store.search(query, kind: kind).map(\.text)
    }

    private func imageNames() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: images) }

    private func everyFile() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.url.path).map { directory.path($0) }.filter {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isFolder) && !isFolder.boolValue
        }
    }

    private func filesContaining(_ bytes: Data) throws -> [String] {
        try everyFile().filter { try Data(contentsOf: URL(fileURLWithPath: $0)).range(of: bytes) != nil }
    }

    private func contents() throws -> [String: Data] {
        try everyFile().reduce(into: [:]) { $0[$1] = try Data(contentsOf: URL(fileURLWithPath: $1)) }
    }

    private func blob(_ column: String, _ id: Int64) throws -> Data {
        let rows = try Database(path: file).rows("SELECT \(column) FROM clips WHERE id = ?", [.integer(Int(id))])
        guard case .blob(let data) = try #require(rows.first)[0] else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private func rowCount() throws -> SQLValue {
        try Database(path: file).rows("SELECT count(*) FROM clips", [])[0][0]
    }

    // MARK: Encryption

    @Test func nothingReadableReachesTheDisk() throws {
        store.add(text("hunter2-marker", rich: "rich-marker"))
        store.add(image(png(1)))
        let id = try #require(store.search("", kind: .image).first?.id)
        store.setImageText(id, "image-marker")
        store.flush()
        for marker in ["hunter2-marker", "rich-marker", "image-marker"] {
            #expect(try filesContaining(Data(marker.utf8)).isEmpty)
        }
        // The files searched are the ones that hold the items.
        #expect(try filesContaining(try blob("text", 1)).isEmpty == false)

        let next = try open()
        #expect(next.search("hunter2", kind: nil).first?.richText == Data("rich-marker".utf8))
        #expect(next.search("image-marker", kind: nil).map(\.id) == [id])
    }

    @Test func deletedTextLeavesTheFiles() throws {
        let long = String(repeating: "long ", count: 20_000)
        for value in ["one", "two", "three", long] { store.add(text(value)) }
        store.flush()
        let ids = Dictionary(uniqueKeysWithValues: store.search("", kind: nil).map { ($0.text, $0.id) })
        // Both in the main file and, for the rewritten row, in the -wal.
        _ = try Database(path: file).rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
        var sealed: [Data] = []
        for value in ["one", long] {
            let id = try #require(ids[value])
            sealed.append(try blob("text", id).prefix(500))
            store.setPinned(id, true)
            store.flush()
            sealed.append(try blob("text", id).prefix(500))
        }
        for bytes in sealed { #expect(try !filesContaining(bytes).isEmpty) }
        store.delete(try #require(ids["one"]))
        store.delete(try #require(ids[long]))
        store.flush()
        for bytes in sealed { #expect(try filesContaining(bytes).isEmpty) }
        #expect(texts(store) == ["three", "two"])
        #expect(texts(try open()) == ["three", "two"])
    }

    @Test func prunedTextLeavesTheFiles() throws {
        store.add(text("old"))
        store.flush()
        let sealed = try blob("text", 1)
        clock.advance(days: 91)
        store.prune()
        store.flush()
        #expect(try filesContaining(sealed).isEmpty)
    }

    @Test func filesArePrivate() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        store.flush()
        let files = try everyFile()
        #expect(files.count == 5)
        for file in files { #expect(try permissions(file) == 0o600) }
        for folder in [directory.url.path, images] { #expect(try permissions(folder) == 0o700) }
    }

    @Test func unreadableRowsAreSkippedAlone() throws {
        for value in ["a", "b", "c"] { store.add(text(value, rich: "r")) }
        store.add(image(png(1)))
        store.flush()
        let database = try Database(path: file)
        // A value moved from another column, broken bytes, and a kind from the future.
        try database.run("UPDATE clips SET text = rich_text WHERE id = 1", [])
        try database.run("UPDATE clips SET image_text = x'00' WHERE id = 4", [])
        try database.run("UPDATE clips SET kind = 'video' WHERE id = 3", [])
        let next = try open()
        #expect(texts(next) == ["b"])
        #expect(!next.historyWasReset)
        // They stay on disk with their images, and new items do not overwrite them.
        next.add(text("a"))
        next.flush()
        #expect(next.search("a", kind: nil).map(\.id) == [5])
        #expect(try rowCount() == .integer(5))
        #expect(try imageNames().count == 1)
        // They still expire.
        clock.advance(days: 91)
        next.prune()
        next.flush()
        #expect(try rowCount() == .integer(0))
        #expect(try imageNames().isEmpty)
    }

    /// The plain columns are not authenticated.
    @Test func changedPlainColumnsAreHarmless() throws {
        let outside = directory.path("outside.png")
        try Data("x".utf8).write(to: URL(fileURLWithPath: outside))
        for fill in 1...4 { store.add(image(png(UInt8(fill)))) }
        store.flush()
        let database = try Database(path: file)
        try database.run("UPDATE clips SET image_file = '../outside.png' WHERE id = 1", [])
        try database.run("UPDATE clips SET byte_count = ? WHERE id = 2", [.integer(.max)])
        try database.run("UPDATE clips SET copy_count = ? WHERE id = 3", [.integer(.max)])
        try database.run("UPDATE clips SET id = ? WHERE id = 4", [.integer(.max)])
        let next = try open()
        #expect(next.search("", kind: nil).isEmpty)
        next.add(image(png(3)))
        #expect(next.search("", kind: nil).map(\.id) == [4])
        next.flush()
        // Skipped like any unreadable row, not taken for one whose image is gone.
        #expect(try rowCount() == .integer(5))
        next.deleteAllUnpinned()
        next.flush()
        #expect(try rowCount() == .integer(0))
        #expect(FileManager.default.fileExists(atPath: outside))
    }

    // MARK: Keys

    private func aside() throws -> [String] {
        try directory.names().filter { $0.hasPrefix("clipboard.sqlite.") }.sorted()
    }

    @Test func createsAKeyOnFirstRunOnly() throws {
        #expect(keys.created == 1)
        #expect(!store.historyWasReset)
        _ = try open()
        #expect(keys.created == 1)
        #expect(try aside().isEmpty)
    }

    /// Of all groups together.
    private func imagesAside() throws -> [String] {
        try aside().map { directory.path($0) + "/clipboard-images" }
            .filter { FileManager.default.fileExists(atPath: $0) }
            .flatMap { try FileManager.default.contentsOfDirectory(atPath: $0) }
    }

    private func databasesAside() throws -> [String] {
        try aside().map { directory.path($0) + "/clipboard.sqlite" }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// What was moved aside just now stays for 7 days.
    private func expectGroupsGoAfterAWeek() throws {
        let groups = try aside()
        #expect(groups.count == 1)
        clock.advance(days: 6.9)
        _ = try open()
        #expect(try aside() == groups)
        clock.advance(days: 0.2)
        _ = try open()
        #expect(try aside().isEmpty)
    }

    @Test func missingKeyMovesHistoryAside() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        store.flush()
        let sealed = try blob("text", 1)
        let name = try #require(try imageNames().first)
        keys.stored = nil
        let next = try open()
        #expect(next.historyWasReset)
        #expect(keys.created == 2)
        #expect(texts(next).isEmpty)
        #expect(try imageNames().isEmpty)

        let names = try aside()
        try #require(names.count == 1)
        #expect(try imagesAside() == [name])
        #expect(try permissions(directory.path(names[0])) == 0o700)
        #expect(try !filesContaining(sealed).isEmpty)
        for file in try everyFile() { #expect(try permissions(file) == 0o600) }
        next.add(text("b"))
        next.flush()
        #expect(texts(try open()) == ["b"])
        #expect(try aside() == names)
    }

    @Test func lockedKeychainTouchesNothing() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        store.close()
        let before = try contents()
        keys.locked = true
        #expect(throws: MemoryKeys.Locked.self) { try open() }
        keys.locked = false
        (keys.stored, keys.cannotCreate) = (nil, true)
        #expect(throws: MemoryKeys.Locked.self) { try open() }
        #expect(try contents() == before)
        #expect(keys.created == 1)
    }

    @Test func lockedKeychainCreatesNothing() throws {
        let empty = try TemporaryDirectory()
        keys.locked = true
        #expect(throws: MemoryKeys.Locked.self) {
            try ClipboardStore(directory: empty.url, keys: keys, now: { Date() })
        }
        #expect(try empty.names().isEmpty)
    }

    // MARK: Damage

    @Test(arguments: [true, false]) func damagedDatabaseMovesAsideWithItsImages(firstPage: Bool) throws {
        for index in 0..<5 { store.add(text("item \(index)")) }
        store.add(image(png(1)))
        store.flush()
        if firstPage {
            _ = try Database(path: file).rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
            try Data(repeating: 0x41, count: 8192).write(to: URL(fileURLWithPath: file))
        } else {
            try corruptPagesAfterFirst(file, try Database(path: file))
        }
        let next = try open()
        #expect(next.historyWasReset)
        #expect(texts(next).isEmpty)
        let moved = try #require(try aside().first)
        #expect(moved.contains(".damaged-"))
        #expect(try imagesAside().count == 1)
        next.add(text("new"))
        next.add(image(png(1)))
        next.flush()
        #expect(try imageNames().count == 1)
        let last = try open()
        #expect(last.search("", kind: nil).count == 2)
        #expect(!last.historyWasReset)
    }

    @Test func damageFoundWhileWritingKeepsItems() throws {
        try addThenDamage()
        store.add(text("late"))
        store.flush()
        // The new file is set up like the first one.
        let id = try #require(store.search("late", kind: nil).first?.id)
        let sealed = try blob("text", id)
        store.delete(id)
        store.flush()
        #expect(try filesContaining(sealed).isEmpty)
        #expect(try aside().isEmpty)
        let next = try open()
        #expect(next.search("", kind: nil).count == 6)
        #expect(try imageNames().count == 1)
        #expect(!next.historyWasReset)
    }

    /// A few texts and a pinned image, in a database whose pages are then overwritten. Returns the image's id.
    @discardableResult
    private func addThenDamage() throws -> Int64 {
        for index in 0..<5 { store.add(text("item \(index)")) }
        store.add(image(png(1)))
        let id = try #require(store.search("", kind: .image).first?.id)
        store.setPinned(id, true)
        store.flush()
        try corruptPagesAfterFirst(file, try Database(path: file))
        return id
    }

    // MARK: Another key

    @Test func otherKeyMovesHistoryAside() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        store.setPinned(2, true)
        store.flush()
        let sealed = try blob("text", 1)
        let name = try #require(try imageNames().first)
        keys.stored = SymmetricKey(size: .bits256)
        // The old rows are expired by now, and have to survive that.
        clock.advance(days: 91)
        let next = try open()
        #expect(next.historyWasReset)
        #expect(texts(next).isEmpty)
        #expect(try !filesContaining(sealed).isEmpty)
        let group = try #require(try aside().first)
        #expect(group.contains(".no-key-"))
        #expect(try imagesAside() == [name])
        next.add(text("b"))
        let last = try open()
        #expect(!last.historyWasReset)
        #expect(texts(last) == ["b"])
    }

    @Test func otherKeyIsNoticedWithoutRows() throws {
        keys.stored = SymmetricKey(size: .bits256)
        #expect(try open().historyWasReset)
        #expect(try !open().historyWasReset)
    }

    @Test func brokenRowsAloneAreNotAnotherKey() throws {
        store.add(text("a"))
        store.flush()
        try Database(path: file).run("UPDATE clips SET text = x'00'", [])
        let next = try open()
        #expect(!next.historyWasReset)
        #expect(try rowCount() == .integer(1))
        // Nor is a broken check value, as long as a row opens.
        next.add(text("b"))
        next.flush()
        try Database(path: file).run("UPDATE clip_key SET sealed = x'00'", [])
        let last = try open()
        #expect(!last.historyWasReset)
        #expect(texts(last) == ["b"])
        last.deleteAllUnpinned()
        #expect(try !open().historyWasReset)
    }

    // MARK: Interruptions

    enum Cause: CaseIterable { case missingKey, damagedPages, damagedFirstPage }

    private static let undoSteps: [ClipboardStep] = [.returnedDatabase, .returnedLog, .returnedImages]
    private static let moveSteps = ClipboardStep.allCases.filter { !undoSteps.contains($0) }
    private static let resets: [(ClipboardStep, Cause, Double)] = [0, 8].flatMap { days in
        moveSteps.flatMap { step in Cause.allCases.map { (step, $0, days) } }
    }

    /// The next launch can be days later.
    @Test(arguments: resets)
    func interruptedResetIsFinished(after step: ClipboardStep, cause: Cause, days: Double) throws {
        if step == .createdKey, cause != .missingKey { return }
        try addThenDamage(cause)
        let name = try #require(try imageNames().first)
        interruption.step = step
        #expect(throws: Interruption.Interrupted.self) { _ = try open() }
        interruption.step = nil
        clock.advance(days: days)

        let next = try open()
        #expect(next.historyWasReset)
        #expect(next.search("", kind: nil).isEmpty)
        #expect(try imageNames().isEmpty)
        #expect(try imagesAside() == [name])
        // One group, with the old database.
        let databases = try databasesAside()
        try #require(databases.count == 1)
        let old = databases[0]
        switch cause {
        case .missingKey:
            #expect(try Database(path: old).rows("SELECT count(*) FROM clips", []) == [[.integer(6)]])
        case .damagedPages:
            #expect(try filesContaining(Data(repeating: 0xA5, count: 4096)) == [old])
        case .damagedFirstPage:
            #expect(try filesContaining(Data(repeating: 0x41, count: 4096)) == [old])
        }

        next.add(text("new"))
        next.add(image(png(2)))
        let last = try open()
        #expect(!last.historyWasReset)
        #expect(last.search("", kind: nil).count == 2)
        #expect(try imageNames().count == 1)
        #expect(try imagesAside() == [name])
        try expectGroupsGoAfterAWeek()
    }

    @Test(arguments: [ClipboardStep.movedLog, .movedDatabase, .opened], undoSteps)
    func interruptedUndoIsFinished(after step: ClipboardStep, undo: ClipboardStep) throws {
        try addThenDamage(.missingKey)
        let name = try #require(try imageNames().first)
        for step in [step, undo] {
            (interruption.step, interruption.count) = (step, 0)
            #expect(throws: Interruption.Interrupted.self) { _ = try open() }
        }
        interruption.step = nil
        #expect(try open().historyWasReset)
        #expect(try imagesAside() == [name])
        let databases = try databasesAside()
        try #require(databases.count == 1)
        #expect(try Database(path: databases[0]).rows("SELECT count(*) FROM clips", []) == [[.integer(6)]])
        #expect(try aside().count == 1)
    }

    /// The marker of a reset that is long finished.
    @Test func leftoverMarkerKeepsTheHistory() throws {
        store.add(text("old"))
        store.flush()
        keys.stored = nil
        interruption.step = .marked
        #expect(throws: Interruption.Interrupted.self) { _ = try open() }
        interruption.step = nil
        let marker = URL(fileURLWithPath: file + ".reset")
        let content = try Data(contentsOf: marker)

        let next = try open()
        next.add(text("a"))
        next.add(image(png(1)))
        next.close()
        for name in try aside() { try FileManager.default.removeItem(atPath: directory.path(name)) }
        try content.write(to: marker)
        let last = try open()
        #expect(!last.historyWasReset)
        #expect(last.search("", kind: nil).count == 2)
        #expect(try imageNames().count == 1)
        #expect(try aside().isEmpty)
    }

    private func addThenDamage(_ cause: Cause) throws {
        switch cause {
        case .missingKey:
            for index in 0..<5 { store.add(text("item \(index)")) }
            store.add(image(png(1)))
            store.setPinned(6, true)
            store.flush()
            keys.stored = nil
        case .damagedPages:
            try addThenDamage()
        case .damagedFirstPage:
            try addThenDamage()
            try Data(repeating: 0x41, count: 8192).write(to: URL(fileURLWithPath: file))
        }
    }

    @Test func imagesWithoutADatabaseAreKept() throws {
        store.add(image(png(1)))
        store.close()
        let name = try #require(try imageNames().first)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file + suffix) }
        #expect(try open().historyWasReset)
        #expect(try imagesAside() == [name])
        #expect(try imageNames().isEmpty)
    }

    private static let rebuildSteps = moveSteps.filter { $0 != .createdKey }

    @Test(arguments: rebuildSteps) func failedRebuildIsRepeated(after step: ClipboardStep) throws {
        try addThenDamage()
        (interruption.step, interruption.once) = (step, true)
        store.add(text("late"))
        store.add(image(png(2)))
        store.flush()
        #expect(interruption.count == 1)
        store.add(text("later"))
        let next = try open()
        #expect(next.search("", kind: nil).count == 9)
        #expect(!next.historyWasReset)
        #expect(try imageNames().count == 2)
        #expect(try aside().isEmpty)
    }

    /// Without another change, `flush` is what repeats it.
    @Test func flushRepeatsTheRebuild() throws {
        try addThenDamage()
        interruption.step = .filled
        store.add(text("late"))
        store.flush()
        interruption.step = nil
        #expect(try imageNames().count == 1)
        let next = try open()
        #expect(next.search("", kind: nil).count == 7)
        #expect(try aside().isEmpty)
    }

    @Test(arguments: rebuildSteps, [0.0, 8])
    func abandonedRebuildPrunesNothing(after step: ClipboardStep, days: Double) throws {
        try addThenDamage()
        let name = try #require(try imageNames().first)
        interruption.step = step
        store.add(text("late"))
        store.prune()
        store.close()
        #expect(interruption.count > 1)
        #expect(store.search("", kind: nil).count == 7)
        #expect(try imageNames() == [name])

        interruption.step = nil
        clock.advance(days: days)
        let next = try open()
        if step == .saved {
            // Everything was in the new database already.
            #expect(!next.historyWasReset)
            #expect(next.search("", kind: nil).count == 7)
            #expect(try imageNames() == [name])
            #expect(try aside().isEmpty)
        } else {
            #expect(next.historyWasReset)
            #expect(try imageNames().isEmpty)
            #expect(try imagesAside() == [name])
            #expect(try databasesAside().count == 1)
            try expectGroupsGoAfterAWeek()
        }
    }

    /// The error that started the rebuild may have been temporary.
    @Test(arguments: [ClipboardStep.marked, .movedImages, .movedLog])
    func abandonedRebuildOfAReadableFileKeepsIt(after step: ClipboardStep) throws {
        let good = try addThenDamageKeepingACopy()
        let names = try imageNames()
        interruption.step = step
        store.add(text("late"))
        store.close()
        #expect(interruption.count > 0)
        interruption.step = nil
        try good.write(to: URL(fileURLWithPath: file))

        let next = try open()
        #expect(!next.historyWasReset)
        #expect(next.search("", kind: nil).count == 7)
        #expect(try Set(imageNames()) == Set(names))
        #expect(try aside().isEmpty)
    }

    /// Like `addThenDamage`, with one more, unpinned image. Returns the good file.
    private func addThenDamageKeepingACopy() throws -> Data {
        store.add(image(png(2)))
        for index in 0..<5 { store.add(text("item \(index)")) }
        store.add(image(png(1)))
        store.setPinned(7, true)
        store.flush()
        let database = try Database(path: file)
        _ = try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
        let good = try Data(contentsOf: URL(fileURLWithPath: file))
        try corruptPagesAfterFirst(file, database)
        return good
    }

    /// A process that is just being started has copies of all descriptors for a moment.
    @Test func lockIsGoneEvenIfItsDescriptorWasCopied() throws {
        let path = directory.path("other.lock")
        var lock: FolderLock? = try FolderLock(path: path)
        let copies = (0..<256).filter { descriptor in
            var (mine, other) = (stat(), stat())
            return fstat(descriptor, &mine) == 0 && lstat(path, &other) == 0 && mine.st_ino == other.st_ino
                && mine.st_dev == other.st_dev
        }.map { dup($0) }
        defer { copies.forEach { close($0) } }
        try #require(copies.count == 1)
        #expect(throws: ClipboardStoreError.inUse) { _ = try FolderLock(path: path) }
        #expect(lock != nil)
        lock = nil
        _ = try FolderLock(path: path)
    }

    // MARK: Delete All during a rebuild

    /// A group from today.
    private func addGroup() throws -> String {
        let group = "clipboard.sqlite.no-key-2027-01-15-000000"
        try Data("x".utf8).write(to: URL(fileURLWithPath: directory.path(group)))
        return group
    }

    @Test(arguments: rebuildSteps, [0.0, 8])
    func deleteAllLeavesAnUnfinishedRebuild(after step: ClipboardStep, days: Double) throws {
        let group = try addGroup()
        store.add(image(png(2)))
        let pinned = try addThenDamage()
        let names = try Set(imageNames())
        interruption.step = step
        store.add(text("late"))
        // Otherwise the first try might come after the items are gone from memory.
        store.flush()
        #expect(!store.deleteAllUnpinned())
        #expect(store.search("", kind: nil).map(\.id) == [pinned])
        #expect(try !aside().contains(group))
        store.add(text("after"))
        store.close()
        #expect(interruption.count > 1)

        interruption.step = nil
        clock.advance(days: days)
        let next = try open()
        if step == .saved {
            // The new database was complete before Delete All, which said that it failed.
            #expect(!next.historyWasReset)
            #expect(next.search("", kind: nil).count == 8)
            #expect(try Set(imageNames()) == names)
            #expect(next.deleteAllUnpinned())
            #expect(next.search("", kind: nil).map(\.id) == [pinned])
            #expect(try aside().isEmpty)
        } else {
            // The only copy on disk is the damaged one.
            #expect(next.historyWasReset)
            #expect(try Set(imagesAside()) == names)
            #expect(try databasesAside().count == 1)
            try expectGroupsGoAfterAWeek()
        }
    }

    /// The old file turns out to be good, but its key is gone.
    @Test(arguments: rebuildSteps.filter { $0 != .saved })
    func deleteAllDoesNotCountForALostKey(after step: ClipboardStep) throws {
        let good = try addThenDamageKeepingACopy()
        let names = try Set(imageNames())
        interruption.step = step
        store.prune()
        #expect(!store.deleteAllUnpinned())
        store.close()
        try good.write(to: URL(fileURLWithPath: try databasesAside().first ?? file))
        interruption.step = nil
        keys.stored = nil
        #expect(try open().historyWasReset)
        #expect(try Set(imagesAside()) == names)
        let databases = try databasesAside()
        try #require(databases.count == 1)
        #expect(try Database(path: databases[0]).rows("SELECT count(*) FROM clips", []) == [[.integer(7)]])
    }

    /// Its row is lost with the damaged database, so the image is all there is.
    @Test func deleteAllKeepsTheImageOfAnUnreadablePin() throws {
        store.add(image(png(9)))
        store.setPinned(1, true)
        store.flush()
        let names = try imageNames()
        try Database(path: file).run("UPDATE clips SET text = x'00'", [])
        let next = try open()
        next.add(text("a"))
        next.flush()
        try corruptPagesAfterFirst(file, try Database(path: file))
        // Again when the rebuild is long done.
        for _ in 1...2 {
            #expect(next.deleteAllUnpinned())
            #expect(try imagesAside() == names)
            #expect(try databasesAside().isEmpty)
        }
        try expectGroupsGoAfterAWeek()
    }

    /// Removing the damaged database after the rebuild failed.
    @Test func deleteAllTakesOnlyTheDatabaseFromARebuild() throws {
        let group = directory.path("clipboard.sqlite.replaced-2027-01-15-000000")
        let folder = group + "/clipboard-images"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".png"
        for path in [folder + "/" + name, group + "/clipboard.sqlite", group + "/clipboard.sqlite-wal"] {
            try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        }
        #expect(store.deleteAllUnpinned())
        #expect(try imagesAside() == [name])
        #expect(try FileManager.default.contentsOfDirectory(atPath: group) == ["clipboard-images"])
    }

    @Test func deleteAllTellsWhatIsLeft() throws {
        let group = directory.path(try addGroup())
        try FileManager.default.removeItem(atPath: group)
        try FileManager.default.createDirectory(atPath: group, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: URL(fileURLWithPath: group + "/clipboard.sqlite"))
        store.add(image(png(1)))
        store.flush()
        for path in [group, images] {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
            #expect(!store.deleteAllUnpinned())
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            #expect(store.search("", kind: nil).isEmpty)
            #expect(store.deleteAllUnpinned())
            #expect(try aside().isEmpty)
            #expect(try imageNames().isEmpty)
            store.add(image(png(2)))
            store.flush()
        }
        store.close()
        #expect(!store.deleteAllUnpinned())
    }

    // MARK: Links

    /// Ordinary files, one of them with a name like the store's.
    private func makeOutside() throws -> TemporaryDirectory {
        let outside = try TemporaryDirectory()
        for name in ["notes.txt", "a.png", UUID().uuidString + ".png", UUID().uuidString + ".png.partial"] {
            try Data(name.utf8).write(to: URL(fileURLWithPath: outside.path(name)))
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: outside.path(name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.url.path)
        return outside
    }

    private func expectUnchanged(_ outside: TemporaryDirectory) throws {
        #expect(try permissions(outside.url.path) == 0o755)
        let names = try outside.names()
        #expect(names.count == 4)
        for name in names {
            #expect(try Data(contentsOf: URL(fileURLWithPath: outside.path(name))) == Data(name.utf8))
            #expect(try permissions(outside.path(name)) == 0o644)
        }
    }

    private func replace(_ path: String, withLinkTo target: String) throws {
        try? FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    }

    @Test(arguments: [true, false]) func linkedImageFolderIsRefused(hasKey: Bool) throws {
        store.add(image(png(1)))
        store.close()
        let outside = try makeOutside()
        try replace(images, withLinkTo: outside.url.path)
        if !hasKey { keys.stored = nil }
        let before = try contents()
        #expect(throws: ClipboardStoreError.unexpectedFile) { try open() }
        #expect(try contents() == before)
        #expect(keys.created == 1)
        try expectUnchanged(outside)
    }

    @Test(arguments: [
        "clipboard.sqlite", "clipboard.sqlite-wal", "clipboard.sqlite-shm", "clipboard.sqlite.reset", "clipboard.lock",
    ])
    func linkedFilesAreRefused(name: String) throws {
        store.add(text("a"))
        store.close()
        let outside = try makeOutside()
        try replace(directory.path(name), withLinkTo: outside.path("notes.txt"))
        let before = try contents()
        #expect(throws: ClipboardStoreError.unexpectedFile) { try open() }
        #expect(try contents() == before)
        try expectUnchanged(outside)
    }

    /// What an interrupted write left, or someone put there, is replaced and not written into.
    @Test(arguments: [true, false]) func linkedTemporaryFileIsNotWrittenTo(isHard: Bool) throws {
        let outside = try makeOutside()
        let (notes, target) = (outside.path("notes.txt"), directory.path("marker"))
        if isHard {
            try FileManager.default.linkItem(atPath: notes, toPath: target + ".partial")
        } else {
            try replace(target + ".partial", withLinkTo: notes)
        }
        try ClipboardFiles.write(Data("new".utf8), to: target)
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("new".utf8))
        #expect(try permissions(target) == 0o600)
        #expect(try !directory.names().contains("marker.partial"))
        try expectUnchanged(outside)
    }

    @Test func folderLinkedWhileRunningIsLeftAlone() throws {
        store.add(image(png(1)))
        store.add(image(png(2)))
        store.setPinned(2, true)
        store.flush()
        let outside = try makeOutside()
        try replace(images, withLinkTo: outside.url.path)
        store.add(image(png(3)))
        store.delete(1)
        store.prune()
        store.flush()
        try expectUnchanged(outside)
        #expect(!store.deleteAllUnpinned())
        try expectUnchanged(outside)
        #expect(store.search("", kind: nil).map(\.id) == [2])
        // Nor does a rebuild go through it.
        try corruptPagesAfterFirst(file, try Database(path: file))
        store.add(image(png(4)))
        store.close()
        try expectUnchanged(outside)
    }

    @Test(arguments: ["", "/clipboard-images", "/clipboard.sqlite"])
    func linksInAGroupAreRefused(name: String) throws {
        try addThenDamage(.missingKey)
        interruption.step = .movedDatabase
        #expect(throws: Interruption.Interrupted.self) { _ = try open() }
        interruption.step = nil
        let outside = try makeOutside()
        let group = directory.path(try #require(try aside().first { !$0.hasSuffix(".reset") }))
        try replace(group + name, withLinkTo: outside.path(name.hasSuffix("sqlite") ? "notes.txt" : ""))
        let before = try contents()
        #expect(throws: ClipboardStoreError.unexpectedFile) { try open() }
        #expect(try contents() == before)
        try expectUnchanged(outside)
        // Removing the group removes the link only.
        try FileManager.default.removeItem(atPath: file + ".reset")
        #expect(try open().deleteAllUnpinned())
        #expect(try aside().isEmpty)
        try expectUnchanged(outside)
    }

    @Test func otherFilesInTheImageFolderStay() throws {
        store.add(image(png(1)))
        store.flush()
        let others = ["notes.txt", "a.png", "\(UUID().uuidString).txt", "x\(UUID().uuidString).png", ".DS_Store"]
        for name in others { try Data("x".utf8).write(to: URL(fileURLWithPath: images + "/" + name)) }
        #expect(store.deleteAllUnpinned())
        #expect(try Set(imageNames()) == Set(others))
        store.add(image(png(2)))
        store.flush()
        keys.stored = nil
        #expect(try open().historyWasReset)
        #expect(try imagesAside().count == 1)
        #expect(try Set(imageNames()) == Set(others))
    }

    // MARK: Marker

    enum MarkerFault: CaseIterable { case missing, empty, malformed }

    /// The group has the only copy of what the store held.
    @Test(arguments: [ClipboardStep.movedDatabase, .opened, .filled], MarkerFault.allCases)
    func rebuildWithoutAMarkerKeepsTheOldDatabase(after step: ClipboardStep, fault: MarkerFault) throws {
        try addThenDamage()
        interruption.step = step
        store.add(text("late"))
        store.close()
        interruption.step = nil
        let marker = URL(fileURLWithPath: file + ".reset")
        switch fault {
        case .missing: try FileManager.default.removeItem(at: marker)
        case .empty: try Data().write(to: marker)
        case .malformed: try Data([0xFF, 0x00, 0x2E]).write(to: marker)
        }
        // Also when the group is old by then.
        clock.advance(days: 8)
        #expect(try open().historyWasReset)
        #expect(try databasesAside().count == 1)
        #expect(try imagesAside().count == 1)
        let groups = try aside()
        clock.advance(days: 6.9)
        #expect(try !open().historyWasReset)
        #expect(try aside() == groups)
        clock.advance(days: 0.2)
        _ = try open()
        #expect(try aside().isEmpty)
    }

    @Test func unreadableMarkerStopsEverything() throws {
        try addThenDamage()
        interruption.step = .opened
        store.add(text("late"))
        store.close()
        interruption.step = nil
        let before = try contents()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file + ".reset")
        #expect(throws: (any Error).self) { try open() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file + ".reset")
        #expect(try contents() == before)
        #expect(try open().historyWasReset)
        #expect(try databasesAside().count == 1)
    }

    /// The rebuild was finished, but its result is no good either.
    @Test func damageAfterARebuildKeepsBothDatabases() throws {
        try addThenDamage()
        interruption.step = .saved
        store.add(text("late"))
        store.close()
        interruption.step = nil
        try corruptPagesAfterFirst(file, try Database(path: file))
        #expect(try open().historyWasReset)
        #expect(try databasesAside().count == 2)
        #expect(try imagesAside().count == 1)
    }

    // MARK: Temporary errors

    @Test func unreadableImageFolderStopsEverything() throws {
        store.add(image(png(1)))
        store.close()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file + suffix) }
        let names = try imageNames()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: images)
        #expect(throws: (any Error).self) { try open() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: images)
        #expect(try imageNames() == names)
        #expect(try aside().isEmpty)
        #expect(try open().historyWasReset)
        #expect(try imagesAside() == names)
    }

    /// Opening the file fails, although nothing is wrong with it.
    @Test(arguments: [nil, ClipboardStep.saved], [true, false])
    func databaseThatCannotBeOpenedStopsEverything(rebuiltUntil step: ClipboardStep?, hasKey: Bool) throws {
        if let step {
            try addThenDamage()
            interruption.step = step
            store.add(text("late"))
        } else {
            store.add(image(png(1)))
        }
        store.close()
        interruption.step = nil
        let key = keys.stored
        let before = try contents()
        if !hasKey { keys.stored = nil }
        // Unlike the mode, the store does not repair this.
        try chmod("+a", "everyone deny read,write", file)
        #expect(throws: DatabaseError.self) { try open() }
        try chmod("-N", file)
        #expect(try contents() == before)
        keys.stored = key
        let next = try open()
        #expect(!next.historyWasReset)
        #expect(next.search("", kind: .image).count == 1)
    }

    private func chmod(_ arguments: String...) throws {
        let process = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: arguments)
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    // MARK: What was moved aside

    @Test func unreadableRowsKeepTheirImagesInARebuild() throws {
        store.add(image(png(9)))
        store.flush()
        let name = try #require(try imageNames().first)
        try Database(path: file).run("UPDATE clips SET text = x'00'", [])
        let store = try open()
        for index in 0..<5 { store.add(text("item \(index)")) }
        store.flush()
        try corruptPagesAfterFirst(file, try Database(path: file))
        store.add(text("late"))
        store.flush()
        #expect(try imagesAside() == [name])
        // The damaged database holds deleted text, so it goes at once.
        #expect(try aside().count == 1)
        #expect(try imageNames().isEmpty)
        clock.advance(days: 7)
        store.prune()
        store.flush()
        #expect(try aside().isEmpty)
        #expect(texts(store).count == 6)
    }

    /// The week starts when the rebuild is done.
    @Test func longRebuildKeepsImagesOfUnreadableRows() throws {
        store.add(image(png(9)))
        store.flush()
        let name = try #require(try imageNames().first)
        try Database(path: file).run("UPDATE clips SET text = x'00'", [])
        let store = try open()
        for index in 0..<5 { store.add(text("item \(index)")) }
        store.flush()
        try corruptPagesAfterFirst(file, try Database(path: file))
        interruption.step = .filled
        store.add(text("late"))
        store.flush()
        clock.advance(days: 8)
        interruption.step = nil
        store.flush()
        #expect(store.search("", kind: nil).count == 6)
        #expect(try imagesAside() == [name])
        try expectGroupsGoAfterAWeek()
    }

    @Test func groupsFromTheFutureStay() throws {
        // The clock says 2027-01-15 08:00.
        let names = ["clipboard.sqlite.damaged-2028-01-01-000000", "clipboard.sqlite.no-key-2027-01-18-080000"]
        for name in names { try Data("x".utf8).write(to: URL(fileURLWithPath: directory.path(name))) }
        for days in [0, 9.9] {
            clock.advance(days: days)
            _ = try open()
            #expect(try aside() == names)
        }
        clock.advance(days: 0.2)
        let next = try open()
        #expect(try aside() == [names[0]])
        #expect(next.deleteAllUnpinned())
        #expect(try aside().isEmpty)
    }

    @Test func aClockThatIsBrieflyBehindChangesNothing() throws {
        store.add(text("a"))
        store.flush()
        keys.stored = nil
        _ = try open()
        let groups = try aside()
        for days in [-30, 30, 6.9] {
            clock.advance(days: days)
            _ = try open()
            #expect(try aside() == groups)
        }
        clock.advance(days: 0.2)
        _ = try open()
        #expect(try aside().isEmpty)
    }

    @Test func groupsGoAfterAWeek() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        store.flush()
        keys.stored = nil
        _ = try open()
        let group = try aside()
        #expect(!group.isEmpty)
        clock.advance(days: 6.9)
        let next = try open()
        #expect(try aside() == group)
        clock.advance(days: 0.2)
        // A failure is repeated at the next prune.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.url.path)
        next.prune()
        next.flush()
        #expect(try aside() == group)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.url.path)
        next.prune()
        next.flush()
        #expect(try aside().isEmpty)
    }

    @Test func onlyExactNamesAreRemoved() throws {
        let kept = [
            "usage.sqlite.damaged-2020-01-01-000000", "clipboard.sqlite.damaged-2020-01-01-000000.txt",
            "clipboard.sqlite.damaged-2020-13-01-000000", "clipboard.sqlite.damaged-2020-01-01",
            "clipboard.sqlite.other-2020-01-01-000000", "my-clipboard.sqlite.damaged-2020-01-01-000000",
            "clipboard.sqlite.damaged-2020-01-01-000000-copy", "clipboard.sqlite.damaged-2020-01-01-000000-wal",
        ]
        let removed = [
            "clipboard.sqlite.damaged-2020-01-01-000000", "clipboard.sqlite.no-key-2020-01-01-000000-2",
            "clipboard.sqlite.replaced-2020-01-01-000000",
        ]
        for name in kept + removed { try Data("x".utf8).write(to: URL(fileURLWithPath: directory.path(name))) }
        let outside = try TemporaryDirectory()
        try Data("x".utf8).write(to: URL(fileURLWithPath: outside.path("a.png")))
        try Data("x".utf8).write(to: URL(fileURLWithPath: outside.path("clipboard.sqlite")))
        // The second one is not old. Its database would be removed if it were a folder.
        let links = ["clipboard.sqlite.damaged-2020-01-02-000000", "clipboard.sqlite.replaced-2027-01-15-000000"]
        for link in links {
            try FileManager.default.createSymbolicLink(
                atPath: directory.path(link), withDestinationPath: outside.url.path)
        }
        store.prune()
        store.flush()
        let names = try directory.names()
        #expect(Set(kept).isSubset(of: names))
        #expect(Set(removed + [links[0]]).isDisjoint(with: names))
        #expect(try outside.names().sorted() == ["a.png", "clipboard.sqlite"])
    }

    @Test func deleteAllUnpinnedRemovesEveryGroup() throws {
        for _ in 1...2 {
            let store = try open()
            store.add(text("a"))
            store.add(image(png(1)))
            store.flush()
            keys.stored = nil
        }
        let next = try open()
        let groups = try aside()
        #expect(try databasesAside().count == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.url.path)
        #expect(!next.deleteAllUnpinned())
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.url.path)
        // Only another call tries again.
        next.flush()
        #expect(try aside() == groups)
        #expect(next.deleteAllUnpinned())
        #expect(try aside().isEmpty)
    }

    @Test func deleteAllUnpinnedInADamagedDatabaseLeavesNothing() throws {
        store.add(image(png(2)))
        store.flush()
        let kept = try addThenDamage()
        #expect(store.deleteAllUnpinned())
        store.flush()
        #expect(store.search("", kind: nil).map(\.id) == [kept])
        #expect(try imageNames() == [store.search("", kind: nil).first?.imageFile])
        #expect(try aside().isEmpty)
    }

    // MARK: Two stores

    @Test func secondStoreIsRefused() throws {
        store.add(text("a"))
        store.setPinned(1, true)
        store.flush()
        let before = try contents()
        keys.stored = nil
        #expect(throws: ClipboardStoreError.inUse) {
            try ClipboardStore(directory: directory.url, keys: keys, now: { [clock] in clock.now })
        }
        #expect(keys.created == 1)
        #expect(try contents() == before)
    }

    @Test func folderIsFreeOnceTheStoreIsGone() throws {
        let other = try TemporaryDirectory()
        for expected in [[], ["a"]] {
            let store = try ClipboardStore(directory: other.url, keys: keys, now: { [clock] in clock.now })
            #expect(texts(store) == expected)
            store.add(text("a"))
            store.flush()
        }
    }

    @Test func closedStoreWritesNothing() throws {
        store.add(text("a"))
        _ = try open()
        let before = try contents()
        store.add(text("b"))
        store.deleteAllUnpinned()
        store.flush()
        #expect(try contents() == before)
    }

    // MARK: Adding

    @Test func sameContentAgainCountsUp() throws {
        let first = clock.now
        store.add(text("a", rich: "old", from: "one"))
        store.setPinned(1, true)
        clock.advance(days: 1)
        store.add(text("b"))
        clock.advance(days: 1)
        store.add(text("a", rich: "new", from: "two"))
        for store in [store, try open()] {
            #expect(texts(store) == ["a", "b"])
            let item = try #require(store.search("a", kind: nil).first)
            #expect(item.id == 1)
            #expect(item.copyCount == 2)
            #expect(item.firstCopied == first)
            #expect(item.lastCopied == clock.now)
            #expect(item.sourceBundleID == "two")
            #expect(item.richText == Data("new".utf8))
            #expect(item.pinned)
        }
    }

    @Test func duplicatesAreFoundAfterReopening() throws {
        store.add(text("a"))
        store.add(image(png(1)))
        let next = try open()
        next.add(text("a"))
        next.add(image(png(1)))
        next.flush()
        #expect(next.search("", kind: nil).map(\.copyCount) == [2, 2])
        #expect(try imageNames().count == 1)
    }

    @Test func otherKindIsOtherContent() {
        store.add(text("https://a.b"))
        store.add(text("https://a.b", kind: .link))
        #expect(store.search("", kind: nil).map(\.copyCount) == [1, 1])
        #expect(texts(store, "", .link) == ["https://a.b"])
    }

    @Test func emptyCapturesAreIgnored() {
        store.add(text(""))
        store.add(image(nil))
        store.add(image(Data()))
        #expect(store.search("", kind: nil).isEmpty)
    }

    @Test func imagesKeepSizeAndBytes() throws {
        let data = png(7)
        store.add(image(data))
        store.add(image(Data("not a png".utf8)))
        store.add(text("né"))
        store.flush()
        for store in [store, try open()] {
            let items = store.search("", kind: nil).sorted { $0.id < $1.id }
            try #require(items.count == 3)
            #expect(items.map(\.byteCount) == [1000, 9, 3])
            #expect(items.map(\.imageSize) == [CGSize(width: 296, height: 30), nil, nil])
            let name = try #require(items[0].imageFile)
            #expect(try Data(contentsOf: store.imageFolder.appending(path: name)) == data)
        }
    }

    @Test func replacedTextLeavesTheFiles() throws {
        store.add(text("a", rich: "old rich text"))
        store.add(image(png(1)))
        store.setImageText(2, "old image text")
        store.flush()
        let (rich, imageText) = (try blob("rich_text", 1), try blob("image_text", 2))
        for sealed in [rich, imageText] { #expect(try !filesContaining(sealed).isEmpty) }
        store.add(text("a", rich: "new"))
        store.flush()
        #expect(try filesContaining(rich).isEmpty)
        store.setImageText(2, "new")
        store.flush()
        #expect(try filesContaining(imageText).isEmpty)
    }

    // MARK: Changing

    @Test func pinsComeFirstThenNewest() throws {
        for value in ["a", "b", "c", "d"] {
            store.add(text(value))
            clock.advance(days: 1)
        }
        store.setPinned(1, true)
        store.setPinned(3, true)
        #expect(texts(store) == ["c", "a", "d", "b"])
        store.setPinned(3, false)
        store.add(text("b"))
        for store in [store, try open()] { #expect(texts(store) == ["a", "b", "d", "c"]) }
    }

    @Test func deletingAnImageDeletesItsFile() throws {
        store.add(image(png(1)))
        store.add(image(png(2)))
        store.flush()
        let kept = try #require(store.search("", kind: nil).last?.imageFile)
        store.delete(try #require(store.search("", kind: nil).first?.id))
        store.flush()
        #expect(try imageNames() == [kept])
        #expect(try open().search("", kind: nil).count == 1)
    }

    @Test func deleteAllUnpinnedKeepsPins() throws {
        for value in ["a", "b", "broken"] { store.add(text(value)) }
        store.add(image(png(1)))
        store.setPinned(2, true)
        store.flush()
        try Database(path: file).run("UPDATE clips SET text = x'00' WHERE id = 3", [])
        let next = try open()
        next.deleteAllUnpinned()
        #expect(texts(next) == ["b"])
        next.flush()
        #expect(try imageNames().isEmpty)
        #expect(try rowCount() == .integer(1))
        #expect(texts(try open()) == ["b"])
    }

    @Test func unknownIDsDoNothing() throws {
        store.add(text("a"))
        store.setPinned(9, true)
        store.setImageText(9, "x")
        store.delete(9)
        store.flush()
        #expect(try rowCount() == .integer(1))
    }

    // MARK: Pruning

    @Test func expiredItemsGoExceptPins() throws {
        store.add(text("pinned"))
        store.add(text("old"))
        store.add(text("copied again"))
        store.setPinned(1, true)
        clock.advance(days: 50)
        store.add(text("copied again"))
        store.add(text("newer"))
        clock.advance(days: 41)
        store.prune()
        store.flush()
        for store in [store, try open()] {
            #expect(Set(texts(store)) == ["pinned", "copied again", "newer"])
        }
    }

    @Test func pruningRunsAtLaunchAndAfterAdding() throws {
        store.add(text("a"))
        clock.advance(days: 89.9)
        #expect(texts(try open()) == ["a"])
        // A longer setting has to hold from the start.
        clock.advance(days: 1)
        #expect(texts(try open(retentionDays: 200)) == ["a"])
        let store = try open()
        #expect(texts(store).isEmpty)
        store.add(text("b"))
        store.flush()
        #expect(texts(store) == ["b"])
        store.retentionDays = 10
        clock.advance(days: 11)
        store.add(text("c"))
        store.flush()
        #expect(texts(store) == ["c"])
    }

    @Test func oldestUnpinnedImagesGoPastTheLimit() throws {
        let store = try open(imageLimit: 2500)
        for index in 1...5 {
            store.add(image(png(UInt8(index))))
            if index == 1 { store.setPinned(1, true) }
            clock.advance(days: 1)
        }
        store.add(text(String(repeating: "x", count: 5000)))
        store.flush()
        #expect(store.search("", kind: .image).map(\.id) == [1, 5, 4])
        #expect(store.search("", kind: .text).count == 1)
        #expect(try imageNames().count == 3)
        #expect(try rowCount() == .integer(4))
    }

    @Test func imagesAndRowsWithoutEachOtherGo() throws {
        store.add(image(png(1)))
        store.add(image(png(2)))
        store.flush()
        let lost = try #require(store.search("", kind: nil).first?.imageFile)
        try FileManager.default.removeItem(atPath: images + "/" + lost)
        for ending in [".png", ".png.partial"] {
            try Data("x".utf8).write(to: URL(fileURLWithPath: images + "/" + UUID().uuidString + ending))
        }
        store.prune()
        store.flush()
        #expect(store.search("", kind: nil).map(\.id) == [1])
        #expect(try imageNames() == [store.search("", kind: nil).first?.imageFile])
        #expect(try rowCount() == .integer(1))
    }

    // MARK: Searching

    @Test func searchIgnoresCaseAndAccents() throws {
        store.add(text("Café MENU"))
        store.add(image(png(1)))
        store.setImageText(2, "Résumé\nof the CAFE")
        store.add(text("tea"))
        for store in [store, try open()] {
            #expect(store.search("cafe", kind: nil).map(\.id) == [2, 1])
            #expect(store.search("CAFÉ m", kind: nil).map(\.id) == [1])
            #expect(store.search("resume", kind: nil).map(\.id) == [2])
            #expect(store.search("cafe", kind: .image).map(\.id) == [2])
            #expect(store.search("nothing", kind: nil).isEmpty)
            #expect(store.search("  ", kind: nil).count == 3)
        }
        // No match across the end of the text.
        store.add(text("tea"))
        #expect(store.search("menutea", kind: nil).isEmpty)
    }

    // MARK: Failing disk

    @Test func failedWritesKeepItemsAndAreRepeated() throws {
        store.add(text("deleted"))
        store.flush()
        let database = try Database(path: file)
        try database.run("ALTER TABLE clips RENAME TO other", [])
        store.add(text("a"))
        store.setPinned(2, true)
        store.delete(1)
        store.flush()
        #expect(texts(store) == ["a"])
        try database.run("ALTER TABLE other RENAME TO clips", [])
        store.add(text("b"))
        #expect(texts(try open()) == ["a", "b"])
        #expect(try rowCount() == .integer(2))
    }

    @Test func failedDeleteIsRepeatedBeforeQuitting() throws {
        store.add(text("deleted"))
        store.add(text("kept"))
        store.flush()
        let sealed = try blob("text", 1)
        let database = try Database(path: file)
        try database.run("ALTER TABLE clips RENAME TO other", [])
        store.delete(1)
        store.flush()
        try database.run("ALTER TABLE other RENAME TO clips", [])
        store.flush()
        #expect(try rowCount() == .integer(1))
        #expect(try filesContaining(sealed).isEmpty)
        #expect(texts(try open()) == ["kept"])
    }

    @Test func imageThatCannotBeWrittenStaysListed() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: images)
        store.add(image(png(1)))
        store.prune()
        store.flush()
        #expect(store.search("", kind: nil).count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: images)
        // Copying it again brings the bytes again.
        store.add(image(png(1)))
        #expect(try open().search("", kind: nil).map(\.copyCount) == [2])
        #expect(try imageNames().count == 1)
    }

    @Test func writingDoesNotBlock() throws {
        let other = try Database(path: file)
        try other.run("BEGIN IMMEDIATE", [])
        let elapsed = ContinuousClock().measure {
            store.add(text("a"))
            store.setPinned(1, true)
            _ = store.search("a", kind: nil)
        }
        #expect(elapsed < .milliseconds(500))
        try other.run("COMMIT", [])
        #expect(texts(try open()) == ["a"])
    }

    @Test func safeFromManyThreads() throws {
        DispatchQueue.concurrentPerform(iterations: 200) { [store] index in
            store.add(Capture(
                kind: .text, text: "item \(index % 50)", richText: nil, imagePNG: nil, sourceBundleID: nil))
            _ = store.search("item", kind: nil)
        }
        for store in [store, try open()] {
            let items = store.search("", kind: nil)
            #expect(items.count == 50)
            #expect(items.allSatisfy { $0.copyCount == 4 })
        }
    }
}
