import Foundation

/// One calculator answer.
public struct Answer: Equatable, Sendable {
    /// What the row shows, and what Enter copies.
    public let display: String
    /// The same without thousands separators. Copied only on request.
    public let plain: String
    /// How the input was understood, so a misreading is visible.
    public let readAs: String
    public let note: String?

    public init(display: String, plain: String, readAs: String, note: String?) {
        self.display = display
        self.plain = plain
        self.readAs = readAs
        self.note = note
    }
}

public enum StatsOutcome: Equatable, Sendable {
    /// Not about statistics or factorials.
    case notMine
    /// About them, but not certain enough to answer, so nothing else may answer it either.
    case unreadable
    case answer(Answer)
}

/// Reads statistics of a list, `mean of 3, 5 and 10` or `mean(3, 5, 10)`, and factorials.
public func parseStats(_ input: String) -> StatsOutcome {
    parseStats(input, locale: .current)
}

public func parseStats(_ input: String, locale: Locale) -> StatsOutcome {
    let text = questionBody(input)
    let numbers = NumberText(locale: locale)
    if let outcome = parseFactorial(text, numbers) { return outcome }
    guard let call = StatsCall(text) else {
        return mentionsStatistics(text) ? .unreadable : .notMine
    }
    // `sum of 3,5 and 10` is about 3.5 where the comma is the decimal separator.
    let hasDecimalComma = locale.decimalSeparator == "," && text.contains(/[0-9],[0-9]/)
    guard !hasDecimalComma, !numbers.isAmbiguous(input), let list = parseList(call.list, isCall: call.hasParentheses),
          !call.needsSeveral || list.values.count > 1,
          let answer = call.answer(list, numbers)
    else { return .unreadable }
    return .answer(answer)
}

/// Lowercase, single spaces, without `what is the` and a closing `=` or `?`.
func questionBody(_ input: String) -> String {
    var text = input.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    while let last = text.last, "=? ".contains(last) { text.removeLast() }
    for opening in ["what is ", "what's ", "the "] where text.hasPrefix(opening) {
        text.removeFirst(opening.count)
    }
    return text
}

private enum Statistic: String {
    case mean, median, mode, variance, range, sum, product, count
    case deviation = "standard deviation"
    case minimum = "min"
    case maximum = "max"

    static let names: [(String, Statistic)] = [
        ("standard deviation", .deviation), ("std deviation", .deviation),
        ("std dev", .deviation), ("stdev", .deviation), ("stddev", .deviation),
        ("std", .deviation), ("sd", .deviation),
        ("variance", .variance), ("var", .variance),
        ("mean", .mean), ("average", .mean), ("avg", .mean),
        ("median", .median), ("mode", .mode), ("range", .range),
        ("sum", .sum), ("total", .sum), ("product", .product), ("count", .count),
        ("minimum", .minimum), ("min", .minimum), ("maximum", .maximum), ("max", .maximum),
    ]

    var hasPopulationForm: Bool { self == .variance || self == .deviation }
}

private struct StatsCall {
    let statistic: Statistic
    let isPopulation: Bool
    let list: Substring
    let hasParentheses: Bool
    /// `max 5` could be anything, `max 5 9` is a list.
    let needsSeveral: Bool

    init?(_ text: String) {
        var rest = Substring(text)
        var kind: String?
        for word in ["population ", "sample "] where rest.hasPrefix(word) {
            kind = word
            rest.removeFirst(word.count)
        }
        guard let (name, statistic) = Statistic.names.first(where: { name, _ in
            rest.hasPrefix(name) && rest.dropFirst(name.count).first?.isLetter != true
        }), kind == nil || statistic.hasPopulationForm else { return nil }
        rest = rest.dropFirst(name.count).drop { $0 == " " }

        let hasOf = rest == "of" || rest.hasPrefix("of ") || rest.hasPrefix("of(")
        if hasOf { rest = rest.dropFirst(2).drop { $0 == " " } }
        let hasParentheses = rest.first == "("
        if hasParentheses {
            // An unclosed list stays as it is and is then unreadable.
            if rest.last == ")" { rest = rest.dropFirst().dropLast() }
        } else if !hasOf {
            guard let first = rest.first, "-.\u{2212}0123456789".contains(first) else { return nil }
        }
        self.statistic = statistic
        isPopulation = kind == "population "
        list = rest
        self.hasParentheses = hasParentheses
        needsSeveral = !hasOf && !hasParentheses
    }

    func answer(_ list: StatsList, _ numbers: NumberText) -> Answer? {
        let kind = isPopulation ? "population" : "sample"
        let readAs = (isPopulation ? "population " : "") + statistic.rawValue + " of "
            + list.texts.joined(separator: ", ")
        var notes = statistic.hasPopulationForm ? [kind] : []

        let results: [ExactNumber]
        if statistic == .mode {
            guard let modes = modes(list.values) else { return nil }
            results = modes
        } else if let result = value(list.values) {
            if statistic == .deviation {
                guard let root = result.exactSquareRoot else {
                    guard let root = Number(result).squareRoot, root.isCertain else { return nil }
                    return Answer(
                        display: numbers.display(root), plain: numbers.plain(root),
                        readAs: readAs, note: kind)
                }
                results = [root]
            } else {
                results = [result]
            }
        } else {
            return nil
        }

        if list.hasFraction {
            if results.contains(where: { !$0.isInteger }) {
                notes.append(results.map(numbers.display).joined(separator: ", "))
            }
            let text = results.map(numbers.fraction).joined(separator: ", ")
            return Answer(
                display: text, plain: text, readAs: readAs,
                note: notes.isEmpty ? nil : notes.joined(separator: ", "))
        }
        return Answer(
            display: results.map(numbers.display).joined(separator: ", "),
            plain: results.map(numbers.plain).joined(separator: ", "),
            readAs: readAs, note: notes.first)
    }

    /// The variance also for the standard deviation, whose root may not be exact.
    private func value(_ values: [ExactNumber]) -> ExactNumber? {
        let count = ExactNumber(Int128(values.count))
        let sorted = values.sorted()
        guard let first = sorted.first, let last = sorted.last else { return nil }
        switch statistic {
        case .mean: return total(values)?.divided(by: count)
        case .sum: return total(values)
        case .count: return count
        case .minimum: return first
        case .maximum: return last
        case .range: return last.minus(first)
        case .product: return values.reduce(ExactNumber.one) { $0?.times($1) }
        case .median:
            let middle = sorted.count / 2
            guard sorted.count.isMultiple(of: 2) else { return sorted[middle] }
            return sorted[middle].plus(sorted[middle - 1])?.divided(by: ExactNumber(2))
        case .variance, .deviation:
            guard isPopulation || values.count > 1 else { return nil }
            let mean = total(values)?.divided(by: count)
            let squares = values.map { value -> ExactNumber? in
                let distance = value.minus(mean)
                return distance?.times(distance)
            }
            let sum = squares.reduce(ExactNumber.zero) { $0?.plus($1) }
            return sum?.divided(by: isPopulation ? count : count.minus(.one))
        case .mode: return nil
        }
    }

    private func total(_ values: [ExactNumber]) -> ExactNumber? {
        values.reduce(ExactNumber.zero) { $0?.plus($1) }
    }

    /// Nil when several values all appear only once: such a list has no mode.
    private func modes(_ values: [ExactNumber]) -> [ExactNumber]? {
        let counts = Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +)
        guard let most = counts.values.max(), most > 1 || values.count == 1 else { return nil }
        return counts.filter { $0.value == most }.keys.sorted()
    }
}

private struct StatsList {
    var values: [ExactNumber] = []
    var texts: [String] = []
    var hasFraction = false
}

/// Nil whenever the list could be read in two ways. `sum(100,200)` is a list like any call, but
/// `sum of 100,200` can be about one number.
private func parseList(_ text: Substring, isCall: Bool) -> StatsList? {
    var list = StatsList()
    var usesCommas = false
    var usesSpaces = false
    /// A comma or `and` came since the last number.
    var isSeparated = true
    var isAfterComma = false

    let words = text.replacingOccurrences(of: ";", with: ", ").split(separator: " ")
    for word in words {
        if word == "and" || word == "&" {
            guard !list.values.isEmpty, !isSeparated || isAfterComma else { return nil }
            isSeparated = true
            isAfterComma = false
            continue
        }
        var body = word
        if body.first == "," {
            guard !list.values.isEmpty, !isSeparated else { return nil }
            body.removeFirst()
            usesCommas = true
            isSeparated = true
            isAfterComma = true
            if body.isEmpty { continue }
        }
        let endsWithComma = body.last == ","
        if endsWithComma { body.removeLast() }

        var entries = body.split(separator: ",", omittingEmptySubsequences: false)
        if entries.count > 1 {
            let hasThousands = entries.dropFirst().allSatisfy { $0.prefix { $0 != "." }.count == 3 }
            if hasThousands, entries.dropFirst().contains(where: { $0.first == "0" }) {
                // `1,000` can only be one number.
                entries = [Substring(entries.joined())]
            } else if hasThousands, words.count > 1, words.allSatisfy(isGroupedNumber) {
                // `1,200 and 1,300`: nobody writes a list like that.
                entries = [Substring(entries.joined())]
            } else if hasThousands, words.count > 1 || !isCall {
                // `100,200 and 300`: one number or two?
                return nil
            } else {
                usesCommas = true
            }
        }
        for (index, entry) in entries.enumerated() {
            guard let value = ExactNumber(text: entry) else { return nil }
            let isFraction = entry.contains("/")
            if index == 0, !isSeparated {
                // `2 3/8` is one mixed number or two entries.
                if isFraction { return nil }
                usesSpaces = true
            }
            list.values.append(value)
            list.texts.append(String(entry))
            list.hasFraction = list.hasFraction || isFraction
        }
        isSeparated = endsWithComma
        isAfterComma = endsWithComma
        usesCommas = usesCommas || endsWithComma
    }
    guard !list.values.isEmpty, !isSeparated, !(usesCommas && usesSpaces) else { return nil }
    return list
}

/// `1,200` or `12,500.5`, perhaps with a comma after it, or an `and` between two of them.
private func isGroupedNumber(_ word: Substring) -> Bool {
    word == "and" || word == "&" || word.wholeMatch(of: /[1-9][0-9]?(,[0-9]{3})+(\.[0-9]+)?,?/) != nil
}

/// Nil when there is no factorial in the text.
private func parseFactorial(_ text: String, _ numbers: NumberText) -> StatsOutcome? {
    let digits: Substring
    if text.hasPrefix("factorial of ") {
        digits = text.dropFirst("factorial of ".count)
    } else if text.hasSuffix(" factorial") {
        digits = text.dropLast(" factorial".count)
    } else if text.last == "!" {
        digits = text.dropLast()
    } else {
        let isMentioned = text.contains("factorial")
            || text.contains("!") && text.contains(where: \.isNumber)
        return isMentioned ? .unreadable : nil
    }
    guard let number = ExactNumber(text: digits), number.isInteger,
          (0...33).contains(number.numerator), !digits.contains("-"), !digits.contains("/"),
          !digits.contains(".")
    else {
        return digits.contains(where: \.isNumber) || text.contains("factorial") ? .unreadable : nil
    }
    // 33! is the largest that fits.
    let result = (1...max(1, number.numerator)).reduce(Int128(1), *)
    return .answer(Answer(
        display: numbers.display(ExactNumber(result)), plain: numbers.plain(ExactNumber(result)),
        readAs: "\(digits)!", note: nil))
}

/// `min` is also minutes, so it and `max` only count when a list follows.
private func mentionsStatistics(_ text: String) -> Bool {
    let words = text.split { !$0.isLetter }
    let names = Statistic.names.filter { ![.minimum, .maximum].contains($0.1) }.map(\.0)
    if words.contains(where: { names.contains(String($0)) }) || text.contains("deviation") {
        return true
    }
    return ["min", "max", "minimum", "maximum"].contains { name in
        ["(", " (", " of"].contains { text.contains(name + $0) }
    }
}
