import Foundation
import Testing
@testable import QuickbarCore

/// Expected values come from Python: fractions, math.comb, math.perm, math.lcm, decimal.
struct PhraseCalculatorTests {
    private func answer(_ input: String, _ region: String = "en_US") -> Answer? {
        PhraseCalculator.answer(input, locale: Locale(identifier: region))
    }

    private func stats(_ input: String, _ region: String) -> String? {
        guard case .answer(let answer) = parseStats(input, locale: Locale(identifier: region)) else { return nil }
        return answer.plain
    }

    private func check(_ input: String, _ display: String?) {
        #expect(answer(input)?.display == display, "\(input)")
    }

    /// Durations follow the same rule.
    @Test func pointInADurationIsAmbiguous() {
        let after = { (input: String, region: String) in
            DateParser(now: Date(timeIntervalSince1970: 1_800_000_000), timeZone: .gmt, locale: Locale(identifier: region))
                .answer(input)
        }
        for input in ["9am + 1.000 hours", "now + 1.000 hours"] {
            #expect(after(input, "de_DE") == nil, "\(input)")
            #expect(after(input, "en_US") != nil, "\(input)")
        }
        #expect(after("9am + 1.5 hours", "de_DE") != nil)
        for region in ["de_DE", "fr_FR"] { #expect(after("9am + 1,000 hours", region) == nil) }
    }

    /// Where a point groups digits, `1.000` can be a thousand or one.
    @Test func pointBeforeThreeDigitsIsAmbiguous() {
        let calculate = { (input: String, region: String) in
            ExpressionParser.answer(input, rates: nil, locale: Locale(identifier: region))
        }
        for region in ["de_DE", "es_ES", "it_IT", "pt_BR", "id_ID", "en_DE"] {
            for input in ["greater of 1.000 and 500", "half of 1.000", "half of 12.345", "12 is what % of 1.500"] {
                #expect(answer(input, region) == nil, "\(input) \(region)")
            }
            for input in ["1.000 + 1", "2 * 1.234", "1.000,5 + 1", "3/1.000", "5.000 km in m"] {
                #expect(calculate(input, region) == nil, "\(input) \(region)")
            }
            for input in ["1.000.000 + 1", "-1.000 + 1", "12.345.678 * 2", "(999.999)*2"] {
                #expect(calculate(input, region) == nil, "\(input) \(region)")
            }
            for input in ["sum of 1.000 and 500", "mean(1.000, 5)", "max 1.000 500", "sum of 1.000.000 and 1",
                          "sum of 5, 12.345", "sum of 1.000, 2.5"] {
                #expect(parseStats(input, locale: Locale(identifier: region)) == .unreadable, "\(input) \(region)")
            }
            // Not a valid grouping, so the point can only be a decimal one.
            #expect(stats("sum of 0.125 and 500", region) == "500.125")
            #expect(stats("sum of 1234.567 and 1", region) == "1235.567")
            #expect(stats("sum of 1.0005 and 1", region) == "2.0005")
            #expect(answer("half of 0.125", region)?.plain == "0.0625")
            #expect(answer("greater of 1234.567 and 500", region)?.plain == "1234.567")
            #expect(calculate("0.125 + 1", region)?.plain == "1.125")
            #expect(calculate("1234.567 + 1", region)?.plain == "1235.567")
            #expect(calculate("1.0005 + 1", region)?.plain == "2.0005")
            #expect(answer("half of 1.5", region)?.plain == "0.75")
            #expect(answer("half of 3.1415", region)?.plain == "1.57075")
            #expect(answer("half of 1000", region)?.plain == "500")
            #expect(calculate("1.5 + 1", region)?.plain == "2.5")
            #expect(calculate("3.1415 + 1", region)?.plain == "4.1415")
            #expect(calculate("10.25 * 2", region)?.plain == "20.5")
        }
        for region in ["en_US", "en_GB", "fr_FR"] {
            #expect(answer("greater of 1.000 and 500", region)?.plain == "500")
            #expect(answer("half of 1.250", region)?.plain == "0.625")
            #expect(stats("sum of 1.000 and 500", region) == "501")
            #expect(calculate("1.250 + 1", region)?.plain == "2.25")
        }
    }

    /// `3,5` is a number there, not two.
    @Test func decimalCommaIsNoListComma() {
        for region in ["de_DE", "fr_FR", "es_ES"] {
            for input in ["sum of 3,5 and 10", "mean(3,5, 10)", "max 1,25 2"] {
                #expect(stats(input, region) == nil, "\(input) \(region)")
            }
            #expect(stats("sum of 3, 5 and 10", region) == "18")
        }
        #expect(stats("sum of 3,5 and 10", "en_US") == "18")
    }

    /// Where a comma is the decimal separator, `5,000` can be five or five thousand.
    @Test func commaBeforeThreeDigitsIsAmbiguous() {
        let calculate = { (input: String, region: String) in
            ExpressionParser.answer(input, rates: nil, locale: Locale(identifier: region))
        }
        for region in ["de_DE", "fr_FR", "es_ES", "pt_BR", "pl_PL", "en_DE"] {
            // `0,500` can only be a half there, but it would be read as 500.
            for input in ["5,000 * 2", "2 * 12,345", "1,000,000 + 1", "-1,000 + 1", "3/1,000", "5,000 km in m",
                          "(999,999)*2", "0,500 * 2"] {
                #expect(calculate(input, region) == nil, "\(input) \(region)")
            }
            for input in ["half of 5,000", "greater of 1,000 and 500", "12 is what % of 1,500"] {
                #expect(answer(input, region) == nil, "\(input) \(region)")
            }
            for input in ["sum of 1,200, 1,300", "sum of 1,200 and 1,300", "mean(1,000)", "max 1,000 500",
                          "sum of 0,500", "sum of 5, 12,345"] {
                #expect(parseStats(input, locale: Locale(identifier: region)) == .unreadable, "\(input) \(region)")
            }
            // A comma before a point can only group.
            #expect(calculate("1,000.5 + 1", region)?.plain == "1001.5")
            #expect(calculate("5000 * 2", region)?.plain == "10000")
            #expect(stats("sum of 1200, 1300", region) == "2500")
            #expect(stats("mean(3, 5, 10)", region) == "6")
        }
        for region in ["en_US", "en_GB"] {
            #expect(calculate("5,000 * 2", region)?.plain == "10000")
            #expect(calculate("1,000,000 + 1", region)?.plain == "1000001")
            #expect(answer("greater of 1,000 and 500", region)?.plain == answer("greater of 1,000 and 500")?.plain)
            #expect(stats("sum of 1,200 and 1,300", region) == "2500")
        }
    }

    @Test func divisorsAndMultiples() {
        check("gcd of 12 and 18", "6")
        check("gcd of 12, 18 and 27", "3")
        check("gcd of 12, 18, and 27", "3")
        check("gcd of 7 and 7", "7")
        check("lcm of 4 and 6", "12")
        check("lcm of 4, 6 and 10", "60")
        check("lcm of 4, 6", "12")
        check("lcm of 999999999 and 999999937", "999,999,936,000,000,063")
        // Too large to be exact.
        check("lcm of 999999999, 999999937, 999999929, 999999893 and 999999883", "9.99999641e44")
        check("greatest common divisor of 12 and 18", "6")
        check("hcf of 12 and 18", "6")
        check("least common multiple of 4 and 6", "12")
        for input in ["gcd of 12", "gcd of 0 and 5", "gcd of 1.5 and 3", "gcd of 12 18", "gcd of 1,000",
                      "gcd of -4 and 6", "gcd of 4, , 6", "gcd of 4 and 6 and", "lcm of 1234567890 and 2"] {
            check(input, nil)
        }
    }

    @Test func choices() {
        check("10 choose 3", "120")
        check("10 permutation 3", "720")
        check("0 choose 0", "1")
        check("5 choose 5", "1")
        check("99 choose 49", "50,445,672,272,782,096,667,406,248,628")
        check("33 permutation 33", "8,683,317,618,811,886,495,518,194,401,280,000,000")
        check("99 permutation 99", "9.3326215444e155")
        for input in ["5 choose 6", "0 permutation 1", "100 choose 2", "5.5 choose 2", "5 choose -1", "choose 3"] {
            check(input, nil)
        }
    }

    @Test func partsAndRoots() {
        check("half of 7", "3.5")
        check("half of 0", "0")
        check("half of 0.00000001", "5e-9")
        check("square root of 144", "12")
        check("square root of 2.25", "1.5")
        check("square root of 2", "1.4142135624")
        check("square root of 0", "0")
        check("cube root of 27", "3")
        check("cube root of 0.001", "0.1")
        check("cube root of 0", "0")
        check("cube root of 2", "1.2599210499")
        check("cube root of 1000000000", "1,000")
        check("half of 1000000000000", nil)
        check("half of", nil)
    }

    @Test func powers() {
        check("2 to the power of 10", "1,024")
        check("2 to the power 10", "1,024")
        check("5 to the power of 0", "1")
        check("0 to the power of 0", "1")
        check("0 to the power of 5", "0")
        check("1.5 to the power of 2", "2.25")
        check("2 to the power of 99", "633,825,300,114,114,700,748,351,602,688")
        check("10 to the power of 50", "1e50")
        check("0.1 to the power of 10", "1e-10")
        check("999999999999 to the power of 99", nil)
        check("2 to the power of -1", nil)
        check("2 to the power of 0.5", nil)
    }

    @Test func remainders() {
        check("remainder of 17 divided by 5", "2")
        check("remainder of 5 divided by 17", "5")
        check("remainder of 10 divided by 5", "0")
        check("remainder when 17 is divided by 5", "2")
        check("remainder of 17 divided by 0", nil)
        check("remainder of 17.5 divided by 5", nil)
    }

    @Test func comparisons() {
        check("greater of 3 and 9", "9")
        check("the larger of 3 and 9", "9")
        check("lesser of 3 and 9", "3")
        check("smaller of 0.30 and 0.3", "0.3")
        check("greater of 999999999999.99999998 and 999999999999.99999999", "999,999,999,999.99999999")
        check("midpoint between 3 and 10", "6.5")
        check("midpoint of 10 and 3", "6.5")
        check("midpoint between 0 and 0", "0")
        check("greater of 1,000 and 500", nil)
        check("greater of 3", nil)
    }

    @Test func percentages() {
        check("30 is 20% of what", "150")
        check("30 is 20 percent of what", "150")
        check("0 is 20% of what", "0")
        check("30 is 0% of what", nil)
        check("12 is what % of 60", "20%")
        check("12 is what percent of 60", "20%")
        check("1 is what % of 3", "33.3333333333%")
        check("1 is what % of 0", nil)
        for words in ["%", "a %", "percent", "a percent", "a percentage"] {
            check("50 as \(words) of 200", "25%")
        }
        check("50 to 75 is what %", "50%")
        check("percent change from 75 to 50", "-33.3333333333%")
        check("percentage change from 50 to 75", "50%")
        check("percent change from 5 to 5", "0%")
        check("percent change from 5 to 0", "-100%")
        check("percent change from 0 to 5", nil)
        check("percent change from 5", nil)
    }

    @Test func bases() {
        check("255 in hex", "0xFF")
        check("255 to hex", "0xFF")
        check("0 in hex", "0x0")
        check("999999999999999 in hex", "0x38D7EA4C67FFF")
        check("10 in binary", "0b1010")
        check("0 in binary", "0b0")
        check("4294967296 in binary", "0b1" + String(repeating: "0", count: 32))
        check("0xff in decimal", "255")
        check("0xFFFFFFFFFFFF in decimal", "281,474,976,710,655")
        for input in ["1000000000000000 in hex", "1.5 in hex", "-1 in binary", "0x in decimal", "0xg in decimal"] {
            check(input, nil)
        }
    }

    @Test func keepsTheWordsAndTheRegion() {
        #expect(answer("What is the GCD of  12 and 18?")
            == Answer(display: "6", plain: "6", readAs: "gcd of 12 and 18", note: nil))
        #expect(answer("percent change from 3 to 10000.5")
            == Answer(display: "333,250%", plain: "333250%", readAs: "percent change from 3 to 10000.5", note: nil))
        #expect(answer("half of 2469.5", "de_DE")
            == Answer(display: "1.234,75", plain: "1234.75", readAs: "half of 2469.5", note: nil))
    }

    @Test func leavesEverythingElseAlone() {
        for input in ["", "5", "#", "# in hex", "half of #", "٣ in hex", "half of ٣", "half of 5 km", "10c3",
                      "half of 1..5", "half of 5.", "half of 1.123456789", "5 in hexagon", "xgcd of 4 and 6",
                      String(repeating: "1", count: 200) + " in hex"] {
            check(input, nil)
        }
    }
}
