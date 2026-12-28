import Foundation

/// Answers calculations asked in words, `half of 50` or `12 is what % of 60`. The whole input has to
/// fit a pattern, with plain numbers in it. Units, currency and dates are not read here.
enum PhraseCalculator {
    private enum Result {
        case number(Number?)
        case percent(Number?)
        case digits(String)
    }

    static func answer(_ input: String, locale: Locale) -> Answer? {
        let text = questionBody(input)
        let numbers = NumberText(locale: locale)
        guard text.utf8.count <= 100, text.utf8.contains(where: isDigit), !numbers.isAmbiguous(input),
              let result = result(text) else { return nil }
        let display: String, plain: String
        switch result {
        case .number(let number):
            guard let number, number.isCertain else { return nil }
            (display, plain) = (numbers.display(number), numbers.plain(number))
        case .percent(let share):
            guard let number = share?.times(Number(100)), number.isCertain else { return nil }
            (display, plain) = (numbers.display(number) + "%", numbers.plain(number) + "%")
        case .digits(let digits):
            (display, plain) = (digits, digits)
        }
        return Answer(display: display, plain: plain, readAs: text, note: nil)
    }

    private static func result(_ text: String) -> Result? {
        for (opening, isMultiple) in lists where text.hasPrefix(opening) {
            guard let list = wholeNumbers(text.dropFirst(opening.count)) else { return nil }
            return .number(isMultiple ? leastCommonMultiple(list) : Number(list.reduce(0, greatestCommonDivisor)))
        }
        for (pattern, calculate) in patterns {
            if let slots = slots(text, pattern) { return calculate(slots) }
        }
        if text.hasPrefix("0x"), text.hasSuffix(" in decimal") {
            let digits = text.dropFirst(2).dropLast(" in decimal".count)
            guard digits.count <= 12, digits.first != "+", digits.first != "-" else { return nil }
            return Int128(digits, radix: 16).map { .number(Number($0)) }
        }
        return nil
    }

    private static let lists: [(opening: String, isMultiple: Bool)] = [
        ("gcd of ", false), ("gcf of ", false), ("hcf of ", false),
        ("greatest common divisor of ", false), ("greatest common factor of ", false),
        ("lcm of ", true), ("least common multiple of ", true),
    ]

    /// Each `#` is a number.
    private static let patterns: [(String, @Sendable ([Substring]) -> Result?)] = {
        var result: [(String, @Sendable ([Substring]) -> Result?)] = []
        func add(_ patterns: String..., calculate: @escaping @Sendable (Number, Number) -> Result?) {
            for pattern in patterns {
                result.append((pattern, { slots in
                    guard let first = number(slots[0]), let last = number(slots[slots.count - 1]) else { return nil }
                    return calculate(first, last)
                }))
            }
        }
        func addWhole(
            _ patterns: String..., digits: Int, calculate: @escaping @Sendable (Int128, Int128) -> Result?
        ) {
            for pattern in patterns {
                result.append((pattern, { slots in
                    guard let first = whole(slots[0], digits: digits),
                          let last = whole(slots[slots.count - 1], digits: digits) else { return nil }
                    return calculate(first, last)
                }))
            }
        }

        add("half of #") { x, _ in .number(x.divided(by: Number(2))) }
        add("square root of #") { x, _ in .number(x.exact == .zero ? x : x.squareRoot) }
        add("cube root of #") { x, _ in .number(cubeRoot(x)) }
        add("# to the power of #", "# to the power #") { x, exponent in
            guard let count = exponent.exact, count.isInteger, count.numerator < 100 else { return nil }
            return .number(count == .zero ? Number(1) : x.power(exponent))
        }
        addWhole("remainder of # divided by #", "remainder when # is divided by #", digits: 9) { x, y in
            y == 0 ? nil : .number(Number(x % y))
        }
        addWhole("# choose #", digits: 2) { n, k in
            guard k <= n else { return nil }
            // After each step the product is itself a count of choices, so it stays whole.
            return .number((0..<k).reduce(Number(1)) { $0.times(Number(n - $1)).divided(by: Number($1 + 1)) ?? $0 })
        }
        addWhole("# permutation #", digits: 2) { n, k in
            guard k <= n else { return nil }
            return .number((0..<k).reduce(Number(1)) { $0.times(Number(n - $1)) })
        }
        add("greater of # and #", "larger of # and #", "bigger of # and #") { x, y in
            guard let a = x.exact, let b = y.exact else { return nil }
            return .number(Number(max(a, b)))
        }
        add("lesser of # and #", "smaller of # and #") { x, y in
            guard let a = x.exact, let b = y.exact else { return nil }
            return .number(Number(min(a, b)))
        }
        add("midpoint between # and #", "midpoint of # and #") { x, y in .number(x.plus(y).divided(by: Number(2))) }

        add("# is #% of what", "# is # % of what", "# is # percent of what") { x, percent in
            .number(x.times(Number(100)).divided(by: percent))
        }
        add("# is what % of #", "# is what percent of #", "# is what percentage of #",
            "# as % of #", "# as a % of #", "# as percent of #", "# as a percent of #", "# as a percentage of #"
        ) { x, y in .percent(x.divided(by: y)) }
        add("# to # is what %", "# to # is what percent", "percent change from # to #",
            "percentage change from # to #", "% change from # to #"
        ) { x, y in .percent(y.minus(x).divided(by: x)) }

        addWhole("# in hex", "# to hex", "# as hex", "# in hexadecimal", "# to hexadecimal", digits: 15) { x, _ in
            .digits("0x" + String(x, radix: 16, uppercase: true))
        }
        addWhole("# in binary", "# to binary", "# as binary", digits: 15) { x, _ in
            .digits("0b" + String(x, radix: 2))
        }
        return result
    }()

    // MARK: Reading

    /// What stands at each `#`, or nil when the rest of the text differs from the pattern.
    private static func slots(_ text: String, _ pattern: String) -> [Substring]? {
        var rest = text.utf8[...]
        var found: [Substring] = []
        for character in pattern.utf8 {
            if character == UInt8(ascii: "#") {
                let number = rest.prefix { isDigit($0) || $0 == UInt8(ascii: ".") }
                guard !number.isEmpty else { return nil }
                found.append(Substring(number))
                rest = rest[number.endIndex...]
            } else {
                guard rest.first == character else { return nil }
                rest = rest.dropFirst()
            }
        }
        return rest.isEmpty ? found : nil
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

    /// Up to 12 digits and 8 decimals, which every calculation here can take exactly.
    private static func number(_ text: Substring) -> Number? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, (1...12).contains(parts[0].count),
              parts.count == 1 || (1...8).contains(parts[1].count) else { return nil }
        return Number(literal: text)
    }

    private static func whole(_ text: Substring, digits: Int) -> Int128? {
        text.count <= digits ? Int128(text) : nil
    }

    /// `12, 18 and 27`. Not `1,000`, and not 0, of which everything is a divisor.
    private static func wholeNumbers(_ text: Substring) -> [Int128]? {
        var parts = text.components(separatedBy: ", ")
        if let last = parts.popLast() {
            let ends = last.components(separatedBy: " and ")
            guard ends.count <= 2 else { return nil }
            if ends.count == 1, last.hasPrefix("and ") {
                parts.append(String(last.dropFirst(4)))
            } else {
                parts += ends
            }
        }
        let numbers = parts.compactMap { part -> Int128? in
            guard part.utf8.count <= 9, part.utf8.allSatisfy(isDigit), part.first != "0" else { return nil }
            return Int128(part)
        }
        return numbers.count == parts.count && numbers.count > 1 ? numbers : nil
    }

    // MARK: Calculating

    /// Each number adds the factor that the ones before it do not have yet, so only the product can
    /// become too large to be exact.
    private static func leastCommonMultiple(_ list: [Int128]) -> Number {
        var result = Number(1)
        for (index, number) in list.enumerated() {
            let shared = list[..<index].reduce(Int128(1)) { shared, earlier in
                let divisor = greatestCommonDivisor(number, earlier)
                return shared / greatestCommonDivisor(shared, divisor) * divisor
            }
            result = result.times(Number(number / shared))
        }
        return result
    }

    private static func cubeRoot(_ number: Number) -> Number? {
        guard let exact = number.exact, exact != .zero else { return number.exact == .zero ? number : nil }
        if let top = wholeCubeRoot(exact.numerator), let bottom = wholeCubeRoot(exact.denominator),
           let root = ExactNumber(top, over: bottom) {
            return Number(root)
        }
        let root = cbrt(number.value)
        return Number(value: root, error: 4 * root.ulp)
    }

    private static func wholeCubeRoot(_ value: Int128) -> Int128? {
        let guess = Int128(cbrt(Double(value)))
        return [guess - 1, guess, guess + 1].first { $0 * $0 * $0 == value }
    }
}
