import Foundation

/// A length of time as typed: `3 weeks`, `1 year, 2 months and 3 days`, `an hour`, `10 business days`.
struct DateSpan {
    private(set) var months = 0
    private(set) var days = 0
    private(set) var workdays = 0
    private(set) var minutes = 0
    /// `0 minutes` has it too.
    private(set) var hasTime = false
    private(set) var hasDays = false

    private enum Unit { case month, day, minute }

    /// How many of the smaller ones it has. The rank makes sure that the largest comes first, and each only once.
    private static let units: [Substring: (rank: Int, unit: Unit, size: Int)] = {
        var result: [Substring: (rank: Int, unit: Unit, size: Int)] = [:]
        let rows: [(String, Unit, Int)] = [
            ("decade decades", .month, 120), ("year years yr yrs y", .month, 12),
            ("quarter quarters qtr qtrs", .month, 3), ("month months mo mos mth mths", .month, 1),
            ("fortnight fortnights", .day, 14), ("week weeks wk wks w", .day, 7), ("day days d", .day, 1),
            ("hour hours hr hrs h", .minute, 60), ("minute minutes min mins", .minute, 1),
        ]
        for (rank, row) in rows.enumerated() {
            for name in row.0.split(separator: " ") { result[name] = (rank, row.1, row.2) }
        }
        return result
    }()

    private static let counts: [Substring: Int] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
    ]

    static let names: Set<Substring> = Set(units.keys).union(["workday", "workdays", "weekday", "weekdays"])

    /// `6.904 days ago` as `6904 days ago` where points group digits. Nil when nothing changes. Days are whole,
    /// so it cannot be a decimal there, unlike in `1.234 hours`.
    static func ungrouped(_ input: String, locale: Locale) -> String? {
        guard input.contains("."), locale.groupingSeparator == ".", NumberText(locale: locale).isAmbiguous(input)
        else { return nil }
        // Building the expression is slow.
        guard input.lowercased().split(whereSeparator: \.isWhitespace)
            .contains(where: { Self.names.contains($0) || $0 == "business" || $0 == "working" }) else { return nil }
        let names = units.filter { $0.value.unit != .minute }.keys.joined(separator: "|")
        let number = "(?<![0-9.,])[1-9][0-9]{0,2}(\\.[0-9]{3})+(?=\\s+(\(names)|business|working|workdays?|weekdays?)\\b)"
        guard let range = input.range(of: number, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return input.replacingCharacters(in: range, with: input[range].filter(\.isNumber))
    }

    init?(_ text: String) {
        // `2w3d`
        var spaced = ""
        for character in text {
            if character.isNumber, spaced.last?.isLetter == true { spaced += " " }
            spaced.append(character)
        }
        var words = spaced.split(separator: " ")
        if let last = words.last, ["workdays", "workday", "weekdays", "weekday"].contains(last)
            || words.count == 3 && ["business", "working"].contains(words[1]) && ["day", "days"].contains(last) {
            guard words.count == (last.count > 4 ? 2 : 3), let count = Self.count(words[0]), count.isInteger
            else { return nil }
            (workdays, hasDays) = (Int(count.numerator), true)
            return
        }
        guard !words.isEmpty else { return nil }
        var total = ExactNumber.zero
        var rank = -1
        while !words.isEmpty {
            if words[0] == "and" {
                guard rank >= 0 else { return nil }
                words.removeFirst()
            }
            guard var word = words.first else { return nil }
            words.removeFirst()
            let count: ExactNumber
            var name: Substring
            if word == "half" {
                if let article = words.first, ["a", "an"].contains(article) { words.removeFirst() }
                guard let half = ExactNumber(1, over: 2), let next = words.first, Self.units[next]?.size == 60
                else { return nil }
                (count, name) = (half, next)
                words.removeFirst()
            } else {
                // `3d`
                let digits = word.prefix { !$0.isLetter }
                name = digits.isEmpty ? "" : word[digits.endIndex...]
                if !name.isEmpty { word = digits }
                guard let number = Self.count(word) else { return nil }
                count = number
                if name.isEmpty {
                    guard let next = words.first else { return nil }
                    name = next
                    words.removeFirst()
                }
            }
            if name.last == ",", !words.isEmpty { name.removeLast() }
            guard let (newRank, unit, size) = Self.units[name], newRank > rank else { return nil }
            rank = newRank
            if unit == .minute {
                guard let part = count.times(ExactNumber(Int128(size))), let sum = total.plus(part) else { return nil }
                total = sum
                hasTime = true
            } else {
                guard count.isInteger else { return nil }
                if unit == .month { months += Int(count.numerator) * size } else { days += Int(count.numerator) * size }
                hasDays = true
            }
        }
        guard total.isInteger, total.numerator <= 60 * 24 * 366 else { return nil }
        minutes = Int(total.numerator)
    }

    private static func count(_ word: Substring) -> ExactNumber? {
        if let count = counts[word] { return ExactNumber(Int128(count)) }
        guard word.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 44 }) else { return nil }
        var digits = String(word)
        if word.contains(",") {
            // `1,234`, as answers show it
            let groups = word.split(separator: ",", omittingEmptySubsequences: false)
            guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.utf8.count == 3 })
            else { return nil }
            digits = groups.joined()
        }
        return ExactNumber(text: digits).flatMap { $0.double <= 600_000 ? $0 : nil }
    }
}
