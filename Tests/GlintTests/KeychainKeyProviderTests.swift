import CryptoKit
import Foundation
import Security
import Testing
@testable import Glint

/// Never the real Keychain: both calls are replaced.
@Suite struct KeychainKeyProviderTests {
    private func provider(find status: OSStatus, _ data: Data? = nil) -> KeychainKeyProvider {
        KeychainKeyProvider(
            find: { _, result in
                result?.pointee = data as CFData?
                return status
            },
            add: { _, _ in errSecUnimplemented })
    }

    @Test func onlyAMissingItemIsNil() throws {
        #expect(try provider(find: errSecItemNotFound).key() == nil)
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled, errSecNotAvailable] {
            let error = #expect(throws: KeychainKeyProvider.Failure.self) { try provider(find: status).key() }
            #expect(error?.status == status)
        }
    }

    @Test func returnsOnlyWholeKeys() throws {
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        #expect(try provider(find: errSecSuccess, data).key() == key)
        for broken in [nil, Data(), data.dropLast()] {
            #expect(throws: KeychainKeyProvider.Failure.self) { try provider(find: errSecSuccess, broken).key() }
        }
    }

    @Test func createsAnUnsyncedItemForThisDevice() throws {
        var added: [String: Any] = [:]
        var searched: [String: Any] = [:]
        let provider = KeychainKeyProvider(
            find: { query, _ in
                if searched.isEmpty { searched = query as? [String: Any] ?? [:] }
                return errSecItemNotFound
            },
            add: { item, _ in
                added = item as? [String: Any] ?? [:]
                return errSecSuccess
            })
        let key = try provider.create()
        _ = try provider.key()
        #expect(added[kSecValueData as String] as? Data == key.withUnsafeBytes { Data($0) })
        #expect(key.bitCount == 256)
        #expect(added[kSecAttrAccessible as String] as? String
            == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect(added[kSecAttrSynchronizable as String] as? Bool == false)
        // It looks for what it stored, before the old name.
        for name in [kSecClass, kSecAttrService, kSecAttrAccount] {
            #expect(searched[name as String] as? String == added[name as String] as? String)
        }
    }

    @Test func anExistingItemIsNotReplaced() {
        let provider = KeychainKeyProvider(
            find: { _, _ in errSecItemNotFound }, add: { _, _ in errSecDuplicateItem })
        #expect(throws: KeychainKeyProvider.Failure.self) { try provider.create() }
    }
}
