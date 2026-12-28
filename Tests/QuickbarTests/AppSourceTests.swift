import AppKit
import QuickbarCore
import Testing
@testable import Quickbar

@MainActor struct AppSourceTests {
    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    private let discord = AppEntry(
        url: URL(fileURLWithPath: "/nowhere/Discord.app", isDirectory: true), name: "Discord", bundleID: nil)
    private let disk = AppEntry(
        url: URL(fileURLWithPath: "/nowhere/Disk Utility.app", isDirectory: true), name: "Disk Utility", bundleID: nil)

    @Test func appsBecomeRankedRows() throws {
        let system = SystemStub()
        let source = AppSource(icons: IconCache(), usage: usage, actions: system.actions)
        #expect(source.results(for: "dis").isEmpty)
        source.apps = [discord, disk]
        usage.recordUse(id: "/nowhere/Disk Utility.app", query: "dis")

        let items = source.results(for: "dis")
        #expect(items.map(\.title) == ["Disk Utility", "Discord"])
        #expect(items.map(\.id) == ["/nowhere/Disk Utility.app", "/nowhere/Discord.app"])
        #expect(items.map(\.kind) == ["Application", "Application"])
        #expect(items.allSatisfy { $0.icon == nil })
        let action = try #require(items.first?.actions.first)
        #expect(action.title == "Open Application")
        action.perform()
        #expect(system.calls == ["open Disk Utility"])
        #expect(source.results(for: "").isEmpty)
    }

    private func app(_ path: String, name: String? = nil) -> AppEntry {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return AppEntry(url: url, name: name ?? url.deletingPathExtension().lastPathComponent, bundleID: nil)
    }

    private func ranks(_ apps: AppEntry...) -> [Int] {
        let source = AppSource(icons: IconCache(), usage: usage, actions: SystemStub().actions)
        source.apps = apps
        return source.candidates.map(\.rank)
    }

    /// Listed below the others, also when used more often, but not when it was chosen for this very text.
    @Test(arguments: [
        "/nowhere/Creative Cloud/Creative Cloud Uninstaller.app", "/nowhere/Uninstall Creative Alpha.app",
        "/nowhere/Creative Alpha UPDATER.app", "/nowhere/Creative Alpha-Helper.app",
        "/nowhere/Acme Support/Creative Beta.app", "/nowhere/Application Support/Acme/Creative Beta.app",
    ])
    func helpersComeAfterOtherApps(_ path: String) {
        let source = AppSource(icons: IconCache(), usage: usage, actions: SystemStub().actions)
        let (helper, owner, other) = (app(path), app("/nowhere/Creative Alpha.app"), app("/nowhere/Creative Zone.app"))
        source.apps = [helper, owner, other]
        usage.recordUse(id: helper.url.path, query: "")
        #expect(source.results(for: "crea").map(\.title) == [owner.name, other.name, helper.name])
        // Only on an equal match.
        #expect(source.results(for: helper.name).first?.title == helper.name)
        usage.recordUse(id: helper.url.path, query: "crea")
        #expect(source.results(for: "crea").map(\.title) == [helper.name, owner.name, other.name])
    }

    /// Its file name tells it when the name is translated.
    @Test func translatedHelpersAreFoundToo() {
        #expect(ranks(app("/nowhere/Acme Uninstaller.app", name: "Acme-Deinstallation"), app("/nowhere/Acme.app")) == [3, 0])
        // Its own other name is not another app.
        #expect(ranks(app("/nowhere/Acme Updater.app", name: "Acme")) == [0])
    }

    @Test(arguments: [
        "/nowhere/Helpers.app", "/nowhere/Updaters Anonymous.app", "/nowhere/Support/Foo.app",
        "/nowhere/Creative Cloud/Creative Cloud.app", "/nowhere/KiCad/PCB Editor.app", "/nowhere/Tech Support.app",
        "/nowhere/App Cleaner & Uninstaller.app", "/nowhere/Uninstaller.app", "/nowhere/Acme Zone Helper.app",
        "/nowhere/App Cleaner & Uninstaller/App Cleaner & Uninstaller.app",
    ])
    func otherAppsAreNotHelpers(_ path: String) {
        #expect(ranks(app(path), app("/nowhere/Acme.app"), app("/nowhere/Cleaner.app")) == [0, 0, 0])
    }

    @Test func itemsAreFoundByID() {
        let source = AppSource(icons: IconCache(), usage: usage, actions: SystemStub().actions)
        #expect(source.item(id: "/nowhere/Discord.app") == nil)
        source.apps = [discord, disk]
        #expect(source.item(id: "/nowhere/Discord.app")?.title == "Discord")
        source.apps = [disk]
        #expect(source.item(id: "/nowhere/Discord.app") == nil)
    }

    /// A missing app never gets as far as macOS, which would show its own alert.
    @Test func openingAMissingAppReportsIt() {
        var launched = 0
        var messages: [String] = []
        FinderActions.openApp(discord, launch: { _, _, _ in launched += 1 }) { messages.append($0) }
        #expect(messages == ["Could not open Discord."])
        #expect(launched == 0)
    }

    @Test func failedLaunchIsReported() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("quickbar-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var prompts: Bool?
        let message = await withCheckedContinuation { done in
            FinderActions.openApp(AppEntry(url: folder, name: "Discord", bundleID: nil), launch: { _, configuration, finish in
                prompts = configuration.promptsUserIfNeeded
                finish(CocoaError(.fileReadUnknown))
            }) { done.resume(returning: $0) }
        }
        #expect(message == "Could not open Discord.")
        #expect(prompts == false)
    }
}

@MainActor struct AppDelegateTests {
    /// A file where the data folder belongs makes the database fail.
    @Test func unusableDataFolderLeavesRankingInMemory() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quickbar-tests-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let usage = AppDelegate.makeUsage(in: file)
        usage.recordUse(id: "a", query: "q")
        usage.flush()
        #expect(usage.score(id: "a") > 0.99)
    }
}
