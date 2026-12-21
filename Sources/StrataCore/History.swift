import CryptoKit
import Darwin
import Foundation
import SQLite3

public struct Snapshot: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let path: String
    public let object: String
    public let date: Date
    public let parent: UUID?
    public let arrangement: Arrangement
    public let changes: [String]
    public var label: String?
}

private final class Index {
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ url: URL) throws {
        let code = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let error = failure()
            sqlite3_close(db)
            db = nil
            throw error
        }
        sqlite3_busy_timeout(db, 3000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS snapshots(
                id TEXT PRIMARY KEY, path TEXT NOT NULL, date REAL NOT NULL, body BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS snapshot_path ON snapshots(path, date DESC);
            """)
    }

    deinit { sqlite3_close(db) }

    private func failure() -> StrataError {
        .database(db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "Database is unavailable.")
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    private func statement<T>(_ sql: String, _ action: (OpaquePointer?) throws -> T) throws -> T {
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { throw failure() }
        defer { sqlite3_finalize(query) }
        return try action(query)
    }

    func transaction<T>(_ action: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try action()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func list(path: String? = nil, limit: Int = 500) throws -> [Snapshot] {
        let sql = if path == nil {
            "SELECT body FROM snapshots ORDER BY date DESC, rowid DESC LIMIT ?1"
        } else {
            "SELECT body FROM snapshots WHERE path=?2 ORDER BY date DESC, rowid DESC LIMIT ?1"
        }
        return try statement(sql) { query in
            sqlite3_bind_int64(query, 1, Int64(limit))
            if let path { sqlite3_bind_text(query, 2, path, -1, transient) }
            var items: [Snapshot] = []
            while true {
                switch sqlite3_step(query) {
                case SQLITE_ROW:
                    guard let bytes = sqlite3_column_blob(query, 0) else { throw failure() }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
                    items.append(try JSONDecoder().decode(Snapshot.self, from: data))
                case SQLITE_DONE: return items
                default: throw failure()
                }
            }
        }
    }

    func get(_ id: UUID) throws -> Snapshot? {
        try statement("SELECT body FROM snapshots WHERE id=?1") { query in
            sqlite3_bind_text(query, 1, id.uuidString, -1, transient)
            switch sqlite3_step(query) {
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(query, 0) else { throw failure() }
                return try JSONDecoder().decode(Snapshot.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0))))
            case SQLITE_DONE: return nil
            default: throw failure()
            }
        }
    }

    func save(_ snapshot: Snapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        try statement("""
            INSERT INTO snapshots(id,path,date,body) VALUES(?1,?2,?3,?4)
            ON CONFLICT(id) DO UPDATE SET body=excluded.body
            """) { query in
            sqlite3_bind_text(query, 1, snapshot.id.uuidString, -1, transient)
            sqlite3_bind_text(query, 2, snapshot.path, -1, transient)
            sqlite3_bind_double(query, 3, snapshot.date.timeIntervalSince1970)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(query, 4, $0.baseAddress, Int32($0.count), transient) }
            guard sqlite3_step(query) == SQLITE_DONE else { throw failure() }
        }
    }
}

public actor ProjectHistory {
    public let root: URL
    private let objects: URL
    private let index: Index
    private var fingerprints: [String: Fingerprint] = [:]
    private let fs = FileManager.default

    private struct Fingerprint: Equatable {
        let modified: Date?
        let created: Date?
        let size: Int?
        let fileID: String?
    }

    public init(folder: URL) throws {
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard root.isFileURL, try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw StrataError.unsupportedProject
        }
        self.root = root
        let store = root.appendingPathComponent(".strata", isDirectory: true)
        let objects = store.appendingPathComponent("objects", isDirectory: true)
        let database = store.appendingPathComponent("history.sqlite")
        for url in [store, objects, database,
                    store.appendingPathComponent("history.sqlite-wal"),
                    store.appendingPathComponent("history.sqlite-shm")] {
            if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw StrataError.unsafePath
            }
        }
        try fs.createDirectory(at: objects, withIntermediateDirectories: true)
        self.objects = objects
        index = try Index(database)
    }

    public func snapshots() throws -> [Snapshot] { try index.list() }

    /// Scans `.als` saves after the watcher debounce. Invalid or in-progress
    /// saves are left untouched and remain eligible for a later scan.
    public func scan() throws -> [String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .contentModificationDateKey, .creationDateKey, .fileSizeKey, .fileResourceIdentifierKey]
        guard let files = fs.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw StrataError.unsupportedProject
        }
        var warnings: [String] = []
        var seen = Set<String>()
        for case let file as URL in files {
            let values = try file.resourceValues(forKeys: keys)
            if values.isDirectory == true &&
                ["backup", "ableton project info", "media cache", "cache"].contains(file.lastPathComponent.lowercased()) {
                files.skipDescendants()
                continue
            }
            guard file.pathExtension.lowercased() == "als", values.isRegularFile == true,
                  values.isSymbolicLink != true else { continue }
            let components = file.resolvingSymlinksInPath().pathComponents
            let prefix = root.pathComponents
            guard components.starts(with: prefix), components.count > prefix.count else { continue }
            let path = components.dropFirst(prefix.count).joined(separator: "/")
            seen.insert(path)
            let fingerprint = Fingerprint(modified: values.contentModificationDate, created: values.creationDate,
                                          size: values.fileSize, fileID: values.fileResourceIdentifier.map { String(describing: $0) })
            guard fingerprints[path] != fingerprint else { continue }
            do {
                try capture(file, relativePath: path)
                fingerprints[path] = fingerprint
            } catch {
                warnings.append("\(path): \(error.localizedDescription)")
            }
        }
        fingerprints = fingerprints.filter { seen.contains($0.key) }
        return warnings
    }

    public func label(_ id: UUID, as label: String?) throws {
        try index.transaction {
            guard var snapshot = try index.get(id) else { return }
            let cleaned = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            snapshot.label = cleaned.isEmpty ? nil : cleaned
            try index.save(snapshot)
        }
    }

    public func restore(_ snapshot: Snapshot, asCopy: Bool) throws -> URL {
        let destination = try resolve(snapshot.path)
        let digest = snapshot.object
        guard digest.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw StrataError.invalidObject
        }
        let object = objects.appendingPathComponent(digest)
        guard try object.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isSymbolicLink != true,
              try Self.hash(object) == digest else { throw StrataError.invalidObject }

        if asCopy {
            let stamp = UUID().uuidString.prefix(8)
            let name = destination.deletingPathExtension().lastPathComponent
            let copy = destination.deletingLastPathComponent().appendingPathComponent("\(name) — Strata \(stamp).als")
            try copyObject(object, to: copy)
            return copy
        }
        let existing = fs.fileExists(atPath: destination.path)
        let original = existing ? try Self.hash(destination) : nil
        if existing {
            try capture(destination, relativePath: snapshot.path)
        }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".strata-restore-\(UUID().uuidString)")
        defer { try? fs.removeItem(at: stage) }
        try copyObject(object, to: stage)
        _ = try resolve(snapshot.path)
        let current = fs.fileExists(atPath: destination.path) ? try Self.hash(destination) : nil
        guard current == original else { throw StrataError.changedDuringRestore }
        if rename(stage.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        fingerprints.removeValue(forKey: snapshot.path)
        return destination
    }

    private func capture(_ file: URL, relativePath: String) throws {
        _ = try resolve(relativePath)
        let stage = objects.appendingPathComponent(".incoming-\(UUID().uuidString)")
        defer { try? fs.removeItem(at: stage) }
        try copyObject(file, to: stage)
        let digest = try Self.hash(stage)
        let arrangement = try Ableton.parse(stage)
        try index.transaction {
            let previous = try index.list(path: relativePath, limit: 1).first
            guard previous?.object != digest else { return }
            let object = objects.appendingPathComponent(digest)
            if !fs.fileExists(atPath: object.path) { try fs.moveItem(at: stage, to: object) }
            try index.save(Snapshot(id: UUID(), path: relativePath, object: digest, date: Date(),
                                    parent: previous?.id, arrangement: arrangement,
                                    changes: arrangement.changes(from: previous?.arrangement), label: nil))
        }
    }

    private func resolve(_ path: String) throws -> URL {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              components.first != ".strata" else { throw StrataError.unsafePath }
        var current = root
        for component in components {
            current.appendPathComponent(String(component))
            if (try? current.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw StrataError.unsafePath
            }
        }
        return current
    }

    private func copyObject(_ from: URL, to: URL) throws {
        if clonefile(from.path, to.path, 0) != 0 { try fs.copyItem(at: from, to: to) }
    }

    private static func hash(_ file: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = SHA256()
        while let data = try reader.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
