import CryptoKit
import Foundation

/// Where the clipboard key is kept: the Keychain in the app, memory in tests.
public protocol KeyProvider {
    /// Nil only when there is no key. Throws when that cannot be told, such as with a locked Keychain,
    /// because a missing key makes the store start a new history.
    func key() throws -> SymmetricKey?
    /// Makes and keeps a new 256-bit key. Never replaces an existing one.
    func create() throws -> SymmetricKey
}

/// Seals clipboard text for the disk, and recognizes content that was copied before.
struct TextCipher: Sendable {
    /// Part of what is authenticated, so a value moved to another column does not open.
    enum Column: String {
        case text, richText, imageText, keyCheck
    }

    private let sealing: SymmetricKey
    private let digesting: SymmetricKey

    init(key: SymmetricKey) {
        func derive(_ purpose: String) -> SymmetricKey {
            // The name the app had first. Part of every history on disk: another word makes them all unreadable.
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: key, info: Data("quickbar.clipboard.\(purpose)".utf8), outputByteCount: 32)
        }
        sealing = derive("seal")
        digesting = derive("digest")
    }

    func seal(_ data: Data, for column: Column) throws -> Data {
        let box = try AES.GCM.seal(data, using: sealing, authenticating: Data(column.rawValue.utf8))
        // Nil only with a nonce of unusual size.
        guard let sealed = box.combined else { throw CryptoKitError.incorrectParameterSize }
        return sealed
    }

    func open(_ sealed: Data, for column: Column) throws -> Data {
        try AES.GCM.open(
            AES.GCM.SealedBox(combined: sealed), using: sealing, authenticating: Data(column.rawValue.utf8))
    }

    /// Equal for the same kind, text and image. Keyed, so that guessed text cannot be checked against it.
    func digest(_ capture: Capture) -> Data {
        var hmac = HMAC<SHA256>(key: digesting)
        for part in [Data(capture.kind.rawValue.utf8), Data(capture.text.utf8), capture.imagePNG ?? Data()] {
            // The length keeps the end of one part from passing as the start of the next.
            withUnsafeBytes(of: UInt64(part.count).bigEndian) { hmac.update(data: $0) }
            hmac.update(data: part)
        }
        return Data(hmac.finalize())
    }
}
