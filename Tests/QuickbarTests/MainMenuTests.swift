import AppKit
import Testing
@testable import Quickbar

@MainActor struct MainMenuTests {
    @Test func editItemsHaveTheStandardShortcuts() throws {
        // macOS treats the first menu as the app menu, so Edit has to come second.
        let edit = try #require(MainMenu.make().items.dropFirst().first?.submenu)
        let expected: [(String, String, NSEvent.ModifierFlags, String)] = [
            ("Undo", "z", .command, "undo:"),
            ("Redo", "z", [.command, .shift], "redo:"),
            ("Cut", "x", .command, "cut:"),
            ("Copy", "c", .command, "copy:"),
            ("Paste", "v", .command, "paste:"),
            ("Select All", "a", .command, "selectAll:"),
        ]
        let items = edit.items.filter { !$0.isSeparatorItem }
        #expect(items.map(\.title) == expected.map(\.0))
        for (item, want) in zip(items, expected) {
            #expect(item.keyEquivalent == want.1)
            #expect(item.keyEquivalentModifierMask == want.2)
            #expect(item.action == Selector(want.3))
            // No target, so the action goes to whatever has the keyboard.
            #expect(item.target == nil)
        }
    }
}
