import AppKit
import QuickbarCore

/// Never seen, since the app has no menu bar. Without it, Cmd+V and the like do not reach the input.
@MainActor enum MainMenu {
    private static let edit = make().items.last?.submenu

    static func isEditing(_ shortcut: Shortcut) -> Bool {
        edit?.items.contains {
            $0.keyEquivalent == shortcut.key && $0.keyEquivalentModifierMask == shortcut.modifiers
        } ?? false
    }

    static func make() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")

        // macOS treats the first menu as the app menu.
        let main = NSMenu()
        for submenu in [NSMenu(title: "Quickbar"), edit] {
            main.addItem(withTitle: submenu.title, action: nil, keyEquivalent: "").submenu = submenu
        }
        return main
    }
}
