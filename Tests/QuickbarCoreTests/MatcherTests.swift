import Foundation
import Testing
@testable import QuickbarCore

@Suite struct MatcherTests {
    @Test(arguments: [
        ("dis", "Discord", MatchTier.prefix),
        ("code", "Visual Studio Code", .wordStart),
        ("studio code", "Visual Studio Code", .wordStart),
        ("vsc", "Visual Studio Code", .initials),
        ("vs", "Visual Studio Code", .initials),
        ("dsc", "Discord", .subsequence),
        ("cafe", "Café", .exact),
        ("CAFÉ", "cafe", .exact),
        ("plane", "X-Plane", .wordStart),
        ("  discord ", "Discord", .exact),
        // WhatsApp ships with an invisible left-to-right mark in front of its name.
        ("whatsapp", "\u{200E}WhatsApp", .exact),
        // File names can arrive decomposed.
        ("\u{D55C}", "\u{1112}\u{1161}\u{11AB}", .exact),
    ])
    func tiers(query: String, name: String, expected: MatchTier) {
        #expect(match(query, SearchKey(name)) == expected)
    }

    @Test(arguments: [
        ("xyz", "Discord"), ("discords", "Discord"), ("csd", "Discord"),
        ("", "Discord"), ("   ", "Discord"), ("a", ""), ("", ""),
        // Shares UTF-8 bytes with the name, but no characters.
        ("\u{4E2D}", "\u{4E00}\u{5E2D}\u{4E2E}"),
    ])
    func noMatch(query: String, name: String) {
        #expect(match(query, SearchKey(name)) == nil)
    }

    @Test func tierOrder() {
        #expect([MatchTier.exact, .initials, .subsequence, .prefix, .wordStart].sorted()
            == [.subsequence, .initials, .wordStart, .prefix, .exact])
    }

    @Test func foldForSearchAgreesWithFold() {
        let ascii = String(String.UnicodeScalarView((0..<128).compactMap(Unicode.Scalar.init)))
        let samples = [
            "", "a" + ascii + "a", "Café MENU", "Cafe\u{301} x", "e\u{200D}\u{301}", "\u{301}a", "É", "aÉb", "STRASSE Straße",
            "ＡＢＣ wide", "Ελλάς ΣΑΣ", "İstanbul", "Привет МИР", "한국어 テスト ガ", "👩‍👩‍👧 family", "\u{200E}WhatsApp",
            "a\r\nB\r\u{301}", "\u{A0}x\u{A0}y", "o\u{302}\u{301}O\u{308}",
        ]
        for text in samples {
            // Letters outside, because only `fold` trims.
            #expect(foldForSearch("a\(text)a") == Array(fold("a\(text)a").utf8), "\(text)")
        }
    }

    @Test func containsFindsEveryPlace() {
        let text = (0..<200).map { UInt8($0) }
        for length in [1, 2, 31, 32, 33, 64, 200] {
            for start in 0...(200 - length) {
                let part = Array(text[start..<start + length])
                #expect(contains(text, part))
                #expect(!contains(text, part + [255]))
                // The first and last byte fit, what is between them does not.
                if length > 2 {
                    var other = part
                    other[1] = 255
                    #expect(!contains(text, other))
                }
            }
        }
        #expect(contains(text, []))
        #expect(contains([], []))
        #expect(!contains([], [1]))
        #expect(!contains([1], [1, 1]))
    }
}
