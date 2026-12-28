import AppKit
import CryptoKit
import QuickbarCore
import Testing
@testable import Quickbar

private struct FixedKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

@MainActor @Suite struct ClipboardHistoryTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-tests-\(UUID().uuidString)")
    private let pasteboard = NSPasteboard.withUniqueName()

    private func cleanUp() {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: folder)
    }

    private func openStore() -> @Sendable () throws -> ClipboardStore {
        { [folder] in
            #expect(!Thread.isMainThread)
            return try ClipboardStore(directory: folder, keys: FixedKeys(), now: { Date() })
        }
    }

    @Test func recordsOnceStarted() async throws {
        defer { cleanUp() }
        let history = ClipboardHistory(pasteboard: pasteboard, open: openStore())
        #expect(history.store == nil)
        await history.start()
        let store = try #require(history.store)
        #expect(history.monitor?.access == .allowed)
        #expect(history.failure == nil)
        #expect(!history.historyWasReset)
        pasteboard.clearContents()
        pasteboard.setString("a", forType: .string)
        for _ in 0..<500 where store.search("", kind: nil).isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.search("", kind: nil).map(\.text) == ["a"])
        history.stop()
    }

    /// The benchmark shows a history without recording.
    @Test func showsWithoutRecording() async throws {
        defer { cleanUp() }
        let history = ClipboardHistory(pasteboard: pasteboard, records: false, open: openStore())
        await history.start()
        let store = try #require(history.store)
        guard case .on(_, .allowed) = history.state else {
            Issue.record("There is no history")
            return
        }
        pasteboard.clearContents()
        pasteboard.setString("a", forType: .string)
        #expect(history.monitor?.isRecording() == false)
        try await Task.sleep(for: .milliseconds(600))
        #expect(store.search("", kind: nil).isEmpty)
        history.stop()
    }

    @Test func keepsTheReasonAndDoesNotRetry() async throws {
        defer { cleanUp() }
        let other = try await Task.detached { [open = openStore()] in try open() }.value
        let history = ClipboardHistory(pasteboard: pasteboard, open: openStore())
        await history.start()
        await history.start()
        #expect(history.store == nil)
        #expect(history.monitor == nil)
        #expect(history.failure as? ClipboardStoreError == .inUse)
        history.stop()
        withExtendedLifetime(other) {}
    }

    @Test func stoppedWhileOpeningStaysOff() async {
        defer { cleanUp() }
        let history = ClipboardHistory(pasteboard: pasteboard, open: openStore())
        async let start: Void = history.start()
        await Task.yield()
        history.stop()
        await start
        #expect(history.monitor == nil)
        await history.start()
        #expect(history.monitor == nil)
    }

    /// The benchmark runs `start` too, and must not record.
    @Test func onlyAFinishedLaunchCreatesIt() {
        defer { cleanUp() }
        #expect(AppDelegate(dataFolder: folder).clipboard == nil)
    }
}
