import Foundation
import SQLite3

public enum SQLValue: Equatable, Sendable {
    case text(String)
    case integer(Int)
    case double(Double)
    case blob(Data)
    case null
}

public struct DatabaseError: Error, CustomStringConvertible {
    public let code: Int32
    public let message: String
    public var description: String { "SQLite error \(code): \(message)" }

    /// The file's contents are broken. Anything else, such as a full disk or too many open files,
    /// says nothing about the file.
    public var isDamage: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }
}

/// One SQLite file in WAL mode. A lock lets any thread call it.
///
/// Opening checks only the first page, to stay fast with a large file. An owner that gets an error with
/// `isDamage` later calls `replaceDamagedFile`. That drops every table, so a database has one owner.
///
/// The folder holding the file is made private to the owner (0700), so give it a folder of its own.
public final class Database: @unchecked Sendable {
    private let path: String
    /// Nil only when a damaged file was closed and no new one could be opened.
    private var handle: OpaquePointer?
    private let lock = NSLock()

    /// Opens or creates the file. One that is damaged is moved aside, never deleted, and replaced.
    /// With `replacingDamaged` off it stays, and the error is thrown.
    public init(path: String, replacingDamaged: Bool = true) throws {
        self.path = path
        try Self.makePrivate(path)
        do {
            handle = try Self.open(path)
        } catch let error as DatabaseError where error.isDamage && replacingDamaged {
            handle = try Self.replaceFile(path)
        }
    }

    /// Moves the file aside, never deletes it, and continues with a new, empty one. Can be repeated if it fails.
    public func replaceDamagedFile() throws {
        try reopen { try Self.moveAside(path) }
    }

    /// Closes the file, lets `replace` move or remove it, and opens a new one. If that fails, every call
    /// throws until a later `reopen` succeeds.
    func reopen(after replace: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_close_v2(handle)
        handle = nil
        try replace()
        try Self.makePrivate(path)
        handle = try Self.open(path)
    }

    /// Every later call throws. Without this, the file stays open until the object is gone.
    func close() {
        lock.withLock {
            sqlite3_close_v2(handle)
            handle = nil
        }
    }

    deinit { sqlite3_close_v2(handle) }

    public func run(_ sql: String, _ args: [SQLValue]) throws {
        _ = try rows(sql, args)
    }

    /// Runs one statement. Every `?` needs exactly one argument.
    public func rows(_ sql: String, _ args: [SQLValue]) throws -> [[SQLValue]] {
        lock.lock()
        defer { lock.unlock() }

        guard let handle else { throw DatabaseError(code: SQLITE_CANTOPEN, message: "no open file") }
        let statement = try Self.prepare(sql, handle)
        defer { sqlite3_finalize(statement) }
        guard Int(sqlite3_bind_parameter_count(statement)) == args.count else {
            throw DatabaseError(code: SQLITE_RANGE, message: "wrong number of arguments")
        }
        for (index, value) in args.enumerated() {
            guard Self.bind(value, to: statement, at: Int32(index + 1)) == SQLITE_OK else {
                throw Self.lastError(handle)
            }
        }

        var result: [[SQLValue]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                result.append((0..<sqlite3_column_count(statement)).map { Self.column(statement, $0) })
            case SQLITE_DONE:
                return result
            default:
                throw Self.lastError(handle)
            }
        }
    }

    // MARK: Statements

    private static func prepare(_ sql: String, _ handle: OpaquePointer) throws -> OpaquePointer {
        try sql.withCString { start in
            var statement: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            guard sqlite3_prepare_v2(handle, start, -1, &statement, &tail) == SQLITE_OK else {
                throw lastError(handle)
            }
            // SQLite compiles only the first statement and would silently skip the rest.
            let rest = tail.map { String(cString: $0) } ?? ""
            guard let statement, rest.allSatisfy(\.isWhitespace) else {
                sqlite3_finalize(statement)
                throw DatabaseError(code: SQLITE_MISUSE, message: "expected exactly one statement")
            }
            return statement
        }
    }

    private static func bind(_ value: SQLValue, to statement: OpaquePointer, at index: Int32) -> Int32 {
        // Tells SQLite to copy the bytes, which are only valid during the call.
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        switch value {
        case .text(var text):
            return text.withUTF8 { bytes in
                bytes.withMemoryRebound(to: CChar.self) { chars in
                    // A nil pointer would bind NULL instead of an empty string.
                    guard let start = chars.baseAddress else { return sqlite3_bind_text(statement, index, "", 0, copy) }
                    return sqlite3_bind_text64(
                        statement, index, start, UInt64(chars.count), copy, UInt8(SQLITE_UTF8))
                }
            }
        case .integer(let integer):
            return sqlite3_bind_int64(statement, index, Int64(integer))
        case .double(let double):
            return sqlite3_bind_double(statement, index, double)
        case .blob(let data):
            if data.isEmpty { return sqlite3_bind_zeroblob(statement, index, 0) }
            return data.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), copy)
            }
        case .null:
            return sqlite3_bind_null(statement, index)
        }
    }

    private static func column(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(Int(sqlite3_column_int64(statement, index)))
        case SQLITE_FLOAT:
            return .double(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            // The pointer has to be read before the length, SQLite may convert the value in between.
            let start = sqlite3_column_text(statement, index)
            let bytes = UnsafeBufferPointer(start: start, count: Int(sqlite3_column_bytes(statement, index)))
            return .text(String(decoding: bytes, as: UTF8.self))
        case SQLITE_BLOB:
            guard let start = sqlite3_column_blob(statement, index) else { return .blob(Data()) }
            return .blob(Data(bytes: start, count: Int(sqlite3_column_bytes(statement, index))))
        default:
            return .null
        }
    }

    private static func lastError(_ handle: OpaquePointer?) -> DatabaseError {
        DatabaseError(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
    }

    // MARK: Opening

    private static func open(_ path: String) throws -> OpaquePointer {
        do {
            return try openOnce(path)
        } catch let error as DatabaseError where error.code == SQLITE_CANTOPEN {
            // Can be temporary, such as too many open files.
            return try openOnce(path)
        }
    }

    private static func openOnce(_ path: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        // Opening reads nothing. Switching to WAL and reading the schema is what finds damage.
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let handle,
              sqlite3_busy_timeout(handle, 5000) == SQLITE_OK,
              sqlite3_exec(handle, """
                  PRAGMA journal_mode = WAL;
                  PRAGMA synchronous = NORMAL;
                  SELECT count(*) FROM sqlite_schema;
                  """, nil, nil, nil) == SQLITE_OK
        else {
            defer { sqlite3_close_v2(handle) }
            throw lastError(handle)
        }
        return handle
    }

    private static func replaceFile(_ path: String) throws -> OpaquePointer {
        try moveAside(path)
        try makePrivate(path)
        return try open(path)
    }

    /// Creates the folder and the file for the owner only. SQLite gives its -wal and -shm files the same mode.
    private static func makePrivate(_ path: String) throws {
        let files = FileManager.default
        let folder = (path as NSString).deletingLastPathComponent
        try makePrivateFolder(folder)

        // Only a new file is opened here: closing an existing one would drop SQLite's locks on it.
        let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        if descriptor >= 0 {
            Darwin.close(descriptor)
        }
        // The system SQLite keeps the -wal and -shm files after closing, so they can exist already.
        for file in [path, path + "-wal", path + "-shm"] where files.fileExists(atPath: file) {
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        }
    }

    /// Creates the folder, and any missing one above it, for the owner only. An existing one is made private.
    static func makePrivateFolder(_ path: String) throws {
        // FileManager would create it with the usual mode first and change that afterwards.
        if mkdir(path, 0o700) == 0 { return }
        if errno == ENOENT {
            let parent = (path as NSString).deletingLastPathComponent
            if !parent.isEmpty, parent != path, !FileManager.default.fileExists(atPath: parent) {
                try makePrivateFolder(parent)
            }
            if mkdir(path, 0o700) == 0 { return }
        }
        guard errno == EEXIST else { throw posixError() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    private static func moveAside(_ path: String) throws {
        let files = FileManager.default
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = path + ".damaged-" + formatter.string(from: Date())
        var target = base
        var copy = 2
        while files.fileExists(atPath: target) {
            target = "\(base)-\(copy)"
            copy += 1
        }
        // Not there, or empty, when an earlier try failed after moving it.
        let size = files.fileExists(atPath: path) ? try files.attributesOfItem(atPath: path)[.size] as? Int : 0
        if size != 0 { try files.moveItem(atPath: path, toPath: target) }
        // These belong to the old file: they may help recover it, and would harm the new one.
        for suffix in ["-wal", "-shm"] where files.fileExists(atPath: path + suffix) {
            try files.moveItem(atPath: path + suffix, toPath: target + suffix)
        }
    }
}
