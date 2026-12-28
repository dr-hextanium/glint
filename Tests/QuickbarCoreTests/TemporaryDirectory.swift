import Foundation
import QuickbarCore
import Testing

/// A fresh directory for one test, removed when the test lets go of it.
final class TemporaryDirectory {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("quickbar-tests-\(UUID().uuidString)")

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: url.path) }
}

func permissions(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
}

/// Moves everything into the main file, then overwrites every page after the first, which holds the schema.
/// Pages in `except` stay as they are.
func corruptPagesAfterFirst(_ path: String, _ database: Database, except intact: [Int] = []) throws {
    _ = try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
    guard case .integer(let page) = try database.rows("PRAGMA page_size", [])[0][0] else { return }
    let file = try FileHandle(forUpdating: URL(fileURLWithPath: path))
    let size = Int(try file.seekToEnd())
    try #require(size > page)
    for number in 2...(size / page) where !intact.contains(number) {
        try file.seek(toOffset: UInt64((number - 1) * page))
        try file.write(contentsOf: Data(repeating: 0xA5, count: page))
    }
    try file.close()
    // A write from elsewhere makes `database` drop the good pages it has cached.
    try Database(path: path).run("PRAGMA user_version = 1", [])
}

/// Creates a fake app at `path` inside the directory, with a minimal Info.plist unless told otherwise.
@discardableResult
func makeApp(
    _ path: String, in directory: TemporaryDirectory, bundleID: String? = "test.app", info: [String: Any] = [:],
    plist: Bool = true
) throws -> URL {
    let app = directory.url.appendingPathComponent(path, isDirectory: true)
    try FileManager.default.createDirectory(
        at: app.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
    if plist { try writePlist(to: app, bundleID: bundleID, info: info) }
    return app
}

func writePlist(to app: URL, bundleID: String?, info: [String: Any] = [:]) throws {
    var info = info
    info["CFBundlePackageType"] = "APPL"
    info["CFBundleIdentifier"] = bundleID
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
}
