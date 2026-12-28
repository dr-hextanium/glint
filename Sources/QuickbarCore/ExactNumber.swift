import Foundation

/// A fraction in lowest terms. Arithmetic that no longer fits gives nil, never a rounded value.
struct ExactNumber: Equatable, Comparable, Hashable, Sendable {
    let numerator: Int128
    /// Always positive.
    let denominator: Int128

    static let zero = ExactNumber(0)
    static let one = ExactNumber(1)

    init(_ integer: Int128) {
        numerator = integer
        denominator = 1
    }

    init?(_ numerator: Int128, over denominator: Int128) {
        guard denominator != 0, numerator != .min, denominator != .min else { return nil }
        let divisor = greatestCommonDivisor(numerator, denominator) * (denominator < 0 ? -1 : 1)
        self.numerator = numerator / divisor
        self.denominator = denominator / divisor
    }

    /// Reads `12`, `-0.5`, `.5` and, without spaces, `3/8`. Nothing else, and no leading zeros,
    /// because `000` is what is left of a number like 1,000 that was split at its comma.
    init?(text: some StringProtocol) {
        var body = Substring(text)
        let isNegative = body.first == "-" || body.first == "\u{2212}"
        if isNegative { body.removeFirst() }

        let value: ExactNumber?
        if let slash = body.firstIndex(of: "/") {
            guard let top = Self.digits(body[..<slash]),
                  let bottom = Self.digits(body[body.index(after: slash)...])
            else { return nil }
            value = ExactNumber(top, over: bottom)
        } else if let point = body.firstIndex(of: ".") {
            let whole = body[..<point]
            let decimals = body[body.index(after: point)...]
            guard let top = whole.isEmpty ? 0 : Self.digits(whole),
                  let bottom = Self.digits(decimals, allowsLeadingZeros: true),
                  let scale = Self.powerOfTen(decimals.count)
            else { return nil }
            value = ExactNumber(top).plus(ExactNumber(bottom, over: scale))
        } else {
            value = Self.digits(body).map { ExactNumber($0) }
        }
        guard let value else { return nil }
        self = isNegative ? value.negated : value
    }

    private static func digits(
        _ text: Substring, allowsLeadingZeros: Bool = false
    ) -> Int128? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        guard allowsLeadingZeros || text.count == 1 || text.first != "0" else { return nil }
        return Int128(text)
    }

    static func powerOfTen(_ exponent: Int) -> Int128? {
        guard (0...38).contains(exponent) else { return nil }
        return (0..<exponent).reduce(Int128(1)) { power, _ in power * 10 }
    }

    var isInteger: Bool { denominator == 1 }
    var negated: ExactNumber { ExactNumber(-numerator, over: denominator) ?? self }
    var double: Double { Double(numerator) / Double(denominator) }

    func plus(_ other: ExactNumber?) -> ExactNumber? {
        guard let other else { return nil }
        let shared = greatestCommonDivisor(denominator, other.denominator)
        guard let left = product(numerator, other.denominator / shared),
              let right = product(other.numerator, denominator / shared),
              let bottom = product(denominator, other.denominator / shared)
        else { return nil }
        let (top, overflow) = left.addingReportingOverflow(right)
        return overflow ? nil : ExactNumber(top, over: bottom)
    }

    func minus(_ other: ExactNumber?) -> ExactNumber? { plus(other?.negated) }

    func times(_ other: ExactNumber?) -> ExactNumber? {
        // Cancelling first keeps the products as small as the result allows.
        guard let other,
              let left = ExactNumber(numerator, over: other.denominator),
              let right = ExactNumber(other.numerator, over: denominator),
              let top = product(left.numerator, right.numerator),
              let bottom = product(left.denominator, right.denominator)
        else { return nil }
        return ExactNumber(top, over: bottom)
    }

    func divided(by other: ExactNumber?) -> ExactNumber? {
        guard let other else { return nil }
        return times(ExactNumber(other.denominator, over: other.numerator))
    }

    /// The square root when it is a fraction itself.
    var exactSquareRoot: ExactNumber? {
        guard let top = wholeSquareRoot(numerator), let bottom = wholeSquareRoot(denominator)
        else { return nil }
        return ExactNumber(top, over: bottom)
    }

    static func < (left: ExactNumber, right: ExactNumber) -> Bool {
        guard let difference = left.minus(right) else { return left.double < right.double }
        return difference.numerator < 0
    }
}

private func product(_ left: Int128, _ right: Int128) -> Int128? {
    let (value, overflow) = left.multipliedReportingOverflow(by: right)
    return overflow ? nil : value
}

func greatestCommonDivisor(_ left: Int128, _ right: Int128) -> Int128 {
    var (a, b) = (abs(left), abs(right))
    while b != 0 { (a, b) = (b, a % b) }
    return max(a, 1)
}

private func wholeSquareRoot(_ value: Int128) -> Int128? {
    guard value >= 0 else { return nil }
    let guess = Int128(Double(value).squareRoot())
    return [guess - 1, guess, guess + 1].first { product($0, $0) == value }
}
