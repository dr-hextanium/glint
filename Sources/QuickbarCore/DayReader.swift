import Foundation

/// Reads one day: `march 3`, `02/02/08`, `next friday`, `thanksgiving 2027`, `end of month`. The text is lowercase,
/// with single spaces and no apostrophes.
struct DayReader {
    let today: Day
    let locale: Locale

    /// A day that may still need a year or a week.
    struct Reading {
        enum Kind {
            case fixed(Day)
            /// Monday is 0.
            case weekday(Int)
            /// Nil in years that do not have it.
            case yearly((Int) -> Day?)
        }

        let kind: Kind
        /// `tomorrow` and `next friday`, which are about now.
        var isRelative = false
        /// `02/02`, which can be a fraction.
        var isNumeric = false
        /// `march` and `next year`, which are only days in `until march`.
        var isPeriod = false
        /// The minute it is, where hours are counted.
        var isNow = false
        /// `end of month`, which is over at midnight.
        var isEnd = false
        /// Which one it has to be, from `sunday jan 3`.
        var expected: Int?

        var fixed: Day? { if case .fixed(let day) = kind { day } else { nil } }
        var isWeekday: Bool { if case .weekday = kind { true } else { false } }

        /// The first such day from `start` on, which counts too.
        func next(from start: Day) -> Day? { find(from: start, step: 1) }
        /// The latest such day up to `start`.
        func last(from start: Day) -> Day? { find(from: start, step: -1) }

        func inYear(_ year: Int) -> Day? {
            switch kind {
            case .fixed(let day): day
            case .weekday: nil
            case .yearly(let find): find(year).flatMap(checked)
            }
        }

        private func checked(_ day: Day) -> Day? { expected == nil || day.weekday == expected ? day : nil }

        /// The day before or after it.
        func shifted(by days: Int) -> Reading? {
            switch kind {
            case .fixed(let day): day.adding(days: days).map { Reading(kind: .fixed($0), isRelative: isRelative) }
            case .weekday(let weekday): Reading(kind: .weekday(Day.modulo(weekday + days, 7)))
            case .yearly(let find): Reading(kind: .yearly { find($0)?.adding(days: days) })
            }
        }

        private func find(from start: Day, step: Int) -> Day? {
            switch kind {
            case .fixed(let day): return day
            case .weekday(let weekday): return start.adding(days: Day.modulo((weekday - start.weekday) * step, 7) * step)
            case .yearly(let find):
                // Up to 8 years, for February 29. The day after December 31 belongs to the year before.
                for offset in -1...8 {
                    guard let day = find(start.year + offset * step) else { continue }
                    if step > 0 ? day >= start : day <= start { return checked(day) }
                }
                return nil
            }
        }
    }

    /// `yearsAhead` is how far in the future a year with two digits can be.
    func read(_ text: some StringProtocol, yearsAhead: Int = 20) -> Reading? {
        var words = Substring(text).split(separator: " ")
        if words.first == "the" { words.removeFirst() }
        guard let first = words.first, words.count <= 7 else { return nil }
        if words.count == 1, first.utf8.first.map({ (48...57).contains($0) }) == true {
            if let year = Self.year(first) { return Day(year, 1, 1).map { Reading(kind: .fixed($0), isPeriod: true) } }
            return numeric(first, yearsAhead: yearsAhead)
        }
        let name = words.joined(separator: " ")
        if let offset = Self.offsets[name] {
            return today.adding(days: offset).map { Reading(kind: .fixed($0), isRelative: true, isNow: name == "now") }
        }
        if words.count > 2, first == "day", let days = ["after": 1, "before": -1][words[1]] {
            guard let day = read(words.dropFirst(2).joined(separator: " ")), !day.isPeriod, !day.isNow, day.expected == nil
            else { return nil }
            return day.shifted(by: days)
        }
        if let weekday = Self.weekdays[first] {
            if words.count == 1 { return Reading(kind: .weekday(weekday)) }
            // `Tue, Feb 2, 2027`, as answers show it. The wrong weekday means that something else is meant.
            guard var rest = read(words.dropFirst().joined(separator: " "), yearsAhead: yearsAhead), !rest.isRelative,
                  !rest.isPeriod, !rest.isWeekday, rest.expected == nil else { return nil }
            if let day = rest.fixed { return day.weekday == weekday ? rest : nil }
            rest.expected = weekday
            return rest
        }
        if words.count == 2, let weekday = Self.weekdays[words[1]], let day = relativeWeekday(first, weekday) { return day }
        // `last month` could be its start or its end.
        if words.count == 2, first == "next", let period = period(words[...], in: today.year) {
            return Reading(kind: .fixed(period.first), isRelative: true, isPeriod: true)
        }
        return edge(words) ?? holiday(words) ?? named(words)
    }

    private func relativeWeekday(_ word: Substring, _ weekday: Int) -> Reading? {
        let ahead = Day.modulo(weekday - today.weekday, 7)
        let days: Int
        switch word {
        case "this": days = ahead
        case "next": days = ahead == 0 ? 7 : ahead
        case "last": days = ahead - 7
        default: return nil
        }
        return today.adding(days: days).map { Reading(kind: .fixed($0), isRelative: true) }
    }

    // MARK: Numbers

    /// `02/02/08`, `02/02`, `2027-03-03`, `02.02.2008`. Which of day and month is first depends on the locale, unless
    /// only one order exists. With points the day is always first.
    private func numeric(_ word: Substring, yearsAhead: Int) -> Reading? {
        guard word.utf8.count <= 10, let separator = word.first(where: { "/-.".contains($0) }) else { return nil }
        let texts = word.split(separator: separator, omittingEmptySubsequences: false)
        let parts = texts.compactMap { part in part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil }
        let sizes = texts.map(\.utf8.count)
        guard parts.count == texts.count else { return nil }
        if parts.count == 2 {
            guard separator == "/", sizes.allSatisfy({ $0 <= 2 }) else { return nil }
            // A leap year, for 2/29.
            guard let date = monthAndDay(parts[0], parts[1], in: 2000, separator) else { return nil }
            return Reading(kind: .yearly { Day($0, date.month, date.day) }, isNumeric: true)
        }
        guard parts.count == 3, sizes[1] <= 2 else { return nil }
        if sizes[0] == 4 {
            guard separator != ".", sizes[2] <= 2 else { return nil }
            return Day(parts[0], parts[1], parts[2]).map { Reading(kind: .fixed($0)) }
        }
        guard sizes[0] <= 2, sizes[2] == 2 || sizes[2] == 4 else { return nil }
        let latest = today.year + yearsAhead
        let year = sizes[2] == 4 ? parts[2] : latest - Day.modulo(latest - parts[2], 100)
        return monthAndDay(parts[0], parts[1], in: year, separator).map { Reading(kind: .fixed($0)) }
    }

    private func monthAndDay(_ a: Int, _ b: Int, in year: Int, _ separator: Character) -> Day? {
        let (monthFirst, dayFirst) = (Day(year, a, b), Day(year, b, a))
        if separator == "." { return dayFirst }
        guard let monthFirst, let dayFirst else { return monthFirst ?? dayFirst }
        return a == b || Self.hasMonthFirst(locale) ? monthFirst : dayFirst
    }

    private static func hasMonthFirst(_ locale: Locale) -> Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "Md", options: 0, locale: locale) ?? "d/M"
        return (format.firstIndex(of: "M") ?? format.endIndex) < (format.firstIndex(of: "d") ?? format.endIndex)
    }

    // MARK: Names

    /// `march 3`, `mar. 3rd, 2027`, `3rd of march 2027`, `march 2027`, `march`.
    private func named(_ words: [Substring]) -> Reading? {
        var words = words
        // `march 3, 2027`
        for index in words.indices.dropLast() where words[index].last == "," { words[index].removeLast() }
        // `march the 3rd`
        if words.count > 2, words[1] == "the" { words.remove(at: 1) }
        if let month = Self.month(words[0]) {
            guard words.count > 1 else { return Reading(kind: .yearly { Day($0, month, 1) }, isPeriod: true) }
            if words.count == 2, let year = Self.year(words[1]) {
                return Day(year, month, 1).map { Reading(kind: .fixed($0), isPeriod: true) }
            }
            return Self.dayNumber(words[1]).flatMap { dated(month, $0, words.dropFirst(2)) }
        }
        guard words.count > 1, let day = Self.dayNumber(words[0]) else { return nil }
        let rest = words.dropFirst(words[1] == "of" ? 2 : 1)
        return rest.first.flatMap(Self.month).flatMap { dated($0, day, rest.dropFirst()) }
    }

    private func dated(_ month: Int, _ day: Int, _ rest: ArraySlice<Substring>) -> Reading? {
        guard let word = rest.first else {
            return Day(2000, month, day).map { _ in Reading(kind: .yearly { Day($0, month, day) }) }
        }
        guard rest.count == 1, let year = Self.year(word) else { return nil }
        return Day(year, month, day).map { Reading(kind: .fixed($0)) }
    }

    /// `christmas`, `easter 2027`
    private func holiday(_ words: [Substring]) -> Reading? {
        if let find = Self.holidays[words.joined(separator: " ")] { return Reading(kind: .yearly(find)) }
        // The next one after today, and the latest before it.
        if words.count > 1, let step = ["next": 1, "last": -1][words[0]],
           let find = Self.holidays[words.dropFirst().joined(separator: " ")], let start = today.adding(days: step) {
            let reading = Reading(kind: .yearly(find))
            return (step > 0 ? reading.next(from: start) : reading.last(from: start))
                .map { Reading(kind: .fixed($0), isRelative: true) }
        }
        if words.count > 2, words.last == "year", let offset = ["this": 0, "next": 1, "last": -1][words[words.count - 2]],
           let find = Self.holidays[words.dropLast(2).joined(separator: " ")] {
            return find(today.year + offset).map { Reading(kind: .fixed($0)) }
        }
        guard words.count > 1, let year = words.last.flatMap(Self.year),
              let find = Self.holidays[words.dropLast().joined(separator: " ")] else { return nil }
        return find(year).map { Reading(kind: .fixed($0)) }
    }

    /// `end of month`, `start of next year`, `end of february`
    private func edge(_ words: [Substring]) -> Reading? {
        guard words.count > 2, words[1] == "of", let isEnd = ["end": true, "start": false, "beginning": false][words[0]]
        else { return nil }
        let rest = words[2...]
        guard let now = period(rest, in: today.year) else { return nil }
        if now.isYearly {
            let month = now.first.month
            return Reading(kind: .yearly { Day($0, month, isEnd ? Day.length(ofMonth: month, in: $0) : 1) }, isEnd: isEnd)
        }
        return Reading(kind: .fixed(isEnd ? now.last : now.first), isRelative: true, isEnd: isEnd)
    }

    /// The first and last day of `month`, `the next year`, `2028`, `february 2028`. `february` is in `year`.
    func period(_ words: ArraySlice<Substring>, in year: Int) -> (first: Day, last: Day, isYearly: Bool)? {
        var words = words
        var offset = 0
        if words.first == "the" { words.removeFirst() }
        if words.count == 2, let shift = ["this": 0, "next": 1, "last": -1][words[words.startIndex]] {
            offset = shift
            words.removeFirst()
            guard words.first == "month" || words.first == "year" else { return nil }
        }
        guard let word = words.first else { return nil }
        func month(_ month: Int, _ year: Int, isYearly: Bool = false) -> (first: Day, last: Day, isYearly: Bool)? {
            guard let first = Day(year, month, 1), let last = Day(year, month, Day.length(ofMonth: month, in: year))
            else { return nil }
            return (first, last, isYearly)
        }
        if words.count == 2 {
            guard let number = Self.month(word), let year = words.last.flatMap(Self.year) else { return nil }
            return month(number, year)
        }
        guard words.count == 1 else { return nil }
        if word == "month" {
            guard let day = Day(today.year, today.month, 1)?.adding(months: offset) else { return nil }
            return month(day.month, day.year)
        }
        if let year = word == "year" ? today.year + offset : Self.year(word) {
            guard let first = Day(year, 1, 1), let last = Day(year, 12, 31) else { return nil }
            return (first, last, false)
        }
        return Self.month(word).flatMap { month($0, year, isYearly: true) }
    }

    static func year(_ word: Substring) -> Int? {
        word.utf8.count == 4 && word.utf8.allSatisfy { (48...57).contains($0) } ? Int(word) : nil
    }

    /// `3`, `3rd`, `third`
    private static func dayNumber(_ word: Substring) -> Int? {
        if let number = ordinals[word] { return number }
        let digits = word.prefix { ("0"..."9").contains($0) }
        let ending = word[digits.endIndex...]
        return (1...2).contains(digits.count) && ["", "st", "nd", "rd", "th"].contains(ending) ? Int(digits) : nil
    }

    private static let ordinals: [Substring: Int] = {
        let names = ("first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth "
            + "fifteenth sixteenth seventeenth eighteenth nineteenth twentieth").split(separator: " ")
        var result: [Substring: Int] = ["thirtieth": 30, "thirty-first": 31]
        for (index, name) in names.enumerated() {
            result[name] = index + 1
            if index < 9 { result["twenty-\(name)"] = index + 21 }
        }
        return result
    }()

    private static func month(_ word: Substring) -> Int? { months[word.last == "." ? word.dropLast() : word] }

    private static let months: [Substring: Int] = {
        var result: [Substring: Int] = ["sept": 9]
        for (index, name) in ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                              "october", "november", "december"].enumerated() {
            result[name[...]] = index + 1
            result[name.prefix(3)] = index + 1
        }
        return result
    }()

    /// With a comma too, from `Tue, Feb 2, 2027`.
    private static let weekdays: [Substring: Int] = {
        var result: [Substring: Int] = ["tues": 1, "thur": 3, "thurs": 3]
        for (index, name) in ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"].enumerated() {
            for text in [name[...], name.prefix(3)] {
                result[text] = index
                result[text + ","] = index
            }
        }
        return result
    }()

    private static let offsets = [
        "today": 0, "now": 0, "tomorrow": 1, "yesterday": -1, "day after tomorrow": 2, "day before yesterday": -2,
    ]

    private static let holidays: [String: @Sendable (Int) -> Day?] = {
        var result: [String: @Sendable (Int) -> Day?] = [:]
        for (names, month, day) in [
            ("christmas,christmas day", 12, 25), ("christmas eve", 12, 24), ("halloween", 10, 31),
            ("new year,new years,new years day", 1, 1), ("new years eve", 12, 31), ("valentines day", 2, 14),
            ("boxing day", 12, 26), ("st patricks day,st. patricks day,saint patricks day", 3, 17),
            ("juneteenth", 6, 19), ("veterans day", 11, 11), ("independence day", 7, 4),
        ] {
            for name in names.split(separator: ",") { result[String(name)] = { Day($0, month, day) } }
        }
        // The nth weekday of a month, counted from its end when negative.
        for (names, month, weekday, count) in [
            ("martin luther king day,martin luther king jr day,mlk day", 1, 0, 3), ("memorial day", 5, 0, -1),
            ("labor day", 9, 0, 1), ("mothers day", 5, 6, 2), ("fathers day", 6, 6, 3), ("thanksgiving,thanksgiving day", 11, 3, 4),
        ] {
            for name in names.split(separator: ",") {
                result[String(name)] = { Self.day(count, weekday, in: month, $0) }
            }
        }
        result["black friday"] = { Self.day(4, 3, in: 11, $0)?.adding(days: 1) }
        result["easter"] = easter
        result["easter sunday"] = easter
        return result
    }()

    private static func day(_ count: Int, _ weekday: Int, in month: Int, _ year: Int) -> Day? {
        if count > 0 {
            guard let first = Day(year, month, 1) else { return nil }
            return first.adding(days: Day.modulo(weekday - first.weekday, 7) + 7 * (count - 1))
        }
        guard let last = Day(year, month, Day.length(ofMonth: month, in: year)) else { return nil }
        return last.adding(days: -Day.modulo(last.weekday - weekday, 7) + 7 * (count + 1))
    }

    /// Western Easter, with the method of Meeus, Jones and Butcher.
    @Sendable private static func easter(_ year: Int) -> Day? {
        let golden = year % 19, century = year / 100, rest = year % 100
        let moon = (19 * golden + century - century / 4 - (century - (century + 8) / 25 + 1) / 3 + 15) % 30
        let sunday = (32 + 2 * (century % 4) + 2 * (rest / 4) - moon - rest % 4) % 7
        let late = (golden + 11 * moon + 22 * sunday) / 451
        let total = moon + sunday - 7 * late + 114
        return Day(year, total / 31, total % 31 + 1)
    }

    /// Whether any word could belong to a question about days. Everything else is given up on right away.
    static func mentionsDay(_ words: [Substring]) -> Bool {
        words.contains { word in
            if let first = word.utf8.first, (48...57).contains(first) {
                return word.contains { "/-.".contains($0) } || DateSpan.names.contains(word.drop { $0.isNumber }.prefix { !$0.isNumber })
            }
            return vocabulary.contains(word.last == "," || word.last == "." ? word.dropLast() : word)
        }
    }

    private static let vocabulary: Set<Substring> = {
        var result = Set(months.keys).union(weekdays.keys).union(DateSpan.names)
        for name in Array(offsets.keys) + Array(holidays.keys) { result.formUnion(name.split(separator: " ")) }
        return result.union(["date", "age", "born", "until", "till", "since"])
    }()
}
