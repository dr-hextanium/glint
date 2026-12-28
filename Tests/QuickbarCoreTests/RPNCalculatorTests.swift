import Foundation
import Testing
@testable import QuickbarCore

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil))
    return try Data(contentsOf: url)
}

private func makeRates(in directory: TemporaryDirectory) async throws -> RateStore {
    let data = try fixture("eurofxref-daily.xml")
    let store = RateStore(cache: directory.url.appendingPathComponent("rates.json"), fetch: { data })
    await store.refreshIfNeeded()
    return store
}

/// Calculations as a person types them, mostly with units that fit. The same ones on each run.
private struct RandomInfix: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// SplitMix64.
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    private mutating func pick(_ values: [String]) -> String {
        values[Int.random(in: 0..<values.count, using: &self)]
    }

    private mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &self) < percent }

    mutating func calculation() -> String { sum(of: pick(["", "", "length", "mass", "time", "money"]), depth: 0) }

    private mutating func sum(of kind: String, depth: Int) -> String {
        var text = term(of: kind, depth: depth)
        for _ in 0..<Int.random(in: depth == 0 ? 1...3 : 0...1, using: &self) {
            text += pick([" + ", " - ", " -", " -", "+", "-"]) + term(of: kind, depth: depth)
        }
        return text
    }

    /// Has the unit in one factor, or once more above and below.
    private mutating func term(of kind: String, depth: Int) -> String {
        var factors = [factor(of: kind, depth: depth)]
        while factors.count < 3, chance(40) { factors.append(factor(of: "", depth: depth)) }
        factors.shuffle(using: &self)
        var text = factors[0]
        for factor in factors.dropFirst() { text += pick([" * ", " * ", " / ", "*", " mod ", " ^ "]) + factor }
        if kind != "", chance(20) {
            text += " * " + factor(of: kind, depth: 2) + " / (" + factor(of: kind, depth: 2) + ")"
        }
        return text
    }

    private mutating func factor(of kind: String, depth: Int) -> String {
        if depth < 2, chance(12) { return "(" + sum(of: kind, depth: depth + 1) + ")" }
        if depth < 2, chance(12) {
            let name = pick(kind == "" ? ["sqrt", "cbrt", "abs", "round", "floor", "ln", "log", "exp"] : ["abs", "round"])
            return pick(["", "", "2 "]) + name + "(" + sum(of: kind, depth: depth + 1) + ")"
        }
        let number = pick(["1", "2", "3", "7", "20", "0.5", "1.5", "3/8", "1/2", "2 3/8", "7 1/2", "-3"])
        switch kind {
        case "length":
            return pick(["5 ft 10 in", "5 km 300 m", number + " m", number + " km", number + " ft", "4 sq ft / (2 ft)"])
        case "mass": return number + pick([" kg", " g"])
        case "time": return pick(["2 h 30 min", "5 min 30 s", number + " min", number + " minutes", number + " h"])
        case "money": return pick(["$20", "$3.50", "€3", "5 usd", "3 eur"])
        default: return number
        }
    }
}

private func makeCalculator(
    region: String = "en_US", usesRPN: Bool = false, in directory: TemporaryDirectory
) async throws -> Calculator {
    let store = try await makeRates(in: directory)
    let date = try #require(ISO8601DateFormatter().date(from: "2026-01-14T15:30:00Z"))
    let calculator = Calculator(
        rates: store, now: { date }, timeZone: try #require(TimeZone(identifier: "America/New_York")),
        locale: Locale(identifier: region))
    calculator.usesRPN = usesRPN
    return calculator
}

/// The fields of each line, with the group it is in.
private func rows(_ name: String) throws -> [(group: String, fields: [String])] {
    var group = ""
    var rows: [(String, [String])] = []
    for line in String(decoding: try fixture(name), as: UTF8.self).split(separator: "\n") {
        if line.hasPrefix("# ") {
            group = String(line.dropFirst(2))
        } else {
            rows.append((group, line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)))
        }
    }
    return rows
}

struct RPNCalculatorTests {
    @Test func answersEveryRow() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        let rows = try rows("rpn.tsv")
        #expect(rows.count { $0.fields[1] != "nil" } >= 120)
        for (group, fields) in rows {
            try #require(fields.count == 4, "\(fields)")
            calculator.usesRPN = group == "mode"
            let answer = calculator.answer(fields[0])
            #expect(answer?.display ?? "nil" == fields[1], "\(group): \(fields[0])")
            #expect(answer?.readAs ?? "" == fields[2], "\(group): \(fields[0])")
        }
    }

    /// The mode is off here, so RPN may only add answers where there were none.
    @Test func changesNoOrdinaryAnswer() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        for (_, fields) in try rows("calculations.tsv") {
            #expect(calculator.answer(fields[0]) == calculator.ordinary(fields[0]), "\(fields[0])")
        }
    }

    /// Everything typed on the way to an infix calculation. Where RPN answers, it must be what infix has so far.
    /// The exceptions are `5 sq` before `ft` and `10 sqrt` before `(`, which are whole calculations like `9 sqrt`.
    @Test func answersNoUnfinishedInfix() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        for (_, fields) in try rows("calculations.tsv") {
            for end in fields[0].indices.dropFirst() {
                let prefix = String(fields[0][..<end])
                guard prefix.wholeMatch(of: /[0-9]+ (sq|sqrt) ?/) == nil,
                      calculator.ordinary(prefix) == nil, let answer = calculator.answer(prefix) else { continue }
                let read = prefix.replacing(/[-\s+−*×\/÷^]+$/, with: "")
                #expect(calculator.ordinary("1 * (\(read))")?.display == answer.display, "\(prefix): \(answer.readAs)")
            }
        }
    }

    /// The same for random calculations. Only what the ordinary calculator answers when complete counts.
    @Test func answersNoUnfinishedRandomInfix() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        let snapshot = try #require(await makeRates(in: directory).snapshot)
        var infix = RandomInfix(seed: 16)
        var answered = 0, prefixes = 0
        for _ in 0..<20_000 where answered < 2_000 {
            let input = infix.calculation()
            guard calculator.ordinary(input) != nil else { continue }
            answered += 1
            // A space at the end changes nothing.
            for end in input.indices.dropFirst() where input[input.index(before: end)] != " " {
                let prefix = String(input[..<end])
                prefixes += 1
                // RPN alone, since the ordinary calculator is slow. It is asked about each answer.
                guard let answer = RPNCalculator.answer(
                    prefix, usesRPN: false, rates: snapshot, locale: Locale(identifier: "en_US"), ordinary: { nil }),
                      calculator.ordinary(prefix) == nil,
                      prefix.wholeMatch(of: Self.oneNumberAndFunction) == nil else { continue }
                let read = prefix.replacing(/(?:[-\s+*\/^]| mod)+$/, with: "")
                #expect(
                    calculator.ordinary("1 * (\(read))")?.display == answer.display,
                    "\(prefix) of \(input): \(answer.readAs)")
            }
        }
        #expect(answered >= 2_000)
        #expect(prefixes > 20_000)
    }

    /// `5 sq`, `$20 sqrt` and `1.5 kg abs`.
    private static var oneNumberAndFunction: Regex<Substring> {
        /-?\$?[0-9.]+(?:\/[0-9]+)?(?: (?:km|m|ft|in|kg|g|h|min|usd|eur))? (?:sq|sqrt|cbrt|abs|round|floor|ceil|ln|log|exp) ?/
    }

    /// `2 pi` is a stack of two in the mode. Everything else that is infix has the same answer.
    @Test func modeKeepsOrdinaryCalculations() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(usesRPN: true, in: directory)
        for (_, fields) in try rows("calculations.tsv") where fields[1] != "nil" && fields[0] != "2 pi" {
            #expect(calculator.answer(fields[0])?.display == fields[1], "\(fields[0])")
        }
    }

    @Test func notesTheStackAndTheDecimal() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(usesRPN: true, in: directory)
        #expect(calculator.answer("3 4")?.note == "Stack: 3, 4")
        #expect(calculator.answer("3 4 + 5")?.note == "Stack: 7, 5")
        #expect(calculator.answer("1/3 1/4 + 2 km")?.note == "Stack: 7/12, 2 km")
        #expect(calculator.answer("1 2 3 4 5 6 7 8 9 10")?.note == "Stack: ..., 3, 4, 5, 6, 7, 8, 9, 10")
        #expect(calculator.answer("1/3 1/4 +")?.note == "0.5833333333")
        #expect(calculator.answer("3 4 +")?.note == nil)
        #expect(calculator.answer("5 usd 3 eur +")?.note == "ECB rate, Jan 13, 2026")
        #expect(calculator.answer("€3 $5 + 2 *")?.note == "ECB rate, Jan 13, 2026")
        #expect(calculator.answer("2 €3 $5 + swap drop")?.note == "ECB rate, Jan 13, 2026")
        #expect(calculator.answer("€3 $5 + drop 4 2 *")?.note == nil)
    }

    @Test func copiesPlainDigits() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(calculator.answer("1,000 1,000.5 *")?.plain == "1000500")
        let german = try await makeCalculator(region: "de_DE", in: directory)
        #expect(german.answer("1000 1.5 *")?.display == "1.500")
        #expect(german.answer("1000 1.5 *")?.plain == "1500")
    }

    /// The same rule as for ordinary calculations, with the mode, without it and for one input.
    @Test func separatorsWithTwoMeaningsHaveNoAnswer() async throws {
        for region in ["de_DE", "fr_FR"] {
            for usesRPN in [false, true] {
                let directory = try TemporaryDirectory()
                let calculator = try await makeCalculator(region: region, usesRPN: usesRPN, in: directory)
                for input in ["5,000 2 *", "rpn 5,000 2 *", "2 1,000,000 +", "5,000 * 2", "sum of 1,200, 1,300"]
                    + (region == "de_DE" ? ["1.000 2 *", "rpn 2 1.000", "1.000.000 2 +"] : []) {
                    #expect(calculator.answer(input) == nil, "\(input) \(region) \(usesRPN)")
                }
                #expect(calculator.answer("0.125 2 *")?.plain == "0.25")
                #expect(calculator.answer("5000 2 *")?.plain == "10000")
            }
        }
        for region in ["en_US", "en_GB"] {
            let directory = try TemporaryDirectory()
            let calculator = try await makeCalculator(region: region, in: directory)
            #expect(calculator.answer("5,000 2 *")?.plain == "10000")
        }
    }

    @Test func modeCanBeSwitchedWhileAnswering() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        #expect(!calculator.usesRPN)
        #expect(calculator.answer("3 4") == nil)
        calculator.usesRPN = true
        #expect(calculator.answer("3 4")?.display == "4")
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    if index.isMultiple(of: 2) { calculator.usesRPN = index.isMultiple(of: 4) }
                    let shown = calculator.answer("3 4")?.display
                    #expect(shown == nil || shown == "4")
                }
            }
        }
        calculator.usesRPN = false
        #expect(calculator.answer("3 4") == nil)
    }

    /// The reading, typed as an ordinary calculation, has the same value. So the brackets are right.
    @Test func readingMeansTheSame() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(in: directory)
        var generator = SystemRandomNumberGenerator()
        var compared = 0
        for _ in 0..<4_000 {
            var words: [String] = []
            var depth = 0
            for _ in 0..<Int.random(in: 3...12, using: &generator) {
                if depth >= 2, Bool.random(using: &generator) {
                    words.append(["+", "-", "*", "/", "^", "mod", "mod", "%"].randomElement(using: &generator)!)
                    depth -= 1
                } else if depth >= 1, Int.random(in: 0..<5, using: &generator) == 0 {
                    words.append(["neg", "sq", "inv", "!", "abs", "sqrt"].randomElement(using: &generator)!)
                } else {
                    words.append(["1", "2", "3", "7", "0.5", "-4", "2/3"].randomElement(using: &generator)!)
                    depth += 1
                }
            }
            while depth > 1 {
                words.append(["+", "-", "*", "/"].randomElement(using: &generator)!)
                depth -= 1
            }
            let input = words.joined(separator: " ")
            guard let answer = calculator.answer("rpn " + input),
                  let again = ExpressionParser.answer(answer.readAs, rates: nil, locale: Locale(identifier: "en_US"))
            else { continue }
            compared += 1
            if again.display == answer.display { continue }
            // Without brackets, a product can be multiplied in another order, which may round the last digit differently.
            let values = [again.plain, answer.plain].compactMap(Double.init)
            #expect(
                values.count == 2 && abs(values[0] - values[1]) <= abs(values[0]) * 1e-9, "\(input): \(answer.readAs)")
        }
        #expect(compared > 500)
    }

    @Test func survivesOddInput() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(usesRPN: true, in: directory)
        let pieces = ["1", "-2", "0", "1/3", "1e308", "1e-308", "999999999999999999999999999999999999999", "5 km",
                      "2 s", "20 °C", "$3", "3 eur", "pi", "e", "+", "-", "*", "/", "^", "mod", "%", "!", "sqrt", "ln",
                      "exp", "tan", "asin", "round", "neg", "inv", "sq", "dup", "swap", "drop", "over", "rot", "clear",
                      "sum", "mean", "min", "max", "product", "rpn", "(", "🙂", "٣", "-", "$", "\u{0}", "170141183460469231731687303715884105727"]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<10_000 {
            let count = Int.random(in: 1...20, using: &generator)
            let input = (0..<count).map { _ in pieces.randomElement(using: &generator)! }.joined(separator: " ")
            if let answer = calculator.answer(input) {
                #expect(!answer.display.contains("nan") && !answer.display.contains("inf"), "\(input)")
            }
        }
    }

    /// As much as fits in 400 bytes. Each one doubles something, or makes the stack as deep as it gets.
    @Test func hostileInputStaysFast() async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(usesRPN: true, in: directory)
        func fill(_ start: String, _ part: String) -> String {
            start + String(repeating: part, count: (400 - start.utf8.count) / part.utf8.count)
        }
        let inputs = [
            fill("1", " dup +"), fill("2 m", " dup *"), fill("2 m", " sq"), fill("1", " dup"), fill("1", " 1"),
            fill("1", " over over"), fill("1 1", " over +"), fill("9", " 9 ^"), fill("1", " neg"), fill("2", " inv"),
            fill("1", " min"), fill("1 m", " min"), fill("1", " m"), fill("", "1 km "), fill("", "min "), fill("", "+ "),
            fill("", "1"), fill("1", " 1 sum"), fill("1.1", " sq"), fill("33", " !"), fill("1", " dup mean"),
        ]
        let clock = ContinuousClock()
        for input in inputs {
            #expect(input.utf8.count <= 400)
            let time = clock.measure { _ = calculator.answer(input) }
            #expect(time < .milliseconds(250), "\(input.prefix(20)): \(time)")
        }
        #expect(calculator.answer(String(repeating: "1 ", count: 100_000)) == nil)
        // 199 numbers and one word: longer than the ordinary calculator reads.
        #expect(calculator.answer(fill("", "1 ").dropLast(4) + "sum")?.display == "198")
    }
}

/// Digits grouped by a space, and answers of Quickbar typed or pasted back in.
struct PastedNumberTests {
    private static let noBreaks = ["\u{A0}", "\u{202F}", "\u{2009}"]

    @Test(arguments: ["en_US", "de_DE", "de_CH", "fr_FR", "en_IN", "sv_SE"], [false, true])
    func groupsWithASpaceAreNotTwoNumbers(region: String, usesRPN: Bool) async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(region: region, usesRPN: usesRPN, in: directory)
        for input in ["1_234 +", "1_234 2 *", "2 1_234 *", "rpn 1_234 +", "1_234 + 1", "1_234/5 + 1", "-1_234 5 +",
                      "1_234_567 +", "sum of 1_234 5", "sum of 5, 1_234", "9am + 1_234 minutes", "half of 1_234",
                      "1_234 km in m", "1_234,5 +", "1_234.5 +", "today + 1_234 days"] {
            for space in Self.noBreaks {
                let text = input.replacingOccurrences(of: "_", with: space)
                #expect(calculator.answer(text) == nil, "\(input) \(region) \(usesRPN)")
            }
        }
        for input in ["10 000 +", "10 000 *", "rpn 10 000 +", "1 000 + 2", "1 000/3 + 1", "10 050.5 +", "1 000+",
                      "-10 000 +", "2 1 000 *", "1 234 000 +", "sum of 10 000 5", "10  000 +", "$10 000 +"] {
            #expect(calculator.answer(input) == nil, "\(input) \(region) \(usesRPN)")
        }
        #expect(calculator.answer("10\u{A0}5 +")?.plain == "15")
        #expect(calculator.answer("5\u{A0}km in m")?.plain == "5000 m")
        #expect(calculator.answer("5 0 +")?.plain == "5")
        #expect(calculator.answer("0.5 100 *")?.plain == "50")
        #expect(calculator.answer("1000 200 +")?.plain == "1200")
        let groupsWithSpace = ["fr_FR", "sv_SE"].contains(region)
        #expect(calculator.answer("10 100 +")?.plain == (groupsWithSpace && !usesRPN ? nil : "110"))
        #expect(calculator.answer("rpn 10 100 +")?.plain == "110")
        if groupsWithSpace, !usesRPN {
            #expect(calculator.answer("1 234/5 + 1") == nil)
            #expect(calculator.answer("sum of 1 234 5") == nil)
        }
    }

    /// `12,34,567` is one number in India and a list elsewhere. A call always has a list.
    @Test func groupsWithACommaAreNotAList() async throws {
        let directory = try TemporaryDirectory()
        let american = try await makeCalculator(in: directory)
        let indian = try await makeCalculator(region: "en_IN", in: directory)
        for input in ["sum of 1,234", "mean of 123,456", "max 12,345.5", "sum of 1,234,567"] {
            #expect(american.answer(input) == nil, "\(input)")
            #expect(indian.answer(input) == nil, "\(input)")
        }
        for input in ["sum of 12,34,567", "sum(12,34,567)", "12,34,567 + 1", "12,34,567 1 +"] {
            #expect(indian.answer(input) == nil, "\(input)")
        }
        #expect(american.answer("sum of 12,34,567")?.plain == "613")
        #expect(american.answer("sum(100,200)")?.plain == "300")
        #expect(american.answer("sum of 1,000")?.plain == "1000")
    }

    /// An answer means the same in every question it is pasted into, or nothing.
    @Test(arguments: ["en_US", "de_DE", "de_CH", "fr_FR", "en_IN", "sv_SE"])
    func ownAnswersAreNotMisread(region: String) async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(region: region, in: directory)
        let reference = try await makeCalculator(in: directory)
        let numbers = NumberText(locale: Locale(identifier: region))
        let questions = [
            "# + 1", "1 + #", "# * 2", "2 - #", "#/4 + 1", "(#) * 2", "sqrt(#) + 1", "#% of 50", "# km in m", "# ft + 1 ft",
            "$# + $1", "# +", "# 1 +", "2 # *", "# 2 /", "#+", "# 1 2 + +", "rpn # 1 +", "rpn #", "half of #",
            "greater of # and 0", "# is what % of 100", "# in hex", "gcd of # and 12", "sum of # and 1", "sum of 1, #",
            "max # 1", "sum of #", "mean of #", "mean(#, 1)", "# factorial", "#!", "9am + # minutes", "now + # hours",
            "today + # days", "# days ago",
        ]
        var random = RandomInfix(seed: 7)
        var answered = 0
        for _ in 0..<40 {
            let size = Int.random(in: 1...9, using: &random)
            let limit = Int((0..<size).reduce(1) { product, _ in product * 10 })
            let whole = Int.random(in: 0..<limit, using: &random)
            let decimals = Int.random(in: 0...4, using: &random)
            let scale = (0..<decimals).reduce(1) { product, _ in product * 10 }
            let sign = Int.random(in: 0..<5, using: &random) == 0 ? -1 : 1
            let value = try #require(ExactNumber(Int128(sign * whole), over: Int128(scale)))
            let plain = numbers.plain(value)
            let shown = numbers.display(value)
            if scale == 1 { #expect(calculator.answer("\(plain) + 0")?.display == shown) }
            var pasted = [shown]
            for space in Self.noBreaks { pasted.append(String(shown.map { $0.isWhitespace ? Character(space) : $0 })) }
            // An editor or a web page may turn them into normal ones.
            let typed = String(shown.map { $0.isWhitespace ? " " : $0 })
            for question in questions {
                for usesRPN in [false, true] {
                    calculator.usesRPN = usesRPN
                    reference.usesRPN = usesRPN
                    // Dates are also copied as the region writes them.
                    let isDate = ["today", "days", "hours", "minutes"].contains { question.contains($0) }
                    let expected = (isDate ? calculator : reference)
                        .answer(question.replacingOccurrences(of: "#", with: plain))?.plain
                    for text in Set(pasted + (usesRPN || question.hasPrefix("rpn") ? [] : [typed])) {
                        let input = question.replacingOccurrences(of: "#", with: text)
                        guard let answer = calculator.answer(input) else { continue }
                        answered += 1
                        #expect(answer.plain == expected, "\(input) \(region) \(usesRPN)")
                    }
                }
            }
        }
        #expect(answered > 50)
    }
}

/// `pm` is a time of day and picometers.
struct ClockUnitTests {
    @Test(arguments: [false, true])
    func timesAreNotCalculatedAsLengths(usesRPN: Bool) async throws {
        let directory = try TemporaryDirectory()
        let calculator = try await makeCalculator(usesRPN: usesRPN, in: directory)
        for input in ["5 pm + 3 pm", "5 pm * 2", "2 * 5 pm", "5 pm 3 pm -", "5pm 3pm -", "rpn 5 pm 3 pm -",
                      "rpn 5 pm 2 *", "5 pm 2 *", "5pm 2 *", "12 pm / 2", "1pm+1pm", "05 pm + 1 pm", "5 pm + 3 nm",
                      "(5 pm) * 2", "5 pm + 3 pm in nm", "5\u{A0}pm + 3\u{202F}pm", "5 pm sqrt", "5 pm^2 in nm^2",
                      "9 am + 3 am", "100 pm + 5 pm", "5 pm dup +", "5 pm / 1 s",
                      "5.30pm 2 *", "5.30 pm + 1 pm", "rpn 5.30pm 2 *"] {
            #expect(calculator.answer(input) == nil, "\(input) \(usesRPN)")
        }
        for (input, hours) in [("5pm - 3pm", 2), ("5 PM - 3 PM", 2), ("9 am - 5 pm", 8), ("5.30pm - 3.30pm", 2)] {
            #expect(calculator.answer(input)?.display == "\(hours) hours", "\(input) \(usesRPN)")
        }
        #expect(calculator.answer("5 pm in nm")?.plain == "0.005 nm")
        #expect(calculator.answer("5.30 pm in nm")?.plain == "0.0053 nm")
        #expect(calculator.answer("what is 5 pm in nm?")?.plain == "0.005 nm")
        #expect(calculator.answer("5pm to m") != nil)
        #expect(calculator.answer("100 pm + 50 pm")?.plain == "150 pm")
        #expect(calculator.answer("100 pm 50 pm +")?.plain == "150 pm")
        #expect(calculator.answer("0 pm + 13 pm")?.plain == "13 pm")
        #expect(calculator.answer("5e3 pm + 100 pm")?.plain == "5100 pm")
        #expect(calculator.answer("1.5 pm + 2.5 pm")?.plain == "4 pm")
        #expect(calculator.answer("5pm + 90 minutes")?.plain == "6:30 PM")
        #expect(calculator.answer("9am to 5pm")?.plain == "8 hours")
        #expect(calculator.answer("5pm london in boston")?.plain == "12:00 PM")
    }
}
