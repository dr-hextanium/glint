import Foundation
import QuickbarCore
import Testing

@Suite struct DatabaseTests {
    let directory: TemporaryDirectory
    init() throws { directory = try TemporaryDirectory() }

    @Test func roundTripsEveryValue() throws {
        let database = try Database(path: directory.path("a.sqlite"))
        let values: [SQLValue] = [
            .text("it's; \0 naïve"), .text(""), .integer(.max), .double(0.1),
            .blob(Data([0, 255, 1])), .blob(Data()), .null,
        ]
        try database.run("CREATE TABLE t (a, b, c, d, e, f, g)", [])
        try database.run("INSERT INTO t VALUES (?, ?, ?, ?, ?, ?, ?)", values)
        #expect(try database.rows("SELECT * FROM t", []) == [values])
        #expect(try database.rows("SELECT * FROM t WHERE c = ?", [.integer(1)]).isEmpty)
    }

    @Test func rejectsBadStatements() throws {
        let database = try Database(path: directory.path("a.sqlite"))
        #expect(throws: (any Error).self) { try database.run("NOT SQL", []) }
        #expect(throws: (any Error).self) { try database.run("", []) }
        #expect(throws: (any Error).self) { try database.rows("SELECT ?, ?", [.integer(1)]) }
        #expect(throws: (any Error).self) { try database.rows("SELECT ?", [.integer(1), .null]) }
        #expect(throws: (any Error).self) { try database.run("SELECT 1; SELECT 2", []) }
        #expect(try database.rows("SELECT 1;\n", []) == [[.integer(1)]])
    }

    @Test func filesArePrivateAndUseWAL() throws {
        let path = directory.path("new/data/a.sqlite")
        let database = try Database(path: path)
        try database.run("CREATE TABLE t (a)", [])
        #expect(try database.rows("PRAGMA journal_mode", []) == [[.text("wal")]])
        for folder in ["new", "new/data"] { #expect(try permissions(directory.path(folder)) == 0o700) }
        for suffix in ["", "-wal", "-shm"] {
            #expect(try permissions(path + suffix) == 0o600)
        }
    }

    @Test func tightensExistingPermissions() throws {
        let path = directory.path("a.sqlite")
        for file in [path, path + "-wal"] { try Data().write(to: URL(fileURLWithPath: file)) }
        for (item, mode) in [(path, 0o644), (path + "-wal", 0o644), (directory.url.path, 0o755)] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: item)
        }
        _ = try Database(path: path)
        #expect(try permissions(path) == 0o600)
        #expect(try permissions(path + "-wal") == 0o600)
        #expect(try permissions(directory.url.path) == 0o700)
    }

    @Test func movesDamagedFileAside() throws {
        let path = directory.path("a.sqlite")
        // Two in a row, within the same second: neither may replace the other.
        let damaged = ["first", "second"].map { Data(String(repeating: $0, count: 500).utf8) }
        for contents in damaged {
            try contents.write(to: URL(fileURLWithPath: path))
            let database = try Database(path: path)
            try database.run("CREATE TABLE t (a)", [])
        }
        // The first replacement's -wal and -shm files move along with the second damaged file.
        let aside = try directory.names().filter {
            $0.hasPrefix("a.sqlite.damaged-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm")
        }
        #expect(aside.count == 2)
        let kept = try aside.map { try Data(contentsOf: directory.url.appendingPathComponent($0)) }
        #expect(Set(kept) == Set(damaged))
        let year = String(Calendar(identifier: .gregorian).component(.year, from: Date()))
        #expect(aside.allSatisfy { $0.hasPrefix("a.sqlite.damaged-\(year)-") })
    }

    @Test func healthyFileThatCannotOpenStaysInPlace() throws {
        let path = directory.path("a.sqlite")
        do {
            let database = try Database(path: path)
            try database.run("CREATE TABLE t (a)", [])
            try database.run("INSERT INTO t VALUES (7)", [])
            _ = try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", [])
        }
        let healthy = try Data(contentsOf: URL(fileURLWithPath: path))
        // A folder where the -wal file belongs makes SQLite fail with SQLITE_CANTOPEN.
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: path + suffix) {
            try FileManager.default.removeItem(atPath: path + suffix)
        }
        try FileManager.default.createDirectory(atPath: path + "-wal", withIntermediateDirectories: false)

        let error = #expect(throws: DatabaseError.self) { try Database(path: path) }
        #expect(error?.code == 14)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == healthy)
        #expect(try !directory.names().contains { $0.contains("damaged") })

        try FileManager.default.removeItem(atPath: path + "-wal")
        #expect(try Database(path: path).rows("SELECT a FROM t", []) == [[.integer(7)]])
    }

    @Test func healthyFileIsKept() throws {
        let path = directory.path("a.sqlite")
        try Database(path: path).run("CREATE TABLE t (a)", [])
        #expect(try Database(path: path).rows("SELECT * FROM t", []).isEmpty)
        #expect(try !directory.names().contains { $0.contains("damaged") })
    }

    @Test func safeFromManyThreads() throws {
        let database = try Database(path: directory.path("a.sqlite"))
        try database.run("CREATE TABLE t (a)", [])
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            try? database.run("INSERT INTO t VALUES (?)", [.integer(index)])
        }
        #expect(try database.rows("SELECT count(*), sum(a) FROM t", []) == [[.integer(200), .integer(19900)]])
    }
}
