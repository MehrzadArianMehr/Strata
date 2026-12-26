import Foundation
import SQLite3

/// The few SQLite calls Strata needs.
final class Database {
    enum Value {
        case int(Int), real(Double), text(String), blob(Data), null
        static func maybe(_ text: String?) -> Value { text.map { .text($0) } ?? .null }
    }
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ file: URL) throws {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_close(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, 3000)
        // Network and USB disks may refuse this. The default mode is fine there.
        try? run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=FULL")
    }

    /// Opens someone else's database, such as an Audacity project, without
    /// changing it or leaving files beside it.
    init(reading file: URL) throws {
        var address = URLComponents(url: file, resolvingAgainstBaseURL: true)
        address?.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        guard sqlite3_open_v2(address?.string ?? file.absoluteString, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let error = failure()
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    /// Opens a database that is a part of another file.
    init(inside data: Data) throws {
        guard sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, data.count > 100, let copy = sqlite3_malloc64(UInt64(data.count)) else {
            sqlite3_close(db)
            db = nil
            throw StrataError.database("it can't be opened")
        }
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: copy, count: data.count))
        let bytes = copy.assumingMemoryBound(to: UInt8.self)
        // There is no journal beside a database in memory.
        for place in 18...19 where bytes[place] == 2 { bytes[place] = 1 }
        // SQLite frees the copy, also when this fails.
        guard sqlite3_deserialize(db, "main", bytes, Int64(data.count), Int64(data.count), UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_READONLY)) == SQLITE_OK else {
            let error = failure()
            sqlite3_close(db)
            db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    private func failure() -> StrataError { .database(db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "it can't be opened") }

    struct Row {
        fileprivate let query: OpaquePointer?
        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(query, column)) }
        func real(_ column: Int32) -> Double { sqlite3_column_double(query, column) }
        func text(_ column: Int32) -> String? { sqlite3_column_text(query, column).map { String(cString: $0) } }
        func blob(_ column: Int32) -> Data? { sqlite3_column_blob(query, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(query, column))) } }
    }

    @discardableResult
    func rows<T>(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> T) throws -> [T] {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(query) }
        for (index, value) in values.enumerated() {
            let place = Int32(index + 1)
            let code = switch value {
            case let .int(value): sqlite3_bind_int64(query, place, Int64(value))
            case let .real(value): sqlite3_bind_double(query, place, value)
            case let .text(value): sqlite3_bind_text(query, place, value, -1, transient)
            case let .blob(value): value.withUnsafeBytes { sqlite3_bind_blob(query, place, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32($0.count), transient) }
            case .null: sqlite3_bind_null(query, place)
            }
            guard code == SQLITE_OK else { throw failure() }
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(query) {
            case SQLITE_ROW: result.append(try read(Row(query: query)))
            case SQLITE_DONE: return result
            default: throw failure()
            }
        }
    }

    func run(_ sql: String, _ values: [Value] = []) throws { try rows(sql, values) { _ in } }

    /// Several statements without values.
    func script(_ sql: String) throws { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() } }

    var lastID: Int { Int(sqlite3_last_insert_rowid(db)) }

    func transaction<T>(_ action: () throws -> T) throws -> T {
        try script("BEGIN IMMEDIATE")
        do {
            let value = try action()
            try script("COMMIT")
            return value
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }
}
