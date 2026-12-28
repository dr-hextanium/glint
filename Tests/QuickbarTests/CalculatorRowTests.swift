import AppKit
import QuickbarCore
import Testing
import os
@testable import Quickbar

/// Answers only when the test lets it.
private final class StubEngine: Sendable {
    private let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let gate = DispatchSemaphore(value: 0)

    var questions: [String] { asked.withLock { $0 } }

    func answer(_ query: String) -> Answer? {
        asked.withLock { $0.append(query) }
        gate.wait()
        guard query.contains(where: \.isNumber) else { return nil }
        return Answer(display: "1,\(query)", plain: "1\(query)", readAs: "read \(query)", note: "note \(query)")
    }

    func release(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }
}

@MainActor private final class NamedSource: ResultSource {
    var names: [String] = []
    var kind = "Application"
    var performed: [String] = []

    func results(for query: String) -> [ResultItem] {
        names.map { name in
            ResultItem(
                id: name, title: name, detail: nil, kind: kind, icon: nil,
                mainAction: Action(id: "open", title: "Open", symbol: "app", shortcut: nil, confirm: nil) {
                    [unowned self] in performed.append(name)
                }, otherActions: [])
        }
    }
}

@MainActor struct CalculatorRowTests {
    private let engine = StubEngine()
    private let source = NamedSource()
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let calculator: CalculatorSource
    private let bar: BarController
    private let copied = Copied()

    private final class Copied { var texts: [String] = []; var pasted: [String] = [] }

    init() {
        calculator = CalculatorSource(
            answer: { [engine] in engine.answer($0) }, paste: { [copied] in copied.pasted.append($0) },
            copy: { [copied] in copied.texts.append($0) })
        bar = BarController(sources: [source], usage: usage, calculator: calculator, panel: OffscreenPanel())
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    private var titles: [String] { bar.items.map(\.title) }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(1)) }
        try #require(done())
    }

    /// Types it and lets the engine answer.
    private func ask(_ query: String) async throws {
        bar.queryChanged(query)
        engine.release()
        try await until { !calculator.isPending }
    }

    @Test func theAnswerArrivesAboveTheResults() async throws {
        source.names = ["Notes 5"]
        bar.queryChanged("5")
        // Drawn before there is an answer.
        #expect(titles == ["Notes 5"])
        engine.release()
        try await until { !calculator.isPending }
        #expect(titles == ["read 5", "Notes 5"])
        #expect(bar.items[0].kind == "Calculator")
        #expect(bar.items[0].answer?.display == "1,5")
        #expect(bar.selection == 0)
    }

    @Test(arguments: [
        (["5"], ["5", "read 5"]), (["5 Minutes", "Notes 5"], ["5 Minutes", "read 5", "Notes 5"]),
        // Picked often for this query, so it comes first although it fits worse.
        (["Notes 5", "5 Minutes"], ["Notes 5", "5 Minutes", "read 5"]),
        (["Notes 5", "A5"], ["read 5", "Notes 5", "A5"]),
    ])
    func onlyAppsThatMatchStronglyStayAbove(_ names: [String], _ expected: [String]) async throws {
        source.names = names
        try await ask("5")
        #expect(titles == expected)
    }

    /// Real answers, with apps whose names start with the number.
    @Test(arguments: [
        ("7", "7-Zip", nil), ("2048", "2048 Game", nil), ("1 2", "1 2 Switch", "2"), ("1 2 +", "1 2 Switch", "3"),
    ] as [(String, String, String?)])
    func appsThatStartWithANumberKeepTheirPlace(query: String, app: String, display: String?) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rates = RateStore(
            cache: folder.appending(path: "rates.json"), fetch: { throw URLError(.notConnectedToInternet) })
        let real = Calculator(rates: rates, now: { Date() }, timeZone: .gmt)
        real.usesRPN = true
        let calculator = CalculatorSource(answer: { real.answer($0) }, paste: { _ in }, copy: { _ in })
        let bar = BarController(sources: [source], usage: usage, calculator: calculator, panel: OffscreenPanel())
        source.names = [app]
        bar.queryChanged(query)
        await calculator.finish(within: .seconds(10))
        #expect(bar.items.compactMap(\.answer?.display) == [display].compactMap(\.self))
        // Only what is typed further than the name is no longer about the app.
        #expect(bar.items.first?.title == (query == "1 2 +" ? "1 + 2" : app))
    }

    @Test func foldersStayBelow() async throws {
        source.names = ["5 Minutes"]
        source.kind = "Folder"
        try await ask("5")
        #expect(titles == ["read 5", "5 Minutes"])
    }

    @Test func computesOnlyTheNewestWaitingQuery() async throws {
        bar.queryChanged("1")
        try await until { engine.questions == ["1"] }
        for query in ["12", "123", "1234"] { bar.queryChanged(query) }
        engine.release()
        try await until { engine.questions.count == 2 }
        // The answer to "1" came too late.
        #expect(bar.items.isEmpty)
        engine.release()
        try await until { !calculator.isPending }
        #expect(engine.questions == ["1", "1234"])
        #expect(titles == ["read 1234"])
    }

    @Test func theOldRowStaysButCannotBeUsed() async throws {
        try await ask("5")
        bar.queryChanged("56")
        #expect(titles == ["read 5"])
        bar.list.onClick(0)
        try bar.panel.press(36, "\r", .command)
        try bar.panel.press(40, "k", .command)
        #expect(!bar.actions.isOpen)
        try await Task.sleep(for: .milliseconds(150))
        #expect(copied.texts.isEmpty && copied.pasted.isEmpty)
        #expect(bar.panel.isVisible)
        engine.release()
        try await until { titles == ["read 56"] }
        bar.runSelected()
        #expect(copied.texts == ["1,56"])
    }

    @Test func theOldRowGoesWhenThereIsNoAnswer() async throws {
        source.names = ["Discord"]
        try await ask("5")
        try await ask("x")
        #expect(titles == ["Discord"])
        try await ask("5")
        bar.queryChanged("")
        #expect(bar.items.isEmpty)
        #expect(!calculator.isPending)
    }

    @Test func enterWaitsForTheAnswer() async throws {
        source.names = ["Notes 5"]
        bar.queryChanged("5")
        try bar.panel.press(36, "\r")
        #expect(source.performed.isEmpty)
        engine.release()
        try await until { !copied.texts.isEmpty }
        #expect(copied.texts == ["1,5"])
        #expect(source.performed.isEmpty)
        #expect(!bar.panel.isVisible)
    }

    @Test func enterWaitsNoLongerThanItShould() async throws {
        source.names = ["Notes 5"]
        bar.queryChanged("5")
        let start = ContinuousClock.now
        bar.runSelected()
        try await until { !source.performed.isEmpty }
        #expect(ContinuousClock.now - start >= .milliseconds(90))
        #expect(copied.texts.isEmpty)
        engine.release()
    }

    @Test func enterRunsAStrongMatchOrAChosenOneAtOnce() {
        source.names = ["5 Minutes", "Notes 5"]
        bar.queryChanged("5")
        bar.runSelected()
        #expect(source.performed == ["5 Minutes"])
        bar.panel.orderFrontRegardless()
        bar.queryChanged("5")
        bar.move(1)
        bar.runSelected()
        #expect(source.performed == ["5 Minutes", "Notes 5"])
        engine.release(2)
    }

    @Test func typingOnCancelsAWaitingEnter() async throws {
        bar.queryChanged("5")
        bar.runSelected()
        bar.queryChanged("56")
        engine.release(2)
        try await until { titles == ["read 56"] }
        try await Task.sleep(for: .milliseconds(120))
        #expect(copied.texts.isEmpty)
        #expect(bar.panel.isVisible)
    }

    @Test func aMovedSelectionStaysOnItsItem() async throws {
        source.names = ["Notes 5", "A5"]
        bar.queryChanged("5")
        bar.move(1)
        engine.release()
        try await until { !calculator.isPending }
        #expect(titles == ["read 5", "Notes 5", "A5"])
        #expect(bar.selection == 2)
    }

    @Test func anOpenActionPanelKeepsItsItem() async throws {
        source.names = ["Notes 5"]
        bar.queryChanged("5")
        try bar.panel.press(40, "k", .command)
        #expect(bar.actions.item?.id == "Notes 5")
        engine.release()
        try await until { !calculator.isPending }
        #expect(bar.selection == 1)
        #expect(bar.actions.item?.id == "Notes 5")
    }

    @Test func actionsCopyEachForm() async throws {
        try await ask("5")
        let actions = bar.items[0].actions
        #expect(actions.map(\.title) == [
            "Copy Answer", "Paste Answer", "Copy Unformatted Number", "Copy Question and Answer",
        ])
        #expect(actions.map(\.shortcut) == [
            Shortcut(key: "\r", modifiers: []), Shortcut(key: "\r", modifiers: .command), nil, nil,
        ])
        for action in actions { action.perform() }
        #expect(copied.texts == ["1,5", "15", "read 5 = 1,5"])
        #expect(copied.pasted == ["1,5"])
    }

    @Test func answersAreNotCountedAsUse() async throws {
        try await ask("5")
        let id = bar.items[0].id
        bar.runSelected()
        #expect(copied.texts == ["1,5"])
        #expect(!bar.panel.isVisible)
        #expect(usage.score(id: id) == 0)
        #expect(usage.pickScore(id: id, query: "5") == 0)
    }

    @Test func aColonSkipsTheCalculator() async throws {
        bar.queryChanged(":5")
        bar.queryChanged("  ")
        #expect(!calculator.isPending)
        try await Task.sleep(for: .milliseconds(20))
        #expect(engine.questions.isEmpty)
    }

    @Test func theRowIsTallerAndShowsEverything() async throws {
        source.names = (1...9).map { "Notes 5 \($0)" }
        bar.queryChanged("5")
        let height = bar.panel.frame.height
        let table = bar.list.table
        engine.release()
        try await until { !calculator.isPending }
        bar.panel.contentView?.layoutSubtreeIfNeeded()
        let extra = AnswerText.rowHeight - ResultList.rowHeight
        #expect(bar.panel.frame.height == height + extra)
        #expect(table.rect(ofRow: 0).height == AnswerText.rowHeight)
        #expect(table.rect(ofRow: 1).height == ResultList.rowHeight)
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: false))
        let text = try #require(cell.subviews.compactMap { $0 as? AnswerText }.first)
        #expect(text.accessibilityLabel() == "read 5, 1,5, note 5, Calculator")
        #expect(!text.isHidden)

        // The same row as a normal one again.
        source.names = ["5 Minutes"]
        try await ask("5")
        #expect(table.rect(ofRow: 0).height == ResultList.rowHeight)
        #expect(table.rect(ofRow: 1).height == AnswerText.rowHeight)
        #expect(text.isHidden)
        bar.queryChanged("")
        #expect(table.rect(ofRow: 1).height == ResultList.rowHeight)
        engine.release()
    }

    @Test(arguments: ["1/3", String(repeating: "123,456,789 ", count: 10)])
    func theTextsDoNotOverlap(_ long: String) {
        let text = AnswerText(frame: NSRect(x: 0, y: 0, width: 660, height: AnswerText.rowHeight))
        text.show(Answer(display: long, plain: long, readAs: long, note: "0.3333333333"), kind: "Calculator")
        let frames = text.frames()
        #expect(frames.count == 4)
        #expect(frames.allSatisfy { text.bounds.contains($0) && $0.width > 0 })
        for (a, frame) in frames.enumerated() {
            #expect(!frames[(a + 1)...].contains { $0.intersects(frame) })
        }
    }

    @Test func ratesAreAskedForAtMostOnceAnHour() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-\(UUID().uuidString)")
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let fetches = OSAllocatedUnfairLock(initialState: 0)
        let now: @Sendable () -> Date = { time.withLock { $0 } }
        let store = RateStore(
            cache: folder.appending(path: "rates.json"),
            fetch: { fetches.withLock { $0 += 1 }; throw URLError(.notConnectedToInternet) }, now: now)
        let refresher = RateRefresher(store, now: now)
        for (minutes, expected) in [(0, 1), (20, 1), (39, 1), (2, 2), (-600, 3)] {
            time.withLock { $0 += Double(minutes) * 60 }
            await refresher.refresh()
            #expect(fetches.withLock { $0 } == expected)
        }
    }
}
