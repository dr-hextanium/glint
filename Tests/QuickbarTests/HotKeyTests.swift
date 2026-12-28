import Carbon.HIToolbox
import Foundation
import Testing
@testable import Quickbar

@MainActor @Suite(.serialized) struct HotKeyTests {
    /// A combo nobody presses: Ctrl+Opt+Shift+Cmd+F19.
    let combo = KeyCombo(keyCode: UInt32(kVK_F19), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))

    @Test func takenComboIsNilUntilReleased() {
        var first = HotKey(combo) {}
        #expect(first != nil)
        #expect(HotKey(combo) {} == nil)
        first = nil
        #expect(HotKey(combo) {} != nil)
    }

    /// Sends the event macOS sends on a press, so nothing is typed.
    @Test func pressRunsOnlyItsOwnHandler() throws {
        var other = combo
        other.keyCode = UInt32(kVK_F18)
        var presses: [String] = []
        let first = try #require(HotKey(combo) { presses.append("first") })
        let second = try #require(HotKey(other) { presses.append("second") })

        for hotKey in [first, second, first] {
            let event = try #require(hotKey.makePressEvent())
            #expect(SendEventToEventTarget(event, GetEventDispatcherTarget()) == noErr)
            ReleaseEvent(event)
        }
        #expect(presses == ["first", "second", "first"])
    }

    @Test func comboSurvivesCoding() throws {
        let data = try JSONEncoder().encode(combo)
        #expect(try JSONDecoder().decode(KeyCombo.self, from: data) == combo)
    }
}
