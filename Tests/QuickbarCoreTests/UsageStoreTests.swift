import Foundation
import QuickbarCore
import Testing

private final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(days: Double) { now += days * 86_400 }
}

@Suite struct UsageStoreTests {
    private let directory: TemporaryDirectory
    private let clock = Clock()
    private let database: Database
    private let usage: UsageStore

    init() throws {
        directory = try TemporaryDirectory()
        database = try Database(path: directory.path("a.sqlite"))
        usage = UsageStore(database: database, now: { [clock] in clock.now })
    }

    private func reopened() throws -> UsageStore {
        usage.flush()
        return UsageStore(database: try Database(path: directory.path("a.sqlite")), now: { [clock] in clock.now })
    }

    private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    private func rank(_ names: [String], _ query: String) -> [String] {
        ranked(names, query: query, key: { SearchKey($0) }, id: { $0 }, usage: usage)
    }

    @Test func scoreDecaysWithTwoWeekHalfLife() {
        #expect(usage.score(id: "a") == 0)
        usage.recordUse(id: "a", query: "q")
        #expect(usage.score(id: "a") == 1)
        #expect(usage.pickScore(id: "a", query: "q") == 1)
        clock.advance(days: 14)
        #expect(close(usage.score(id: "a"), 0.5))
        #expect(close(usage.pickScore(id: "a", query: "q"), 0.5))
        usage.recordUse(id: "a", query: "other")
        #expect(close(usage.score(id: "a"), 1.5))
        #expect(close(usage.pickScore(id: "a", query: "q"), 0.5))
    }

    @Test func clockMovingBackDoesNotInflateScores() {
        usage.recordUse(id: "a", query: "q")
        clock.advance(days: -28)
        #expect(usage.score(id: "a") == 1)
    }

    @Test func picksUseFoldedQueries() {
        usage.recordUse(id: "a", query: " CAFÉ ")
        #expect(usage.pickScore(id: "a", query: "cafe") == 1)
        #expect(usage.pickScore(id: "a", query: "caf") == 0)
        #expect(usage.pickScore(id: "b", query: "cafe") == 0)
    }

    @Test func emptyQueryIsAUseButNotAPick() throws {
        usage.recordUse(id: "a", query: " ")
        for store in [usage, try reopened()] {
            #expect(store.score(id: "a") == 1)
            #expect(store.pickScore(id: "a", query: "") == 0)
        }
    }

    @Test func seedDecaysFromLastUse() throws {
        usage.seed(id: "a", lastUsed: clock.now - 14 * 86_400)
        usage.seed(id: "future", lastUsed: clock.now + 86_400)
        #expect(close(usage.score(id: "a"), 0.5))
        #expect(close(try reopened().score(id: "a"), 0.5))
        clock.advance(days: 14)
        #expect(close(usage.score(id: "future"), 0.5))
    }

    @Test func seedNeverOverwrites() {
        usage.recordUse(id: "a", query: "q")
        usage.recordUse(id: "a", query: "q")
        usage.seed(id: "a", lastUsed: clock.now)
        #expect(usage.score(id: "a") == 2)
    }

    @Test func seedsOnlyOnceSoAResetStays() throws {
        let dates = ["a": clock.now, "b": clock.now]
        #expect(usage.needsSeeding)
        usage.seedOnce(dates)
        #expect(usage.score(id: "a") == 1)
        usage.reset(id: "a")
        for store in [usage, try reopened()] {
            #expect(!store.needsSeeding)
            store.seedOnce(dates)
            #expect(store.score(id: "a") == 0)
            #expect(store.score(id: "b") == 1)
        }
    }

    /// Whatever is stored has to survive a run that could not read it.
    @Test func seedsNothingAfterFailingToLoad() throws {
        usage.recordUse(id: "a", query: "q")
        usage.recordUse(id: "a", query: "q")
        usage.seedOnce(["b": clock.now])
        usage.reset(id: "b")
        usage.flush()
        // Makes reading fail without damage. Writing works again afterwards, as after a busy file.
        try database.run("ALTER TABLE usage RENAME COLUMN updated TO other", [])
        let store = UsageStore(database: database, now: { [clock] in clock.now })
        try database.run("ALTER TABLE usage RENAME COLUMN other TO updated", [])

        #expect(!store.needsSeeding)
        store.seedOnce(["a": clock.now, "b": clock.now])
        store.flush()
        let next = try reopened()
        #expect(next.score(id: "a") == 2)
        #expect(next.score(id: "b") == 0)
    }

    @Test func seedingWithoutDatesStillCounts() throws {
        usage.seedOnce([:])
        #expect(try !reopened().needsSeeding)
    }

    @Test func worksFromMemoryWithoutADatabase() {
        let store = UsageStore(database: nil, now: { [clock] in clock.now })
        store.seedOnce(["b": clock.now])
        store.recordUse(id: "a", query: "q")
        store.reset(id: "b")
        store.flush()
        #expect(store.score(id: "a") == 1)
        #expect(store.pickScore(id: "a", query: "q") == 1)
        #expect(store.score(id: "b") == 0)
    }

    @Test func survivesReopening() throws {
        usage.recordUse(id: "a", query: "Q")
        clock.advance(days: 14)
        let store = try reopened()
        #expect(close(store.score(id: "a"), 0.5))
        #expect(close(store.pickScore(id: "a", query: "q"), 0.5))
    }

    @Test func resetClearsScoreAndPicks() throws {
        usage.recordUse(id: "a", query: "q")
        usage.recordUse(id: "a", query: "r")
        usage.recordUse(id: "b", query: "q")
        usage.reset(id: "a")
        for store in [usage, try reopened()] {
            #expect(store.score(id: "a") == 0)
            #expect(store.pickScore(id: "a", query: "q") == 0)
            #expect(store.pickScore(id: "a", query: "r") == 0)
            #expect(store.pickScore(id: "b", query: "q") == 1)
        }
    }

    @Test func failedWriteKeepsScoreInMemory() throws {
        try database.run("DROP TABLE usage", [])
        usage.recordUse(id: "Discord", query: "dis")
        usage.flush()
        #expect(usage.score(id: "Discord") == 1)
        // Ranking works from memory alone.
        #expect(rank(["Disk Utility", "Discord"], "dis") == ["Discord", "Disk Utility"])
    }

    // MARK: Failures without damage

    /// Whatever fails is written later, by the next change or before quitting.
    @Test(arguments: [true, false]) func failedResetIsRepeated(byQuitting: Bool) throws {
        usage.recordUse(id: "a", query: "q")
        usage.recordUse(id: "b", query: "q")
        usage.toggleFavorite(id: "a")
        usage.flush()
        try database.run("CREATE TRIGGER no BEFORE DELETE ON usage BEGIN SELECT RAISE(ABORT, 'no'); END", [])
        usage.reset(id: "a")
        usage.flush()
        #expect(try reopened().score(id: "a") == 1)
        try database.run("DROP TRIGGER no", [])
        if !byQuitting { usage.recordUse(id: "c", query: "") }
        let next = try reopened()
        #expect(next.score(id: "a") == 0)
        #expect(next.pickScore(id: "a", query: "q") == 0)
        #expect(next.pickScore(id: "b", query: "q") == 1)
        #expect(next.score(id: "c") == (byQuitting ? 0 : 1))
        #expect(next.favorites == ["a"])
    }

    private func hide(_ column: String, of table: String) throws {
        try database.run("ALTER TABLE \(table) RENAME COLUMN \(column) TO other", [])
    }

    private func unhide(_ column: String, of table: String) throws {
        try database.run("ALTER TABLE \(table) RENAME COLUMN other TO \(column)", [])
    }

    /// What was stored is not in memory, so changes are applied to what is on disk, even when that works only later.
    @Test(arguments: [true, false]) func changesAfterAFailedLoadAddUp(whileUnreadable: Bool) throws {
        for id in ["a", "a", "b"] { usage.recordUse(id: id, query: "q") }
        for id in ["x", "y"] { usage.toggleFavorite(id: id) }
        usage.flush()
        try hide("updated", of: "usage")
        try hide("id", of: "favorites")
        let store = UsageStore(database: database, now: { [clock] in clock.now })
        #expect(store.score(id: "a") == 0)
        func restore() throws {
            try unhide("updated", of: "usage")
            try unhide("id", of: "favorites")
        }
        if !whileUnreadable { try restore() }
        clock.advance(days: 14)
        store.recordUse(id: "a", query: "q")
        store.recordUse(id: "a", query: "new")
        store.seed(id: "b", lastUsed: clock.now)
        store.recordUse(id: "c", query: "")
        store.reset(id: "c")
        store.toggleFavorite(id: "z")
        store.flush()
        if whileUnreadable {
            try restore()
            store.flush()
        }
        let next = try reopened()
        #expect(close(next.score(id: "a"), 3))
        #expect(close(next.pickScore(id: "a", query: "q"), 2))
        #expect(next.pickScore(id: "a", query: "new") == 1)
        #expect(close(next.score(id: "b"), 0.5))
        #expect(next.score(id: "c") == 0)
        #expect(next.favorites == ["x", "y", "z"])
    }

    /// One table is damaged, and the other could not be read for another reason.
    @Test func anUnreadTableIsNeverReplacedByAnEmptyOne() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q") }
        for id in ["c", "a", "b"] { usage.toggleFavorite(id: id) }
        usage.flush()
        try hide("id", of: "favorites")
        let pages = try database.rows(
            "SELECT rootpage FROM sqlite_schema WHERE tbl_name = 'favorites' AND rootpage > 0", [])
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database, except: pages.compactMap {
            if case .integer(let page) = $0[0] { page } else { nil }
        })
        let store = UsageStore(database: database, now: { [clock] in clock.now })
        store.recordUse(id: "app1", query: "q")
        store.flush()
        // Replacing the file now would lose the favorites.
        #expect(try movedAside().isEmpty)

        try unhide("id", of: "favorites")
        store.toggleFavorite(id: "d")
        store.flush()
        #expect(try movedAside().count == 3)
        let next = try reopened()
        #expect(next.favorites == ["c", "a", "b", "d"])
        #expect(next.score(id: "app1") == 1)
        #expect(next.score(id: "app2") == 0)
    }

    /// The damaged file has moved, but its log could not.
    @Test func rebuildThatFailedPartwayIsRepeated() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q") }
        usage.toggleFavorite(id: "a")
        usage.flush()
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database)
        let log = directory.path("a.sqlite-wal")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: log)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: log) }
        usage.recordUse(id: "late", query: "q")
        usage.flush()
        #expect(try movedAside().count == 1)
        #expect(try !directory.names().contains("a.sqlite"))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: log)

        let next = try reopened()
        #expect(next.score(id: "app1") == 1)
        #expect(next.pickScore(id: "app299", query: "q") == 1)
        #expect(next.score(id: "late") == 1)
        #expect(next.favorites == ["a"])
        #expect(try movedAside().count == 3)
    }

    // MARK: Damage

    private func movedAside() throws -> [String] {
        try directory.names().filter { $0.hasPrefix("a.sqlite.damaged-") }.sorted()
    }

    @Test func damageFoundWhileLoadingIsRebuilt() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q") }
        usage.flush()
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database)

        let store = try reopened()
        #expect(store.score(id: "app1") == 0)
        // The -wal and -shm files move along.
        let aside = try movedAside()
        #expect(aside.count == 3)
        #expect(aside.last?.hasSuffix("-wal") == true)

        store.recordUse(id: "a", query: "q")
        store.flush()
        let next = try reopened()
        #expect(next.score(id: "a") == 1)
        #expect(next.pickScore(id: "a", query: "q") == 1)
        #expect(try movedAside() == aside)
    }

    @Test func damageFoundWhileWritingKeepsScores() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q\(index)") }
        usage.reset(id: "app0")
        usage.flush()
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database)

        usage.recordUse(id: "app1", query: "q1")
        usage.recordUse(id: "late", query: "q")
        let store = try reopened()
        #expect(try movedAside().count == 3)
        #expect(store.score(id: "app0") == 0)
        #expect(store.score(id: "app1") == 2)
        #expect(store.pickScore(id: "app1", query: "q1") == 2)
        #expect(store.score(id: "late") == 1)
        for index in 2..<300 {
            #expect(store.score(id: "app\(index)") == 1)
            #expect(store.pickScore(id: "app\(index)", query: "q\(index)") == 1)
        }
    }

    @Test func favoritesKeepTheOrderTheyWereAddedIn() throws {
        #expect(usage.favorites.isEmpty)
        for id in ["c", "a", "b"] { usage.toggleFavorite(id: id) }
        #expect(usage.favorites == ["c", "a", "b"])
        usage.toggleFavorite(id: "c")
        usage.toggleFavorite(id: "b")
        usage.toggleFavorite(id: "c")
        #expect(usage.favorites == ["a", "c"])
        #expect(try reopened().favorites == ["a", "c"])
    }

    @Test func resetKeepsAFavorite() throws {
        usage.recordUse(id: "a", query: "q")
        usage.toggleFavorite(id: "a")
        usage.reset(id: "a")
        #expect(usage.favorites == ["a"])
        #expect(try reopened().favorites == ["a"])
    }

    @Test func favoritesWorkWithoutADatabase() {
        let store = UsageStore(database: nil, now: { [clock] in clock.now })
        store.toggleFavorite(id: "a")
        #expect(store.favorites == ["a"])
    }

    @Test func favoritesSurviveDamageFoundWhileWriting() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q") }
        for id in ["c", "a", "b"] { usage.toggleFavorite(id: id) }
        usage.flush()
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database)
        usage.recordUse(id: "late", query: "q")
        let store = try reopened()
        #expect(try movedAside().count == 3)
        #expect(store.favorites == ["c", "a", "b"])
    }

    /// Only the scores are broken, so the favorites can still be read.
    @Test func favoritesSurviveDamageFoundWhileLoading() throws {
        for index in 0..<300 { usage.recordUse(id: "app\(index)", query: "q") }
        for id in ["c", "a", "b"] { usage.toggleFavorite(id: id) }
        usage.flush()
        let favorites = try database.rows(
            "SELECT rootpage FROM sqlite_schema WHERE tbl_name = 'favorites' AND rootpage > 0", [])
        let intact = favorites.compactMap { if case .integer(let page) = $0[0] { page } else { nil } }
        try #require(!intact.isEmpty)
        try corruptPagesAfterFirst(directory.path("a.sqlite"), database, except: intact)

        let store = try reopened()
        #expect(try movedAside().count == 3)
        #expect(store.score(id: "app1") == 0)
        #expect(store.favorites == ["c", "a", "b"])
        #expect(try reopened().favorites == ["c", "a", "b"])
    }

    @Test func recordUseDoesNotWaitForTheDisk() throws {
        let other = try Database(path: directory.path("a.sqlite"))
        try other.run("BEGIN IMMEDIATE", [])
        let elapsed = ContinuousClock().measure { usage.recordUse(id: "a", query: "q") }
        #expect(elapsed < .milliseconds(500))
        #expect(usage.score(id: "a") == 1)
        try other.run("COMMIT", [])
        #expect(try reopened().score(id: "a") == 1)
    }

    @Test func orderIsPickThenTierThenScoreThenName() {
        let names = ["Decode", "Zed Code", "Codex", "Xcode", "Code", "Beta Code", "Alpha Code", "Mail"]
        #expect(rank(names, "code")
            == ["Code", "Codex", "Alpha Code", "Beta Code", "Zed Code", "Decode", "Xcode"])

        usage.recordUse(id: "Zed Code", query: "zed")
        usage.recordUse(id: "Mail", query: "code")
        #expect(rank(names, "code")
            == ["Code", "Codex", "Zed Code", "Alpha Code", "Beta Code", "Decode", "Xcode"])

        usage.recordUse(id: "Decode", query: "CODE")
        #expect(rank(names, "code").prefix(2) == ["Decode", "Code"])
        #expect(rank(names, "cod").first == "Code")

        usage.recordUse(id: "Xcode", query: "code")
        usage.recordUse(id: "Xcode", query: "code")
        #expect(rank(names, "code").prefix(3) == ["Xcode", "Decode", "Code"])
    }

    @Test func emptyInputsRankNothing() {
        #expect(rank(["Discord"], "").isEmpty)
        #expect(rank(["Discord"], "  ").isEmpty)
        #expect(rank([], "d").isEmpty)
    }

    @Test func sameNameHasAStableOrder() {
        for ids in [["1", "2"], ["2", "1"]] {
            let result = ranked(ids, query: "mail", key: { _ in SearchKey("Mail") }, id: { $0 }, usage: usage)
            #expect(result == ["1", "2"])
        }
    }
}
