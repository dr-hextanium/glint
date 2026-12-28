import Testing
@testable import Quickbar

/// Reads layouts that come with macOS. Turns none of them on.
@MainActor @Suite struct KeyboardLayoutTests {
    private func layout(_ name: String) throws -> KeyboardLayout {
        try #require(KeyboardLayout(id: "com.apple.keylayout.\(name)"))
    }

    /// The keys that are K, P and full stop on a US keyboard.
    @Test(arguments: [
        ("US", ["k", "p", "."]), ("Dvorak", ["t", "l", "v"]), ("Russian", ["k", "p", "."]), ("Greek", ["k", "p", "."]),
    ])
    func findsLatinCharacters(_ name: String, _ expected: [String]) throws {
        let layouts = [try layout(name), try layout("US")]
        #expect([40, 35, 47].map { KeyboardLayout.latinCharacter(of: $0, in: layouts) } == expected)
    }

    @Test func keysWithoutALatinCharacterHaveNone() throws {
        // É on a French keyboard, an arrow, F1, and a key that does not exist.
        for key: UInt16 in [19, 126, 122, 500] {
            #expect(KeyboardLayout.latinCharacter(of: key, in: [try layout("French")]) == nil)
        }
        #expect(KeyboardLayout.latinCharacter(of: 40, in: []) == nil)
    }

    /// The last one types like Dvorak, except while Command is held.
    @Test(arguments: [
        ("US", 9), ("French", 9), ("Dvorak", 47), ("Russian", 9), ("DVORAK-QWERTYCMD", 9),
    ] as [(String, UInt16)])
    func findsThePasteKey(_ name: String, _ key: UInt16) throws {
        #expect(KeyboardLayout.pasteKey(in: [try layout(name), try layout("US")]) == key)
    }

    @Test func withoutALayoutThePasteKeyIsTheOneOnAUSKeyboard() {
        #expect(KeyboardLayout.pasteKey(in: []) == 9)
        #expect(!KeyboardLayout.current.isEmpty)
    }
}
