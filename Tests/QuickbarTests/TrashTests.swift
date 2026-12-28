import AppKit
import QuickbarCore
import Synchronization
import Testing
@testable import Quickbar

/// Never the real Trash.
private final class StubTrash: TrashControl {
    struct State {
        var items = 12
        var counts = 0
        var emptied = 0
        var error: (any Error)?
        var ranOnMain = false
    }

    let state = Mutex(State())

    func count() throws -> Int {
        try state.withLock {
            $0.counts += 1
            $0.ranOnMain = $0.ranOnMain || Thread.isMainThread
            if let error = $0.error { throw error }
            return $0.items
        }
    }

    func empty(expecting count: Int) throws {
        try state.withLock {
            $0.ranOnMain = $0.ranOnMain || Thread.isMainThread
            if let error = $0.error { throw error }
            guard $0.items == count else { throw TrashChanged() }
            $0.emptied += 1
        }
    }

    var counts: Int { state.withLock(\.counts) }
    var ranOnMain: Bool { state.withLock(\.ranOnMain) }
    var emptied: Int { state.withLock(\.emptied) }
}

@MainActor struct TrashTests {
    private let trash = StubTrash()
    private let system = SystemStub()
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let bar: BarController

    init() {
        let apps = AppSource(icons: IconCache(), usage: usage, actions: system.actions)
        apps.apps = [AppEntry(url: URL(fileURLWithPath: "/nowhere/Trash Sorter.app"), name: "Trash Sorter", bundleID: nil)]
        let source = TrashSource(control: trash, usage: usage, actions: system.actions)
        bar = BarController(sources: [LaunchSource([apps, source], usage: usage)], usage: usage, panel: OffscreenPanel())
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
    }

    private func enter(isARepeat: Bool = false) throws { try bar.panel.press(36, "\r", isARepeat: isARepeat) }
    private func down() throws { try bar.panel.press(125, "\u{F701}") }
    private func up() throws { try bar.panel.press(126, "\u{F700}") }

    private func wait(for done: () -> Bool) async throws {
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(1)) }
        let isDone = done()
        try #require(isDone)
    }

    /// Long enough for anything still on its way to arrive.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    private func ask() async throws {
        bar.queryChanged("empty trash")
        try enter()
        try await wait { bar.actions.isConfirming }
    }

    private var question: String? { bar.actions.visible.first?.confirm }

    @Test func rowIsFoundWithoutLookingAtTheTrash() {
        for query in ["empty trash", "empty", "trash", "TRASH"] {
            bar.queryChanged(query)
            let item = bar.items.first { $0.title == "Empty Trash" }
            #expect(item?.kind == "Command")
            #expect(item?.icon != nil)
        }
        bar.queryChanged("trash")
        #expect(bar.items.map(\.title) == ["Trash Sorter", "Empty Trash"])
        #expect(trash.counts == 0)
    }

    @Test func secondEnterEmpties() async throws {
        try await ask()
        #expect(question == "Empty 12 items? Press Enter again")
        #expect(trash.emptied == 0)
        #expect(bar.panel.isVisible)
        try enter()
        #expect(!bar.panel.isVisible)
        try await wait { trash.emptied == 1 }
        try await settle()
        #expect(trash.emptied == 1)
        #expect(trash.counts == 1)
        #expect(!trash.ranOnMain)
        #expect(usage.pickScore(id: "command:empty-trash", query: "empty trash") == 1)
        #expect(system.messages.isEmpty)
    }

    @Test func trashThatChangedIsNotEmptied() async throws {
        try await ask()
        trash.state.withLock { $0.items = 42 }
        try enter()
        try await wait { !system.messages.isEmpty }
        #expect(system.messages == ["The Trash changed. Try again."])
        #expect(trash.emptied == 0)

        // Counted and asked again, for what is in it now.
        bar.panel.orderFrontRegardless()
        try await ask()
        #expect(question == "Empty 42 items? Press Enter again")
        #expect(trash.counts == 2)
        #expect(trash.emptied == 0)
        try enter()
        try await wait { trash.emptied == 1 }
    }

    /// With a closure standing in for Finder.
    @Test func finderComparesAndEmptiesInOneScript() throws {
        let scripts = Mutex<[String]>([])
        func finder(_ answer: String) -> FinderTrash {
            FinderTrash { script in
                scripts.withLock { $0.append(script) }
                return answer
            }
        }
        #expect(try finder("12\n").count() == 12)
        try finder("\n").empty(expecting: 12)
        #expect(throws: TrashChanged.self) { try finder("changed\n").empty(expecting: 12) }
        #expect(throws: FinderTrash.UnexpectedOutput.self) { try finder("many\n").count() }
        let all = scripts.withLock { $0 }
        #expect(all.count == 4)
        let check = try #require(all[1].range(of: "if (count items of trash) is not 12 then return \"changed\""))
        let empty = try #require(all[1].range(of: "empty trash"))
        #expect(check.upperBound < empty.lowerBound)
        #expect(!all[0].contains("empty trash"))
    }

    @Test func oneItemIsSingular() async throws {
        trash.state.withLock { $0.items = 1 }
        try await ask()
        #expect(question == "Empty 1 item? Press Enter again")
    }

    @Test func emptyTrashSaysSo() async throws {
        trash.state.withLock { $0.items = 0 }
        bar.queryChanged("empty trash")
        try enter()
        try await wait { bar.message != nil }
        #expect(bar.message == "Trash is empty")
        #expect(!bar.actions.isOpen)
        #expect(bar.panel.isVisible)
        try enter()
        try await wait { trash.counts == 2 }
        try await settle()
        #expect(trash.emptied == 0)
    }

    @Test func heldEnterAndClicksNeverEmpty() async throws {
        try await ask()
        for _ in 0..<5 { try enter(isARepeat: true) }
        for _ in 0..<3 { bar.actions.click(0) }
        try await settle()
        #expect(bar.actions.isConfirming)
        #expect(trash.emptied == 0)

        // Clicks on the row itself.
        bar.queryChanged("empty trash")
        for _ in 0..<3 { bar.list.onClick(0) }
        try await wait { bar.actions.isConfirming }
        try await settle()
        #expect(trash.emptied == 0)
    }

    @Test func movingCancels() async throws {
        try await ask()
        try down()
        #expect(!bar.actions.isConfirming)
        try enter()
        #expect(bar.actions.isConfirming)
        try up()
        #expect(!bar.actions.isConfirming)
        try await settle()
        #expect(trash.emptied == 0)
    }

    /// The count can take a while. By then its question may be out of place.
    @Test func questionStaysAwayOnceTheOwnerWentOn() async throws {
        bar.queryChanged("trash")
        bar.move(1)
        #expect(bar.items[bar.selection].title == "Empty Trash")
        let goOn: [() -> Void] = [
            { bar.queryChanged("tra") }, { bar.move(-1) }, { bar.move(-1); bar.move(1) }, { bar.panel.hide() },
        ]
        for (index, step) in goOn.enumerated() {
            bar.panel.orderFrontRegardless()
            bar.queryChanged("trash")
            bar.move(1)
            bar.runSelected()
            step()
            try await wait { trash.counts == index + 1 }
            try await settle()
            #expect(!bar.actions.isOpen)
            #expect(bar.message == nil)
        }
        #expect(trash.emptied == 0)
    }

    @Test func deniedPermissionSaysWhereToAllowIt() async throws {
        trash.state.withLock {
            $0.error = FinderActions.ScriptError(status: 1, output: "execution error: Not authorized. (-1743)\n")
        }
        bar.queryChanged("empty trash")
        try enter()
        try await wait { !system.messages.isEmpty }
        #expect(system.messages == [FinderActions.permissionMessage])
        #expect(!bar.actions.isOpen)
    }

    @Test func failuresAreReported() async throws {
        trash.state.withLock { $0.error = CocoaError(.fileReadUnknown) }
        bar.queryChanged("empty trash")
        try enter()
        try await wait { !system.messages.isEmpty }
        #expect(system.messages == ["Could not look into the Trash."])

        trash.state.withLock { $0.error = nil }
        try await ask()
        trash.state.withLock { $0.error = CocoaError(.fileReadUnknown) }
        try enter()
        try await wait { system.messages.count == 2 }
        #expect(system.messages.last == "Could not empty the Trash.")
    }

    /// With a shell standing in for the script.
    @Test func outputOfAProgramIsRead() throws {
        #expect(try FinderTrash.output("/bin/sh", ["-c", "echo 12; echo ignored >&2"]) == "12\n")
        let error = #expect(throws: FinderActions.ScriptError.self) {
            try FinderTrash.output("/bin/sh", ["-c", "echo 'Not authorized. (-1743)' >&2; exit 1"])
        }
        #expect(error?.isPermissionDenied == true)
    }
}
