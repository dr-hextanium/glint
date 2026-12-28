import Foundation
import os

/// The scores and favorites on disk. Nothing that fails is lost: the next change, or `catchUp`, tries it again.
///
/// Used by one thread at a time: at first by the one that loads, then by the queue that writes.
final class UsageFile: @unchecked Sendable {
    typealias Entry = UsageStore.Entry

    enum Table: CaseIterable { case usage, favorites }

    struct Memory: Sendable {
        var uses: [String: Entry] = [:]
        /// Folded query, then app.
        var picks: [String: [String: Entry]] = [:]
        /// In the order they were added.
        var favorites: [String] = []
    }

    enum Change: Sendable {
        /// The new entries by query. The empty query holds the app's overall score.
        case use(id: String, [(query: String, entry: Entry)])
        case seed(id: String, Entry)
        case reset(id: String)
        case addFavorite(id: String)
        case removeFavorite(id: String)

        var table: Table {
            switch self {
            case .use, .seed, .reset: .usage
            case .addFavorite, .removeFavorite: .favorites
            }
        }
    }

    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "usage")
    private let database: Database

    /// Reading them failed, although they are not damaged. What they hold is not in memory, so they are never
    /// written from memory, only changed.
    private(set) var unread: Set<Table> = []
    /// Changes of unread tables that are not on disk yet.
    private var waiting: [Change] = []
    /// The file still has to be replaced.
    private var isDamaged = false
    /// The other tables on disk are not what is in memory.
    private var needsFullWrite = false
    /// The rows of unread tables from a damaged file, until they are in the new one.
    private var rescued: [Table: [[SQLValue]]] = [:]

    init(database: Database) { self.database = database }

    // MARK: Reading

    /// What can be read. A damaged file is replaced.
    func load() -> Memory {
        var memory = Memory()
        // One after the other, because damage to one may leave the other readable.
        for table in Table.allCases {
            do {
                try create(table)
                try Self.fill(&memory, with: rows(of: table), of: table)
            } catch {
                Self.log.error("Reading usage data failed: \(error)")
                if Self.isDamage(error) { isDamaged = true } else { unread.insert(table) }
            }
        }
        catchUp(memory)
        return memory
    }

    private static func fill(_ memory: inout Memory, with rows: [[SQLValue]], of table: Table) {
        for row in rows {
            switch table {
            case .favorites:
                if case .text(let id) = row[0] { memory.favorites.append(id) }
            case .usage:
                guard case .text(let id) = row[0], case .text(let query) = row[1],
                      let entry = entry(row[2], row[3]) else { continue }
                if query.isEmpty { memory.uses[id] = entry } else { memory.picks[query, default: [:]][id] = entry }
            }
        }
    }

    private static func entry(_ score: SQLValue, _ updated: SQLValue) -> Entry? {
        guard case .double(let score) = score, case .double(let updated) = updated else { return nil }
        return Entry(score: score, updated: Date(timeIntervalSince1970: updated))
    }

    private func rows(of table: Table) throws -> [[SQLValue]] {
        switch table {
        case .usage: try database.rows("SELECT id, query, score, updated FROM usage", [])
        case .favorites: try database.rows("SELECT id FROM favorites ORDER BY position", [])
        }
    }

    private static func isDamage(_ error: any Error) -> Bool { (error as? DatabaseError)?.isDamage == true }

    // MARK: Writing

    /// - Parameter memory: Everything as of this change.
    func write(_ change: Change, _ memory: Memory) {
        if unread.contains(change.table) {
            waiting.append(change)
        } else if !isDamaged, !needsFullWrite {
            do {
                try run(change)
            } catch {
                Self.log.error("Writing usage failed: \(error)")
                needsFullWrite = true
                if Self.isDamage(error) { isDamaged = true } else { return }
            }
        }
        catchUp(memory)
    }

    /// Writes what could not be written before.
    func catchUp(_ memory: Memory) {
        do {
            do {
                try writeMissing(memory)
            } catch where Self.isDamage(error) && !isDamaged {
                Self.log.error("Usage data is damaged, writing it again: \(error)")
                isDamaged = true
                try writeMissing(memory)
            }
        } catch {
            Self.log.error("Writing usage failed: \(error)")
        }
    }

    private func writeMissing(_ memory: Memory) throws {
        if isDamaged { try replaceFile() }
        if needsFullWrite { try writeAll(memory) }
        while let change = waiting.first {
            try create(change.table)
            try runOnUnread(change)
            waiting.removeFirst()
        }
    }

    /// Stops before replacing anything while there is a table that is intact but cannot be read.
    private func replaceFile() throws {
        for table in unread where rescued[table] == nil {
            do {
                let exists = try !database.rows(
                    "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?", [.text("\(table)")]).isEmpty
                rescued[table] = exists ? try rows(of: table) : []
            } catch where Self.isDamage(error) {
                // Nothing is left of it but what is in memory.
                unread.remove(table)
                waiting.removeAll { $0.table == table }
            }
        }
        try database.replaceDamagedFile()
        (isDamaged, needsFullWrite) = (false, true)
    }

    private func writeAll(_ memory: Memory) throws {
        do {
            try database.run("BEGIN", [])
            if !unread.contains(.usage) {
                try create(.usage)
                try database.run("DELETE FROM usage", [])
                for (query, entries) in memory.picks.merging(["": memory.uses], uniquingKeysWith: { $1 }) {
                    for (id, entry) in entries { try insert([(query, entry)], id: id) }
                }
            }
            if !unread.contains(.favorites) {
                try create(.favorites)
                try database.run("DELETE FROM favorites", [])
                for id in memory.favorites { try run(.addFavorite(id: id)) }
            }
            for (table, rows) in rescued {
                try create(table)
                for row in rows {
                    switch table {
                    case .usage:
                        try database.run("INSERT INTO usage (id, query, score, updated) VALUES (?, ?, ?, ?)", row)
                    case .favorites:
                        try database.run("INSERT INTO favorites (id) VALUES (?)", row)
                    }
                }
            }
            try database.run("COMMIT", [])
        } catch {
            try? database.run("ROLLBACK", [])
            throw error
        }
        needsFullWrite = false
        rescued = [:]
    }

    private func create(_ table: Table) throws {
        switch table {
        case .usage:
            // The row with an empty query holds the app's overall score.
            try database.run("""
                CREATE TABLE IF NOT EXISTS usage (
                    id TEXT NOT NULL, query TEXT NOT NULL, score REAL NOT NULL, updated REAL NOT NULL,
                    PRIMARY KEY (id, query))
                """, [])
        case .favorites:
            // SQLite gives a new row the highest position.
            try database.run(
                "CREATE TABLE IF NOT EXISTS favorites (position INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE)", [])
        }
    }

    private func run(_ change: Change) throws {
        switch change {
        case .use(let id, let entries): try insert(entries, id: id)
        case .seed(let id, let entry): try insert([("", entry)], id: id)
        case .reset(let id): try database.run("DELETE FROM usage WHERE id = ?", [.text(id)])
        case .addFavorite(let id): try database.run("INSERT OR IGNORE INTO favorites (id) VALUES (?)", [.text(id)])
        case .removeFavorite(let id): try database.run("DELETE FROM favorites WHERE id = ?", [.text(id)])
        }
    }

    /// Adds to what is stored instead of replacing it.
    private func runOnUnread(_ change: Change) throws {
        switch change {
        case .use(let id, let entries):
            try insert(entries.map { query, entry in
                let row = try database.rows(
                    "SELECT score, updated FROM usage WHERE id = ? AND query = ?", [.text(id), .text(query)]).first
                let stored = row.flatMap { Self.entry($0[0], $0[1]) }?.score(at: entry.updated) ?? 0
                return (query, Entry(score: stored + 1, updated: entry.updated))
            }, id: id)
        case .seed(let id, let entry): try insert([("", entry)], id: id, orIgnore: true)
        case .reset, .addFavorite, .removeFavorite: try run(change)
        }
    }

    /// One statement, so an app's rows are written together or not at all.
    private func insert(_ entries: [(query: String, entry: Entry)], id: String, orIgnore: Bool = false) throws {
        let values = entries.map { _ in "(?, ?, ?, ?)" }.joined(separator: ", ")
        try database.run(
            "INSERT OR \(orIgnore ? "IGNORE" : "REPLACE") INTO usage (id, query, score, updated) VALUES \(values)",
            entries.flatMap {
                [.text(id), .text($0.query), .double($0.entry.score), .double($0.entry.updated.timeIntervalSince1970)]
            })
    }
}
