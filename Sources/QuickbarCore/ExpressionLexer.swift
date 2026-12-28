import Foundation

struct Token {
    enum Kind {
        case number(Number, isWhole: Bool)
        /// `3/8`, written without spaces.
        case fraction(top: ExactNumber, bottom: ExactNumber)
        case word
        case symbol
    }

    let kind: Kind
    /// As typed. Symbols are normalized, `×` is `*`.
    let text: String
    /// Whether a space comes before it.
    let isSpaced: Bool

    var isNumeric: Bool {
        switch kind {
        case .number, .fraction: true
        default: false
        }
    }

    var word: String? {
        if case .word = kind { text } else { nil }
    }

    func `is`(_ symbol: String) -> Bool {
        if case .symbol = kind { text == symbol } else { false }
    }
}

/// Nil when something is not a number, word or known symbol, or looks like a phone number,
/// a date or a version.
func tokenize(_ input: String) -> [Token]? {
    let text = Array(input)
    guard text.count <= 200 else { return nil }
    var tokens: [Token] = []
    var index = 0
    var isSpaced = false

    func isDigit(_ position: Int) -> Bool {
        text.indices.contains(position) && text[position].isASCII && text[position].isNumber
    }
    func isLetter(_ position: Int) -> Bool {
        text.indices.contains(position) && (text[position].isLetter || text[position] == "°")
    }
    func add(_ kind: Token.Kind, _ content: String) {
        tokens.append(Token(kind: kind, text: content, isSpaced: isSpaced))
        isSpaced = false
    }

    while index < text.count {
        let character = text[index]
        if character.isWhitespace {
            isSpaced = true
            index += 1
        } else if isDigit(index) || character == "." && isDigit(index + 1) {
            if let (number, end) = hexadecimal(text, from: index) {
                add(.number(number, isWhole: true), String(text[index..<end]))
                index = end
                if isDigit(index) || isLetter(index) || index < text.count && text[index] == "." { return nil }
                continue
            }
            guard let end = numberEnd(text, from: index, isDigit) else { return nil }
            let literal = String(text[index..<end])
            let digits = literal.filter { $0 != "," }
            guard let number = Number(literal: digits) else { return nil }
            let isWhole = digits.allSatisfy(\.isNumber)
            let isMixed = isSpaced && tokens.last?.isNumeric == true
            if isWhole, end + 1 < text.count, text[end] == "/", isDigit(end + 1),
               let bottomEnd = numberEnd(text, from: end + 1, isDigit),
               let top = ExactNumber(text: digits) {
                let after = text[bottomEnd...].drop(while: \.isWhitespace)
                let isAfterSlash = tokens.last?.is("/") == true
                let bottom = ExactNumber(text: String(text[end + 1..<bottomEnd]).filter { $0 != "," })
                // Plain divisions: `10/2.5`, `10/2^2`, `10/5!` and `100/10/2`.
                let isDivision = bottom?.isInteger != true || text[end + 1..<bottomEnd].contains(".")
                    || after.first.map { "^²³!".contains($0) } == true || after.starts(with: "**")
                    || bottomEnd < text.count && text[bottomEnd] == "/" && isDigit(bottomEnd + 1)
                if isDivision || isAfterSlash && !isSpaced {
                    // `12 / 3/4.5`
                    guard !isAfterSlash || !isSpaced else { return nil }
                    add(.number(number, isWhole: true), literal)
                    index = end
                    continue
                }
                guard let bottom else { return nil }
                if bottomEnd < text.count, text[bottomEnd] == "%", !isMixed {
                    // `200/50%` divides, but `1/2%` can be half a percent.
                    guard digits.count > 1 || bottomEnd - end > 2 else { return nil }
                    add(.number(number, isWhole: true), literal)
                    index = end
                    continue
                }
                add(.fraction(top: top, bottom: bottom), String(text[index..<bottomEnd]))
                index = bottomEnd
            } else {
                add(.number(number, isWhole: isWhole), literal)
                index = end
            }
            if index < text.count, text[index] == "." || isDigit(index) { return nil }
        } else if isLetter(index) {
            let start = index
            while isLetter(index) || index < text.count && isLetter(index + 1)
                && ("'’".contains(text[index]) || text[index] == "-" && index > start) {
                index += 1
            }
            let word = String(text[start..<index]).replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "\u{3BC}", with: "\u{B5}")
                .replacingOccurrences(of: "\u{2126}", with: "\u{3A9}")
            add(.word, word)
        } else {
            let normalized: [Character: String] = [
                "×": "*", "·": "*", "÷": "/", "−": "-", "’": "'", "′": "'", "″": "\"", "”": "\"",
            ]
            let symbol = normalized[character] ?? String(character)
            guard "+-*/^()%,²³$€£¥'\"√!".contains(symbol) else { return nil }
            if symbol == "*", index + 1 < text.count, text[index + 1] == "*" {
                add(.symbol, "^")
                index += 1
            } else {
                add(.symbol, symbol)
            }
            index += 1
        }
    }
    return looksLikeCode(input) || hasDate(input) ? nil : tokens
}

/// `0x1F`. The `x` in `0 x 10` and `10x10` multiplies.
private func hexadecimal(_ text: [Character], from start: Int) -> (Number, end: Int)? {
    guard text[start] == "0", start + 2 < text.count, "xX".contains(text[start + 1]) else { return nil }
    let digits = text[(start + 2)...].prefix { $0.isASCII && $0.isHexDigit }
    guard let value = UInt64(String(digits), radix: 16) else { return nil }
    return (Number(Int128(value)), digits.endIndex)
}

/// The end of `1,234.5e-6` starting at `start`. A comma counts only before exactly three digits.
private func numberEnd(_ text: [Character], from start: Int, _ isDigit: (Int) -> Bool) -> Int? {
    var end = start
    while isDigit(end) { end += 1 }
    if end - start <= 3, end > start {
        while end < text.count, text[end] == ",", isDigit(end + 1), isDigit(end + 2), isDigit(end + 3),
              !isDigit(end + 4) { end += 4 }
    }
    if end < text.count, text[end] == ".", isDigit(end + 1) {
        end += 1
        while isDigit(end) { end += 1 }
    }
    if end < text.count, "eE".contains(text[end]) {
        let hasSign = end + 1 < text.count && "+-".contains(text[end + 1])
        var exponent = end + (hasSign ? 2 : 1)
        if isDigit(exponent) {
            while isDigit(exponent) { exponent += 1 }
            end = exponent
        }
    }
    return end
}

/// `12/25/2026`, `3/4/27` or `2026/12/25` anywhere in it. `100/10/2` and `7/2/2` are calculations.
/// With dashes only a year with four digits makes a date, `2026-12-25`, and only without spaces: `2000 - 10 - 5` is none.
func hasDate(_ input: String) -> Bool {
    hasDashedDate(input) || input.split { !$0.isNumber && $0 != "/" && $0 != "." }.contains { piece in
        let parts = piece.split(separator: "/", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard parts.count == 3, !parts.contains(-1) else { return false }
        let years = 1900...2100, months = 1...12, days = 1...31
        let isDayAndMonth = days.contains(parts[0]) && days.contains(parts[1])
            && months.contains(min(parts[0], parts[1]))
        let isShortYear = piece.suffix(3).first == "/"
        return isDayAndMonth && (isShortYear || years.contains(parts[2]))
            || years.contains(parts[0]) && months.contains(parts[1]) && days.contains(parts[2])
    }
}

private func hasDashedDate(_ input: String) -> Bool {
    // Written out in full it is a date beside any symbol too, `2026-12-28/2`. `2000-10-5/5` is none.
    let isFull = { (piece: Substring) in piece.count == 10 && piece.split { !$0.isNumber }.map(\.count) == [4, 2, 2] }
    return input.split { $0.isWhitespace || "+()*/×÷^".contains($0) }
        .contains { isFull($0.drop { "-\u{2212}".contains($0) }) && isDashedDate($0.drop { "-\u{2212}".contains($0) }) }
        || input.split { $0.isWhitespace || "+()".contains($0) }.contains(where: isDashedDate)
}

private func isDashedDate(_ piece: Substring) -> Bool {
    let parts = piece.split(omittingEmptySubsequences: false) { "-\u{2212}".contains($0) }
    guard parts.count == 3, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return false }
    let hasYearFirst = parts[0].count == 4
    guard let year = Int(hasYearFirst ? parts[0] : parts[2]), (1900...9999).contains(year),
          let a = Int(hasYearFirst ? parts[2] : parts[0]), let b = Int(parts[1]) else { return false }
    // `2026-13-01` is a mistake, not a calculation.
    if parts.contains(where: { $0.count == 2 && $0.first == "0" }) { return true }
    return min(a, b) > 0 && max(a, b) <= 31 && (hasYearFirst ? b : min(a, b)) <= 12
}

/// `555-1234`, `2026-12-26`, `1-800-555`. Not `12/25`, `9-5` or `2026-12`.
private func looksLikeCode(_ input: String) -> Bool {
    let parts = input.trimmingCharacters(in: .whitespaces)
        .split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count > 1, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) })
    else { return false }
    return parts.count > 2 || parts.contains { $0.first == "0" && $0.count > 1 }
        || parts[0].count == 3 && parts[1].count == 4
}
