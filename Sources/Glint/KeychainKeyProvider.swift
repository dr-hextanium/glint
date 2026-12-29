import CryptoKit
import Foundation
import GlintCore
import Security
import os

/// Keeps the clipboard key in the login Keychain.
struct KeychainKeyProvider: KeyProvider {
    struct Failure: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error \(status)" }
    }

    private static let log = Logger(subsystem: "page.abrar.glint", category: "clipboard")

    // The Keychain itself. Tests pass their own.
    var find: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd

    private static func item(_ service: String = "page.abrar.glint") -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "clipboard-key",
            kSecAttrSynchronizable: false,
        ]
    }

    /// Only a missing item is nil. Everything else, such as a locked Keychain or a denied request, throws.
    func key() throws -> SymmetricKey? {
        if let key = try read(Self.item()) { return key }
        // macOS asks the owner here, since another app made that item.
        guard let old = try read(Self.item(OldName.identifier)) else { return nil }
        // Without the copy, the next start reads the old one again.
        do { try store(old) } catch {
            Self.log.error("The old key was not copied: \(error, privacy: .public)")
        }
        return old
    }

    /// Fails if there is a key already.
    func create() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        try store(key)
        return key
    }

    private func read(_ item: [CFString: Any]) throws -> SymmetricKey? {
        var query = item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = find(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = result as? Data, data.count == 32 else { throw Failure(status: errSecDecode) }
        return SymmetricKey(data: data)
    }

    private func store(_ key: SymmetricKey) throws {
        var item = Self.item()
        item[kSecAttrLabel] = "Glint clipboard history"
        // macOS applies this only in the data protection Keychain, which needs an entitlement that Glint
        // does not have. In the login Keychain, it is the Mac's login password that protects the key.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData] = key.withUnsafeBytes { Data($0) }
        let status = add(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
