import Foundation

/// How often and how recently each app was used, overall and per query. Also the favorites.
///
/// All of it lives in memory and is read once from disk, at init. Writes go to a background queue.
/// Use it from one thread.
public final class UsageStore {
    struct Entry: Sendable {
        var score: Double
        var updated: Date

        func score(at date: Date) -> Double {
            // A clock that moved back must not make scores grow.
            let days = max(0, date.timeIntervalSince(updated)) / 86_400
            return score * exp2(-days / 14)
        }
    }

    /// The scores for one query at one moment, so a whole ranking uses the same time.
    struct Snapshot {
        fileprivate let uses: [String: Entry]
        fileprivate let picks: [String: Entry]
        fileprivate let date: Date

        func score(_ id: String) -> Double { uses[id]?.score(at: date) ?? 0 }
        func pick(_ id: String) -> Double { picks[id]?.score(at: date) ?? 0 }
    }

    /// Nil without a database. After init, used only on `writes`.
    private let file: UsageFile?
    private let now: () -> Date
    private let writes = DispatchQueue(label: "quickbar.usage-writes", qos: .utility)
    private var memory: UsageFile.Memory
    /// In the order they were added.
    public var favorites: [String] { memory.favorites }

    /// An entry under this ID, which no app has, says that seeding is done. As an entry it is kept
    /// when a damaged file is written again.
    private static let seedMark = ""
    /// The file may hold scores that are not in memory, so whether it was seeded is unknown.
    private let loadFailed: Bool

    /// If the stored scores cannot be read, it starts empty and keeps working from memory.
    /// Without a database it always works from memory.
    public init(database: Database?, now: @escaping () -> Date) {
        self.now = now
        file = database.map(UsageFile.init)
        memory = file?.load() ?? UsageFile.Memory()
        loadFailed = file?.unread.contains(.usage) ?? false
    }

    /// Adds it at the end, or removes it.
    public func toggleFavorite(id: String) {
        if let index = favorites.firstIndex(of: id) {
            memory.favorites.remove(at: index)
            write(.removeFavorite(id: id))
        } else {
            memory.favorites.append(id)
            write(.addFavorite(id: id))
        }
    }

    public func recordUse(id: String, query: String) {
        let query = fold(query)
        let date = now()
        let use = Entry(score: (memory.uses[id]?.score(at: date) ?? 0) + 1, updated: date)
        memory.uses[id] = use
        guard !query.isEmpty else { return write(.use(id: id, [("", use)])) }
        let pick = Entry(score: (memory.picks[query]?[id]?.score(at: date) ?? 0) + 1, updated: date)
        memory.picks[query, default: [:]][id] = pick
        write(.use(id: id, [("", use), (query, pick)]))
    }

    public func score(id: String) -> Double {
        memory.uses[id]?.score(at: now()) ?? 0
    }

    public func pickScore(id: String, query: String) -> Double {
        memory.picks[fold(query)]?[id]?.score(at: now()) ?? 0
    }

    /// Gives an app without a score a starting one: a single use at `lastUsed`.
    public func seed(id: String, lastUsed: Date) {
        guard memory.uses[id] == nil else { return }
        let entry = Entry(score: 1, updated: min(lastUsed, now()))
        memory.uses[id] = entry
        write(.seed(id: id, entry))
    }

    /// False once seeded. Also false when the stored scores could not be read, because seeding would overwrite them.
    public var needsSeeding: Bool { !loadFailed && memory.uses[Self.seedMark] == nil }

    /// Seeds from last-used dates by ID, on the first call only, so that it never undoes a later `reset`.
    public func seedOnce(_ lastUsed: [String: Date]) {
        guard needsSeeding else { return }
        for (id, date) in lastUsed { seed(id: id, lastUsed: date) }
        seed(id: Self.seedMark, lastUsed: now())
    }

    /// Forgets the app's score and every pick of it. It stays a favorite.
    public func reset(id: String) {
        memory.uses[id] = nil
        for query in memory.picks.keys { memory.picks[query]?[id] = nil }
        write(.reset(id: id))
    }

    /// Waits until everything recorded so far has been written, and tries again what failed. Call it before
    /// quitting.
    public func flush() {
        writes.sync { file?.catchUp(memory) }
    }

    func scores(foldedQuery: String) -> Snapshot {
        Snapshot(uses: memory.uses, picks: memory.picks[foldedQuery] ?? [:], date: now())
    }

    private func write(_ change: UsageFile.Change) {
        guard let file else { return }
        writes.async { [memory] in file.write(change, memory) }
    }
}
