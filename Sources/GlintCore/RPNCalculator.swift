import Foundation

/// Reads postfix: `3 4 + 2 *` is (3 + 4) × 2. The arithmetic, units and functions are `ExpressionParser`'s.
struct RPNCalculator {
    private typealias Failure = ExpressionParser.Failure

    /// How tightly the outermost operation of a reading binds.
    private enum Level: Int, Comparable {
        case share, sum, product, negative, power, factorial, atom

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    private struct Item {
        /// Its text is the infix reading.
        var value: ExpressionParser.Value
        var level: Level
        /// `-5` as typed, which may stand after `^` without brackets.
        var isNegativeNumber = false
        /// `17 mod 6` and `17 mod 6 × 5`, which bind like a product but need brackets after `×`.
        var hasRemainder = false
        /// The ordinary rule: an angle without a unit needs a pi.
        var usesPi = false
        /// What its answer shows: a fraction, and the note about the rates.
        var hasFraction = false
        var hasCrossedCurrencies = false

        var text: String { value.text }
        func text(above level: Level) -> String { self.level > level ? text : "(\(text))" }
    }

    /// Everything of the input was read.
    private struct Outcome {
        var parser: ExpressionParser
        var stack: [Item]
        /// How many numbers and operations there were.
        var count: Int
        var hasCalculated: Bool
        var endsWithCalculation: Bool
        /// `10 20 min`, which could be 20 minutes.
        var endsWithUnclearMinimum = false
    }

    private static let functions: Set<String> = [
        "sqrt", "cbrt", "ln", "log", "log2", "log10", "exp", "abs", "round", "floor", "ceil", "sin", "cos", "tan",
        "asin", "acos", "atan", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
    ]
    private static let changes: Set<String> = ["neg", "chs", "inv", "sq"]
    private static let stackWords: Set<String> = ["dup", "swap", "drop", "over", "rot", "clear"]
    private static let wholeStack: Set<String> = ["sum", "mean", "min", "max", "product"]
    private static let constants: Set<String> = ["pi", "π", "e"]
    private static let words = functions.union(changes).union(stackWords).union(wholeStack).union(constants)
        .union(["mod"])
    private static let operators: [Substring: String] = [
        "+": "+", "-": "-", "−": "-", "*": "*", "×": "*", "·": "*", "/": "/", "÷": "/", "^": "^", "**": "^",
        "%": "%", "!": "!",
    ]
    private static let operatorSigns = Set("+-−*×·/÷^%!")

    /// `dup +` doubles a reading and `dup *` an exponent, so both have a limit. Without `dup` and `over`,
    /// no input reaches it.
    private static let longestText = 2_000
    private static let largestExponent = 99
    private static let shownItems = 8

    private var words: [Substring]
    private let locale: Locale
    private let rates: RateStore.Snapshot?
    /// With the mode, `%` works and an unfinished input counts.
    private let hasMode: Bool

    /// Without the mode, RPN gets only what `ordinary` has no answer for. `rpn 3 4` turns it on for one input.
    static func answer(
        _ input: String, usesRPN: Bool, rates: RateStore.Snapshot?, locale: Locale, ordinary: () -> Answer?
    ) -> Answer? {
        let words = input.split(whereSeparator: \.isWhitespace)
        let isForced = words.first?.lowercased() == "rpn" && words.count > 1
        guard !NumberText(locale: locale).isAmbiguous(input, spaceSeparates: usesRPN || isForced) else { return nil }
        if isForced {
            let forced = RPNCalculator(words.dropFirst(), rates, locale, hasMode: true)
            let outcomes = forced.outcomes()
            return forced.result(outcomes) ?? forced.unfinished(outcomes)?.answer
        }
        guard usesRPN else {
            if let answer = ordinary() { return answer }
            let calculator = RPNCalculator(words[...], rates, locale, hasMode: false)
            guard let answer = calculator.result(calculator.outcomes()),
                  !calculator.isUnfinishedInfix(words, answer) else { return nil }
            return answer
        }
        let calculator = RPNCalculator(words[...], rates, locale, hasMode: true)
        let outcomes = calculator.outcomes()
        if let answer = calculator.result(outcomes) { return answer }
        guard let (answer, hasCalculated) = calculator.unfinished(outcomes) else { return ordinary() }
        // `100 -20` and `8 -3 -2`.
        if !hasCalculated, calculator.words.dropFirst().contains(where: { $0.count > 1 && "-−".contains($0.first!) }),
           let answer = ordinary() { return answer }
        // `2 3/8 + 1/4` is a stack of two, but also a finished calculation.
        return hasCalculated ? ExpressionParser.answer(input, rates: rates, locale: locale) ?? answer : answer
    }

    private init(_ words: ArraySlice<Substring>, _ rates: RateStore.Snapshot?, _ locale: Locale, hasMode: Bool) {
        self.words = words.flatMap(Self.split)
        self.rates = rates
        self.locale = locale
        self.hasMode = hasMode
    }

    /// `4+` as `4` and `+`. Not `10/5!`, where the sign belongs to the 5.
    private static func split(_ word: Substring) -> [Substring] {
        let end = word.lastIndex { !operatorSigns.contains($0) }.map(word.index(after:)) ?? word.startIndex
        guard end != word.startIndex, end != word.endIndex else { return [word] }
        let (body, sign) = (word[..<end], word[end...])
        if body.contains("/"), !["+", "-", "*", "/"].contains(operators[sign]) { return [word] }
        return [body, sign]
    }

    // MARK: Answer

    /// `2 3/8 *` and `$20 -3 * sqrt`, on the way to `2 3/8 * 4` and `$20 -3 * sqrt(4) * $1`. Not when infix has the
    /// same value so far, as in `2 3/8 +`.
    private func isUnfinishedInfix(_ typed: [Substring], _ answer: Answer) -> Bool {
        let names = Self.functions.union(Self.changes).union(["!"])
        var body = words[...]
        while let last = body.last, names.contains(last.lowercased()) { body.removeLast() }
        let ending = words[body.endIndex...]
        guard let sign = body.last, Self.isBinary(sign) else { return false }
        if ending.isEmpty, let word = typed.last, word.count > 1, word.hasSuffix("/") { return true }
        var part = self
        part.words = Array(body)
        body.removeLast()
        if !["+", "-"].contains(Self.operators[sign]), body.count > 1, let last = body.last,
           last.count > 1, "-−".contains(last.first ?? " ") { return true }
        // The start of a negative number, as in `2 3/8 * -`.
        if Self.operators[sign] == "-", let before = body.last, Self.isBinary(before) {
            return isInfix(body.dropLast())
        }
        let infix = ExpressionParser.reading(body.joined(separator: " "), rates: rates, locale: locale)
        guard infix.isValue || isInfix(body) else { return false }
        // `sqrt` could be the start of `sqrt(4)`. Nothing infix starts with `neg`.
        guard !ending.contains(where: { Self.functions.contains($0.lowercased()) || $0.lowercased() == "sq" })
        else { return true }
        let value = ending.isEmpty ? answer : part.result(part.outcomes())
        return infix.answer == nil || infix.answer?.display != value?.display
    }

    private static func isBinary(_ word: Substring) -> Bool {
        word.lowercased() == "mod" || operators[word].map { $0 != "!" } == true
    }

    /// Whether signs and numbers take turns, whatever the units: `$20 -3 * 2` is no sum yet, but `$20 -3 * 2 * $1` is.
    private func isInfix(_ words: ArraySlice<Substring>) -> Bool {
        func isUnit(_ index: Int) -> Bool {
            guard index < words.endIndex, !startsNumber(words[index]), Self.operators[words[index]] == nil
            else { return false }
            let name = words[index].lowercased()
            // `4 sq ft`, not `4 sq`.
            return name == "sq" ? isUnit(index + 1) : name == "min" || !Self.words.contains(name)
        }
        var needsNumber = true
        var start = words.startIndex, index = words.startIndex
        while index < words.endIndex {
            let word = words[index]
            var end = index + 1
            if startsNumber(word) || Self.constants.contains(word.lowercased()) {
                while isUnit(end) { end += 1 }
                if !needsNumber, !"-−".contains(word.first ?? " ") {
                    // Only `2 3/8`, `2 h 30 min` and `2 pi` have no sign between them.
                    let first = words[start].drop { "-−".contains($0) }
                    let text = ([first] + words[(start + 1)..<end]).joined(separator: " ")
                    guard ExpressionParser.reading(text, rates: rates, locale: locale).isValue else { return false }
                }
                (start, needsNumber) = (index, false)
            } else if Self.isBinary(word) {
                guard !needsNumber || Self.operators[word] == "-" else { return false }
                needsNumber = true
            } else if word != "!" || needsNumber {
                return false
            }
            index = end
        }
        return !needsNumber
    }

    /// `5 min 30 s +` has minutes and `3 4 min` the smallest number. All of an input is read the one way or the
    /// other, minutes first.
    private func outcomes() -> [Outcome] {
        let hasMinimum = words.contains { $0.lowercased() == "min" }
        return (hasMinimum ? [true, false] : [true]).compactMap { try? read(minIsUnit: $0) }
    }

    /// The answer of a finished calculation. Nil when both meanings of `min` give one and they differ.
    private func result(_ outcomes: [Outcome]) -> Answer? {
        let answers = outcomes.filter {
            $0.stack.count == 1 && $0.hasCalculated
                && (hasMode || $0.endsWithCalculation && !$0.endsWithUnclearMinimum)
        }.compactMap { outcome in answer(outcome.stack[0], outcome.parser) }
        guard let first = answers.first, answers.allSatisfy({ $0.display == first.display }) else { return nil }
        return first
    }

    /// The top of the stack, with the rest in the note. A single number is no calculation.
    private func unfinished(_ outcomes: [Outcome]) -> (answer: Answer, hasCalculated: Bool)? {
        guard let outcome = outcomes.first, outcome.count > 1, !outcome.stack.isEmpty else { return nil }
        let shown = outcome.stack.suffix(Self.shownItems)
        let answers = shown.compactMap { answer($0, outcome.parser) }
        guard answers.count == shown.count, let top = answers.last else { return nil }
        let dots = shown.count < outcome.stack.count ? ["..."] : []
        func list(_ texts: [String]) -> String { (dots + texts).joined(separator: ", ") }
        return (
            Answer(
                display: top.display, plain: top.plain, readAs: list(answers.map(\.readAs)),
                note: "Stack: " + list(answers.map(\.display))),
            outcome.hasCalculated)
    }

    private func answer(_ item: Item, _ parser: ExpressionParser) -> Answer? {
        var parser = parser
        parser.hasFraction = item.hasFraction
        parser.hasCrossedCurrencies = item.hasCrossedCurrencies
        return try? parser.answer(item.value, nil, isCertain: true)
    }

    // MARK: Reading

    private func read(minIsUnit: Bool) throws -> Outcome {
        var outcome = Outcome(
            parser: ExpressionParser(rates: rates, numbers: NumberText(locale: locale)), stack: [], count: 0,
            hasCalculated: false, endsWithCalculation: false)
        var index = 0
        while index < words.count {
            let word = words[index]
            let name = word.lowercased()
            outcome.count += 1
            outcome.endsWithCalculation = false
            outcome.endsWithUnclearMinimum = false
            outcome.parser.hasFraction = false
            outcome.parser.hasCrossedCurrencies = false
            if startsNumber(word) {
                var (item, length) = try number(at: index, minIsUnit: minIsUnit, &outcome.parser)
                item.hasFraction = outcome.parser.hasFraction
                outcome.stack.append(item)
                index += length
                continue
            }
            index += 1
            if Self.constants.contains(name), let (quantity, text) = Constants.byName[name] {
                let value = ExpressionParser.Value(quantity: quantity, text: text)
                outcome.stack.append(Item(value: value, level: .atom, usesPi: name != "e"))
                continue
            }
            // A number comes first.
            guard outcome.count > 1 else { throw Failure() }
            if Self.stackWords.contains(name) {
                try move(name, &outcome.stack)
                continue
            }
            var item: Item
            let before = outcome.stack
            if let sign = Self.operators[word] ?? (name == "mod" ? name : nil), sign != "!" {
                guard sign != "%" || hasMode else { throw Failure() }
                let right = try pop(&outcome.stack), left = try pop(&outcome.stack)
                item = try combine(left, right, sign, &outcome.parser)
            } else if Self.wholeStack.contains(name) {
                item = try reduce(outcome.stack, name, &outcome.parser)
                outcome.endsWithUnclearMinimum = name == "min"
                    && outcome.stack.allSatisfy(\.value.quantity.units.isEmpty)
                outcome.stack = []
            } else {
                item = try change(pop(&outcome.stack), name, &outcome.parser)
            }
            let used = before[outcome.stack.count...]
            item.hasFraction = outcome.parser.hasFraction || used.contains(where: \.hasFraction)
            item.hasCrossedCurrencies = outcome.parser.hasCrossedCurrencies
                || used.contains(where: \.hasCrossedCurrencies)
            outcome.stack.append(try checked(item))
            outcome.hasCalculated = true
            outcome.endsWithCalculation = true
        }
        return outcome
    }

    private func startsNumber(_ word: Substring) -> Bool {
        let body = word.first.map { "-−".contains($0) } == true ? word.dropFirst() : word
        guard let first = body.first else { return false }
        return first.isASCII && first.isNumber || ".$€£¥".contains(first)
    }

    private static func namesMinutes(_ word: Substring) -> Bool {
        word.lowercased().split { !$0.isLetter }.contains { ["min", "mins", "minute", "minutes"].contains($0) }
    }

    /// The number at `start` with the longest unit after it, and how many words that takes.
    private func number(
        at start: Int, minIsUnit: Bool, _ parser: inout ExpressionParser
    ) throws -> (Item, Int) {
        let isNegative = "-−".contains(words[start].first ?? " ")
        let body = isNegative ? words[start].dropFirst() : words[start]
        // The longest name of a unit has five words, and `sq` starts some: `4 sq ft`.
        // One `min` at most, `2 min 3 min min` ends with the smallest.
        var hasMinutes = Self.namesMinutes(words[start])
        let unit = words[(start + 1)...].prefix(6).prefix { word in
            let name = word.lowercased()
            if Self.namesMinutes(word) {
                if hasMinutes { return false }
                hasMinutes = true
            }
            return !startsNumber(word) && Self.operators[word] == nil
                && (!Self.words.contains(name) || name == "sq" || name == "min" && minIsUnit)
        }
        for count in stride(from: unit.count, through: 0, by: -1) {
            let text = ([body] + unit.prefix(count)).joined(separator: " ")
            guard var value = parser.operand(text) else { continue }
            let isPlain = value.quantity.units.isEmpty && !value.isFraction
            if isNegative {
                value.quantity.number = value.quantity.number.negated
                value.text = "-" + value.text
            }
            let isNegativeNumber = isNegative && isPlain
            // `3/8` and `2 kg` need brackets where a product does. `$5` does not, but they do no harm.
            let level: Level = !isPlain ? .product : isNegative ? .negative : .atom
            return (Item(value: value, level: level, isNegativeNumber: isNegativeNumber), count + 1)
        }
        throw Failure()
    }

    private func pop(_ stack: inout [Item]) throws -> Item {
        guard let item = stack.popLast() else { throw Failure() }
        return item
    }

    private func checked(_ item: Item) throws -> Item {
        guard item.value.quantity.number.isFinite, item.text.utf8.count <= Self.longestText,
              item.value.quantity.units.allSatisfy({ abs($0.exponent) <= Self.largestExponent })
        else { throw Failure() }
        return item
    }

    // MARK: Operations

    private func move(_ name: String, _ stack: inout [Item]) throws {
        let needed = ["dup": 1, "drop": 1, "swap": 2, "over": 2, "rot": 3][name] ?? 0
        guard stack.count >= needed else { throw Failure() }
        let end = stack.count
        switch name {
        case "dup": stack.append(stack[end - 1])
        case "drop": stack.removeLast()
        case "swap": stack.swapAt(end - 1, end - 2)
        case "over": stack.append(stack[end - 2])
        // The third comes to the top.
        case "rot": stack.append(stack.remove(at: end - 3))
        default: stack = []
        }
    }

    private func combine(
        _ left: Item, _ right: Item, _ sign: String, _ parser: inout ExpressionParser
    ) throws -> Item {
        var value: ExpressionParser.Value
        let level: Level
        switch sign {
        case "+", "-":
            value = try parser.add(left.value, right.value, isMinus: sign == "-")
            value.text = "\(left.text) \(sign) \(sign == "+" ? right.text : right.text(above: .sum))"
            level = .sum
        case "*", "/":
            try parser.noteCurrencies(left.value.quantity.units, right.value.quantity.units)
            let (a, b) = (left.value.quantity, right.value.quantity)
            value = left.value
            value.quantity = try parser.require(sign == "*" ? a.times(b) : a.divided(by: b))
            let needsNone = sign == "*" && right.level == .product && !right.hasRemainder
            value.text = left.text(above: .sum) + (sign == "*" ? " × " : " ÷ ")
                + (needsNone ? right.text : right.text(above: .product))
            level = .product
        case "mod":
            value = try parser.remainder(left.value, right.value)
            value.text = "\(left.text(above: .sum)) mod \(right.text(above: .product))"
            level = .product
        case "^":
            value = left.value
            value.quantity = try parser.require(left.value.quantity.power(right.value.quantity))
            value.text = left.text(above: .power) + "^"
                + (right.isNegativeNumber ? right.text : right.text(above: .negative))
            level = .power
        default:
            // `200 15 %` is 15% of 200.
            guard right.value.quantity.units.isEmpty, !left.value.quantity.isPointOnScale,
                  let hundredth = right.value.quantity.number.divided(by: Number(100)) else { throw Failure() }
            value = left.value
            value.quantity.number = value.quantity.number.times(hundredth)
            let share = right.isNegativeNumber ? right.text : right.text(above: .factorial)
            let isProduct = left.level == .product && !left.hasRemainder
            value.text = "\(share)% of \(isProduct ? left.text : left.text(above: .negative))"
            level = .share
        }
        value.isFraction = false
        let hasRemainder = sign == "mod" || level == .product && left.level == .product && left.hasRemainder
        return Item(value: value, level: level, hasRemainder: hasRemainder, usesPi: left.usesPi || right.usesPi)
    }

    private func change(_ item: Item, _ name: String, _ parser: inout ExpressionParser) throws -> Item {
        var result = item
        result.value.isFraction = false
        result.isNegativeNumber = false
        result.hasRemainder = false
        switch name {
        case "neg", "chs":
            result.value.quantity.number = item.value.quantity.number.negated
            result.value.text = "-" + item.text(above: .negative)
            result.level = .negative
        case "inv":
            result.value.quantity = try parser.require(Quantity(number: Number(1)).divided(by: item.value.quantity))
            result.value.text = "1 ÷ " + item.text(above: .product)
            result.level = .product
        case "sq":
            result.value.quantity = try parser.require(item.value.quantity.power(Quantity(number: Number(2))))
            result.value.text = item.text(above: .power) + "^2"
            result.level = .power
        case "!":
            guard item.value.quantity.units.isEmpty, let whole = item.value.quantity.number.exact, whole.isInteger
            else { throw Failure() }
            result.value.quantity.number = try parser.require(ExpressionParser.factorial(whole.numerator))
            // `3!!` would be a double factorial.
            result.value.text = item.text(above: .factorial) + "!"
            result.level = .factorial
        default:
            guard Self.functions.contains(name) else { throw Failure() }
            result.value = try parser.call(name, [item.value], usesPi: item.usesPi)
            // `asin` answers in degrees, but its text is that of a function.
            result.level = .atom
        }
        return result
    }

    private func reduce(_ stack: [Item], _ name: String, _ parser: inout ExpressionParser) throws -> Item {
        guard stack.count > 1, var result = stack.first else { throw Failure() }
        guard name == "min" || name == "max" else {
            for item in stack.dropFirst() {
                result = try checked(combine(result, item, name == "product" ? "*" : "+", &parser))
            }
            guard name == "mean" else { return result }
            let count = ExpressionParser.Value(quantity: Quantity(number: Number(Int128(stack.count))), text: "\(stack.count)")
            return try combine(result, Item(value: count, level: .atom), "/", &parser)
        }
        guard stack.reduce(0, { $0 + $1.text.utf8.count }) <= Self.longestText else { throw Failure() }
        for item in stack.dropFirst() {
            let (best, other) = (result.value.quantity, item.value.quantity)
            guard !best.isPointOnScale, !other.isPointOnScale, best.dimensions == other.dimensions
            else { throw Failure() }
            try parser.noteCurrencies(best.units, other.units)
            let difference = try parser.require(other.converted(to: best.units)).number.minus(best.number)
            guard difference.isFinite else { throw Failure() }
            if name == "min" ? difference.value < 0 : difference.value > 0 { result = item }
        }
        result.value.text = "\(name)(\(stack.map(\.text).joined(separator: ", ")))"
        result.value.isFraction = false
        result.level = .atom
        result.isNegativeNumber = false
        result.hasRemainder = false
        result.usesPi = stack.contains(where: \.usesPi)
        return result
    }
}
