import Foundation
import Testing
@testable import QuickbarCore

@Suite struct EmojiIndexTests {
    /// The bundled data.
    private static let all = Result { try EmojiIndex.load() }
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })

    private func search(_ query: String) throws -> [String] {
        try Self.all.get().search(query, usage: usage).map(\.symbol)
    }

    @Test func nameComesBeforeKeyword() throws {
        let found = try search("fire")
        #expect(found.first == "🔥")
        #expect(found.contains("🚒"))
        let index = EmojiIndex([
            Emoji(symbol: "a", name: "flame", keywords: ["fire"]),
            Emoji(symbol: "b", name: "forest fire", keywords: []),
            // Its letters are there, which only counts when nothing else fits.
            Emoji(symbol: "c", name: "first quarter moon", keywords: []),
            Emoji(symbol: "d", name: "fire", keywords: []),
        ])
        #expect(index.search("fire", usage: usage).map(\.symbol) == ["d", "b", "a"])
    }

    @Test func caseAccentsAndSpacesDoNotMatter() throws {
        #expect(try search(" FIRÉ ") == search("fire"))
    }

    @Test func keywordAloneFinds() throws {
        #expect(try search("lol").contains("😂"))
        #expect(try search("germ").contains("🇩🇪"))
    }

    @Test func nothingFitsNonsense() throws {
        #expect(try search("zzzz").isEmpty)
        #expect(EmojiIndex([]).search("", usage: usage).isEmpty)
    }

    @Test func emptyQueryListsPinnedThenMostUsed() throws {
        let everything = try search("")
        #expect(everything.count > 1800)
        #expect(everything.first == "😀")

        usage.recordUse(id: "emoji:🚒", query: ":")
        for _ in 0..<2 { usage.recordUse(id: "emoji:🔥", query: ":fire") }
        usage.toggleFavorite(id: "emoji:🐙")
        usage.toggleFavorite(id: "emoji:🐈")
        // An app's use counts for nothing here.
        usage.recordUse(id: "🍎", query: "")
        let sorted = try search("")
        #expect(Array(sorted.prefix(5)) == ["🐙", "🐈", "🔥", "🚒", "😀"])
        #expect(Set(sorted) == Set(everything))
        #expect(sorted.count == everything.count)
    }

    @Test func aPickForTheQueryComesFirst() throws {
        usage.recordUse(id: "emoji:🚒", query: ":fire")
        for _ in 0..<2 { usage.recordUse(id: "emoji:🔥", query: ":hot") }
        #expect(try search("fire").first == "🚒")
        #expect(try search("fir").first == "🔥")
    }

    @Test func dataHasNoSkinTonesAndNoDoubles() throws {
        let everything = try search("")
        #expect(Set(everything).count == everything.count)
        #expect(!everything.contains { $0.unicodeScalars.contains { (0x1F3FB...0x1F3FF).contains($0.value) } })
        // Fully qualified: with the selector that makes it colorful.
        #expect(everything.contains("❤\u{FE0F}"))
        #expect(!everything.contains("❤"))
    }

    @Test func scatteredLettersCountOnlyAlone() throws {
        let cats = try search("cat")
        #expect(cats.contains("🐈") && cats.contains("😹"))
        #expect(!cats.contains("👉") && !cats.contains("🖤"))
        // In the name of the first only, as scattered letters.
        #expect(try search("grnfce").contains("😀"))
    }
}
