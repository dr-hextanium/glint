import Foundation

/// How well a query fits a name, worst to best.
public enum MatchTier: Int, Comparable, Sendable {
    case subsequence, initials, wordStart, prefix, exact

    public static func < (a: MatchTier, b: MatchTier) -> Bool { a.rawValue < b.rawValue }
}

/// A name prepared for matching. Build it once when the item is indexed, not per keystroke.
public struct SearchKey: Sendable {
    let folded: String
    let scalars: [Unicode.Scalar]
    /// Where each word begins in `scalars`.
    let wordStarts: [Int]
    let initials: [Unicode.Scalar]

    public init(_ name: String) {
        folded = fold(name)
        scalars = Array(folded.unicodeScalars)
        var starts: [Int] = []
        var insideWord = false
        for (index, scalar) in scalars.enumerated() {
            let isWord = CharacterSet.alphanumerics.contains(scalar)
            if isWord && !insideWord { starts.append(index) }
            insideWord = isWord
        }
        wordStarts = starts
        initials = starts.map { [scalars] in scalars[$0] }
    }
}

func foldedWords(_ text: String) -> [String] {
    fold(text).components(separatedBy: .alphanumerics.inverted).filter { !$0.isEmpty }
}

/// Drops case, accents, width, outer spaces and invisible marks (WhatsApp's name starts with one),
/// so names and queries compare scalar by scalar.
func fold(_ text: String) -> String {
    foldUntrimmed(text).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func foldUntrimmed(_ text: String) -> String {
    var visible = String.UnicodeScalarView()
    visible.append(contentsOf: text.unicodeScalars.lazy.filter { $0.properties.generalCategory != .format })
    return String(visible)
        .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        .precomposedStringWithCanonicalMapping
}

/// Long text prepared for `contains`: `fold` in UTF-8, but with its outer spaces. Much faster than `fold`
/// for text that is mostly ASCII.
func foldForSearch(_ text: String) -> [UInt8] {
    var text = text
    return text.withUTF8 { bytes in
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte < 0x80 {
                result.append(byte &- 0x41 < 26 ? byte | 0x20 : byte)
                index += 1
                continue
            }
            // An accent can be a character of its own, which belongs to the letter before it.
            let hasBase = index > 0 && bytes[index - 1] < 0x80
            if hasBase { result.removeLast() }
            var end = index
            while end < bytes.count, bytes[end] >= 0x80 { end += 1 }
            let run = bytes[(hasBase ? index - 1 : index)..<end]
            result.append(contentsOf: foldUntrimmed(String(decoding: run, as: UTF8.self)).utf8)
            index = end
        }
        return result
    }
}

/// Whether `query` is somewhere in `text`. Several times as fast as `memmem`, which is too slow for a whole
/// clipboard history per keystroke: it looks at 8 places at once for the query's first and last byte.
func contains(_ text: [UInt8], _ query: [UInt8]) -> Bool {
    guard let first = query.first, let last = query.last else { return true }
    guard text.count >= query.count else { return false }
    return text.withUnsafeBytes { text in
        query.withUnsafeBytes { query in
            guard let start = text.baseAddress, let queryStart = query.baseAddress else { return false }
            let places = text.count - query.count + 1
            let ones: UInt64 = 0x0101_0101_0101_0101
            let (firsts, lasts) = (ones &* UInt64(first), ones &* UInt64(last))
            var place = 0
            while place + 8 <= places {
                let starts = text.loadUnaligned(fromByteOffset: place, as: UInt64.self)
                let ends = text.loadUnaligned(fromByteOffset: place + query.count - 1, as: UInt64.self)
                // A byte is zero where both fit. The next line sets the top bit of each zero byte, and
                // sometimes of a byte after one, which the comparison then rejects.
                let differences = (starts ^ firsts) | (ends ^ lasts)
                var candidates = (differences &- ones) & ~differences & (ones << 7)
                while candidates != 0 {
                    let candidate = place + candidates.trailingZeroBitCount / 8
                    if memcmp(start + candidate, queryStart, query.count) == 0 { return true }
                    candidates &= candidates - 1
                }
                place += 8
            }
            while place < places {
                if memcmp(start + place, queryStart, query.count) == 0 { return true }
                place += 1
            }
            return false
        }
    }
}

/// The best tier at which `query` fits, or nil. An empty query matches nothing.
public func match(_ query: String, _ key: SearchKey) -> MatchTier? {
    match(folded: Array(fold(query).unicodeScalars), key)
}

func match(folded query: [Unicode.Scalar], _ key: SearchKey) -> MatchTier? {
    guard !query.isEmpty, query.count <= key.scalars.count else { return nil }
    if key.scalars.starts(with: query) {
        return query.count == key.scalars.count ? .exact : .prefix
    }
    if key.wordStarts.contains(where: { key.scalars[$0...].starts(with: query) }) { return .wordStart }
    if key.initials.starts(with: query) { return .initials }

    var matched = 0
    for scalar in key.scalars where scalar == query[matched] {
        matched += 1
        if matched == query.count { return .subsequence }
    }
    return nil
}

/// The items that match, best first: picks for this exact query, then tier, then the lower rank, then use, then
/// name. Reads only memory.
public func ranked<T>(
    _ items: [T], query: String, key: (T) -> SearchKey, id: (T) -> String, usage: UsageStore,
    rank: (T) -> Int = { _ in 0 }
) -> [T] {
    let foldedQuery = fold(query)
    let scalars = Array(foldedQuery.unicodeScalars)
    guard !scalars.isEmpty else { return [] }

    let scores = usage.scores(foldedQuery: foldedQuery)
    var matches: [Match] = []
    for (index, item) in items.enumerated() {
        guard let tier = match(folded: scalars, key(item)) else { continue }
        let id = id(item)
        matches.append(Match(
            index: index, tier: tier, rank: rank(item), pick: scores.pick(id), score: scores.score(id)))
    }
    matches.sort { a, b in
        if a.pick != b.pick { return a.pick > b.pick }
        if a.tier != b.tier { return a.tier > b.tier }
        if a.rank != b.rank { return a.rank < b.rank }
        if a.score != b.score { return a.score > b.score }
        let (first, second) = (items[a.index], items[b.index])
        let (firstName, secondName) = (key(first).folded, key(second).folded)
        return firstName != secondName ? firstName < secondName : id(first) < id(second)
    }
    return matches.map { items[$0.index] }
}

/// Plain numbers only: sorting strings and items around is what made ranking slow.
private struct Match {
    let index: Int
    let tier: MatchTier
    let rank: Int
    let pick: Double
    let score: Double
}
