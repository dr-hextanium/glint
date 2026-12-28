import Carbon.HIToolbox

/// What the keys of a keyboard layout type.
@MainActor struct KeyboardLayout {
    /// In the `uchr` format.
    private let data: Data

    /// Nil when there is no such layout, or it has no such data.
    private init?(_ source: TISInputSource?) {
        guard let source, let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    }

    /// An installed layout, whether or not it is turned on. For tests.
    init?(id: String) {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
        self.init(sources?.first)
    }

    /// The one in use, then the one macOS uses for Latin letters, which is another one when the first has none.
    static var current: [KeyboardLayout] {
        [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
            .compactMap { KeyboardLayout($0?.takeRetainedValue()) }
    }

    /// The ASCII character of a key, in lower case. Nil when no layout has one there.
    static func latinCharacter(of key: UInt16, in layouts: [KeyboardLayout] = current) -> String? {
        for layout in layouts {
            // Many layouts without Latin letters have them while Command is held.
            for withCommand in [true, false] {
                if let typed = layout.character(of: key, withCommand: withCommand),
                   typed.unicodeScalars.allSatisfy({ (0x20..<0x7F).contains($0.value) }) {
                    return typed.lowercased()
                }
            }
        }
        return nil
    }

    /// The key that apps take for V when it is pressed with Command. Its place on a US keyboard if there is none.
    static func pasteKey(in layouts: [KeyboardLayout] = current) -> UInt16 {
        // Only the first one is in use. Some layouts have other letters while Command is held.
        if let layout = layouts.first {
            for withCommand in [true, false] {
                if let key = (0..<128).first(where: { layout.character(of: $0, withCommand: withCommand) == "v" }) {
                    return key
                }
            }
        }
        return UInt16(kVK_ANSI_V)
    }

    private func character(of key: UInt16, withCommand: Bool) -> String? {
        data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var deadKeys: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout, key, UInt16(kUCKeyActionDown), withCommand ? UInt32(cmdKey >> 8) : 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return nil }
            return String(decoding: characters[..<length], as: UTF16.self)
        }
    }
}
