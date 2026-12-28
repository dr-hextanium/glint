import Foundation
import Testing
@testable import QuickbarCore

@Suite struct FolderIndexTests {
    private let directory: TemporaryDirectory

    init() throws {
        directory = try TemporaryDirectory()
        for path in ["home/Desktop/inside", "home/dev/quickbar/deep", "home/dev/.git", "home/dev/secret", "home/dev/Tool.app", "books"] {
            try FileManager.default.createDirectory(atPath: directory.path(path), withIntermediateDirectories: true)
        }
        try Data().write(to: URL(fileURLWithPath: directory.path("home/dev/notes.txt")))
        var secret = URL(fileURLWithPath: directory.path("home/dev/secret"))
        var hidden = URLResourceValues()
        hidden.isHidden = true
        try secret.setResourceValues(hidden)
    }

    private func scan(fixed: [String] = [], parents: [String] = [], added: [String] = []) -> [String] {
        func urls(_ names: [String]) -> [URL] { names.map { URL(fileURLWithPath: directory.path($0)) } }
        return FolderIndex(fixed: urls(fixed), parents: urls(parents), added: urls(added)).scan().map(\.path)
    }

    @Test func findsFixedChildrenAndAdded() {
        #expect(scan(fixed: ["home", "home/Desktop"], parents: ["home/dev"], added: ["books"]) == [
            directory.path("home"), directory.path("home/Desktop"), directory.path("books"),
            directory.path("home/dev/quickbar"),
        ])
    }

    @Test func missingFoldersFilesAndDoublesAreLeftOut() {
        #expect(scan(
            fixed: ["home", "gone", "home/dev/notes.txt"], parents: ["gone", "home/dev"],
            added: ["home", "home/dev/quickbar"]
        ) == [directory.path("home"), directory.path("home/dev/quickbar")])
        #expect(scan().isEmpty)
    }

    @Test func linkToAFolderCounts() throws {
        for (name, target) in [("books", "books"), ("broken", "gone")] {
            try FileManager.default.createSymbolicLink(
                atPath: directory.path("home/dev/\(name)"), withDestinationPath: directory.path(target))
        }
        #expect(scan(parents: ["home/dev"]) == ["home/dev/books", "home/dev/quickbar"].map(directory.path))
    }

    @Test func rankGoesBeforeUseButAfterTierAndPick() {
        let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        func names(_ query: String) -> [String] {
            ranked(["dev tools", "dev", "development"], query: query, key: SearchKey.init, id: \.self, usage: usage) {
                $0 == "dev tools" ? 0 : 1
            }
        }
        usage.recordUse(id: "development", query: "other")
        #expect(names("de") == ["dev tools", "development", "dev"])
        #expect(names("dev") == ["dev", "dev tools", "development"])
        usage.recordUse(id: "development", query: "de")
        #expect(names("de") == ["development", "dev tools", "dev"])
    }
}
