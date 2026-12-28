import AppKit
import Carbon.HIToolbox

/// The hotkeys of the app, which can be changed while it runs.
@MainActor final class HotKeys {
    enum Name: CaseIterable { case bar, clipboard }

    /// Returns something that holds the hotkey for as long as it is kept, or nil if the combo is taken.
    typealias Register = @MainActor (KeyCombo, @escaping @MainActor () -> Void) -> AnyObject?

    var onPress: (Name) -> Void = { _ in }
    /// Gets the presses instead, while a new shortcut is being chosen.
    var intercept: ((Name) -> Void)?

    private let register: Register
    private var active: [Name: AnyObject] = [:]

    init(register: @escaping Register) { self.register = register }

    /// Nil if it is not registered, because the combo was taken.
    subscript(name: Name) -> AnyObject? { active[name] }

    /// False if the combo is taken. The old one stays then.
    func set(_ combo: KeyCombo, for name: Name) -> Bool {
        let new = register(combo) { [weak self] in
            guard let self else { return }
            if let intercept { intercept(name) } else { onPress(name) }
        }
        guard let new else { return false }
        active[name] = new
        return true
    }
}

extension KeyCombo {
    init(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        let pairs: [(NSEvent.ModifierFlags, Int)] = [
            (.command, cmdKey), (.option, optionKey), (.control, controlKey), (.shift, shiftKey),
        ]
        self.init(
            keyCode: UInt32(keyCode),
            modifiers: pairs.reduce(0) { flags.contains($1.0) ? $0 | UInt32($1.1) : $0 })
    }

    /// Without one of these, a key could no longer be typed anywhere.
    var isAllowed: Bool { modifiers & UInt32(cmdKey | optionKey | controlKey) != 0 }

    /// Such as ⌥Space.
    @MainActor var title: String {
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return symbols.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + keyName
    }

    @MainActor private var keyName: String { Self.names[Int(keyCode)] ?? typed ?? "Key \(keyCode)" }

    /// What the key types on the current keyboard.
    @MainActor private var typed: String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var (dead, length) = (UInt32(0), 0)
        var characters = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes { bytes -> OSStatus in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return OSStatus(paramErr) }
            return UCKeyTranslate(
                layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &length, &characters)
        }
        let text = String(utf16CodeUnits: characters, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
        return status == noErr && !text.isEmpty ? text.uppercased() : nil
    }

    private static let names: [Int: String] = {
        var names = [
            kVK_Space: "Space", kVK_Return: "Return", kVK_ANSI_KeypadEnter: "Enter", kVK_Tab: "Tab",
            kVK_Escape: "Esc", kVK_Delete: "Delete", kVK_ForwardDelete: "Forward Delete", kVK_Home: "Home",
            kVK_End: "End", kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_LeftArrow: "←",
            kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        ]
        let functionKeys = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
            kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        ]
        for (index, key) in functionKeys.enumerated() { names[key] = "F\(index + 1)" }
        return names
    }()
}
