import AppKit
import Testing
@testable import Quickbar

@MainActor struct BarPanelTests {
    let visible = NSRect(x: 0, y: 0, width: 1710, height: 1073)

    @Test func frameIsCenteredInTheUpperThird() {
        let frame = BarPanel.frame(in: visible, contentHeight: 56)
        #expect(frame.width == 750)
        #expect(frame.height == 56)
        #expect(frame.midX == visible.midX)
        #expect(frame.maxY < visible.maxY)
        #expect(frame.maxY > visible.maxY - visible.height / 3)
    }

    @Test func topEdgeStaysWhenContentGrows() {
        let short = BarPanel.frame(in: visible, contentHeight: 56)
        let tall = BarPanel.frame(in: visible, contentHeight: 400)
        #expect(tall.height == 400)
        #expect(tall.maxY == short.maxY)
    }

    @Test func frameFollowsTheScreenOrigin() {
        let second = NSRect(x: -1920, y: 300, width: 1920, height: 1055)
        let frame = BarPanel.frame(in: second, contentHeight: 56)
        #expect(frame.midX == second.midX)
        #expect(second.contains(frame))
    }

    @Test func panelTakesKeysWithoutActivatingTheApp() {
        let panel = OffscreenPanel()
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeKey)
        #expect(panel.animationBehavior == .none)
        #expect(panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
    }

    @Test func inputStaysAtTheTopWhenThePanelGrows() throws {
        let panel = OffscreenPanel()
        let content = try #require(panel.contentView)
        func gap() -> CGFloat {
            content.layoutSubtreeIfNeeded()
            return content.bounds.maxY - panel.input.frame.maxY
        }
        panel.setFrame(BarPanel.frame(in: visible, contentHeight: 56), display: false)
        let before = gap()
        panel.setFrame(BarPanel.frame(in: visible, contentHeight: 400), display: false)
        #expect(gap() == before)
    }

    /// Goes through the real key path.
    @Test func escapeClearsThenCloses() throws {
        let panel = orderedInPanel()
        panel.makeFirstResponder(panel.input)
        panel.input.stringValue = "dis"
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        panel.sendEvent(escape)
        #expect(panel.input.stringValue.isEmpty)
        #expect(panel.isVisible)
        panel.sendEvent(escape)
        #expect(!panel.isVisible)
    }

    @Test func resetEmptiesTheInput() {
        let panel = OffscreenPanel()
        panel.input.stringValue = "left over"
        panel.reset()
        #expect(panel.input.stringValue.isEmpty)
    }

    /// Emptied on closing, so that opening has nothing left to do.
    @Test func closingEmptiesTheInputAndOpeningDoesNotRepeatIt() throws {
        let screen = try #require(NSScreen.screens.first)
        let panel = orderedInPanel()
        var resets = 0
        panel.onReset = { resets += 1 }
        panel.input.stringValue = "left over"
        panel.hide()
        #expect(panel.input.stringValue.isEmpty)
        #expect(resets == 1)
        panel.show(in: screen.visibleFrame)
        #expect(panel.isVisible)
        #expect(panel.input.stringValue.isEmpty)
        #expect(resets == 1)
    }

    @Test func openingStartsEmptyWhateverIsInTheInput() throws {
        let screen = try #require(NSScreen.screens.first)
        let panel = OffscreenPanel()
        var resets = 0
        panel.onReset = { resets += 1 }
        panel.input.stringValue = "left over"
        panel.show(in: screen.visibleFrame)
        #expect(panel.input.stringValue.isEmpty)
        #expect(resets == 1)
        #expect(panel.frame.height == BarPanel.inputHeight)
    }

    @Test func warmUpLeavesNothingBehind() {
        let panel = OffscreenPanel()
        panel.warmUp(in: visible)
        #expect(!panel.isVisible)
        #expect(!panel.isKeyWindow)
        #expect(panel.alphaValue == 1)
        #expect(panel.input.stringValue.isEmpty)
    }

    @Test func losingFocusCloses() {
        let panel = orderedInPanel()
        panel.resignKey()
        #expect(!panel.isVisible)
    }

    private func orderedInPanel() -> BarPanel {
        let panel = OffscreenPanel()
        panel.orderFrontRegardless()
        #expect(panel.isVisible)
        return panel
    }
}
