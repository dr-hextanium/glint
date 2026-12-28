import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

@MainActor struct FolderSourceTests {
    private let system = SystemStub()
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let home = URL(fileURLWithPath: "/nowhere/me", isDirectory: true)

    private func makeSource(_ folders: [URL], index: FolderIndex = FolderIndex(fixed: [], parents: [], added: [])) -> FolderSource {
        let source = FolderSource(index: index, usage: usage, actions: system.actions, home: home)
        source.folders = folders
        return source
    }

    private func dev(_ name: String) -> URL { home.appendingPathComponent("dev/\(name)", isDirectory: true) }

    @Test func foldersBecomeRows() throws {
        let source = makeSource([home, dev("quickbar")])
        let item = try #require(source.results(for: "quick").first)
        #expect(item.id == "/nowhere/me/dev/quickbar")
        #expect(item.title == "quickbar")
        #expect(item.detail == "~/dev/quickbar")
        #expect(item.kind == "Folder")
        #expect(item.icon != nil)
        #expect(source.results(for: "home").map(\.id) == ["/nowhere/me"])
        #expect(source.item(id: "/nowhere/me")?.title == "Home")
        #expect(source.item(id: "/nowhere/else") == nil)
        #expect(source.results(for: "").isEmpty)
    }

    @Test func appStaysAboveAFolderThatFitsAsWell() {
        let apps = AppSource(icons: IconCache(), usage: usage, actions: system.actions)
        apps.apps = ["Safari", "Dev Tools"].map {
            AppEntry(url: URL(fileURLWithPath: "/nowhere/\($0).app", isDirectory: true), name: $0, bundleID: nil)
        }
        let all = LaunchSource([apps, makeSource([dev("safari-notes"), dev("dev")])], usage: usage)
        for _ in 0..<5 { usage.recordUse(id: dev("safari-notes").path, query: "notes") }
        #expect(all.results(for: "saf").map(\.title) == ["Safari", "safari-notes"])
        // A better fit wins.
        #expect(all.results(for: "dev").map(\.title) == ["dev", "Dev Tools"])
        // So does what was picked for the same letters.
        usage.recordUse(id: dev("safari-notes").path, query: "saf")
        #expect(all.results(for: "saf").map(\.title) == ["safari-notes", "Safari"])
        #expect(all.item(id: dev("dev").path)?.kind == "Folder")
        #expect(all.item(id: "/nowhere/Safari.app")?.kind == "Application")
        #expect(all.item(id: "gone") == nil)
    }

    @Test func actionsHaveTheirOrderAndShortcuts() throws {
        let source = makeSource([dev("quickbar")])
        func actions() throws -> [Action] { try #require(source.results(for: "quick").first).actions }
        #expect(try !actions().map(\.title).contains("Open in Ghostty"))

        system.ghostty = URL(fileURLWithPath: "/nowhere/Ghostty.app")
        let expected: [(String, Shortcut?)] = [
            ("Open", Shortcut(key: "\r", modifiers: [])),
            ("Show in Finder", Shortcut(key: "\r", modifiers: .command)),
            ("Open in Ghostty", nil),
            ("Show Info", Shortcut(key: "i", modifiers: .command)),
            ("Add to Favorites", Shortcut(key: "f", modifiers: [.shift, .command])),
            ("Copy Path", nil), ("Reset Ranking", nil),
        ]
        let all = try actions()
        #expect(all.map(\.title) == expected.map(\.0))
        #expect(all.map(\.shortcut) == expected.map(\.1))
        #expect(all.filter(\.keepsOpen).map(\.title) == ["Add to Favorites", "Reset Ranking"])
        #expect(all.allSatisfy { $0.confirm == nil })
        for action in all {
            #expect(NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil) != nil, "\(action.symbol)")
        }
    }

    @Test func actionsReachTheSystem() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quickbar-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        system.ghostty = URL(fileURLWithPath: "/nowhere/Ghostty.app")
        let path = folder.path
        usage.recordUse(id: path, query: "q")
        for action in try #require(makeSource([folder]).item(id: path)).actions { action.perform() }
        #expect(system.calls == [
            "open \(path) in Finder", "reveal \(path)", "open \(path) in Ghostty.app", "info \(path)", "copy \(path)",
        ])
        #expect(usage.favorites == [path])
        #expect(usage.score(id: path) == 0)
        #expect(system.messages.isEmpty)
    }

    @Test func missingFolderIsReportedInsteadOfOpened() throws {
        system.ghostty = URL(fileURLWithPath: "/nowhere/Ghostty.app")
        for action in try #require(makeSource([dev("gone")]).item(id: dev("gone").path)).actions.prefix(4) {
            action.perform()
        }
        #expect(system.calls.isEmpty)
        #expect(system.messages == [
            "Could not open gone.", "Could not show gone in Finder.", "Could not open gone in Ghostty.",
            "Could not show info for gone.",
        ])
    }

    @Test func reloadReadsInTheBackgroundAndReportsOnlyChanges() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quickbar-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("one"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = makeSource([], index: FolderIndex(fixed: [], parents: [folder], added: []))
        var changes = 0
        source.onChange = { changes += 1 }
        await source.reload()
        #expect(source.folders.map(\.lastPathComponent) == ["one"])
        await source.reload()
        #expect(changes == 1)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("one"))
        await source.reload()
        #expect(source.folders.isEmpty)
        #expect(changes == 2)
    }
}
