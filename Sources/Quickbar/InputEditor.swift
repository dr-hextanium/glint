import AppKit

/// Edits the text of the inputs. Like the one every window has, except that it hides the mouse pointer only after the
/// frame with the letter: that call waits for the window server, and `NSTextView` makes it at every key.
@MainActor final class InputEditor: NSTextView {
    // Replaced in tests.
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    var hidePointer: () -> Void = { NSCursor.setHiddenUntilMouseMoves(true) }

    /// Where the pointer was hidden. It stays hidden until it moves.
    private var hiddenAt: NSPoint?

    convenience init() {
        self.init(usingTextLayoutManager: true)
        isFieldEditor = true
    }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
        let location = mouseLocation()
        guard location != hiddenAt else { return }
        hiddenAt = location
        perform(#selector(hide), with: nil, afterDelay: 0.05, inModes: [.common])
    }

    /// Meanwhile something else may have shown it.
    override func becomeFirstResponder() -> Bool {
        hiddenAt = nil
        return super.becomeFirstResponder()
    }

    @objc private func hide() {
        // On its way somewhere. The next key tries again.
        guard mouseLocation() == hiddenAt else { return hiddenAt = nil }
        hidePointer()
    }
}
