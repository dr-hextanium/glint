import Foundation
import Testing
@testable import Quickbar

/// The source folder, which only the tests may know.
let sourceFolder = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

struct BenchTests {
    @Test func p95IsTheNearestRank() {
        #expect(Bench.p95((1...200).map(Double.init).shuffled()) == 190)
        #expect(Bench.p95([7]) == 7)
    }

    @Test func findsTheCalculations() throws {
        let fixtures = try #require(Bench.fixtures(in: sourceFolder))
        #expect(Bench.fixtures(in: fixtures)?.path == fixtures.path)
        let inputs = try Bench.calculations(in: fixtures)
        #expect(inputs.count >= 150)
        #expect(inputs.first == "2 + 3 * 4")
    }

    @Test func theFolderCanBeGiven() {
        #expect(Bench.folder(in: ["Quickbar", "--bench", "/a/b"]).path == "/a/b")
        #expect(Bench.folder(in: ["Quickbar", "--bench"]).path == FileManager.default.currentDirectoryPath)
    }

    /// Before anything is on the screen.
    @MainActor @Test func missingFixturesStopIt() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(Bench.fixtures(in: folder) == nil)
        try Data().write(to: folder.appending(path: "calculations.tsv"))
        #expect(Bench.fixtures(in: folder) == nil)
        #expect(Bench.run(["Quickbar", "--bench", folder.path]) == 1)
    }
}
