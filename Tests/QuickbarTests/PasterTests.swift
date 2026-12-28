import AppKit
import Testing
@testable import Quickbar

/// Stands in for macOS. Presses no key, asks nothing, and takes notes in the order things happen.
@MainActor final class PasteStub {
    var isTrusted = true
    var hasAsked = false
    var isRunning = true
    var isSecure = false
    var works = true
    /// How often to wait until the app is in front. Nil for never.
    var frontAfter: Int? = 0
    var waits = 0
    /// Runs at every wait. Stands for what other apps do meanwhile.
    var onWait: () -> Void = {}
    var notes: [String] = []

    var system: Paster.System {
        Paster.System(
            isTrusted: { [unowned self] in isTrusted },
            askForTrust: { [unowned self] in
                hasAsked = true
                notes.append("ask")
            },
            hasAsked: { [unowned self] in hasAsked },
            isRunning: { [unowned self] _ in isRunning },
            isFrontmost: { [unowned self] _ in frontAfter.map { waits >= $0 } ?? false },
            isSecureInput: { [unowned self] in isSecure },
            wait: { [unowned self] _ in
                waits += 1
                onWait()
            },
            pressPaste: { [unowned self] in
                notes.append("press")
                return works
            })
    }
}

@MainActor struct PasterTests {
    private let stub = PasteStub()
    /// Never used for anything but its type.
    private let app = NSRunningApplication.current

    /// Pastes "a" on a pasteboard of its own, which has to hold it afterwards.
    private func paste(into app: NSRunningApplication?, write: ((NSPasteboard) -> Void)? = nil) -> PasteResult {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let stub = stub
        let paster = Paster(
            pasteboard: pasteboard, system: stub.system, ignoreNextChange: { stub.notes.append("ignore") },
            hide: { stub.notes.append("hide") })
        let result = paster.paste(write ?? {
            stub.notes.append("write")
            $0.clearContents()
            $0.setString("a", forType: .string)
        }, into: app)
        if write == nil { #expect(pasteboard.string(forType: .string) == "a") }
        #expect(paster.isAsking == stub.notes.contains("ask"))
        return result
    }

    @Test func writesThenHidesThenPresses() {
        #expect(paste(into: app) == .pasted)
        // The monitor has to know before the change.
        #expect(stub.notes == ["ignore", "write", "hide", "press"])
        #expect(stub.waits == 1)
    }

    @Test func waitsForTheApp() {
        stub.frontAfter = 5
        #expect(paste(into: app) == .pasted)
        #expect(stub.waits == 5)
    }

    @Test func pressesNothingWhenTheAppStaysBehind() {
        stub.frontAfter = nil
        #expect(paste(into: app) == .copiedOnly(reason: Paster.notInFront))
        #expect(!stub.notes.contains("press"))
        #expect(stub.waits == 25)
    }

    @Test func pressesNothingWithoutAnApp() {
        #expect(paste(into: nil) == .copiedOnly(reason: Paster.gone))
        stub.isRunning = false
        #expect(paste(into: app) == .copiedOnly(reason: Paster.gone))
        #expect(!stub.notes.contains("press"))
    }

    @Test func pressesNothingInAPasswordField() {
        stub.isSecure = true
        #expect(paste(into: app) == .copiedOnly(reason: Paster.secure))
        #expect(!stub.notes.contains("press"))
    }

    @Test func asksForAccessibilityOnce() {
        stub.isTrusted = false
        let reason = "Copied. Turn on Accessibility for Quickbar to paste."
        #expect(paste(into: app) == .copiedOnly(reason: reason))
        #expect(stub.notes == ["ignore", "write", "hide", "ask"])
        stub.notes = []
        #expect(paste(into: app) == .copiedOnly(reason: reason))
        #expect(stub.notes == ["ignore", "write", "hide"])
    }

    /// Another app copied while this one was waiting, and its content would be pasted.
    @Test func pressesNothingWhenThePasteboardChanged() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let paster = Paster(pasteboard: pasteboard, system: stub.system, ignoreNextChange: {}, hide: {})
        func write(_ text: String) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        stub.onWait = { write("theirs") }
        let result = paster.paste({ _ in write("a") }, into: app)
        #expect(result == .copiedOnly(reason: "The clipboard changed. Nothing was pasted."))
        #expect(stub.notes.isEmpty)
        #expect(pasteboard.string(forType: .string) == "theirs")
    }

    @Test func theNoticeAfterAskingIsOwedOnce() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let paster = Paster(pasteboard: pasteboard, system: stub.system, ignoreNextChange: {}, hide: {})
        func paste() {
            _ = paster.paste({
                $0.clearContents()
                $0.setString("a", forType: .string)
            }, into: app)
        }
        #expect(paster.takeNotice() == nil)
        stub.isTrusted = false
        paste()
        #expect(paster.takeNotice() == Paster.untrusted)
        #expect(paster.takeNotice() == nil)
        // Turned on before the bar opened again.
        stub.hasAsked = false
        paste()
        stub.isTrusted = true
        #expect(paster.takeNotice() == nil)
    }

    @Test func pressesNothingWhenNothingWasWritten() {
        #expect(paste(into: app) { $0.clearContents() } == .copiedOnly(reason: Paster.failed))
        #expect(!stub.notes.contains("press"))
        stub.works = false
        #expect(paste(into: app) == .copiedOnly(reason: Paster.notPressed))
    }
}
