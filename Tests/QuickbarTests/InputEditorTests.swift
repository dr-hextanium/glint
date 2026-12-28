import AppKit
import Testing
@testable import Quickbar

@MainActor @Suite struct InputEditorTests {
    private let panel = OffscreenPanel()

    private func editor() throws -> InputEditor {
        panel.orderFrontRegardless()
        panel.makeFirstResponder(panel.input)
        let editor = try #require(panel.input.currentEditor() as? InputEditor)
        editor.hidePointer = {}
        editor.mouseLocation = { .zero }
        return editor
    }

    @Test func keysEditTheInput() throws {
        let editor = try editor()
        try panel.press(0, "a")
        try panel.press(11, "b")
        try panel.press(123, "\u{F702}")
        try panel.press(8, "c")
        #expect(editor.string == "acb")
        try panel.press(51, "\u{7F}")
        #expect(editor.string == "ab")
        #expect(panel.input.stringValue == "ab")
    }

    @Test func thePointerIsHiddenAfterTheKeyAndOnlyOnce() async throws {
        let editor = try editor()
        var hidden = 0
        editor.hidePointer = { hidden += 1 }
        try panel.press(0, "a")
        #expect(hidden == 0)
        try await wait { hidden == 1 }
        try panel.press(0, "a")
        try await Task.sleep(for: .milliseconds(120))
        #expect(hidden == 1)
        // Moving shows it again.
        editor.mouseLocation = { NSPoint(x: 5, y: 5) }
        try panel.press(0, "a")
        try await wait { hidden == 2 }
    }

    /// Or it would vanish while the owner is on the way to a row.
    @Test func aPointerThatMovesRightAfterAKeyStaysVisible() async throws {
        let editor = try editor()
        var hidden = 0
        editor.hidePointer = { hidden += 1 }
        try panel.press(0, "a")
        editor.mouseLocation = { NSPoint(x: 5, y: 5) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(hidden == 0)
        // Back where it was, it still has to be hidden at the next key.
        editor.mouseLocation = { .zero }
        try panel.press(0, "a")
        try await wait { hidden == 1 }
    }

    @Test func thePointerIsHiddenAgainAfterReopening() async throws {
        let editor = try editor()
        var hidden = 0
        editor.hidePointer = { hidden += 1 }
        try panel.press(0, "a")
        try await wait { hidden == 1 }
        panel.makeFirstResponder(nil)
        panel.makeFirstResponder(panel.input)
        try panel.press(0, "a")
        try await wait { hidden == 2 }
    }

    private func wait(for done: () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }
}
