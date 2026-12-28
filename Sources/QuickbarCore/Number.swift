import Foundation

/// A calculated number: exact while that is possible, otherwise a Double with a bound on how
/// wrong it can be, so that digits which are only noise are never shown.
struct Number: Sendable {
    let exact: ExactNumber?
    let value: Double
    let error: Double

    init(_ exact: ExactNumber) {
        self.exact = exact
        value = exact.double
        error = value.ulp
    }

    init(_ integer: Int128) { self.init(ExactNumber(integer)) }

    init(value: Double, error: Double) {
        exact = nil
        self.value = value
        self.error = error + value.ulp
    }

    /// `1200`, `0.5`, `1.5e-3`. The caller has already removed grouping commas.
    init?(literal: some StringProtocol) {
        let parts = literal.lowercased().split(separator: "e", omittingEmptySubsequences: false)
        guard parts.count <= 2, let value = Double(String(literal)), value.isFinite else { return nil }
        let exponent = parts.count == 2 ? Int(parts[1]) : 0
        // Nothing outside this range fits a Double.
        guard let exponent, (-400...400).contains(exponent) else { return nil }
        // Leading zeros mean nothing here, `007` is 7.
        let digits = parts[0].drop { $0 == "0" }
        let mantissa = digits.isEmpty || digits.first == "." ? "0" + digits : String(digits)
        if let scale = ExactNumber.powerOfTen(abs(exponent)),
           let number = ExactNumber(text: mantissa.hasSuffix(".") ? "" : mantissa),
           let exact = exponent < 0
               ? number.divided(by: ExactNumber(scale)) : number.times(ExactNumber(scale)) {
            self.init(exact)
        } else {
            // Too small for a Double.
            guard value != 0 || !mantissa.contains(where: { $0 != "0" && $0 != "." }) else { return nil }
            self.init(value: value, error: value.ulp)
        }
    }

    /// A result that is 0 although it cannot be: it became too small for a Double.
    private static let vanished = Number(value: .nan, error: .nan)

    var isFinite: Bool { value.isFinite && error.isFinite }

    /// Whether enough digits are certain to be worth showing.
    var isCertain: Bool {
        guard exact == nil else { return true }
        return isFinite && (abs(value) <= error ? error < 1e-9 : error < abs(value) * 1e-7)
    }

    var negated: Number {
        exact.map { Number($0.negated) } ?? Number(value: -value, error: error)
    }

    func plus(_ other: Number) -> Number {
        if let sum = exact?.plus(other.exact) { return Number(sum) }
        return Number(value: value + other.value, error: error + other.error)
    }

    func minus(_ other: Number) -> Number { plus(other.negated) }

    func times(_ other: Number) -> Number {
        if let result = exact?.times(other.exact) { return Number(result) }
        guard value * other.value != 0 || value == 0 || other.value == 0 else { return .vanished }
        return Number(
            value: value * other.value,
            error: abs(value) * other.error + abs(other.value) * error + error * other.error)
    }

    /// Nil when dividing by zero, or by something that may be zero.
    func divided(by other: Number) -> Number? {
        if let result = exact?.divided(by: other.exact) { return Number(result) }
        guard abs(other.value) > other.error else { return nil }
        let result = value / other.value
        guard result != 0 || value == 0 else { return nil }
        return Number(
            value: result,
            error: (error + abs(result) * other.error) / (abs(other.value) - other.error))
    }

    func power(_ exponent: Number) -> Number? {
        if value == 0 {
            guard exact != nil, exponent.value > 0 else { return nil }
            return Number(0)
        }
        if let whole = exponent.exact, whole.isInteger, abs(whole.numerator) <= 1000 {
            let count = Int(whole.numerator)
            if let exact {
                var result: ExactNumber? = .one
                for _ in 0..<abs(count) where result != nil { result = result?.times(exact) }
                if let result, let answer = count < 0 ? ExactNumber.one.divided(by: result) : result {
                    return Number(answer)
                }
            }
            let result = pow(value, Double(count))
            guard result != 0 else { return nil }
            return Number(
                value: result, error: abs(result) * (Double(abs(count)) * error / abs(value) + 1e-15))
        }
        guard value > error else { return nil }
        if exponent.exact == ExactNumber(1, over: 2) { return squareRoot }
        let result = pow(value, exponent.value)
        guard result != 0 else { return nil }
        let relative = abs(exponent.value) * error / value + abs(log(value)) * exponent.error
        return Number(value: result, error: result * (relative + 1e-15))
    }

    var squareRoot: Number? {
        if let root = exact?.exactSquareRoot { return Number(root) }
        guard value > error else { return nil }
        let root = value.squareRoot()
        return Number(value: root, error: error / (2 * root))
    }

    /// Nil when it is uncertain on which side of a whole number the value lies.
    func rounded(_ rule: FloatingPointRoundingRule) -> Number? {
        if let exact {
            let whole = exact.numerator / exact.denominator
            let rest = exact.minus(ExactNumber(whole))?.double ?? 0
            return Number(whole + Int128(rest.rounded(rule)))
        }
        let low = (value - error).rounded(rule)
        guard low == (value + error).rounded(rule), abs(low) < 1e15 else { return nil }
        return Number(Int128(low))
    }
}

/// Numbers as the answer row shows them: at most 10 decimals, no trailing zeros.
struct NumberText {
    let locale: Locale
    var decimals = 10

    /// Whether it has a number with two meanings: `1.000` in a locale that groups digits with a point, or
    /// `1,000` in one with a decimal comma. Everything here reads the point as a decimal one and the comma as
    /// grouping. `0.125`, `1234.567`, `1.0005` and `1,000.5` have one meaning, as nobody groups like that.
    /// `0,125` can only be a decimal there, but it would be read as 125, so it counts too.
    /// `12,34,567` is one number in India, and elsewhere a list.
    ///
    /// A space can group too. A no-break one before three digits always does, and no one types `000` as a number
    /// of its own. `1 234` counts where that is how digits are grouped, unless `spaceSeparates`.
    func isAmbiguous(_ input: String, spaceSeparates: Bool = false) -> Bool {
        if input.contains(where: \.isWhitespace) {
            if input.contains(/[0-9][\u{A0}\u{202F}\u{2009}][0-9]{3}(?![0-9])/)
                || input.contains(/[0-9]\s+0[0-9]{2}(?![0-9])/)
                || !spaceSeparates && locale.groupingSeparator?.allSatisfy(\.isWhitespace) == true
                && input.contains(/(?:^|[^0-9.,])[0-9]{1,3}\s+[0-9]{3}(?![0-9])/) { return true }
        }
        return input.contains(".") && locale.groupingSeparator == "."
            && input.contains(/(?:^|[^0-9.])[1-9][0-9]{0,2}(?:\.[0-9]{3})+(?!\.?[0-9])/)
            || input.contains(",") && locale.decimalSeparator == ","
            && input.contains(/(?:^|[^0-9.,])[0-9]{1,3}(?:,[0-9]{3})+(?![.,]?[0-9])/)
            || input.contains(",") && input.contains(/(?:^|[^0-9.,])[0-9]{1,2}(?:,[0-9]{2})+,[0-9]{3}(?![0-9])/)
            && 1_234_567.formatted(.number.locale(locale)).hasPrefix("12,")
    }

    /// Digits with a point and no grouping, for copying.
    func plain(_ value: ExactNumber) -> String {
        let top = abs(value.numerator)
        var whole = top / value.denominator
        guard let scale = ExactNumber.powerOfTen(decimals),
              value == .zero || abs(value.double) >= Self.smallest
        else { return plain(Number(value: value.double, error: 0)) }
        let (scaled, overflow) = (top % value.denominator).multipliedReportingOverflow(by: scale)
        guard !overflow else { return plain(Number(value: value.double, error: 0)) }
        let rest = scaled % value.denominator
        var rounded = scaled / value.denominator
        if rest >= value.denominator - rest { rounded += 1 }
        if rounded == scale { (whole, rounded) = (whole + 1, 0) }
        let digits = String(rounded)
        let fraction = String(repeating: "0", count: decimals - digits.count) + digits
        let sign = value.numerator < 0 ? "-" : ""
        return sign + trimmed("\(whole).\(fraction)")
    }

    func plain(_ number: Number) -> String {
        if let exact = number.exact { return plain(exact) }
        let size = abs(number.value)
        guard size > number.error else { return "0" }
        // Decimal places that are certain.
        let certain = Int((-log10(2 * number.error)).rounded(.down))
        if size < Self.smallest || size >= 1e15 || certain < 0 {
            let digits = max(0, min(10, certain + Int(log10(size).rounded(.down))))
            let parts = String(format: "%.\(digits)e", number.value).split(separator: "e")
            return trimmed(String(parts[0])) + "e" + String(Int(parts[1]) ?? 0)
        }
        return trimmed(String(format: "%.\(min(decimals, certain))f", number.value))
    }

    func display(_ value: ExactNumber) -> String { localized(plain(value)) }
    func display(_ number: Number) -> String { localized(plain(number)) }

    /// `7/12`, `2 5/8`, `-1 1/2`, `4`.
    func fraction(_ value: ExactNumber) -> String {
        guard !value.isInteger else { return plain(value) }
        let top = abs(value.numerator)
        let sign = value.numerator < 0 ? "-" : ""
        let whole = top / value.denominator
        let part = "\(top % value.denominator)/\(value.denominator)"
        return sign + (whole == 0 ? part : "\(whole) \(part)")
    }

    /// Below this, 10 decimals would hide most of the number.
    private static let smallest = 1e-6

    private func trimmed(_ digits: String) -> String {
        guard digits.contains(".") else { return digits }
        var text = digits
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    private func localized(_ plain: String) -> String {
        let parts = plain.split(separator: "e")
        guard let number = Decimal(string: String(parts[0]), locale: Locale(identifier: "en_US_POSIX"))
        else { return plain }
        let style = Decimal.FormatStyle.number.locale(locale).precision(.fractionLength(0...10))
        return number.formatted(style) + (parts.count > 1 ? "e" + parts[1] : "")
    }
}
