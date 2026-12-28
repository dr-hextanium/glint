import AppKit
import Testing
@testable import Quickbar

/// Acts as if it was ordered in, but never reaches the screen or takes the keyboard.
final class OffscreenPanel: BarPanel {
    /// Kept until the tests end, because AppKit still looks at a focused field some time later
    /// and throws when its window is gone.
    private static var all: [OffscreenPanel] = []
    private var shown = false

    override init() {
        super.init()
        Self.all.append(self)
    }

    override var isVisible: Bool { shown }
    override func orderFrontRegardless() { shown = true }
    override func makeKeyAndOrderFront(_ sender: Any?) { shown = true }
    override func orderOut(_ sender: Any?) { shown = false }
}

extension BarPanel {
    /// Sends a key press the way it arrives while the panel has the keyboard.
    func press(
        _ keyCode: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false
    ) throws {
        sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat,
            keyCode: keyCode)))
    }
}

extension RowTable {
    /// As a table view has it. Views only exist for the rows in view.
    func view(atColumn column: Int, row: Int, makeIfNecessary: Bool) -> NSView? { view(ofRow: row) }
}
