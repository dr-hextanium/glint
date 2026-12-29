import CryptoKit
import Foundation
import Security
import Testing
@testable import Glint

/// Never the real Keychain or data folder.
@Suite struct OldNameTests {
    private func support(_ files: [String: String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "glint-old-name-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (path, text) in files {
            let file = folder.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return folder
    }

    private func text(_ path: String, in folder: URL) -> String? {
        try? String(contentsOf: folder.appending(path: path), encoding: .utf8)
    }

    @Test func movesTheOldData() throws {
        let folder = try support(["Quickbar/settings.json": "old", "Quickbar/clipboard-images/a": "image"])
        defer { try? FileManager.default.removeItem(at: folder) }
        try OldName.moveData(in: folder) { false }
        #expect(text("Glint/settings.json", in: folder) == "old")
        #expect(text("Glint/clipboard-images/a", in: folder) == "image")
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Quickbar").path))
    }

    @Test func neverReplacesNewData() throws {
        let folder = try support(["Quickbar/settings.json": "old", "Glint/settings.json": "new"])
        defer { try? FileManager.default.removeItem(at: folder) }
        try OldName.moveData(in: folder) { false }
        #expect(text("Glint/settings.json", in: folder) == "new")
        #expect(text("Quickbar/settings.json", in: folder) == "old")
    }

    @Test func movesNothingWhileTheOldAppRuns() throws {
        let folder = try support(["Quickbar/settings.json": "old"])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: OldName.Problem.self) { try OldName.moveData(in: folder) { true } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Quickbar"])
    }

    @Test func aFailedMoveIsAnErrorAndKeepsTheOldData() throws {
        let folder = try support(["Quickbar/settings.json": "old"])
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer {
            try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? files.removeItem(at: folder)
        }
        #expect(throws: OldName.Problem.self) { try OldName.moveData(in: folder) { false } }
        #expect(text("Quickbar/settings.json", in: folder) == "old")
        #expect(try files.contentsOfDirectory(atPath: folder.path) == ["Quickbar"])
    }

    @Test func doesNothingWithoutOldData() throws {
        let folder = try support([:])
        defer { try? FileManager.default.removeItem(at: folder) }
        try OldName.moveData(in: folder) { false }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    private static let bytes = Data((0..<32).map { UInt8($0) })

    @Test(arguments: [errSecSuccess, errSecDuplicateItem, errSecAuthFailed])
    func copiesTheOldKey(adding status: OSStatus) throws {
        var added: [String: Any] = [:]
        let provider = KeychainKeyProvider(
            find: { query, result in
                let service = (query as? [String: Any])?[kSecAttrService as String] as? String
                guard service == "page.abrar.quickbar" else { return errSecItemNotFound }
                result?.pointee = Self.bytes as CFData
                return errSecSuccess
            },
            add: { item, _ in
                added = item as? [String: Any] ?? [:]
                return status
            })
        // It opens the history even if the copy fails. The next start tries again.
        #expect(try provider.key() == SymmetricKey(data: Self.bytes))
        #expect(added[kSecAttrService as String] as? String == "page.abrar.glint")
        #expect(added[kSecValueData as String] as? Data == Self.bytes)
    }

    @Test func aDeniedOldKeyIsNotAMissingOne() {
        let provider = KeychainKeyProvider(
            find: { query, _ in
                let service = (query as? [String: Any])?[kSecAttrService as String] as? String
                return service == "page.abrar.glint" ? errSecItemNotFound : errSecAuthFailed
            },
            add: { _, _ in errSecUnimplemented })
        #expect(throws: KeychainKeyProvider.Failure.self) { try provider.key() }
    }

    @Test func theOldKeyIsNotReadWithANewOne() throws {
        var services: [String] = []
        let provider = KeychainKeyProvider(
            find: { query, result in
                services.append((query as? [String: Any])?[kSecAttrService as String] as? String ?? "")
                result?.pointee = Self.bytes as CFData
                return errSecSuccess
            },
            add: { _, _ in errSecUnimplemented })
        _ = try provider.key()
        #expect(services == ["page.abrar.glint"])
    }
}
