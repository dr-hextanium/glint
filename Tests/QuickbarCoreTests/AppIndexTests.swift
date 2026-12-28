import Foundation
import QuickbarCore
import Testing

private var files: FileManager { .default }

private func translateName(of app: URL, to name: String) throws {
    let folder = app.appendingPathComponent("Contents/Resources/en.lproj")
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("\"CFBundleDisplayName\" = \"\(name)\";".utf8).write(to: folder.appendingPathComponent("InfoPlist.strings"))
}

@MainActor private final class Recorder {
    private(set) var lists: [[AppEntry]] = []
    var names: [String]? { lists.last?.map(\.name) }

    func record(_ list: [AppEntry]) { lists.append(list) }

    /// The limit is far above the product target, since a busy Mac delivers file events late.
    /// `newAppShowsUpWithinTwoSeconds` checks the target.
    func wait(until condition: () -> Bool, at location: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("not within 15 seconds, last: \(names ?? [])", sourceLocation: location)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func wait(for names: [String], at location: SourceLocation = #_sourceLocation) async throws {
        try await wait(until: { self.names == names }, at: location)
    }
}

@Suite struct AppScanTests {
    private let directory: TemporaryDirectory

    init() throws { directory = try TemporaryDirectory() }

    private func scan(_ roots: [String] = ["."], extras: [URL] = []) -> [AppEntry] {
        AppIndex(roots: roots.map { directory.url.appendingPathComponent($0).standardizedFileURL }, extras: extras).scan()
    }

    @Test func findsAppsInSubfoldersButNotInsideApps() throws {
        let a = try makeApp("A.app", in: directory, bundleID: "test.a")
        try makeApp("A.app/Contents/Helper.app", in: directory)
        try makeApp("Sub/Deeper/B.app", in: directory)
        try makeApp(".hidden/H.app", in: directory)
        try Data().write(to: directory.url.appendingPathComponent("File.app"))

        let apps = scan()
        #expect(apps.map(\.name) == ["A", "B"])
        #expect(apps.first?.url.path == a.path)
        #expect(apps.first?.bundleID == "test.a")
        #expect(apps.first.flatMap { match("a", $0.key) } == .exact)
    }

    @Test func sameBundleIDAtTwoPathsKeepsBoth() throws {
        try makeApp("A.app", in: directory)
        try makeApp("Sub/A.app", in: directory)
        #expect(scan().map(\.name) == ["A", "A"])
    }

    @Test func missingAndEmptyRootsAreNotErrors() throws {
        try files.createDirectory(at: directory.url.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try makeApp("real/A.app", in: directory)
        #expect(scan(["missing", "empty", "real"]).map(\.name) == ["A"])
        #expect(AppIndex(roots: [], extras: []).scan().isEmpty)
    }

    @Test func overlappingRootsAndExtrasListAnAppOnce() throws {
        let finder = try makeApp("Core/Finder.app", in: directory)
        try makeApp("root/Sub/A.app", in: directory)
        let gone = directory.url.appendingPathComponent("Gone.app")
        #expect(scan(["root", "root/Sub", "root"], extras: [finder, finder, gone]).map(\.name) == ["A", "Finder"])
    }

    @Test func linkedRootIsFollowed() throws {
        try makeApp("real/A.app", in: directory)
        try files.createSymbolicLink(
            at: directory.url.appendingPathComponent("link"), withDestinationURL: directory.url.appendingPathComponent("real"))
        #expect(scan(["link"]).map(\.name) == ["A"])
        #expect(scan(["link", "real"]).map(\.name) == ["A"])
    }

    @Test func linkedAppIsFoundOnceAndTheAppItselfWinsOverALink() throws {
        let real = try makeApp("elsewhere/Real.app", in: directory)
        try files.createDirectory(at: directory.url.appendingPathComponent("root"), withIntermediateDirectories: true)
        let link = directory.url.appendingPathComponent("root/Link.app")
        try files.createSymbolicLink(at: link, withDestinationURL: real)
        try files.createSymbolicLink(
            at: directory.url.appendingPathComponent("root/Broken.app"),
            withDestinationURL: directory.url.appendingPathComponent("nothing.app"))

        let linked = scan(["root"])
        #expect(linked.map(\.name) == ["Link"])
        #expect(linked.first?.url.path == link.path)
        #expect(scan(["root", "elsewhere"]).map(\.name) == ["Real"])
    }

    @Test func linkBackToTheRootDoesNotLoop() throws {
        try makeApp("A.app", in: directory)
        try files.createSymbolicLink(at: directory.url.appendingPathComponent("loop"), withDestinationURL: directory.url)
        #expect(scan().map(\.name) == ["A"])
    }

    @Test func appWithoutAReadableInfoPlistIsLeftOut() throws {
        try makeApp("Empty.app", in: directory, plist: false)
        let broken = try makeApp("Broken.app", in: directory, plist: false)
        try Data("<plist><dict>".utf8).write(to: broken.appendingPathComponent("Contents/Info.plist"))
        try makeApp("NoID.app", in: directory, bundleID: nil)
        let apps = scan()
        #expect(apps.map(\.name) == ["NoID"])
        #expect(apps.first?.bundleID == nil)
    }

    /// Like Finder: `CFBundleName` only counts for an app that says its name is translated.
    @Test func usesTheTranslatedNameOnlyWhereFinderDoes() throws {
        let apps: [(path: String, info: [String: Any])] = [
            ("A.app", ["CFBundleName": "A"]),
            ("B.app", ["CFBundleName": "B", "LSHasLocalizedDisplayName": true]),
            ("C.app", ["CFBundleDisplayName": "C"]),
            ("Renamed.app", ["CFBundleDisplayName": "D", "CFBundleName": "D", "LSHasLocalizedDisplayName": true]),
        ]
        for app in apps {
            let info = app.info.merging(["CFBundleDevelopmentRegion": "en"]) { $1 }
            try translateName(of: makeApp(app.path, in: directory, info: info), to: "Nice \(app.path.prefix(1))")
        }
        #expect(scan().map(\.name) == ["A", "Nice B", "Nice C", "Renamed"])
    }

    /// iPhone apps from the App Store have no Contents folder.
    @Test func findsWrappedPhoneApp() throws {
        let inner = directory.url.appendingPathComponent("Phone.app/Wrapper/Inner.app")
        try files.createDirectory(at: inner, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.phone"], format: .binary, options: 0)
            .write(to: inner.appendingPathComponent("Info.plist"))
        try files.createSymbolicLink(
            atPath: directory.path("Phone.app/WrappedBundle"), withDestinationPath: "Wrapper/Inner.app")
        #expect(scan().map(\.name) == ["Phone"])
        #expect(scan().map(\.bundleID) == ["test.phone"])
    }
}

@MainActor @Suite struct AppIndexEventTests {
    private let directory: TemporaryDirectory
    private let recorder = Recorder()
    private let root: URL

    init() throws {
        directory = try TemporaryDirectory()
        root = directory.url.appendingPathComponent("root")
    }

    private func started() -> AppIndex {
        let index = AppIndex(roots: [root], extras: [])
        index.start { [recorder] in recorder.record($0) }
        return index
    }

    /// The product target. The fastest of a few tries counts, since other work on the Mac can delay any of them.
    @Test func newAppShowsUpWithinTwoSeconds() async throws {
        try makeApp("root/A.app", in: directory)
        let index = started()
        try await recorder.wait(for: ["A"])

        var fastest = Duration.seconds(60)
        for number in 1...5 where fastest >= .seconds(2) {
            let start = ContinuousClock.now
            try makeApp("root/B\(number).app", in: directory)
            try await recorder.wait(until: { recorder.names?.contains("B\(number)") == true })
            fastest = min(fastest, ContinuousClock.now - start)
        }
        #expect(fastest < .seconds(2))
        withExtendedLifetime(index) {}
    }

    @Test func reportsAddedRemovedAndReplacedApps() async throws {
        try makeApp("root/A.app", in: directory)
        let index = started()
        try await recorder.wait(for: ["A"])

        try makeApp("root/C.app", in: directory)
        try await recorder.wait(for: ["A", "C"])

        try files.removeItem(at: root.appendingPathComponent("C.app"))
        try await recorder.wait(for: ["A"])

        let update = try makeApp("staged/A.app", in: directory, bundleID: "test.new")
        try files.removeItem(at: root.appendingPathComponent("A.app"))
        try files.moveItem(at: update, to: root.appendingPathComponent("A.app"))
        try await recorder.wait(until: { recorder.lists.last?.map(\.bundleID) == ["test.new"] })
        #expect(recorder.names == ["A"])
        withExtendedLifetime(index) {}
    }

    @Test func staysSilentWhenTheListIsTheSame() async throws {
        let a = try makeApp("root/A.app", in: directory)
        let index = started()
        try await recorder.wait(for: ["A"])

        try Data("x".utf8).write(to: a.appendingPathComponent("Contents/Resources/x"))
        try Data("x".utf8).write(to: root.appendingPathComponent("notes.txt"))
        // A later change elsewhere, seen by a second index, shows that the events above were delivered.
        let witness = Recorder()
        let other = AppIndex(roots: [directory.url.appendingPathComponent("other")], extras: [])
        other.start { witness.record($0) }
        try makeApp("other/Z.app", in: directory)
        try await witness.wait(for: ["Z"])
        try makeApp("root/B.app", in: directory)
        try await recorder.wait(for: ["A", "B"])
        #expect(recorder.lists.count == 2)
        withExtendedLifetime((index, other)) {}
    }

    @Test func slowCopyShowsUpOnceItsInfoPlistArrives() async throws {
        try makeApp("root/A.app", in: directory)
        let index = started()
        try await recorder.wait(for: ["A"])

        let slow = try makeApp("root/Slow.app", in: directory, plist: false)
        try makeApp("root/B.app", in: directory)
        try await recorder.wait(for: ["A", "B"])
        try writePlist(to: slow, bundleID: "test.slow")
        try await recorder.wait(for: ["A", "B", "Slow"])
        #expect(recorder.lists.last?.last?.bundleID == "test.slow")
        withExtendedLifetime(index) {}
    }

    @Test func nameFollowsALocalizationThatArrivesLate() async throws {
        let app = try makeApp("root/A.app", in: directory, info: [
            "LSHasLocalizedDisplayName": true, "CFBundleDevelopmentRegion": "en", "CFBundleName": "A",
        ])
        let index = started()
        try await recorder.wait(for: ["A"])
        try translateName(of: app, to: "Late Name")
        try await recorder.wait(for: ["Late Name"])
        withExtendedLifetime(index) {}
    }

    @Test func missingRootIsPickedUpWhenItAppears() async throws {
        let index = AppIndex(roots: [root.appendingPathComponent("deep")], extras: [])
        index.start { [recorder] in recorder.record($0) }
        try makeApp("root/deep/A.app", in: directory)
        try await recorder.wait(for: ["A"])
        try makeApp("root/deep/B.app", in: directory)
        try await recorder.wait(for: ["A", "B"])

        try files.removeItem(at: root)
        try await recorder.wait(for: [])
        try makeApp("root/deep/C.app", in: directory)
        try await recorder.wait(for: ["C"])
        withExtendedLifetime(index) {}
    }

    @Test func rootThatBecomesALinkOrChangesItsTargetIsFollowed() async throws {
        try makeApp("first/A.app", in: directory)
        try makeApp("second/B.app", in: directory)
        try makeApp("witness/W.app", in: directory)
        let index = AppIndex(roots: [root, directory.url.appendingPathComponent("witness")], extras: [])
        index.start { [recorder] in recorder.record($0) }
        try await recorder.wait(for: ["W"])

        try files.createSymbolicLink(at: root, withDestinationURL: directory.url.appendingPathComponent("first"))
        try await recorder.wait(for: ["A", "W"])
        try makeApp("first/A2.app", in: directory)
        try await recorder.wait(for: ["A", "A2", "W"])

        try files.removeItem(at: root)
        try files.createSymbolicLink(at: root, withDestinationURL: directory.url.appendingPathComponent("second"))
        try await recorder.wait(for: ["B", "W"])
        try makeApp("second/B2.app", in: directory)
        try await recorder.wait(for: ["B", "B2", "W"])

        // A link whose target is gone, for example on a disk that is not connected.
        try files.removeItem(at: directory.url.appendingPathComponent("second"))
        try await recorder.wait(for: ["W"])
        try makeApp("second/B3.app", in: directory)
        try await recorder.wait(for: ["B3", "W"])
        withExtendedLifetime(index) {}
    }

    @Test func stopsWhenReleased() async throws {
        try makeApp("root/A.app", in: directory)
        var index: AppIndex? = started()
        try await recorder.wait(for: ["A"])
        weak let released = index
        index = nil
        #expect(released == nil)

        let witness = Recorder()
        let other = AppIndex(roots: [root], extras: [])
        other.start { witness.record($0) }
        try await witness.wait(for: ["A"])
        try makeApp("root/B.app", in: directory)
        try await witness.wait(for: ["A", "B"])
        #expect(recorder.lists.count == 1)
        withExtendedLifetime(other) {}
    }

    @Test func startingAgainReplacesTheEarlierCallback() async throws {
        try makeApp("root/A.app", in: directory)
        let index = started()
        try await recorder.wait(for: ["A"])
        let second = Recorder()
        index.start { second.record($0) }
        try await second.wait(for: ["A"])
        try makeApp("root/B.app", in: directory)
        try await second.wait(for: ["A", "B"])
        #expect(recorder.lists.count == 1)
        withExtendedLifetime(index) {}
    }
}
