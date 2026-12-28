import AppKit
import QuickbarCore

/// The result that turns the calculator's RPN mode on and off.
@MainActor final class RPNCommand: CandidateSource {
    private static let id = "command:rpn"

    let candidates = [Candidate(id: RPNCommand.id, key: SearchKey("RPN Mode"), rank: 1)]
    let usage: UsageStore

    private let isOn: @MainActor () -> Bool
    private let toggle: @MainActor () -> Void
    private let icon = NSImage(systemSymbolName: "plus.forwardslash.minus", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))

    init(usage: UsageStore, isOn: @escaping @MainActor () -> Bool, toggle: @escaping @MainActor () -> Void) {
        self.usage = usage
        self.isOn = isOn
        self.toggle = toggle
    }

    func item(id: String) -> ResultItem? {
        guard id == Self.id else { return nil }
        let title = isOn() ? "Turn Off RPN Mode" : "Turn On RPN Mode"
        return ResultItem(
            id: id, title: title, detail: "Calculator", kind: "Command", icon: icon,
            mainAction: Action(
                id: "toggle", title: title, symbol: "plus.forwardslash.minus",
                shortcut: Shortcut(key: "\r", modifiers: []), confirm: nil, keepsOpen: true, perform: toggle),
            otherActions: [])
    }
}
