import CryptoKit
import Foundation
import QuickbarCore
import Security

/// Keeps the clipboard key in the login Keychain.
struct KeychainKeyProvider: KeyProvider {
    struct Failure: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "Keychain error \(status)" }
    }

    // The Keychain itself. Tests pass their own.
    var find: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    var add: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd

    private static var item: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "page.abrar.quickbar",
            kSecAttrAccount: "clipboard-key",
            kSecAttrSynchronizable: false,
        ]
    }

    /// Only a missing item is nil. Everything else, such as a locked Keychain or a denied request, throws.
    func key() throws -> SymmetricKey? {
        var query = Self.item
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = find(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = result as? Data, data.count == 32 else { throw Failure(status: errSecDecode) }
        return SymmetricKey(data: data)
    }

    /// Fails if there is a key already.
    func create() throws -> SymmetricKey {
        let key = SymmetricKey(size: .bits256)
        var item = Self.item
        item[kSecAttrLabel] = "Quickbar clipboard history"
        // macOS applies this only in the data protection Keychain, which needs an entitlement that Quickbar
        // does not have. In the login Keychain, it is the Mac's login password that protects the key.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData] = key.withUnsafeBytes { Data($0) }
        let status = add(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
        return key
    }
}
