import AppKit
import Carbon.HIToolbox

enum PasteResult: Equatable {
    case pasted
    /// No key was pressed. The item is on the pasteboard, unless the reason, a message to show, says otherwise.
    case copiedOnly(reason: String)
}

/// Puts something on the pasteboard, and into the app that was in use before the bar opened.
@MainActor final class Paster {
    /// Everything that reaches outside Quickbar, so tests replace it.
    @MainActor struct System {
        /// Whether macOS lets Quickbar press keys.
        var isTrusted: () -> Bool
        /// Shows macOS's own question.
        var askForTrust: () -> Void
        /// Kept across launches, because macOS would ask at every paste.
        var hasAsked: () -> Bool
        var isRunning: (NSRunningApplication) -> Bool
        var isFrontmost: (NSRunningApplication) -> Bool
        /// True while the keyboard is in a password field.
        var isSecureInput: () -> Bool
        /// Lets that many seconds pass, in which macOS reports which app is in front.
        var wait: (TimeInterval) -> Void
        /// Presses Cmd+V. False if that fails.
        var pressPaste: () -> Bool
    }

    static let untrusted = "Copied. Turn on Accessibility for Quickbar to paste."
    static let gone = "Copied. The app to paste into is gone."
    static let notInFront = "Copied. The app to paste into did not come to the front."
    static let secure = "Copied. macOS allows no pasting while a password field is in use."
    static let changed = "The clipboard changed. Nothing was pasted."
    static let failed = "Could not copy."
    static let notPressed = "Copied. Pasting did not work."

    private static let step = 0.02
    private static let steps = 25

    /// True when the last paste made macOS ask for Accessibility. The bar would cover that question.
    private(set) var isAsking = false

    /// macOS's question covered why nothing was pasted, so the bar still has to say it.
    private var owesNotice = false

    private let pasteboard: NSPasteboard
    private let system: System
    private let ignoreNextChange: () -> Void
    private let hide: () -> Void

    /// - Parameters:
    ///   - ignoreNextChange: Runs right before the pasteboard changes, so that the history does not record it.
    ///   - hide: Closes the bar, which gives the keyboard back.
    init(
        pasteboard: NSPasteboard, system: System, ignoreNextChange: @escaping () -> Void, hide: @escaping () -> Void
    ) {
        self.pasteboard = pasteboard
        self.system = system
        self.ignoreNextChange = ignoreNextChange
        self.hide = hide
    }

    /// `write` clears the pasteboard once and fills it. False if nothing is on it afterwards.
    func copy(_ write: (NSPasteboard) -> Void) -> Bool {
        ignoreNextChange()
        write(pasteboard)
        return pasteboard.types?.isEmpty == false
    }

    /// What to say when the bar opens after macOS asked. Not nil once.
    func takeNotice() -> String? {
        defer { owesNotice = false }
        return owesNotice && !system.isTrusted() ? Self.untrusted : nil
    }

    /// Waits up to half a second for the app to be in front.
    func paste(_ write: (NSPasteboard) -> Void, into app: NSRunningApplication?) -> PasteResult {
        (isAsking, owesNotice) = (false, false)
        let isWritten = copy(write)
        let written = pasteboard.changeCount
        hide()
        guard isWritten else { return .copiedOnly(reason: Self.failed) }
        guard system.isTrusted() else {
            if !system.hasAsked() {
                (isAsking, owesNotice) = (true, true)
                system.askForTrust()
            }
            return .copiedOnly(reason: Self.untrusted)
        }
        guard let app else { return .copiedOnly(reason: Self.gone) }
        // Always once, because the keyboard goes back only after the bar has closed.
        var waited = 0
        repeat {
            system.wait(Self.step)
            waited += 1
            guard system.isRunning(app) else { return .copiedOnly(reason: Self.gone) }
        } while !system.isFrontmost(app) && waited < Self.steps
        guard system.isFrontmost(app) else { return .copiedOnly(reason: Self.notInFront) }
        guard !system.isSecureInput() else { return .copiedOnly(reason: Self.secure) }
        // Another app may have copied while this one waited. That is not what the owner chose.
        guard pasteboard.changeCount == written else { return .copiedOnly(reason: Self.changed) }
        return system.pressPaste() ? .pasted : .copiedOnly(reason: Self.notPressed)
    }
}

extension Paster.System {
    private static let askedKey = "askedForAccessibility"

    static let live = Paster.System(
        isTrusted: { AXIsProcessTrusted() },
        askForTrust: {
            UserDefaults.standard.set(true, forKey: askedKey)
            // The constant for this key is a global variable, which Swift 6 does not accept.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        },
        hasAsked: { UserDefaults.standard.bool(forKey: askedKey) },
        isRunning: { !$0.isTerminated },
        isFrontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier == $0.processIdentifier },
        isSecureInput: { IsSecureEventInputEnabled() },
        wait: { seconds in
            // `NSWorkspace` learns about other apps only while the run loop runs.
            let end = Date(timeIntervalSinceNow: seconds)
            while Date() < end {
                // False when there is nothing to wait for.
                guard RunLoop.main.run(mode: .default, before: end) else { return Thread.sleep(until: end) }
            }
        },
        pressPaste: {
            let source = CGEventSource(stateID: .combinedSessionState)
            let key = KeyboardLayout.pasteKey()
            let events = [true, false].compactMap {
                CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: $0)
            }
            guard events.count == 2 else { return false }
            for event in events {
                // Only Command, although Shift may still be held from Shift+Enter.
                event.flags = .maskCommand
                event.post(tap: .cgSessionEventTap)
            }
            return true
        })
}
