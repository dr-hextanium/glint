import AppKit
import QuickbarCore

/// The result that opens the clipboard history.
@MainActor final class ClipboardCommand: CandidateSource {
    private static let id = "command:clipboard-history"

    let candidates = [Candidate(id: ClipboardCommand.id, key: SearchKey("Clipboard History"), rank: 1)]
    let usage: UsageStore

    private let open: @MainActor () -> Void
    private let icon = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))

    init(usage: UsageStore, open: @escaping @MainActor () -> Void) {
        self.usage = usage
        self.open = open
    }

    func item(id: String) -> ResultItem? {
        guard id == Self.id else { return nil }
        return ResultItem(
            id: id, title: "Clipboard History", detail: nil, kind: "Command", icon: icon,
            mainAction: Action(
                id: "open", title: "Open Clipboard History", symbol: "doc.on.clipboard",
                shortcut: Shortcut(key: "\r", modifiers: []), confirm: nil, keepsOpen: true, perform: open),
            otherActions: [])
    }
}
