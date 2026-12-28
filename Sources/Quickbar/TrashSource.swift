import AppKit
import QuickbarCore

/// Both can wait for Finder, or for the owner to allow it, so they never run on the main thread.
protocol TrashControl: Sendable {
    func count() throws -> Int
    /// Throws `TrashChanged`, and empties nothing, when there are not exactly `count` items.
    func empty(expecting count: Int) throws
}

struct TrashChanged: Error {}

/// The command that empties the Trash. Enter counts what is in it and asks, the next Enter empties it.
@MainActor final class TrashSource: CandidateSource {
    private static let id = "command:empty-trash"

    let candidates = [Candidate(id: TrashSource.id, key: SearchKey("Empty Trash"), rank: 1)]
    let usage: UsageStore

    private let control: any TrashControl
    private let actions: FinderActions
    private let icon = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))

    init(control: any TrashControl, usage: UsageStore, actions: FinderActions) {
        self.control = control
        self.usage = usage
        self.actions = actions
    }

    func item(id: String) -> ResultItem? {
        guard id == Self.id else { return nil }
        let empty = Action(
            id: "empty", title: "Empty Trash", symbol: "trash", shortcut: Shortcut(key: "\r", modifiers: []),
            confirm: nil, find: { [self] in await count() }, perform: {})
        return ResultItem(
            id: id, title: "Empty Trash", detail: nil, kind: "Command", icon: icon, mainAction: empty, otherActions: [])
    }

    private func count() async -> Finding {
        switch await inBackground({ try $0.count() }) {
        case .success(let count) where count > 0:
            return .ask("Empty \(count) \(count == 1 ? "item" : "items")? Press Enter again") { [self] in empty(count) }
        case .success:
            return .say("Trash is empty")
        case .failure(let error):
            actions.reporting("Could not look into the Trash.")(error)
            return .failed
        }
    }

    /// Only what the owner was asked about.
    private func empty(_ count: Int) {
        Task {
            guard case .failure(let error) = await inBackground({ try $0.empty(expecting: count) }) else { return }
            let message = error is TrashChanged ? "The Trash changed. Try again." : "Could not empty the Trash."
            actions.reporting(message)(error)
        }
    }

    /// On a queue, because waiting for a script would block one of the few threads that tasks share.
    private func inBackground<T: Sendable>(
        _ work: @escaping @Sendable (any TrashControl) throws -> T
    ) async -> Result<T, any Error> {
        await withCheckedContinuation { [control] done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: Result { try work(control) }) }
        }
    }
}

/// The real Trash, through Finder.
struct FinderTrash: TrashControl {
    struct UnexpectedOutput: Error {}

    /// Runs a script and returns what it wrote. Tests replace it.
    var run: @Sendable (String) throws -> String = { try output("/usr/bin/osascript", ["-e", $0]) }

    func count() throws -> Int {
        let text = try tellFinder("count items of trash")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(text) else { throw UnexpectedOutput() }
        return count
    }

    /// Compares in the same script, so that nothing gets in between.
    func empty(expecting count: Int) throws {
        let answer = try tellFinder("""
            if (count items of trash) is not \(count) then return "changed"
            empty trash
            """)
        if answer.trimmingCharacters(in: .whitespacesAndNewlines) == "changed" { throw TrashChanged() }
    }

    /// The usual limit of two minutes is too short for a full Trash.
    private func tellFinder(_ commands: String) throws -> String {
        try run("""
            with timeout of 3600 seconds
            tell application "Finder"
            \(commands)
            end tell
            end timeout
            """)
    }

    /// Runs a program and waits for what it writes.
    static func output(_ program: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let (output, errors) = (Pipe(), Pipe())
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Both are a line or two, so neither fills its pipe while the other is read.
        let text = try output.fileHandleForReading.readToEnd() ?? Data()
        let errorText = try errors.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FinderActions.ScriptError(
                status: process.terminationStatus, output: String(decoding: errorText, as: UTF8.self))
        }
        return String(decoding: text, as: UTF8.self)
    }
}
