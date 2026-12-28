import Foundation
import Testing
@testable import QuickbarCore

private let boston = TimeZone(identifier: "America/New_York")!

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
    return try Data(contentsOf: url)
}

/// 10:30 in Boston on Wednesday, January 14, 2026, unless told otherwise.
private func makeCalculator(
    rates hasRates: Bool = true, now: String = "2026-01-14T15:30:00Z", zone: TimeZone = boston,
    region: String = "en_US",
    in directory: TemporaryDirectory
) async throws -> Calculator {
    let data = try fixture("eurofxref-daily.xml")
    let store = RateStore(cache: directory.url.appendingPathComponent("rates.json"), fetch: { data })
    if hasRates { await store.refreshIfNeeded() }
    let date = try #require(ISO8601DateFormatter().date(from: now))
    return Calculator(
        rates: store, now: { date }, timeZone: zone, locale: Locale(identifier: region))
}

struct CalculatorTests {
    @Test func answersEveryFixtureRow() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        let text = String(decoding: try fixture("calculations.tsv"), as: UTF8.self)
        var group = ""
        var counts: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            if line.hasPrefix("# ") {
                group = String(line.dropFirst(2))
                continue
            }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            try #require(fields.count == 3, "\(line)")
            counts[group, default: 0] += 1
            let shown = calculator.answer(fields[0])?.display ?? "nil"
            #expect(shown == fields[1], "\(group): \(fields[0])")
        }
        #expect(counts.values.reduce(0, +) >= 150)
        for name in ["arithmetic and percent", "units", "science units", "fractions", "dates",
                     "time zones", "functions"] {
            #expect(counts[name, default: 0] >= 15, "\(name)")
        }
    }

    @Test func showsTheDecimalNextToAFraction() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("1/3 + 1/4")?.note == "0.5833333333")
        #expect(calculator.answer("2 3/8 + 1/4")?.note == "2.625")
        #expect(calculator.answer("1/2 + 1/2")?.note == nil)
        #expect(calculator.answer("0.5 + 1/4")?.note == "0.75")
    }

    @Test func copiesPlainDigits() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("1,000 * 1,000.5")?.plain == "1000500")
        #expect(calculator.answer("1,000 * 1,000.5")?.display == "1,000,500")
        #expect(calculator.answer("5 T in gauss")?.plain == "50000 gauss")
    }

    @Test func showsHowTheInputWasRead() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("5 gb in mb")?.readAs == "5 GB in MB")
        #expect(calculator.answer("log(1000)")?.readAs == "log10(1000)")
        #expect(calculator.answer("2+3*4")?.readAs == "2 + 3 × 4")
        #expect(calculator.answer("5pm london in boston")?.readAs == "5:00 PM London in Boston")
        #expect(calculator.answer("mean of 3, 5 and 10")?.readAs == "mean of 3, 5, 10")
        #expect(calculator.answer("20% tip on 80")?.note == "total 96")
        #expect(calculator.answer("20% tip on 80 + 5")?.note == nil)
    }

    @Test func currencyNeedsRatesAndShowsTheirDate() async throws {
        let directory = try TemporaryDirectory()
        let without = try await makeCalculator(rates: false, in: directory)
        #expect(without.answer("100 usd in eur") == nil)
        #expect(without.answer("$5 + £5") == nil)
        #expect(without.answer("$20 at £2") == nil)
        #expect(without.answer("£5 in $") == nil)
        #expect(without.answer("3 hours at $15/hour")?.display == "45 USD")
        #expect(without.answer("$80 + 20%")?.display == "96 USD")
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("100 usd in eur")?.display == "96.85 EUR")
        #expect(calculator.answer("100 usd in eur")?.note == "ECB rate, Jan 13, 2026")
        #expect(calculator.answer("$80 + 20%")?.note == nil)
    }

    @Test func notesWhenTheOtherPlaceIsOnAnotherDay() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("11pm boston in singapore")?.note == "next day, from Boston, Massachusetts")
        #expect(calculator.answer("midnight london in new york")?.note == "previous day, from London, UK")
        #expect(calculator.answer("5pm tokyo in boston")?.note == "in Boston, Massachusetts")
        #expect(calculator.answer("noon london in paris")?.note == "from London, UK, in Paris, France")
        #expect(calculator.answer("5pm tokyo in seoul")?.note == nil)
    }

    @Test func saysWhichPlaceIsAhead() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        let answer = calculator.answer("time difference between boston and london")
        #expect(answer?.readAs == "Boston to London")
        #expect(answer?.note == "London is ahead, Boston, Massachusetts, London, UK")
        #expect(calculator.answer("time in washington")?.note == "Washington, DC")
    }

    /// The US is already on summer time and the UK is not: 4 hours apart instead of 5.
    @Test func usesTheOffsetsOfTheDay() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(now: "2026-03-10T14:00:00Z", in: directory)
        #expect(calculator.answer("5pm london in boston")?.display == "1:00 PM")
        #expect(calculator.answer("5pm est in london") == nil)
        #expect(calculator.answer("5pm edt in london")?.display == "9:00 PM")
    }

    /// 2:30 does not exist in Boston on March 8, 2026, and 1:30 comes twice on November 1.
    @Test func refusesClockTimesThatDoNotExistOnce() async throws {
        let directory = try TemporaryDirectory()
        let spring = try await makeCalculator(now: "2026-03-08T16:00:00Z", in: directory)
        #expect(spring.answer("2:30am boston in london") == nil)
        #expect(spring.answer("3:30am boston in london")?.display == "7:30 AM")
        let autumn = try await makeCalculator(now: "2026-11-01T16:00:00Z", in: directory)
        #expect(autumn.answer("1:30am boston in london") == nil)
        // Whole days, although this one has 25 hours.
        #expect(autumn.answer("days since oct 31")?.display == "1 day")
    }

    @Test func survivesOddInput() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        let pieces = ["(", ")", "^", "/", "%", "-", "5", "1/2", " in ", "cm", ",", "e", "log", "2",
                      "999999999999999999999999999999999999999", "$", "'", "\"", "²", "of", "pi", " ",
                      "days until", "5pm", "am", "°C", "+", "1e308", "!", "round(", "🙂", "٣"]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            let count = Int.random(in: 1...7, using: &generator)
            let input = (0..<count).map { _ in pieces.randomElement(using: &generator)! }.joined()
            if let answer = calculator.answer(input) {
                #expect(!answer.display.contains("nan") && !answer.display.contains("inf"), "\(input)")
            }
        }
        #expect(calculator.answer(String(repeating: "(", count: 100_000)) == nil)
        #expect(calculator.answer("9^9^9^9") == nil)
    }

    /// The city in the user's own region, and a world city before a small one. Always named.
    @Test(arguments: [
        ("san jose", "en_US", "7:30 AM", "San Jose, California"),
        ("san jose", "es_CR", "9:30 a. m.", "San Jose, Costa Rica"),
        ("cambridge", "en_US", "10:30 AM", "Cambridge, Massachusetts"),
        ("cambridge", "en_GB", "15:30", "Cambridge, UK"),
        ("birmingham", "en_US", "9:30 AM", "Birmingham, Alabama"),
        ("birmingham", "en_GB", "15:30", "Birmingham, UK"),
        ("portland", "en_US", "7:30 AM", "Portland, Oregon"),
        ("manchester", "en_US", "3:30 PM", "Manchester, UK"),
        ("athens", "en_US", "5:30 PM", "Athens, Greece"),
        ("paris", "en_US", "4:30 PM", "Paris, France"),
        ("london", "en_CA", "3:30 PM", "London, UK"),
        ("vancouver", "en_US", "7:30 AM", "Vancouver, Canada"),
        ("melbourne", "en_US", "2:30 AM", "next day, Melbourne, Australia"),
        ("dublin", "en_US", "3:30 PM", "Dublin, Ireland"),
        ("rome", "en_US", "4:30 PM", "Rome, Italy"),
    ])
    func namesTheCityItMeans(city: String, region: String, time: String, note: String) async throws {
        let directory = try TemporaryDirectory()
        let answer = try await makeCalculator(region: region, in: directory).answer("time in \(city)")
        #expect(answer?.display == time)
        #expect(answer?.note == note)
    }

    @Test func saysWhichCaloriesItMeans() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("200 calories in kJ")?.note == "food calories")
        #expect(calculator.answer("200 cal in kJ")?.note == nil)
        #expect(calculator.answer("200 kcal in kJ")?.note == nil)
    }

    @Test func definesEveryUnitOnce() {
        #expect(UnitTable.shared.duplicates.isEmpty, "\(UnitTable.shared.duplicates)")
    }
}
