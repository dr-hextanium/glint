import Foundation

public struct Emoji: Codable, Sendable {
    public let symbol: String
    public let name: String
    public let keywords: [String]

    public init(symbol: String, name: String, keywords: [String]) {
        self.symbol = symbol
        self.name = name
        self.keywords = keywords
    }

    /// Under which its use and pin are kept. The prefix tells it from an app's path.
    public var usageID: String { "emoji:\(symbol)" }
}

/// All emoji, prepared for searching. Making one takes a while, so not on the main thread.
public final class EmojiIndex: Sendable {
    private struct Entry: Sendable {
        let emoji: Emoji
        let id: String
        let name: SearchKey
        let keywords: [SearchKey]

        /// How well the query fits, or nil. A name goes before a keyword. Only names are searched for
        /// initials and scattered letters, which come last.
        func fit(_ query: [Unicode.Scalar]) -> Int? {
            let inName = match(folded: query, name)
            if let inName, inName >= .wordStart { return 20 + inName.rawValue }
            let inKeyword = keywords.lazy.compactMap { match(folded: query, $0) }.max()
            if let inKeyword, inKeyword >= .wordStart { return 10 + inKeyword.rawValue }
            return inName?.rawValue
        }
    }

    private struct File: Decodable {
        let emoji: [Emoji]
    }

    private let entries: [Entry]

    /// In the order they are listed.
    public init(_ emoji: [Emoji]) {
        entries = emoji.map {
            Entry(emoji: $0, id: $0.usageID, name: SearchKey($0.name), keywords: $0.keywords.map(SearchKey.init))
        }
    }

    /// Reads the emoji that come with Quickbar. Written by Scripts/make-emoji.py.
    public static func load() throws -> EmojiIndex {
        guard let url = Bundle.module.url(forResource: "emoji", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return EmojiIndex(try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).emoji)
    }

    public var emoji: [Emoji] { entries.map(\.emoji) }

    public func search(_ q: String, usage: UsageStore) -> [Emoji] {
        places(q, usage: usage).map { entries[$0].emoji }
    }

    /// Where in `emoji` the finds are, best first. Without a query all of them: the pinned, then the most used, then the rest.
    /// `q` comes without the colon, which the store has in front of the queries it learned.
    public func places(_ q: String, usage: UsageStore) -> [Int] {
        let folded = fold(q)
        let query = Array(folded.unicodeScalars)
        guard !query.isEmpty else { return byUse(usage) }
        let scores = usage.scores(foldedQuery: ":" + folded)
        var found: [(index: Int, pick: Double, fit: Int, score: Double)] = []
        for (index, entry) in entries.enumerated() {
            guard let fit = entry.fit(query) else { continue }
            found.append((index, scores.pick(entry.id), fit, scores.score(entry.id)))
        }
        // Scattered letters help with a typo or a shorthand. Beside whole words they are only noise.
        if found.contains(where: { $0.fit >= 10 }) {
            found.removeAll { $0.fit == MatchTier.subsequence.rawValue && $0.pick == 0 }
        }
        found.sort { a, b in
            if a.pick != b.pick { return a.pick > b.pick }
            if a.fit != b.fit { return a.fit > b.fit }
            if a.score != b.score { return a.score > b.score }
            return a.index < b.index
        }
        return found.map(\.index)
    }

    private func byUse(_ usage: UsageStore) -> [Int] {
        let scores = usage.scores(foldedQuery: "")
        let pins = Dictionary(uniqueKeysWithValues: usage.favorites.enumerated().map { ($1, $0) })
        var pinned: [(place: Int, index: Int)] = []
        var used: [(score: Double, index: Int)] = []
        // Most were never used, so they need no sorting.
        var rest: [Int] = []
        for (index, entry) in entries.enumerated() {
            let score = scores.score(entry.id)
            if let place = pins[entry.id] {
                pinned.append((place, index))
            } else if score > 0 {
                used.append((score, index))
            } else {
                rest.append(index)
            }
        }
        pinned.sort { $0.place < $1.place }
        used.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return pinned.map(\.index) + used.map(\.index) + rest
    }
}
