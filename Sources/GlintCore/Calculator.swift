import Foundation
import os

/// Answers calculations typed into the bar. A wrong answer is worse than none, so input that is
/// unknown, incomplete or could be read in two ways gives nil.
public final class Calculator: Sendable {
    private let rates: RateStore
    private let now: @Sendable () -> Date
    private let timeZone: TimeZone
    private let locale: Locale
    private let rpnMode = OSAllocatedUnfairLock(initialState: false)

    public init(
        rates: RateStore, now: @escaping @Sendable () -> Date, timeZone: TimeZone,
        locale: Locale = .current
    ) {
        self.rates = rates
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
    }

    /// Whether postfix is tried first. Safe to use from any thread, and counts from the next question.
    public var usesRPN: Bool {
        get { rpnMode.withLock { $0 } }
        set { rpnMode.withLock { $0 = newValue } }
    }

    public func answer(_ input: String) -> Answer? {
        guard input.utf8.count <= 400 else { return nil }
        let text = expression(input)
        if let days = DateSpan.ungrouped(input, locale: locale) {
            return DateParser(now: now(), timeZone: timeZone, locale: locale).answer(days)
        }
        guard !DateParser.isImpossibleDay(text) else { return nil }
        guard !calculatesWithClockTime(text) else { return ordinary(input) }
        return RPNCalculator.answer(
            text, usesRPN: usesRPN, rates: rates.snapshot, locale: locale
        ) { ordinary(input) }
    }

    /// Everything but RPN.
    func ordinary(_ input: String) -> Answer? {
        switch parseStats(input, locale: locale) {
        case .answer(let answer): return answer
        case .unreadable:
            // `5! / 3!` is arithmetic. The phrases must still not see it.
            guard input.contains("!"),
                  input.wholeMatch(of: /\s*[0-9(][0-9\s.()!^*\/×÷+−-]*/) != nil else { return nil }
            return ExpressionParser.answer(expression(input), rates: nil, locale: locale)
        case .notMine: break
        }
        return DateParser(now: now(), timeZone: timeZone, locale: locale).answer(input)
            ?? PhraseCalculator.answer(input, locale: locale)
            ?? expressionAnswer(expression(input))
    }

    private func expressionAnswer(_ text: String) -> Answer? {
        calculatesWithClockTime(text) ? nil : ExpressionParser.answer(text, rates: rates.snapshot, locale: locale)
    }

    /// `5pm - 3pm` and `5.30pm - 3pm` are about times, not picometers. `5 pm in nm` is a conversion, and `100 pm` is no time.
    private func calculatesWithClockTime(_ text: String) -> Bool {
        text.contains(/(?:^|[^0-9.,eE])(?:0?[1-9]|1[0-2])(?:\.[0-5][0-9])?\s*[aApP][mM](?!\p{L})/)
            && text.wholeMatch(of: /[-−]?[0-9]+(?:\.[0-9]+)?\s*\p{L}+(?:\s+(?i:in|to|as|into)\s+\p{L}+(?:\s+\p{L}+)*)?/) == nil
    }

    /// Does the slow loading ahead of the first question. Safe to call from any thread.
    public func warmUp() {
        _ = answer("half of 50")
        _ = answer("time in london")
        _ = answer("5 km in mi")
    }

    /// Keeps the case, which units need: `mW` is not `MW`.
    private func expression(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, "=? ".contains(last) { text.removeLast() }
        for opening in ["what is ", "what's ", "the "]
        where text.lowercased().hasPrefix(opening) {
            text.removeFirst(opening.count)
        }
        return text
    }
}
