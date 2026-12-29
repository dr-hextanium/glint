import Foundation

/// Reads and calculates `2 3/8 + 1/4`, `50 kg * 9.8 m/s^2 in newtons` or `15% of 80`.
/// Everything that is unknown or could be read in two ways gives nil.
struct ExpressionParser {
    struct Failure: Error {}

    struct Value {
        var quantity: Quantity
        var text: String
        var isPercent = false
        /// A lone literal, where `1/2` before `^` or `(` is ambiguous.
        var isFraction = false
    }

    enum Target {
        case units([UnitPower], text: String)
        case percent, fraction, decimal
    }

    private var tokens: [Token]
    private let rates: RateStore.Snapshot?
    private let numbers: NumberText
    private var index = 0
    private var depth = 0
    var hasFraction = false
    private var hasCalculated = false
    var hasCrossedCurrencies = false
    private var notes: [String] = []
    private var tipBase: Number?
    /// The last operator was a division or `mod`, after which `2(3)` and `2pi` are ambiguous.
    private var isAfterDivision = false

    static func answer(
        _ input: String, rates: RateStore.Snapshot?, locale: Locale
    ) -> Answer? {
        let numbers = NumberText(locale: locale)
        guard !numbers.isAmbiguous(input), let tokens = tokenize(input), !tokens.isEmpty else { return nil }
        var parser = ExpressionParser(tokens: tokens, rates: rates, numbers: numbers)
        return try? parser.run()
    }

    /// The answer of an infix text, also of a lone `2 3/8` or `2 h 30 min`, which `answer` leaves out.
    static func reading(_ input: String, rates: RateStore.Snapshot?, locale: Locale) -> (isValue: Bool, answer: Answer?) {
        var parser = ExpressionParser(
            tokens: tokenize(input) ?? [], rates: rates, numbers: NumberText(locale: locale))
        guard let value = try? parser.sum(), parser.current == nil else { return (false, nil) }
        return (true, try? parser.answer(value, nil, isCertain: true))
    }

    init(tokens: [Token] = [], rates: RateStore.Snapshot?, numbers: NumberText) {
        self.tokens = tokens
        self.rates = rates
        self.numbers = numbers
    }

    // MARK: Tokens

    private var current: Token? { tokens.indices.contains(index) ? tokens[index] : nil }
    private func peek(_ offset: Int = 1) -> Token? {
        tokens.indices.contains(index + offset) ? tokens[index + offset] : nil
    }

    private mutating func take(_ symbol: String) -> Bool {
        guard current?.is(symbol) == true else { return false }
        index += 1
        return true
    }

    private mutating func takeWords(_ words: String...) -> Bool {
        for (offset, word) in words.enumerated() where peek(offset)?.word?.lowercased() != word {
            return false
        }
        index += words.count
        return true
    }

    func require<T>(_ value: T?) throws -> T {
        guard let value else { throw Failure() }
        return value
    }

    // MARK: Answer

    private mutating func run() throws -> Answer {
        let value = try sum()
        var target: Target?
        if let word = current?.word?.lowercased(), ["in", "to", "as", "into"].contains(word) {
            index += 1
            target = try parseTarget()
        }
        guard current == nil, hasCalculated || target != nil else { throw Failure() }
        return try answer(value, target)
    }

    private mutating func parseTarget() throws -> Target {
        if takeWords("a", "fraction") || takeWords("fraction") { return .fraction }
        if takeWords("a", "decimal") || takeWords("decimal") { return .decimal }
        if take("%") || takeWords("percent") || takeWords("a", "percent") { return .percent }
        for symbol in Self.currencySymbols where take(symbol) {
            let units = [UnitPower(unit: try require(currency(symbol)), exponent: 1)]
            return .units(units, text: Quantity.symbol(units))
        }
        let start = index
        let units = try require(parseUnits())
        guard index > start else { throw Failure() }
        return .units(units, text: Quantity.symbol(units))
    }

    /// `isCertain` when the input has only one reading, which `10/2.5 kg` has not.
    mutating func answer(_ value: Value, _ target: Target?, isCertain: Bool = false) throws -> Answer {
        var result = value.quantity
        var text = value.text
        var showsPercent = value.isPercent
        var showsFraction = hasFraction
        switch target {
        case .units(let units, let name):
            guard !value.isPercent else { throw Failure() }
            try noteCurrencies(result.units, units)
            result = try require(result.converted(to: units))
            text += " in " + name
            showsFraction = false
            for part in units { addNote(part.unit) }
        case .percent:
            guard result.units.isEmpty, !value.isPercent else { throw Failure() }
            showsPercent = true
            text += " as %"
        case .fraction:
            guard result.units.isEmpty, result.number.exact != nil else { throw Failure() }
            (showsFraction, showsPercent) = (true, false)
            text += " as fraction"
        case .decimal:
            guard result.units.isEmpty else { throw Failure() }
            (showsFraction, showsPercent) = (false, false)
            text += " as decimal"
        case nil:
            guard !result.isPointOnScale else { throw Failure() }
            result = try require(result.simplified())
            // `10/2.5 kg` is 4 kg to some and 4 per kg to others.
            guard isCertain || result.units.isEmpty || result.units.contains(where: { $0.exponent > 0 })
            else { throw Failure() }
        }
        for part in value.quantity.units { addNote(part.unit) }
        guard result.number.isFinite, result.number.isCertain else { throw Failure() }

        if showsPercent {
            let percent = result.number.times(Number(100))
            return Answer(
                display: numbers.display(percent) + "%", plain: numbers.plain(percent) + "%",
                readAs: text, note: notes.first)
        }
        var format = numbers
        let isMoney = result.units.contains { $0.unit.isMoney }
        // Dollars times euros mean nothing.
        guard !isMoney || result.units.allSatisfy({ !$0.unit.isMoney || $0.exponent == 1 })
        else { throw Failure() }
        if isMoney { format.decimals = abs(result.number.value) >= 1 ? 2 : 6 }
        /// `11.50`, not `11.5`.
        func cents(_ text: String) -> String {
            isMoney && text.dropLast().last.map { ".,".contains($0) } == true ? text + "0" : text
        }
        let display = cents(format.display(result.number)), plain = cents(format.plain(result.number))
        if hasCrossedCurrencies, let rates {
            notes.append("ECB rate, " + rates.dateText(numbers.locale))
        }
        if let base = tipBase, target == nil {
            notes.append("total " + cents(format.display(result.number.plus(base))))
        }
        let suffix = { Quantity.suffix(result.units, after: $0) }
        if showsFraction, !isMoney, let exact = result.number.exact, !exact.isInteger,
           exact.denominator <= 1_000_000 {
            let fraction = numbers.fraction(exact)
            return Answer(
                display: fraction + suffix(fraction), plain: fraction + suffix(fraction),
                readAs: text, note: ([display + suffix(display)] + notes).joined(separator: ", "))
        }
        return Answer(
            display: display + suffix(display), plain: plain + suffix(plain), readAs: text,
            note: notes.isEmpty ? nil : notes.joined(separator: ", "))
    }

    private mutating func addNote(_ unit: Unit) {
        if let note = unit.note, !notes.contains(note) { notes.append(note) }
    }

    /// One currency needs no rates, two do.
    mutating func noteCurrencies(_ left: [UnitPower], _ right: [UnitPower]) throws {
        let codes = Set((left + right).filter(\.unit.isMoney).map(\.unit.symbol))
        guard codes.count > 1 else { return }
        guard rates != nil else { throw Failure() }
        hasCrossedCurrencies = true
    }

    // MARK: Arithmetic

    private mutating func sum() throws -> Value {
        depth += 1
        defer { depth -= 1 }
        guard depth < 30 else { throw Failure() }
        var left = try product()
        while true {
            let isMinus: Bool
            if take("+") || takeWords("plus") {
                isMinus = false
            } else if take("-") || takeWords("minus") {
                isMinus = true
            } else {
                return left
            }
            hasCalculated = true
            isAfterDivision = false
            let right = try product()
            tipBase = nil
            if right.isPercent {
                // `$10 + 15% tip`
                for word in isMinus ? ["discount", "off"] : ["tip", "tax", "vat"] where takeWords(word) { break }
            }
            left = try add(left, right, isMinus: isMinus)
        }
    }

    mutating func add(_ left: Value, _ right: Value, isMinus: Bool) throws -> Value {
        let text = left.text + (isMinus ? " - " : " + ") + right.text
        let signed = isMinus ? right.quantity.number.negated : right.quantity.number
        guard !left.quantity.isPointOnScale, !right.quantity.isPointOnScale else { throw Failure() }
        if right.isPercent, !left.isPercent {
            // `80 + 20%` is 20% of the 80.
            var result = left.quantity
            result.number = result.number.times(Number(1).plus(signed))
            return Value(quantity: result, text: text)
        }
        guard left.isPercent == right.isPercent,
              left.quantity.dimensions == right.quantity.dimensions,
              let other = right.quantity.converted(to: left.quantity.units) else { throw Failure() }
        try noteCurrencies(left.quantity.units, right.quantity.units)
        var result = left.quantity
        result.number = result.number.plus(isMinus ? other.number.negated : other.number)
        return Value(quantity: result, text: text, isPercent: left.isPercent)
    }

    private mutating func product() throws -> Value {
        var left = try unary()
        while true {
            var isDivision = false
            var isRemainder = false
            if take("*") || takeWords("times") || takeWords("multiplied", "by") || takeTimesSign() {
            } else if take("/") || takeWords("divided", "by") {
                isDivision = true
            } else if takeWords("mod") {
                isRemainder = true
            } else if current?.is("%") == true, !left.isPercent {
                index += 1
                isRemainder = true
            } else if takeWords("at") {
                left = try rate(left, unary())
                continue
            } else {
                return left
            }
            hasCalculated = true
            isAfterDivision = isDivision || isRemainder
            let right = try unary()
            tipBase = nil
            // `12 / 3/4`
            if isDivision, right.isFraction { throw Failure() }
            if isRemainder {
                left = try remainder(left, right)
                continue
            }
            try noteCurrencies(left.quantity.units, right.quantity.units)
            let result = isDivision
                ? left.quantity.divided(by: right.quantity) : left.quantity.times(right.quantity)
            left = Value(
                quantity: try require(result),
                text: left.text + (isDivision ? " ÷ " : " × ") + right.text)
        }
    }

    /// `3 hours at $15/hour`, `4 at $2.50`, `2 h at 60 mph`. Not `5 at 3`.
    private mutating func rate(_ left: Value, _ right: Value) throws -> Value {
        hasCalculated = true
        isAfterDivision = false
        tipBase = nil
        try noteCurrencies(left.quantity.units, right.quantity.units)
        guard !left.isPercent, !right.isPercent, !right.quantity.units.isEmpty,
              !left.quantity.units.contains(where: \.unit.isMoney),
              left.quantity.units.isEmpty == (right.quantity.units.count == 1 && right.quantity.units[0].unit.isMoney),
              let total = left.quantity.times(right.quantity)?.simplified(),
              total.units.count == 1, total.units[0].exponent == 1 else { throw Failure() }
        return Value(quantity: total, text: left.text + " at " + right.text)
    }

    /// The `x` in `5 x 3` and `1920x1080`.
    private mutating func takeTimesSign() -> Bool {
        guard current?.word?.lowercased() == "x", let next = peek(), next.isNumeric || next.is("(")
        else { return false }
        index += 1
        return true
    }

    func remainder(_ left: Value, _ right: Value) throws -> Value {
        guard left.quantity.units.isEmpty, right.quantity.units.isEmpty, !right.isPercent,
              let top = left.quantity.number.exact, let bottom = right.quantity.number.exact,
              // Languages disagree about negative remainders.
              top >= .zero, bottom > .zero,
              let ratio = top.divided(by: bottom),
              let whole = ExactNumber(ratio.numerator / ratio.denominator).times(bottom),
              let rest = top.minus(whole) else { throw Failure() }
        return Value(quantity: Quantity(number: Number(rest)), text: left.text + " mod " + right.text)
    }

    private mutating func unary() throws -> Value {
        if take("-") {
            var value = try unarySafely()
            value.quantity.number = value.quantity.number.negated
            value.text = "-" + value.text
            return value
        }
        if take("+") { return try unarySafely() }
        return try percentPhrase()
    }

    private mutating func unarySafely() throws -> Value {
        depth += 1
        defer { depth -= 1 }
        guard depth < 30 else { throw Failure() }
        return try unary()
    }

    /// `15% of 80`, `20% off 50`, `8% on 50`, `20% tip on 80`, `1/2 of 80`.
    private mutating func percentPhrase() throws -> Value {
        if let value = try sharePhrase() { return value }
        let left = try implicitProduct()
        guard left.isPercent || left.isFraction, let word = current?.word?.lowercased() else {
            return left
        }
        let isTip = left.isPercent && takeWords("tip", "on")
        guard isTip || takeWords("of") || left.isPercent && (takeOff() || takeWords("on"))
        else { return left }
        hasCalculated = true
        let right = try implicitProduct()
        guard !right.isPercent, !right.quantity.isPointOnScale else { throw Failure() }
        var result = right.quantity
        let share = left.quantity.number
        switch word {
        case "off": result.number = result.number.times(Number(1).minus(share))
        case "on": result.number = result.number.times(Number(1).plus(share))
        default: result.number = result.number.times(share)
        }
        if isTip { tipBase = right.quantity.number }
        return Value(
            quantity: result, text: "\(left.text) \(isTip ? "tip on" : word) \(right.text)")
    }

    /// The `off` in `20% off $50`, not the one in `$80 - 25% off`.
    private mutating func takeOff() -> Bool {
        guard let next = peek(), !next.is("+"), !next.is("-") else { return false }
        return takeWords("off")
    }

    /// `quarter of 80`, `two thirds of 9`, `half a mile`, `twice 15`.
    private mutating func sharePhrase() throws -> Value? {
        depth += 1
        defer { depth -= 1 }
        guard depth < 30 else { throw Failure() }
        if takeWords("half", "a") || takeWords("half", "an") {
            let units = try require(parseUnits(afterNumber: true))
            guard let half = ExactNumber(1, over: 2) else { throw Failure() }
            let quantity = Quantity(number: Number(half), units: units)
            guard !quantity.isPointOnScale else { throw Failure() }
            hasCalculated = true
            return Value(quantity: quantity, text: "half a " + Quantity.symbol(units))
        }
        for (words, top, bottom) in [("two thirds", 2, 3), ("three quarters", 3, 4)] as [(String, Int128, Int128)] {
            let parts = words.components(separatedBy: " ")
            guard takeWords(parts[0], parts[1], "of") else { continue }
            return try share(ExactNumber(top, over: bottom), of: words + " of ")
        }
        let hasArticle = ["a", "one"].contains(current?.word?.lowercased() ?? "")
        let word = (hasArticle ? peek() : current)?.word?.lowercased() ?? ""
        let factor: ExactNumber?, isShare = peek(hasArticle ? 2 : 1)?.word?.lowercased() == "of"
        switch word {
        case "half" where isShare: factor = ExactNumber(1, over: 2)
        case "third" where isShare: factor = ExactNumber(1, over: 3)
        case "quarter" where isShare: factor = ExactNumber(1, over: 4)
        case "twice" where !hasArticle, "double" where !hasArticle: factor = ExactNumber(2)
        case "triple" where !hasArticle: factor = ExactNumber(3)
        default: return nil
        }
        index += 1 + (hasArticle ? 1 : 0) + (isShare ? 1 : 0)
        return try share(factor, of: word + (isShare ? " of " : " "))
    }

    private mutating func share(_ factor: ExactNumber?, of words: String) throws -> Value {
        let factor = try require(factor)
        hasCalculated = true
        var value = try percentPhrase()
        guard !value.isPercent, !value.quantity.isPointOnScale else { throw Failure() }
        value.quantity.number = value.quantity.number.times(Number(factor))
        value.text = words + value.text
        value.isFraction = false
        tipBase = nil
        return value
    }

    /// `2(3 + 4)`, `2(3)^2`, `2pi`: a power binds tighter. `8/2(2 + 2)` could mean two things.
    private mutating func implicitProduct() throws -> Value {
        var left = try power()
        while let next = current, startsImplicitFactor() {
            guard !isAfterDivision, !left.isFraction, !left.isPercent, left.quantity.units.isEmpty
            else { throw Failure() }
            let right = try power()
            hasCalculated = true
            let isPi = isCircleConstant(next) && left.text.last?.isNumber == true
            left = Value(
                quantity: try require(left.quantity.times(right.quantity)),
                text: left.text + (isPi ? "" : " × ") + right.text)
        }
        return left
    }

    /// A bracket, `pi`, `√` or `sqrt(`.
    private func startsImplicitFactor() -> Bool {
        guard let next = current else { return false }
        return next.is("(") || next.is("√") || isCircleConstant(next)
            || Self.functions.contains(next.word?.lowercased() ?? "") && peek()?.is("(") == true
    }

    private func isCircleConstant(_ token: Token?) -> Bool {
        ["pi", "π"].contains(token?.word?.lowercased() ?? "")
    }

    private mutating func power() throws -> Value {
        depth += 1
        defer { depth -= 1 }
        guard depth < 30 else { throw Failure() }
        let base = try primary()
        var exponent: Value?
        if take("^") {
            let isNegative = take("-")
            var value = try power()
            if isNegative {
                value.quantity.number = value.quantity.number.negated
                value.text = "-" + value.text
            }
            exponent = value
        } else if take("²") || takeWords("squared") {
            exponent = Value(quantity: Quantity(number: Number(2)), text: "2")
        } else if take("³") || takeWords("cubed") {
            exponent = Value(quantity: Quantity(number: Number(3)), text: "3")
        }
        guard let exponent else { return base }
        // `2^1/2` and `1/2^2`
        guard !exponent.isFraction, !base.isFraction, !base.isPercent, !exponent.isPercent
        else { throw Failure() }
        hasCalculated = true
        return Value(
            quantity: try require(base.quantity.power(exponent.quantity)),
            text: base.text + "^" + exponent.text)
    }

    // MARK: Operands

    /// One number with its unit, `5 km`, `3/8` or `$5`. Nil when `text` is more or less than that.
    mutating func operand(_ text: String) -> Value? {
        guard let read = tokenize(text), let first = read.first,
              first.isNumeric || Self.currencySymbols.contains(where: first.is) else { return nil }
        (tokens, index) = (read, 0)
        guard let value = try? primary(), current == nil, !value.isPercent else { return nil }
        return value
    }

    private mutating func primary() throws -> Value {
        let token = try require(current)
        if token.is("(") {
            var value = try parentheses()
            value.text = "(" + value.text + ")"
            try takeFactorial(&value)
            // `(1 + 2) kg`
            if value.quantity.units.isEmpty, !value.isPercent, current?.word != nil,
               let units = try parseUnits(afterNumber: true) {
                value.quantity.units = units
                value.text += Quantity.suffix(units, after: value.text)
            }
            return value
        }
        if token.is("√") {
            index += 1
            return try call("sqrt", [primary()])
        }
        if token.isNumeric { return try literal() }
        for symbol in Self.currencySymbols where token.is(symbol) {
            index += 1
            let unit = try require(currency(symbol))
            var value = try number()
            value.quantity.units = [UnitPower(unit: unit, exponent: 1)]
            value.text = symbol + value.text
            value.isFraction = false
            if current?.is("/") == true || current?.word?.lowercased() == "per", longestUnit(from: 1) != nil {
                // `$15/hour`, but not `$15/$3/hour`, which reads two ways.
                guard !isAfterDivision else { throw Failure() }
                index += 1
                let part = try unitFactor()
                guard !part.unit.isMoney, part.unit.offset == nil else { throw Failure() }
                value.quantity.units.append(UnitPower(unit: part.unit, exponent: -part.exponent))
                value.text += "/" + Quantity.symbol([part])
            }
            skipPurpose()
            return value
        }
        let word = try require(token.word)
        if let value = constant() {
            hasCalculated = true
            return value
        }
        return try function(word.lowercased())
    }

    private static let currencySymbols = ["$", "€", "£", "¥"]

    /// The `for lunch` in `$10 for lunch + 15% tip`. Up to four words, none with a meaning.
    private mutating func skipPurpose() {
        guard current?.word?.lowercased() == "for" else { return }
        let endings = ["in", "to", "plus", "minus"]
        let meaningful = ["each", "every", "per", "for", "at", "of", "off", "on", "as", "into", "times", "x",
                          "divided", "multiplied", "mod", "percent", "half", "twice", "double", "triple"]
        var count = 0
        while let word = peek(count + 1)?.word?.lowercased(), !endings.contains(word) {
            guard count < 4, !meaningful.contains(word),
                  ["a", "the"].contains(word) || longestUnit(from: count + 1) == nil else { return }
            count += 1
        }
        let next = peek(count + 1)
        guard count > 0, next == nil || next?.word != nil || next?.is("+") == true || next?.is("-") == true
        else { return }
        index += count + 1
    }

    /// `5!` and `(2 + 1)!`, up to 33, the largest that fits.
    private mutating func takeFactorial(_ value: inout Value) throws {
        guard take("!") else { return }
        guard let number = value.quantity.number.exact, number.isInteger, value.quantity.units.isEmpty,
              !value.isPercent, !value.isFraction, let result = Self.factorial(number.numerator),
              current?.is("!") != true, current?.isNumeric != true else { throw Failure() }
        hasCalculated = true
        value.quantity.number = result
        value.text += "!"
    }

    static func factorial(_ number: Int128) -> Number? {
        guard (0...33).contains(number) else { return nil }
        return Number((1...max(1, number)).reduce(Int128(1), *))
    }

    private mutating func parentheses() throws -> Value {
        guard take("(") else { throw Failure() }
        let wasAfterDivision = isAfterDivision
        isAfterDivision = false
        var value = try sum()
        guard take(")") else { throw Failure() }
        isAfterDivision = wasAfterDivision
        value.isFraction = false
        return value
    }

    /// `12`, `3/8` or `2 3/8`.
    private mutating func number() throws -> Value {
        let token = try require(current)
        index += 1
        switch token.kind {
        case .fraction(let top, let bottom):
            hasFraction = true
            hasCalculated = true
            return Value(
                quantity: Quantity(number: Number(try require(top.divided(by: bottom)))),
                text: token.text, isFraction: true)
        case .number(let number, let isWhole):
            if token.text.lowercased().hasPrefix("0x") { hasCalculated = true }
            var value = Value(quantity: Quantity(number: number), text: token.text)
            if isWhole, let next = current, case .fraction(let top, let bottom) = next.kind {
                // `2 3/8`
                guard next.isSpaced, top > .zero, bottom > top, let whole = number.exact
                else { throw Failure() }
                index += 1
                hasFraction = true
                let sum = whole.plus(top.divided(by: bottom))
                value.quantity.number = Number(try require(sum))
                value.text += " " + next.text
                value.isFraction = true
            }
            return value
        default:
            throw Failure()
        }
    }

    private mutating func literal() throws -> Value {
        var value = try number()
        if current?.is("!") == true {
            try takeFactorial(&value)
            return value
        }
        guard let next = current else { return value }
        if next.isNumeric { throw Failure() }
        if next.is("%") && !isRemainderSign() || next.word?.lowercased() == "percent" {
            index += 1
            value.quantity.number = value.quantity.number.times(try require(Number(literal: "0.01")))
            value.text += "%"
            value.isPercent = true
            value.isFraction = false
            // `20% 50`
            if let after = current, after.isNumeric || after.is("(") { throw Failure() }
            return value
        }
        if next.is("'") || next.is("\"") { return try feetAndInches(value) }
        guard let units = try parseUnits(afterNumber: true) else { return value }
        value.quantity.units = units
        value.text += Quantity.suffix(units, after: value.text)
        value.isFraction = false
        if units.contains(where: \.unit.isMoney) { skipPurpose() }
        return try compound(value)
    }

    /// `17 % 5` and `17%5`, not `17% 5`.
    private func isRemainderSign() -> Bool {
        guard let sign = current, let after = peek(), after.isNumeric || after.is("(") else { return false }
        return sign.isSpaced == after.isSpaced
    }

    /// `5 ft 10 in`, `2 h 30 min`.
    private mutating func compound(_ first: Value) throws -> Value {
        var value = first
        var last = first.quantity
        while let next = current, next.isNumeric {
            let part = try number()
            let units = try parseUnits(afterNumber: true) ?? impliedInches(part, after: last)
            guard last.units.count == 1, units.count == 1, last.units[0].exponent == 1,
                  units[0].exponent == 1, !last.isPointOnScale, !last.units[0].unit.isMoney,
                  units[0].unit.dimensions == last.units[0].unit.dimensions,
                  units[0].unit.factor.value < last.units[0].unit.factor.value,
                  let converted = Quantity(number: part.quantity.number, units: units)
                      .converted(to: value.quantity.units) else { throw Failure() }
            value.quantity.number = value.quantity.number.plus(converted.number)
            value.text += " " + part.text + Quantity.suffix(units, after: part.text)
            last = Quantity(number: part.quantity.number, units: units)
        }
        return value
    }

    /// The 10 in `5 foot 10 in cm`.
    private func impliedInches(_ part: Value, after feet: Quantity) throws -> [UnitPower] {
        guard feet.units.first?.unit.symbol == "ft", part.quantity.number.value < 12,
              ["in", "to", "into"].contains(current?.word?.lowercased() ?? ""),
              let inch = UnitTable.shared.unit("in") else { throw Failure() }
        return [UnitPower(unit: inch, exponent: 1)]
    }

    /// `6'2"`, `6'`, `15"`, `5'10 in cm`.
    private mutating func feetAndInches(_ first: Value) throws -> Value {
        let foot = try require(UnitTable.shared.unit("ft")), inch = try require(UnitTable.shared.unit("in"))
        var value = first
        value.isFraction = false
        if take("\"") {
            value.quantity.units = [UnitPower(unit: inch, exponent: 1)]
            value.text += " in"
        } else {
            index += 1
            value.quantity.units = [UnitPower(unit: foot, exponent: 1)]
            value.text += " ft"
            if current?.isNumeric == true {
                let inches = try number()
                if !take("\"") {
                    let units = try parseUnits(afterNumber: true) ?? impliedInches(inches, after: value.quantity)
                    guard units.count == 1, units[0].exponent == 1, units[0].unit.symbol == "in"
                    else { throw Failure() }
                }
                let part = try require(Quantity(
                    number: inches.quantity.number, units: [UnitPower(unit: inch, exponent: 1)]
                ).converted(to: value.quantity.units))
                value.quantity.number = value.quantity.number.plus(part.number)
                value.text += " \(inches.text) in"
            }
        }
        if current?.isNumeric == true { throw Failure() }
        return value
    }

    private mutating func constant() -> Value? {
        guard let (count, name) = longestName({ Constants.byName[$0.lowercased()] != nil }),
              let (quantity, text) = Constants.byName[name.lowercased()] else { return nil }
        // A single `e` is a letter somebody typed.
        if name.lowercased() == "e", tokens.count == 1 { return nil }
        index += count
        return Value(quantity: quantity, text: text)
    }

    /// The most words from here that make one known name.
    private func longestName(_ isKnown: (String) -> Bool) -> (Int, String)? {
        var words: [String] = []
        while words.count < 5, let word = peek(words.count)?.word { words.append(word) }
        while !words.isEmpty {
            let name = words.joined(separator: " ")
            if isKnown(name) { return (words.count, name) }
            words.removeLast()
        }
        return nil
    }

    // MARK: Units

    private func currency(_ text: String) -> Unit? {
        (rates ?? .sameCurrency).unit(text)
    }

    private func unit(_ text: String) -> Unit? {
        UnitTable.shared.unit(text) ?? currency(text)
    }

    /// Nil when there is no unit here. Throws on one that starts like a unit and is not.
    private mutating func parseUnits(afterNumber: Bool = false) throws -> [UnitPower]? {
        if afterNumber, let word = current?.word?.lowercased() {
            if startsImplicitFactor() { return nil }
            if word == "in" {
                // The unit in `5 in` and `5 in to cm`, not in `5 in cm`.
                if let next = peek(), next.isNumeric { throw Failure() }
                if let next = peek()?.word?.lowercased(), !["in", "to", "as", "into", "plus", "minus",
                   "times", "divided", "multiplied", "x", "squared", "cubed", "per"].contains(next) {
                    return nil
                }
            } else if ["to", "as", "into", "of", "on", "off", "plus", "minus", "times", "divided",
                       "multiplied", "mod", "x", "squared", "cubed", "at", "for"].contains(word) {
                return nil
            }
        }
        guard current?.word != nil else { return nil }
        var units = [try unitFactor()]
        var isDivided = false
        while let next = current {
            if next.is("/") || next.word?.lowercased() == "per" {
                guard let after = peek() else { throw Failure() }
                if after.is("(") {
                    index += 2
                    let inner = try require(parseUnits())
                    guard take(")") else { throw Failure() }
                    units += inner.map { UnitPower(unit: $0.unit, exponent: -$0.exponent) }
                    isDivided = true
                    continue
                }
                if after.isNumeric, units.count == 1, units[0].unit.symbol == "L", let fuel = consumption() {
                    return [UnitPower(unit: fuel, exponent: 1)]
                }
                guard after.word != nil else {
                    // `10 m / 2 s`
                    if next.is("/") { break }
                    throw Failure()
                }
                index += 1
                var part = try unitFactor()
                part.exponent = -part.exponent
                units.append(part)
                isDivided = true
            } else if next.is("*"), let word = peek()?.word, longestUnit(from: 1) != nil,
                      Constants.byName[word.lowercased()] == nil {
                if isDivided { throw Failure() }
                index += 1
                units.append(try unitFactor())
            } else if let word = next.word?.lowercased(), word != "in", word != "x", longestUnit() != nil {
                // `N m`. `J/mol K` is ambiguous.
                if isDivided { throw Failure() }
                units.append(try unitFactor())
            } else {
                break
            }
            if units.count > 6 { throw Failure() }
        }
        guard units.count == 1 || !units.contains(where: { $0.unit.offset != nil }) else { throw Failure() }
        // The same rules as for multiplied quantities: `m·m` is m².
        var merged = Quantity(number: Number(1))
        for part in units {
            if part.unit.offset != nil { return units }
            merged = try require(merged.times(Quantity(number: Number(1), units: [part])))
        }
        // `km/m` is not a unit.
        guard merged.units.count == units.count || merged.number.exact == .one, !merged.units.isEmpty
        else { throw Failure() }
        return merged.units
    }

    /// `l/100km`
    private mutating func consumption() -> Unit? {
        guard peek()?.text == "100", let word = peek(2)?.word?.lowercased(),
              ["km", "kilometers", "kilometres"].contains(word),
              let unit = UnitTable.shared.unit("L/100km") else { return nil }
        index += 3
        return unit
    }

    private func longestUnit(from offset: Int = 0) -> (Int, Unit)? {
        var words: [String] = []
        while words.count < 5, let word = peek(offset + words.count)?.word { words.append(word) }
        while !words.isEmpty {
            if let unit = unit(words.joined(separator: " ")) { return (words.count, unit) }
            words.removeLast()
        }
        return nil
    }

    /// One unit with its power: `m`, `s^2`, `cm3`, `square feet`, `meters squared`.
    private mutating func unitFactor() throws -> UnitPower {
        var exponent = 1
        if longestUnit() == nil {
            if takeWords("square") || takeWords("sq") {
                exponent = 2
            } else if takeWords("cubic") || takeWords("cu") {
                exponent = 3
            }
        }
        let (count, unit) = try require(longestUnit())
        index += count
        var written: Int?
        if take("²") || takeWords("squared") {
            written = 2
        } else if take("³") || takeWords("cubed") {
            written = 3
        } else if let next = current, !next.isSpaced, next.text == "2" || next.text == "3" {
            written = Int(next.text)
            index += 1
        } else if take("^") {
            let isNegative = take("-")
            guard let next = current, case .number(_, true) = next.kind, let power = Int(next.text),
                  (1...9).contains(power) else { throw Failure() }
            written = isNegative ? -power : power
            index += 1
        }
        if let written {
            guard exponent == 1, unit.offset == nil else { throw Failure() }
            exponent = written
        }
        if exponent != 1, unit.offset != nil { throw Failure() }
        // `5 cm 3` and `m2x`
        if let next = current, !next.isSpaced, next.isNumeric { throw Failure() }
        return UnitPower(unit: unit, exponent: exponent)
    }

    // MARK: Functions

    private static let functions: Set<String> = [
        "sqrt", "cbrt", "ln", "log", "log2", "log10", "exp", "abs", "round", "floor", "ceil", "sin",
        "cos", "tan", "asin", "acos", "atan", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh",
        "gcd", "lcm",
    ]

    private mutating func function(_ word: String) throws -> Value {
        guard Self.functions.contains(word) else { throw Failure() }
        index += 1
        var name = word
        if name == "log", let next = current, !next.isSpaced, peek()?.is("(") == true,
           next.text == "2" || next.text == "10" {
            name += next.text
            index += 1
        }
        let start = index
        if take("(") {
            let wasAfterDivision = isAfterDivision
            isAfterDivision = false
            var arguments = [try sum()]
            while take(",") {
                isAfterDivision = false
                arguments.append(try sum())
            }
            guard take(")") else { throw Failure() }
            isAfterDivision = wasAfterDivision
            return try call(name, arguments, usesPi: tokens[start..<index].contains {
                ["pi", "π", "tau"].contains($0.word?.lowercased() ?? "")
            })
        }
        // `sqrt 16`, and only if nothing could belong to it as well.
        guard ["sqrt", "cbrt", "ln"].contains(name), current?.isNumeric == true, peek() == nil
        else { throw Failure() }
        return try call(name, [number()])
    }

    mutating func call(_ word: String, _ arguments: [Value], usesPi: Bool = false) throws -> Value {
        hasCalculated = true
        let name = word.replacingOccurrences(of: "arc", with: "a")
        guard !arguments.contains(where: \.isPercent) else { throw Failure() }
        let list = arguments.map(\.text).joined(separator: ", ")
        if name == "gcd" || name == "lcm" {
            let numbers = arguments.map(\.quantity).filter(\.units.isEmpty).compactMap(\.number.exact)
                .filter { $0.isInteger && $0 > .zero }.map(\.numerator)
            guard numbers.count == arguments.count, numbers.count > 1 else { throw Failure() }
            var result = numbers[0]
            for number in numbers.dropFirst() {
                let divisor = greatestCommonDivisor(result, number)
                let (multiple, overflow) = (result / divisor).multipliedReportingOverflow(by: number)
                guard name == "gcd" || !overflow else { throw Failure() }
                result = name == "gcd" ? divisor : multiple
            }
            return Value(quantity: Quantity(number: Number(result)), text: "\(name)(\(list))")
        }
        if name == "log", arguments.count == 2 {
            let base = try logarithm(arguments[1].quantity, "ln")
            let value = try logarithm(arguments[0].quantity, "ln")
            return Value(
                quantity: Quantity(number: try require(value.divided(by: base))),
                text: "log base \(arguments[1].text) of \(arguments[0].text)")
        }
        guard arguments.count == 1 else { throw Failure() }
        let input = arguments[0].quantity
        let text = "\(name == "log" ? "log10" : name)(\(list))"
        func result(_ number: Number?) throws -> Value {
            Value(quantity: Quantity(number: try require(number)), text: text)
        }

        if ["sin", "cos", "tan"].contains(name) {
            return try result(trigonometric(name, input, usesPi: usesPi))
        }
        if name == "abs" {
            guard !input.isPointOnScale else { throw Failure() }
            let number = input.number.value < 0 ? input.number.negated : input.number
            return Value(quantity: Quantity(number: number, units: input.units), text: text)
        }
        guard input.units.isEmpty else { throw Failure() }
        let x = input.number
        /// `slope` is how much the function changes when its input does.
        func computed(_ value: Double, slope: Double) -> Number {
            Number(value: value, error: abs(slope) * x.error + 4 * value.ulp)
        }
        switch name {
        case "sqrt":
            return try result(x.exact == .zero ? x : x.squareRoot)
        case "cbrt":
            guard abs(x.value) > x.error || x.exact == .zero else { throw Failure() }
            if x.exact == .zero { return try result(x) }
            let root = Foundation.cbrt(x.value)
            return try result(computed(root, slope: root / (3 * x.value)))
        case "ln", "log", "log2", "log10":
            return try result(logarithm(input, name))
        case "exp":
            let value = Foundation.exp(x.value)
            return try result(computed(value, slope: value))
        case "round": return try result(x.rounded(.toNearestOrAwayFromZero))
        case "floor": return try result(x.rounded(.down))
        case "ceil": return try result(x.rounded(.up))
        case "sinh": return try result(computed(Foundation.sinh(x.value), slope: Foundation.cosh(x.value)))
        case "cosh": return try result(computed(Foundation.cosh(x.value), slope: Foundation.sinh(x.value)))
        case "tanh": return try result(computed(Foundation.tanh(x.value), slope: 1))
        case "asin", "acos", "atan":
            guard name == "atan" || abs(x.value) <= 1, let degree = UnitTable.shared.unit("deg")
            else { throw Failure() }
            let radians = name == "asin" ? Foundation.asin(x.value)
                : name == "acos" ? Foundation.acos(x.value) : Foundation.atan(x.value)
            // Close to 1 the slope is steep, but only for inputs that are not exact.
            let slope = name == "atan" ? 1 : 1 / max(1e-8, (1 - x.value * x.value).squareRoot())
            let isExact = x.exact != nil
            let angle = isExact ? Number(value: radians, error: 4e-16) : computed(radians, slope: slope)
            let degrees = angle.times(Number(180)).divided(by: .pi)
            return Value(
                quantity: Quantity(number: try require(degrees), units: [UnitPower(unit: degree, exponent: 1)]),
                text: text)
        default:
            throw Failure()
        }
    }

    private func logarithm(_ quantity: Quantity, _ name: String) throws -> Number {
        let x = quantity.number
        guard quantity.units.isEmpty, x.value > x.error else { throw Failure() }
        let value = name == "ln" ? Foundation.log(x.value)
            : name == "log2" ? Foundation.log2(x.value) : Foundation.log10(x.value)
        return Number(value: value, error: 2 * x.error / x.value + 4 * value.ulp)
    }

    /// `sin(30)` could be degrees or radians, so the angle needs a unit or a pi.
    private func trigonometric(_ name: String, _ input: Quantity, usesPi: Bool) throws -> Number {
        let radians: Number
        if input.dimensions == .angle, let degrees = input.baseNumber {
            radians = try require(degrees.times(.pi).divided(by: Number(180)))
        } else {
            guard input.units.isEmpty, usesPi || input.number.exact == .zero else { throw Failure() }
            radians = input.number
        }
        guard abs(radians.value) < 1e6 else { throw Failure() }
        let error = radians.error + 4e-16
        let sine = Number(value: Foundation.sin(radians.value), error: error)
        let cosine = Number(value: Foundation.cos(radians.value), error: error)
        switch name {
        case "sin": return sine
        case "cos": return cosine
        default: return try require(sine.divided(by: cosine))
        }
    }
}
