import Foundation
import Testing
@testable import QuickbarCore

@Suite struct StatsParserTests {
    private let english = Locale(identifier: "en_US")

    private func answer(_ input: String) -> Answer? {
        guard case .answer(let answer) = parseStats(input, locale: english) else { return nil }
        return answer
    }

    @Test(arguments: [
        ("mean of 3, 5 and 10", "6"), ("mean(3, 5, 10)", "6"), ("average of 3 5 10", "6"),
        ("median of 3, 5, 10, 12", "7.5"), ("median of 9, 1, 5", "5"),
        ("mode of 1, 2, 2, 3", "2"), ("mode of 1, 1, 2, 2", "1, 2"), ("mode of 7", "7"),
        ("range of 3, 5, 10", "7"), ("sum of 1, 2, 3", "6"), ("product of 2, 3, 4", "24"),
        ("count of 4, 4, 4", "3"), ("min(3, 9, 4)", "3"), ("max of 3, 9, 4", "9"),
        ("5!", "120"), ("0!", "1"), ("20!", "2,432,902,008,176,640,000"),
        ("33!", "8,683,317,618,811,886,495,518,194,401,280,000,000"),
        ("factorial of 5", "120"), ("5 factorial", "120"),
        ("  What is the MEAN of 3,5,10 ?", "6"), ("mean(3,5,10)", "6"), ("max 3 9 4", "9"),
        ("mean of 3, 5, and 10", "6"), ("mean of 3 , 5", "4"), ("sum(100,200,300)", "600"),
        ("mean of -3, 5.5, .5", "1"), ("sum of 0.1, 0.2", "0.3"),
        ("sum of 1,000, 2,000", "3,000"), ("mean of 1, 1, 2", "1.3333333333"),
        ("mean of 0.00000000001, 0.00000000003", "2e-11"),
    ])
    func listAnswers(input: String, expected: String) {
        #expect(answer(input)?.display == expected)
    }

    @Test(arguments: [
        ("variance of 3, 5, 10", "13", "sample"),
        ("population variance of 3, 5, 10", "8.6666666667", "population"),
        ("standard deviation of 3, 5, 10", "3.6055512755", "sample"),
        ("stdev(3,5,10)", "3.6055512755", "sample"),
        ("population standard deviation of 2, 4, 4, 4, 5, 5, 7, 9", "2", "population"),
        ("population variance of 3", "0", "population"),
        ("mean of 1/2, 1/3", "5/12", "0.4166666667"),
        ("sum of 5/2, -1", "1 1/2", "1.5"),
        ("variance of 1/2, 1/4", "1/32", "sample, 0.03125"),
    ])
    func notes(input: String, display: String, note: String) {
        #expect(answer(input)?.display == display)
        #expect(answer(input)?.note == note)
    }

    @Test(arguments: [
        "variance of 3", "mean of apples", "variance of", "mean()", "mean of 3, , 5",
        "mean of 3, 5,", "mean(3, 5", "mean of 5 kg and 7 kg", "2 * mean(3, 5)",
        "mode of 1, 2, 3", "mean of 1/0, 2", "mean of 100,200 and 300", "mean of 2 3/8",
        "mean of 3-5", "geometric mean of 2, 8", "population mean of 1, 2", "3 + max(1, 2)",
        "-3!", "2.5!", "5!!", "5! + 1", "34!", "factorial of x", "3, 5 mode", "sum of 3, 4 5",
        "product of 99999999999999999999, 99999999999999999999",
    ])
    func unreadable(input: String) {
        #expect(parseStats(input, locale: english) == .unreadable)
    }

    @Test(arguments: ["65 kg in pounds", "safari", "", " ", "5 min in seconds", "yahoo!", "max"])
    func notMine(input: String) {
        #expect(parseStats(input, locale: english) == .notMine)
    }

    @Test func saysHowItRead() {
        #expect(answer("average of 3 5 10")?.readAs == "mean of 3, 5, 10")
        #expect(answer("population variance of 1,000, 2")?.readAs == "population variance of 1000, 2")
        #expect(answer("5!")?.readAs == "5!")
    }

    @Test func plainHasNoGrouping() {
        #expect(answer("product of 1000, 1000.5")?.plain == "1000500")
        let german = parseStats("sum of 1000.5, 1000", locale: Locale(identifier: "de_DE"))
        #expect(german == .answer(Answer(
            display: "2.000,5", plain: "2000.5", readAs: "sum of 1000.5, 1000", note: nil)))
    }
}
