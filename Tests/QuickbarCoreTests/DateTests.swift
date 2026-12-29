import Foundation
import Testing
@testable import QuickbarCore

private let boston = TimeZone(identifier: "America/New_York")!

/// Noon in Boston on Monday, December 28, 2026, unless told otherwise.
private func makeCalculator(
    now: String = "2026-12-28T17:00:00Z", zone: TimeZone = boston, region: String = "en_US",
    in directory: TemporaryDirectory
) throws -> Calculator {
    let store = RateStore(cache: directory.url.appendingPathComponent("rates.json"), fetch: { Data() })
    let date = try #require(ISO8601DateFormatter().date(from: now))
    return Calculator(rates: store, now: { date }, timeZone: zone, locale: Locale(identifier: region))
}

struct DateTests {
    @Test(arguments: [false, true])
    func answersEveryFixtureRow(usesRPN: Bool) throws {
        let directory = try TemporaryDirectory()
        let calculator = try makeCalculator(in: directory)
        calculator.usesRPN = usesRPN
        let url = try #require(Bundle.module.url(forResource: "Fixtures/dates.tsv", withExtension: nil))
        var group = "", count = 0
        for line in String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("# ") {
                group = String(line.dropFirst(2))
                continue
            }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            try #require(fields.count == 3, "\(line)")
            count += 1
            let shown = calculator.answer(fields[0])?.display ?? "nil"
            #expect(shown == fields[1], "\(group): \(fields[0])")
        }
        #expect(count >= 450)
    }

    /// Input, region, answer, how it was read, note.
    @Test(arguments: [
        ("02/02/08 - today", "en_US", "18 years 10 months 3 weeks 5 days", "Feb 2, 2008 to Dec 28, 2026", "6,904 days"),
        ("days until 02/02", "en_US", "36 days", "days until Tue, Feb 2, 2027", nil),
        ("days until 02/03", "en_US", "37 days", "days until Wed, Feb 3, 2027", nil),
        ("days until 02/03", "en_GB", "64 days", "days until Tue, 2 Mar 2027", nil),
        ("days until 02/03", "de_DE", "64 days", "days until Di. 2. März 2027", nil),
        ("days until 25/12/2027", "en_US", "362 days", "days until Sat, Dec 25, 2027", nil),
        ("days until 12/25/2027", "de_DE", "362 days", "days until Sa. 25. Dez. 2027", nil),
        ("02.03.2027", "en_US", "Tue, Mar 2, 2027", "day of Mar 2, 2027", "in 64 days"),
        ("02/02/2008", "en_US", "Sat, Feb 2, 2008", "day of Feb 2, 2008", "6,904 days ago"),
        ("yesterday - today", "en_US", "1 day", "Dec 27, 2026 to Dec 28, 2026", nil),
        ("until jan 4", "en_US", "1 week", "time until Mon, Jan 4, 2027", "7 days"),
        ("until 11am", "en_US", "23 hours", "time until 11:00 AM", "tomorrow"),
        ("hours between march 14 2027 and march 15 2027", "en_US", "23 hours", "Mar 14, 2027 to Mar 15, 2027",
         "the clocks change"),
        ("age 02/02/2008", "en_US", "18 years 10 months 3 weeks 5 days", "age, born Feb 2, 2008", "turns 19 in 36 days"),
        ("workdays until friday", "en_US", "4 business days", "business days until Fri, Jan 1, 2027", "without holidays"),
        ("jan 31 + 1 month", "en_US", "Sun, Feb 28, 2027", "Jan 31, 2027 + 1 month", "last day of the month"),
        ("jan 31 + 1 month 3 days", "en_US", "Wed, Mar 3, 2027", "Jan 31, 2027 + 1 month 3 days", "from Feb 28, 2027"),
        ("today + 10 business days", "en_US", "Mon, Jan 11, 2027", "Dec 28, 2026 + 10 business days", "without holidays"),
        ("time in hawaii + 3 hours", "en_US", "10:00 AM", "time in Hawaii + 3 hours", nil),
        ("time in hawaii + 20 hours", "en_US", "3:00 AM", "time in Hawaii + 20 hours", "next day"),
        ("time in tokyo + 40 hours", "en_US", "6:00 PM", "time in Tokyo + 40 hours", "Dec 30, 2026"),
        ("3 hours from now in tokyo", "en_US", "5:00 AM", "time in Tokyo + 3 hours", "next day"),
        ("week number", "en_US", "Week 53", "week of Mon, Dec 28, 2026", "ISO week"),
        ("week of jan 1 2027", "en_US", "Week 53", "week of Fri, Jan 1, 2027", "ISO week of 2026"),
        ("now + 1 day 3 hours", "en_US", "3:00 PM", "12:00 PM + 1 day 3 hours", "Dec 29, 2026"),
        ("hours until end of year", "en_US", "84 hours", "hours until the end of Thu, Dec 31, 2026", nil),
        ("hours between now and tomorrow", "en_US", "12 hours", "12:00 PM to Dec 29, 2026", nil),
        ("hours between now and 5pm", "en_US", "5 hours", "hours until 5:00 PM", nil),
    ] as [(String, String, String, String, String?)])
    func saysHowItRead(input: String, region: String, display: String, readAs: String, note: String?) throws {
        let directory = try TemporaryDirectory()
        let answer = try makeCalculator(region: region, in: directory).answer(input)
        #expect(answer?.display == display)
        #expect(answer?.readAs == readAs)
        #expect(answer?.note == note)
    }

    /// Every row, also with its dates written with dashes, as it is typed letter by letter. The rest of a date must
    /// never be subtracted from it.
    @Test(arguments: [false, true])
    func neverCalculatesWithPartsOfADate(usesRPN: Bool) throws {
        let directory = try TemporaryDirectory()
        let calculator = try makeCalculator(in: directory)
        calculator.usesRPN = usesRPN
        let url = try #require(Bundle.module.url(forResource: "Fixtures/dates.tsv", withExtension: nil))
        let rows = String(decoding: try Data(contentsOf: url), as: UTF8.self).split(separator: "\n")
            .filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: "\t").first.map(String.init) }
        var questions = Set(rows)
        for row in rows {
            questions.insert(row.replacing(/([0-9]{1,2})\/([0-9]{1,2})\/([0-9]{4})/) { "\($0.3)-\($0.1)-\($0.2)" })
            questions.insert(row.replacing(/([0-9]{1,2})\/([0-9]{1,2})\/([0-9]{4})/) { "\($0.1)-\($0.2)-\($0.3)" })
        }
        let day = "(0?[1-9]|[12][0-9]|3[01])", month = "(0?[1-9]|1[0-2])"
        let dates = try Regex(
            "(^|[ (+])((19|20)[0-9]{2}-\(month)-\(day)|\(month)-\(day)-(19|20)[0-9]{2}|\(month)/\(day)/(19|20)[0-9]{2}"
                + "|(19|20)[0-9]{2}/\(month)/\(day))($|[ )+])")
        var checked = 0
        for prefix in Set(questions.flatMap { question in question.indices.map { String(question[...$0]) } }) {
            guard prefix.contains(dates) else { continue }
            checked += 1
            let answer = calculator.answer(prefix)
            #expect(answer?.display.contains(where: \.isLetter) != false, "\(prefix) = \(answer?.display ?? "")")
        }
        #expect(checked > 300)
    }

    /// 6,904 as each region writes it, which answers do too.
    @Test func readsGroupedDaysOfTheLocale() throws {
        let directory = try TemporaryDirectory()
        for (region, text, day) in [
            ("en_US", "6,904", "Feb 2, 2008"), ("de_DE", "6.904", "2. Feb. 2008"), ("en_CH", "6’904", "2 Feb 2008"),
        ] {
            for usesRPN in [false, true] {
                let calculator = try makeCalculator(region: region, in: directory)
                calculator.usesRPN = usesRPN
                #expect(calculator.answer("\(text) days ago")?.plain == day, "\(region) \(text)")
                #expect(calculator.answer("today - \(text) days")?.plain == day, "\(region) \(text)")
            }
        }
        let german = try makeCalculator(region: "de_DE", in: directory)
        for input in ["6,904 days ago", "in 1.234 hours", "6.904 days in hours", "6.90 days ago"] {
            #expect(german.answer(input) == nil, "\(input)")
        }
    }

    @Test(arguments: [
        ("2026-12-31T17:00:00Z", "hours until end of year", "12 hours"),
        ("2026-12-31T17:00:00Z", "hours until end of month", "12 hours"),
        ("2026-12-31T17:00:00Z", "minutes until end of year", "720 minutes"),
        ("2026-12-31T17:00:00Z", "days until end of year", "0 days"),
        ("2026-12-25T17:00:00Z", "next christmas", "Sat, Dec 25, 2027"),
        ("2026-12-25T17:00:00Z", "last christmas", "Thu, Dec 25, 2025"),
        ("2026-12-24T17:00:00Z", "next christmas", "Fri, Dec 25, 2026"),
        ("2027-01-01T17:00:00Z", "days until the day after new year's eve", "0 days"),
    ])
    func answersOnTheDayItself(now: String, input: String, display: String) throws {
        let directory = try TemporaryDirectory()
        #expect(try makeCalculator(now: now, in: directory).answer(input)?.display == display)
    }

    /// The same moment is still the 28th in Honolulu and already the 29th in Auckland.
    @Test func todayDependsOnTheZone() throws {
        let directory = try TemporaryDirectory()
        for (name, days) in [("Pacific/Honolulu", "36 days"), ("Pacific/Auckland", "35 days"), ("Asia/Kolkata", "36 days")] {
            let zone = try #require(TimeZone(identifier: name))
            #expect(try makeCalculator(zone: zone, in: directory).answer("days until 02/02")?.display == days, "\(name)")
        }
        // Midnight does not exist in Beirut on March 28, 2027.
        let beirut = try #require(TimeZone(identifier: "Asia/Beirut"))
        let calculator = try makeCalculator(zone: beirut, in: directory)
        #expect(calculator.answer("march 27 2027 + 1 day")?.plain == "Mar 28, 2027")
        #expect(calculator.answer("days between march 27 2027 and march 29 2027")?.plain == "2")
    }

    @Test func skipsAClockTimeThatDoesNotExist() throws {
        let directory = try TemporaryDirectory()
        let calculator = try makeCalculator(now: "2027-03-14T05:30:00Z", in: directory)
        #expect(calculator.answer("time until 2:30am") == nil)
        #expect(calculator.answer("time until 4am")?.display == "2 hours 30 minutes")
        #expect(calculator.answer("time until 4am")?.note == "the clocks change")
    }

    @Test func countsDaysLikeFoundation() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        for number in stride(from: -25_567, through: 2_932_896, by: 1009) {
            let day = try #require(Day(number: number))
            let parts = calendar.dateComponents(
                [.year, .month, .day, .weekday, .weekOfYear, .yearForWeekOfYear],
                from: Date(timeIntervalSince1970: Double(number) * 86400))
            #expect(parts.year == day.year && parts.month == day.month && parts.day == day.day)
            #expect(parts.weekday == (day.weekday + 1) % 7 + 1)
            #expect(Day(day.year, day.month, day.day)?.number == number)
        }
    }

    /// The answer, typed back in as a shift, leads to the other day.
    @Test func earlierPlusSpanIsLater() throws {
        let directory = try TemporaryDirectory()
        let calculator = try makeCalculator(in: directory)
        for _ in 0..<1_000 {
            let days = try [0, 1].map { _ in try #require(Day(number: .random(in: -25_567...50_000))) }.sorted()
            let texts = days.map { "\($0.month)/\($0.day)/\($0.year)" }
            guard days[0] != days[1] else { continue }
            let span = try #require(calculator.answer("\(texts[0]) - \(texts[1])"), "\(texts)")
            #expect(calculator.answer("\(texts[1]) - \(texts[0])") == span)
            let end = try #require(calculator.answer("\(texts[0]) + \(span.display)"), "\(texts) \(span.display)")
            #expect(end.display == calculator.answer(texts[1])?.display, "\(texts) \(span.display)")
            let workdays = days[0].workdays(until: days[1])
            #expect(days[1].weekday > 4 || days[0].adding(workdays: workdays) == days[1], "\(texts)")
        }
    }

    @Test func survivesOddInput() throws {
        let directory = try TemporaryDirectory()
        let calculator = try makeCalculator(in: directory)
        let pieces = ["days", "until", "since", "from", "to", "and", "between", "today", "02/02", "02/02/08", "march", "3",
                      "2027", "-", "+", ",", "in", "ago", "end of", "next", "friday", "week", "99999999999999999999", "born",
                      "a", "half", "hours", "5pm", "/", ".", "'", "the", "٣", "🙂", "easter", "business days"]
        for _ in 0..<3_000 {
            _ = calculator.answer((0..<Int.random(in: 1...7)).map { _ in pieces.randomElement()! }.joined(separator: " "))
        }
    }
}
