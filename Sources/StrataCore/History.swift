import CryptoKit
import Darwin
import Foundation

/// A project file, or a package that looks like one, inside a watched folder.
public struct Document: Identifiable, Equatable, Hashable, Sendable {
    public let id: Int
    /// Relative to the watched folder.
    public let path: String
    /// The catalog's name for the kind of file.
    public let app: String
    /// The variation that is in the file right now.
    public let variation: String
    public let isIgnored: Bool
    public let versions: Int
    public let lastChange: Date
    /// No longer in the folder. Its versions can still be restored.
    public let isMissing: Bool

    /// Files with a fixed name, such as CapCut's `draft_info.json`, are known
    /// by their folder.
    public var name: String {
        let parts = path.split(separator: "/")
        let file = String(parts.last ?? "")
        return Catalog.fixedNames.contains(file.lowercased()) && parts.count > 1 ? String(parts[parts.count - 2]) : (file as NSString).deletingPathExtension
    }
    public var folder: String { path.split(separator: "/").dropLast().joined(separator: "/") }
}

/// One kept save of a document.
public struct Version: Identifiable, Equatable, Sendable {
    public enum Origin: String, Sendable { case save, restore, variation }
    public let id: UUID
    public let document: Int
    public let date: Date
    public let variation: String
    public let parent: UUID?
    public let label: String?
    public let origin: Origin
    /// What the user did, for versions that aren't ordinary saves.
    public let note: String?
    public let size: Int
    public let changes: [Change]
    /// Identical contents have identical hashes.
    public let hash: String
}

/// A media file a version uses.
public struct MediaFile: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let isThere: Bool
    /// Strata has its own copy of it.
    public let isKept: Bool
    public var name: String { (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent }
}

extension Version {
    /// Its name, or when it was saved.
    public var title: String { label ?? "the version from \(date.formatted(date: .abbreviated, time: .shortened))" }
}

public struct ScanReport: Sendable, Equatable {
    /// Documents with a new version.
    public var saved: [String] = []
    /// Documents that look half-written. Worth another scan in a few seconds.
    public var waiting: [String] = []
    public var problems: [String] = []
    public init() {}
}

/// All versions of the projects in one folder, kept in its hidden `.strata`
/// folder.
public actor History {
    public static let mainVariation = "Main"
    static let storeName = ".strata"
    public nonisolated let root: URL
    private let store: Store
    private let db: Database
    private let catalog: Catalog
    /// Names of apps whose projects aren't kept.
    private var leftOut: Set<String> = []
    private let lock: Int32
    private nonisolated var fs: FileManager { .default }
    /// What each document looked like when it was last read.
    private var stamps: [String: String] = [:]
    /// How often a document was found half-written in the same state.
    private var doubts: [String: (stamp: String, count: Int)] = [:]
    /// Files that look like a known document under a new name, by path.
    private var moves: [String: String] = [:]

    public init(folder: URL, catalog: Catalog) throws {
        let root = Self.real(folder)
        guard root.isFileURL, (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { throw StrataError.notAFolder }
        guard !Self.isTooBroad(root) else { throw StrataError.tooBroad }
        self.root = root
        self.catalog = catalog
        let place = root.appending(path: Self.storeName), fs = FileManager.default
        guard fs.fileExists(atPath: place.path) || fs.isWritableFile(atPath: root.path) else { throw StrataError.readOnly }
        guard !Store.isLink(place) else { throw StrataError.unsafePath }
        try fs.createDirectory(at: place, withIntermediateDirectories: true)
        for name in ["history.sqlite", "history.sqlite-wal", "history.sqlite-shm", "lock"] where Store.isLink(place.appending(path: name)) { throw StrataError.unsafePath }
        // Two copies of Strata would delete each other's half-made versions,
        // so the lock comes before anything else is touched.
        let lock = open(place.appending(path: "lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        self.lock = lock
        if lock >= 0, flock(lock, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK { throw StrataError.inUse }
        store = try Store(place)
        let db = try Database(place.appending(path: "history.sqlite"))
        try Self.prepare(db, objects: place.appending(path: "objects"))
        self.db = db
    }

    deinit { if lock >= 0 { close(lock) } }

    /// The path without links, spelled the way file events spell it.
    /// Foundation would leave out the `/private` some of them start with.
    static func real(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// Watching these would mean reading most of the disk on every change.
    static func isTooBroad(_ folder: URL) -> Bool {
        let home = real(FileManager.default.homeDirectoryForCurrentUser).path, path = real(folder).path
        return (home + "/").hasPrefix(path == "/" ? path : path + "/") || path == home + "/Library"
            || ["/Volumes", "/System", "/Library", "/Applications", "/usr", "/private", "/opt"].contains(path)
    }

    // MARK: - Tables

    private static func prepare(_ db: Database, objects: URL) throws {
        let version = try db.rows("PRAGMA user_version") { $0.int(0) }.first ?? 0
        guard version <= 2 else { throw StrataError.database("it was made by a newer version of Strata") }
        guard version < 2 else { return }
        try db.transaction {
            try db.script("""
                CREATE TABLE documents(
                    id INTEGER PRIMARY KEY AUTOINCREMENT, path TEXT NOT NULL UNIQUE, app TEXT NOT NULL,
                    variation TEXT NOT NULL DEFAULT 'Main', ignored INTEGER NOT NULL DEFAULT 0, file TEXT);
                CREATE TABLE versions(
                    number INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE,
                    document INTEGER NOT NULL, date REAL NOT NULL, variation TEXT NOT NULL, parent TEXT,
                    label TEXT, origin TEXT NOT NULL, note TEXT, size INTEGER NOT NULL, hash TEXT NOT NULL,
                    files BLOB NOT NULL, unsettled INTEGER NOT NULL DEFAULT 0,
                    changes BLOB NOT NULL, info BLOB, reader INTEGER NOT NULL DEFAULT 0, preview BLOB, media BLOB);
                CREATE INDEX version_document ON versions(document, number DESC);
                CREATE TABLE copies(version TEXT NOT NULL, object TEXT NOT NULL, PRIMARY KEY(object, version)) WITHOUT ROWID;
                CREATE TABLE settings(name TEXT PRIMARY KEY, value TEXT NOT NULL);
                """)
            try adoptFirstFormat(db, objects)
            try db.script("PRAGMA user_version=2")
        }
    }

    /// Strata 0.1 knew only Ableton and kept each version as one JSON body.
    private static func adoptFirstFormat(_ db: Database, _ objects: URL) throws {
        guard try db.rows("SELECT name FROM sqlite_master WHERE type='table' AND name='snapshots'", [], { _ in true }).first == true else { return }
        struct Old: Decodable {
            let id: UUID, path: String, object: String, date: Date, parent: UUID?, changes: [String], label: String?
        }
        for body in try db.rows("SELECT body FROM snapshots ORDER BY date, rowid", [], { $0.blob(0) }) {
            guard let body, let old = try? JSONDecoder().decode(Old.self, from: body), Store.isHash(old.object) else { continue }
            try db.run("INSERT OR IGNORE INTO documents(path, app) VALUES(?1, 'Ableton Live')", [.text(old.path)])
            let document = try db.rows("SELECT id FROM documents WHERE path=?1", [.text(old.path)]) { $0.int(0) }[0]
            let size = (try? objects.appending(path: old.object).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let files = [FileRecord(path: "", size: size, hash: old.object, object: old.object, mode: 0o644)]
            try insert(db, id: old.id, document: document, date: old.date, variation: mainVariation, parent: old.parent, label: old.label, origin: .save, note: nil,
                       size: size, hash: old.object, files: files, changes: old.changes.map { Change(.note, $0) }, info: nil, reader: 0)
        }
    }

    private static func insert(_ db: Database, id: UUID, document: Int, date: Date, variation: String, parent: UUID?, label: String?, origin: Version.Origin, note: String?,
                               size: Int, hash: String, files: [FileRecord], changes: [Change], info: ProjectInfo?, reader: Int = Readers.generation) throws {
        try db.run("""
            INSERT INTO versions(id, document, date, variation, parent, label, origin, note, size, hash, files, unsettled, changes, info, reader)
            VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
            """, [
                .text(id.uuidString), .int(document), .real(date.timeIntervalSince1970), .text(variation), .maybe(parent?.uuidString),
                .maybe(label), .text(origin.rawValue), .maybe(note), .int(size), .text(hash), .blob(try pack(files)),
                .int(files.contains(where: \.isUnsettled) ? 1 : 0), .blob(try pack(changes)), info.map { .blob(try pack($0)) } ?? .null, .int(reader),
            ])
        try noteCopies(db, id, files)
    }

    /// Records which whole copies a version needs.
    private static func noteCopies(_ db: Database, _ id: UUID, _ files: [FileRecord]) throws {
        try db.run("DELETE FROM copies WHERE version=?1", [.text(id.uuidString)])
        for object in Set(files.compactMap(\.object)) { try db.run("INSERT INTO copies(version, object) VALUES(?1, ?2)", [.text(id.uuidString), .text(object)]) }
    }

    private static func pack<T: Encodable>(_ value: T) throws -> Data {
        try (JSONEncoder().encode(value) as NSData).compressed(using: .lzfse) as Data
    }

    private static func unpack<T: Decodable>(_ type: T.Type, _ data: Data?) throws -> T {
        guard let data, let plain = try? (data as NSData).decompressed(using: .lzfse) as Data, let value = try? JSONDecoder().decode(type, from: plain) else {
            throw StrataError.damaged("its description can't be read")
        }
        return value
    }

    // MARK: - Looking

    public func documents() throws -> [Document] {
        try db.rows("""
            SELECT d.id, d.path, d.app, d.variation, d.ignored, COUNT(v.id), MAX(v.date)
            FROM documents d LEFT JOIN versions v ON v.document=d.id GROUP BY d.id ORDER BY MAX(v.number) DESC
            """) { row in
            let path = row.text(1) ?? ""
            return Document(id: row.int(0), path: path, app: row.text(2) ?? "", variation: row.text(3) ?? Self.mainVariation, isIgnored: row.int(4) != 0,
                            versions: row.int(5), lastChange: Date(timeIntervalSince1970: row.real(6)), isMissing: !fs.fileExists(atPath: root.appending(path: path).path))
        }
    }

    private static let versionColumns = "id, document, date, variation, parent, label, origin, size, changes, hash, note"
    private static func version(_ row: Database.Row) throws -> Version {
        Version(id: row.text(0).flatMap(UUID.init) ?? UUID(), document: row.int(1), date: Date(timeIntervalSince1970: row.real(2)), variation: row.text(3) ?? mainVariation,
                parent: row.text(4).flatMap(UUID.init), label: row.text(5), origin: row.text(6).flatMap(Version.Origin.init) ?? .save, note: row.text(10), size: row.int(7),
                changes: (try? unpack([Change].self, row.blob(8))) ?? [], hash: row.text(9) ?? "")
    }

    /// Newest first.
    public func versions(of document: Int) throws -> [Version] {
        try db.rows("SELECT \(Self.versionColumns) FROM versions WHERE document=?1 ORDER BY number DESC", [.int(document)], Self.version)
    }

    /// By the order they were kept, as the clock may have been wrong.
    private func newest(_ document: Int, _ variation: String) throws -> Version? {
        try db.rows("SELECT \(Self.versionColumns) FROM versions WHERE document=?1 AND variation=?2 ORDER BY number DESC LIMIT 1", [.int(document), .text(variation)], Self.version).first
    }

    private func version(_ id: UUID) throws -> Version {
        guard let version = try db.rows("SELECT \(Self.versionColumns) FROM versions WHERE id=?1", [.text(id.uuidString)], Self.version).first else { throw StrataError.missingVersion }
        return version
    }

    private func document(_ id: Int) throws -> Document {
        guard let document = try documents().first(where: { $0.id == id }) else { throw StrataError.missingVersion }
        return document
    }

    /// What Strata understood of a version. Versions kept by an older Strata
    /// are read again the first time they are needed, as it may understand
    /// more by now.
    public func info(_ version: UUID) throws -> ProjectInfo? {
        guard let (data, reader, path, name) = try db.rows("SELECT v.info, v.reader, d.path, d.app FROM versions v JOIN documents d ON d.id=v.document WHERE v.id=?1", [.text(version.uuidString)], {
            ($0.blob(0), $0.int(1), $0.text(2) ?? "", $0.text(3) ?? "")
        }).first else { throw StrataError.missingVersion }
        if reader < Readers.generation, let app = catalog.named(name), app.hasDetails, let stage = try? rebuild(version) {
            defer { try? fs.removeItem(at: stage) }
            let info = Readers.read(stage, original: root.appending(path: path), app: app).info
            if info != nil || data == nil {
                try db.run("UPDATE versions SET info=?2, reader=?3 WHERE id=?1", [.text(version.uuidString), try info.map { .blob(try Self.pack($0)) } ?? .null, .int(Readers.generation)])
                return info
            }
        }
        return try data.map { try Self.unpack(ProjectInfo.self, $0) }
    }

    public func preview(_ version: UUID) throws -> Data? {
        try db.rows("SELECT preview FROM versions WHERE id=?1", [.text(version.uuidString)]) { $0.blob(0) }.first ?? nil
    }

    private func files(_ version: UUID) throws -> [FileRecord] {
        guard let data = try db.rows("SELECT files FROM versions WHERE id=?1", [.text(version.uuidString)], { $0.blob(0) }).first else { throw StrataError.missingVersion }
        return try Self.unpack([FileRecord].self, data)
    }

    /// What changed between any two versions.
    public func compare(_ version: UUID, with other: UUID) throws -> [Change] {
        guard let new = try info(version), let old = try info(other) else { return [Change(.note, "Strata can't look inside this kind of file, so it can't list the changes.")] }
        return Self.changes(new, old)
    }

    private static func changes(_ new: ProjectInfo, _ old: ProjectInfo) -> [Change] {
        let changes = new.changes(since: old)
        return changes.isEmpty ? [Change(.note, "Saved again. Nothing Strata tracks has changed.")] : changes
    }

    /// The bytes the history takes: pieces that are its own, and whole copies
    /// that share their space with the originals.
    public func size() -> (pieces: Int, copies: Int) { store.size() }

    // MARK: - Settings

    private func setting(_ name: String) -> String? { (try? db.rows("SELECT value FROM settings WHERE name=?1", [.text(name)]) { $0.text(0) }.first) ?? nil }
    private func set(_ name: String, _ value: String) throws {
        try db.run("INSERT INTO settings(name, value) VALUES(?1, ?2) ON CONFLICT(name) DO UPDATE SET value=excluded.value", [.text(name), .text(value)])
    }

    /// Whether each version also keeps the media files it uses.
    public var keepsMedia: Bool { setting("media") == "1" }
    public func setKeepsMedia(_ isOn: Bool) throws { try set("media", isOn ? "1" : "0") }

    public func ignore(_ document: Int, _ isIgnored: Bool) throws {
        try db.run("UPDATE documents SET ignored=?2 WHERE id=?1", [.int(document), .int(isIgnored ? 1 : 0)])
        stamps = [:]
    }

    /// Stops keeping new versions of these apps' projects. What is kept stays.
    public func leaveOut(_ apps: Set<String>) { leftOut = apps }

    public func label(_ version: UUID, as text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try db.run("UPDATE versions SET label=?2 WHERE id=?1", [.text(version.uuidString), text.isEmpty ? .null : .text(String(text.prefix(200)))])
    }

    // MARK: - Finding documents

    /// Keeps a version of every document that changed since the last scan.
    /// With `changed`, only documents at or around those paths are looked at.
    public func scan(changed: Set<String>? = nil, progress: (@Sendable (_ done: Int, _ of: Int) -> Void)? = nil) async throws -> ScanReport {
        guard fs.fileExists(atPath: root.path) else { throw StrataError.notAFolder }
        var report = ScanReport()
        let found = (changed.map { find(near: $0) } ?? findAll()).filter { !leftOut.contains($0.app.name) }
        let moving = try noticeRenames(found.map(\.path))
        report.waiting = moving.sorted()
        for (index, item) in found.enumerated() where !moving.contains(item.path) {
            guard !Task.isCancelled else { break }
            progress?(index, found.count)
            // Lets the window ask for something between two projects.
            await Task.yield()
            do {
                if let kept = try keep(item.path, app: item.app) {
                    report.saved.append(item.path)
                    await finish(kept)
                }
            } catch StrataError.stillSaving {
                report.waiting.append(item.path)
            } catch StrataError.diskAlmostFull {
                report.problems.append(StrataError.diskAlmostFull.localizedDescription)
                break
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                // Deleted or renamed between finding and reading.
            } catch {
                report.problems.append("\(item.path): \(error.localizedDescription)")
            }
        }
        return report
    }

    private struct Found { let path: String, app: CatalogApp }

    private func findAll(in start: String = "") -> [Found] {
        var found: [Found] = [], folders = [start]
        while let folder = folders.popLast() {
            guard !Task.isCancelled else { break }
            let place = folder.isEmpty ? root : root.appending(path: folder)
            guard let names = try? fs.contentsOfDirectory(atPath: place.path) else { continue }
            // A folder with a history of its own is looked after there.
            if !folder.isEmpty, names.contains(Self.storeName) { continue }
            let siblings = Set(names)
            for name in names.sorted() where !name.hasPrefix(".") {
                let path = folder.isEmpty ? name : "\(folder)/\(name)"
                var info = stat()
                guard lstat(root.appending(path: path).path, &info) == 0 else { continue }
                let kind = info.st_mode & S_IFMT
                if kind == S_IFDIR {
                    if let app = catalog.app(for: name, isFolder: true, at: root.appending(path: path)) { found.append(Found(path: path, app: app)) }
                    else if !catalog.skips(folder: name, beside: siblings) { folders.append(path) }
                } else if kind == S_IFREG, info.st_size > 0, let app = catalog.app(for: name, isFolder: false, at: root.appending(path: path)) {
                    found.append(Found(path: path, app: app))
                }
            }
        }
        return found
    }

    /// The documents that contain, are, or are inside the given changed paths.
    private func find(near changed: Set<String>) -> [Found] {
        let prefix = root.path + "/"
        var found: [String: Found] = [:]
        next: for full in changed where full.hasPrefix(prefix) {
            var folder = ""
            let parts = full.dropFirst(prefix.count).split(separator: "/").map(String.init)
            for (index, name) in parts.enumerated() {
                let path = folder.isEmpty ? name : "\(folder)/\(name)", place = root.appending(path: path)
                var info = stat()
                guard !name.hasPrefix("."), lstat(place.path, &info) == 0 else { continue next }
                let kind = info.st_mode & S_IFMT
                if kind == S_IFDIR || kind == S_IFREG && info.st_size > 0, let app = catalog.app(for: name, isFolder: kind == S_IFDIR, at: place) {
                    found[path] = Found(path: path, app: app)
                    continue next
                }
                guard kind == S_IFDIR else { continue next }
                let siblings = Set((try? fs.contentsOfDirectory(atPath: place.deletingLastPathComponent().path)) ?? [])
                if catalog.skips(folder: name, beside: siblings) || fs.fileExists(atPath: place.appending(path: Self.storeName).path) { continue next }
                folder = path
                // A folder that was moved in, with everything in it.
                if index == parts.count - 1 { for item in findAll(in: path) { found[item.path] = item } }
            }
        }
        return found.values.sorted { $0.path < $1.path }
    }

    /// A renamed or moved document keeps its history. Some apps move the old
    /// file aside for a moment while they save, so a move counts only when it
    /// is still so at the next scan. Returns the paths to leave until then.
    private func noticeRenames(_ present: [String]) throws -> Set<String> {
        let known = try db.rows("SELECT id, path, file FROM documents") { ($0.int(0), $0.text(1) ?? "", $0.text(2)) }
        let knownPaths = Set(known.map(\.1)), new = present.filter { !knownPaths.contains($0) }
        guard !new.isEmpty else { return [] }
        var missing: [String: Int] = [:]
        for (id, path, file) in known where !fs.fileExists(atPath: root.appending(path: path).path) { if let file { missing[file] = id } }
        var waiting = Set<String>()
        for path in new {
            guard let file = fileNumber(root.appending(path: path)), let id = missing[file] else { continue }
            if moves[path] == file {
                missing[file] = nil
                moves[path] = nil
                try db.run("UPDATE documents SET path=?2 WHERE id=?1", [.int(id), .text(path)])
            } else {
                moves[path] = file
                waiting.insert(path)
            }
        }
        return waiting
    }

    private func fileNumber(_ url: URL) -> String? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? "\(info.st_dev).\(info.st_ino).\(info.st_birthtimespec.tv_sec)" : nil
    }

    // MARK: - Keeping a version

    /// Size, date and file number of a file, or of everything in a package.
    private func stamp(_ url: URL, _ app: CatalogApp?) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return Self.stamp(info) }
        var hash = SHA256()
        for path in packageFiles(url, app) {
            guard lstat(url.appending(path: path).path, &info) == 0 else { continue }
            hash.update(data: Data("\(path)|\(info.st_mode & S_IFMT == S_IFDIR ? "" : Self.stamp(info))\n".utf8))
        }
        return Store.hex(hash.finalize())
    }

    private static func stamp(_ info: stat) -> String { "\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec).\(info.st_ino)" }

    /// Relative paths of all files and folders in a package, in a fixed order.
    private func packageFiles(_ url: URL, _ app: CatalogApp?) -> [String] {
        var result: [String] = [], folders = [""]
        while let folder = folders.popLast() {
            let place = folder.isEmpty ? url : url.appending(path: folder)
            for name in ((try? fs.contentsOfDirectory(atPath: place.path)) ?? []).sorted() where name != ".DS_Store" {
                if app?.skipsInside(name) == true { continue }
                let path = folder.isEmpty ? name : "\(folder)/\(name)"
                result.append(path)
                var info = stat()
                if lstat(url.appending(path: path).path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { folders.append(path) }
            }
        }
        return result.sorted()
    }

    /// A new version whose picture is still to be made from `stage`.
    private struct Kept { let id: UUID, stage: URL, preview: Data?, info: ProjectInfo? }

    /// Audacity, Acorn and some others keep a project in a database. While it
    /// is open, or after a crash, the last edits are in a second file. A copy
    /// without that file would be incomplete, and an older version put beside
    /// it would be damaged by it.
    private static func isOpenDatabase(_ file: URL) -> Bool {
        ["-wal", "-journal"].contains { tail in
            var info = stat()
            return lstat(file.path + tail, &info) == 0 && info.st_size > 0
        }
    }

    /// Keeps the document as it is now, or returns nil when nothing changed.
    /// `base` is the version a new variation starts from. An urgent call keeps
    /// even what looks half-written, as going back is how one repairs that.
    private func keep(_ path: String, app: CatalogApp, origin: Version.Origin = .save, note: String? = nil, base: Version? = nil, isUrgent: Bool = false) throws -> Kept? {
        let original = try resolve(path)
        let before = try stamp(original, app)
        guard stamps[path] != before || base != nil else { return nil }
        let known = try db.rows("SELECT id, ignored, variation FROM documents WHERE path=?1", [.text(path)]) { (id: $0.int(0), isIgnored: $0.int(1) != 0, variation: $0.text(2) ?? Self.mainVariation) }.first
        if let known, known.isIgnored, origin == .save { return nil }

        var info = stat()
        guard lstat(original.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let isPackage = info.st_mode & S_IFMT == S_IFDIR
        guard store.freeSpace > 200 << 20 else { throw StrataError.diskAlmostFull }
        if Self.isOpenDatabase(original) { throw isUrgent ? StrataError.openInApp : StrataError.stillSaving }

        // The app may save again at any moment, so everything below works on
        // Strata's own copy.
        let stage = store.stage().appendingPathExtension(original.pathExtension)
        var isDone = false
        defer { if !isDone { try? fs.removeItem(at: stage) } }
        let isInstant = try Store.copy(original, to: stage)
        if !isInstant || isPackage, try stamp(original, app) != before { throw StrataError.stillSaving }

        let variation = known?.variation ?? Self.mainVariation
        let previous = try base ?? known.flatMap { try newest($0.id, variation) }
        let earlier = try previous.map { try files($0.id) } ?? []
        var records: [FileRecord], content: Data?
        if isPackage { records = try keepPackage(stage, original, app, Dictionary(earlier.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })) } else {
            let gzip = Inflate.wholeGzip(try Bytes(mapping: stage))
            content = gzip?.content
            records = [try store.save(stage, path: "", isMedia: false, mode: UInt16(info.st_mode & 0o777), stamp: nil, gzip: gzip)]
            // Strata 0.1 compared the packed file.
            if let old = earlier.first, old.object == old.hash, old.hash != records[0].hash, try Store.hash(stage) == old.hash { records[0].hash = old.hash }
        }
        let hash = Self.identity(records)
        guard previous?.hash != hash || base != nil else {
            stamps[path] = before
            return nil
        }

        let reading = Readers.read(stage, content: content, original: original, app: app)
        if reading.isCutOff, !isUrgent {
            // Give a slow save a few chances, then keep it as it is: some
            // files are damaged for good, and some only look that way.
            let doubt = doubts[path].flatMap { $0.stamp == before ? $0.count : nil } ?? 0
            doubts[path] = (before, doubt + 1)
            if doubt < 2 { throw StrataError.stillSaving }
        }
        doubts[path] = nil

        let size = records.reduce(0) { $0 + $1.size }
        let changes = try previous.map { $0.hash == hash ? [] : try self.changes(from: $0, to: reading.info, size) } ?? []
        let id = UUID()
        try db.transaction {
            if known == nil { try db.run("INSERT INTO documents(path, app) VALUES(?1, ?2)", [.text(path), .text(app.name)]) }
            let document = known?.id ?? db.lastID
            try db.run("UPDATE documents SET file=?2 WHERE id=?1", [.int(document), .maybe(fileNumber(original))])
            try Self.insert(db, id: id, document: document, date: .now, variation: variation, parent: previous?.id, label: nil, origin: origin, note: note,
                            size: size, hash: hash, files: records, changes: changes, info: reading.info)
        }
        stamps[path] = before
        if keepsMedia, let info = reading.info { try? keepMedia(info.media, beside: original, for: id) }
        if let known { settle(known.id, except: id) }
        isDone = true
        return Kept(id: id, stage: stage, preview: reading.preview, info: reading.info)
    }

    private func finish(_ kept: Kept) async {
        let picture = await Preview.make(kept.stage, embedded: kept.preview, info: kept.info)
        try? fs.removeItem(at: kept.stage)
        if let picture { try? db.run("UPDATE versions SET preview=?2 WHERE id=?1", [.text(kept.id.uuidString), .blob(picture)]) }
    }

    /// Turns the whole copies of older versions into pieces. Whatever doesn't
    /// work out now is tried again with the next version.
    private func settle(_ document: Int, except newest: UUID) {
        let waiting = (try? db.rows("SELECT id, files FROM versions WHERE document=?1 AND unsettled=1 AND id<>?2 ORDER BY number", [.int(document), .text(newest.uuidString)]) { ($0.text(0).flatMap(UUID.init), $0.blob(1)) }) ?? []
        for (id, body) in waiting {
            guard let id, let old = try? Self.unpack([FileRecord].self, body), let files = try? old.map(store.settle) else { continue }
            let isSaved: Void? = try? db.transaction {
                try db.run("UPDATE versions SET files=?2, unsettled=0 WHERE id=?1", [.text(id.uuidString), .blob(try Self.pack(files))])
                try Self.noteCopies(db, id, files)
            }
            guard isSaved != nil else { continue }
            for name in Set(old.compactMap(\.object)) {
                let users = try? db.rows("SELECT COUNT(*) FROM copies WHERE object=?1", [.text(name)]) { $0.int(0) }.first
                if users == 0 { store.removeObject(name) }
            }
        }
    }

    private func changes(from old: Version, to new: ProjectInfo?, _ size: Int) throws -> [Change] {
        if let new, let earlier = try? info(old.id) { return Self.changes(new, earlier) }
        return [Change(.note, Self.sizeChange(old.size, size))]
    }

    private static func sizeChange(_ old: Int, _ new: Int) -> String {
        let style = ByteCountFormatStyle(style: .file)
        if old == 0 { return "Saved" }
        return old.formatted(style) == new.formatted(style) ? "Saved, still \(new.formatted(style))" : "Size \(old.formatted(style)) → \(new.formatted(style))"
    }

    private static func identity(_ records: [FileRecord]) -> String {
        if records.count == 1, records[0].path.isEmpty { return records[0].hash }
        var hash = SHA256()
        for record in records { hash.update(data: Data((record.identity + "\n").utf8)) }
        return Store.hex(hash.finalize())
    }

    private func keepPackage(_ stage: URL, _ original: URL, _ app: CatalogApp, _ earlier: [String: FileRecord]) throws -> [FileRecord] {
        try packageFiles(stage, app).map { path in
            let staged = stage.appending(path: path)
            var copy = stat(), source = stat()
            guard lstat(staged.path, &copy) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            let mode = UInt16(copy.st_mode & 0o777)
            switch copy.st_mode & S_IFMT {
            case S_IFDIR: return FileRecord(path: path, size: 0, hash: "", isFolder: true, mode: mode)
            case S_IFLNK: return FileRecord(path: path, size: 0, hash: "", link: try fs.destinationOfSymbolicLink(atPath: staged.path), mode: mode)
            case S_IFREG: break
            default: throw StrataError.unsafePath
            }
            // The copy has the same size and date as the original it was
            // made from, but its own file number.
            let isSame = lstat(original.appending(path: path).path, &source) == 0 && source.st_size == copy.st_size
                && source.st_mtimespec.tv_sec == copy.st_mtimespec.tv_sec && source.st_mtimespec.tv_nsec == copy.st_mtimespec.tv_nsec
            let stamp = isSame ? Self.stamp(source) : nil
            if let stamp, let known = earlier[path], known.stamp == stamp, known.mode == mode { return known }
            return try store.save(staged, path: path, isMedia: Store.mediaTypes.contains(staged.pathExtension.lowercased()), mode: mode, stamp: stamp)
        }
    }

    /// The place of a relative path, refusing anything that leads elsewhere.
    private func resolve(_ path: String) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }), parts.first! != Self.storeName else { throw StrataError.unsafePath }
        var place = root
        for part in parts {
            place.append(path: String(part))
            if Store.isLink(place) { throw StrataError.unsafePath }
        }
        return place
    }

    // MARK: - Media

    /// The full path, with "." and ".." worked out. Foundation would also
    /// change how an existing file's path is spelled, but not a missing one's.
    static func locate(_ path: String, from folder: URL) -> URL {
        var parts: [Substring] = []
        for part in (path.hasPrefix("/") ? path : folder.path + "/" + path).split(separator: "/") where part != "." { if part == ".." { _ = parts.popLast() } else { parts.append(part) } }
        return URL(fileURLWithPath: "/" + parts.joined(separator: "/"), isDirectory: false)
    }

    private struct KeptMedia: Codable { let path: String, key: String }

    /// Instant copies of the media files a version uses, so deleting or
    /// replacing one of them doesn't break old versions. Only on disks where
    /// such a copy costs nothing.
    private func keepMedia(_ paths: [String], beside project: URL, for version: UUID) throws {
        var kept: [KeptMedia] = []
        for path in paths.prefix(5000) {
            let file = Self.locate(path, from: project.deletingLastPathComponent())
            var info = stat()
            guard Store.mediaTypes.contains(file.pathExtension.lowercased()), lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let key = Store.hex(SHA256.hash(data: Data("\(file.path)|\(Self.stamp(info))".utf8)))
            let copy = store.media.appending(path: key)
            if !fs.fileExists(atPath: copy.path) {
                guard clonefile(file.path, copy.path, UInt32(CLONE_NOFOLLOW)) == 0 else { continue }
                lchflags(copy.path, 0)
            }
            kept.append(KeptMedia(path: file.path, key: key))
        }
        if !kept.isEmpty { try db.run("UPDATE versions SET media=?2 WHERE id=?1", [.text(version.uuidString), .blob(try Self.pack(kept))]) }
    }

    private func keptMedia(_ version: UUID) throws -> [KeptMedia] {
        guard let data = try db.rows("SELECT media FROM versions WHERE id=?1", [.text(version.uuidString)], { $0.blob(0) }).first ?? nil else { return [] }
        return try Self.unpack([KeptMedia].self, data)
    }

    public func media(of version: UUID) throws -> [MediaFile] {
        guard let document = try db.rows("SELECT d.path FROM documents d JOIN versions v ON v.document=d.id WHERE v.id=?1", [.text(version.uuidString)], { $0.text(0) }).first ?? nil,
              let info = try info(version) else { return [] }
        let folder = root.appending(path: document).deletingLastPathComponent()
        let kept = Set(try keptMedia(version).filter { fs.fileExists(atPath: store.media.appending(path: $0.key).path) }.map(\.path))
        return info.media.map { path in
            let file = Self.locate(path, from: folder).path
            return MediaFile(path: path, isThere: fs.fileExists(atPath: file), isKept: kept.contains(file))
        }
    }

    /// Puts back kept media files that are gone. Never replaces a file.
    /// Returns how many came back.
    public func restoreMedia(of version: UUID) throws -> Int {
        var count = 0
        for item in try keptMedia(version) where Store.isHash(item.key) && !fs.fileExists(atPath: item.path) {
            let target = URL(fileURLWithPath: item.path)
            try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Store.copy(store.media.appending(path: item.key), to: target)
            count += 1
        }
        return count
    }

    // MARK: - Going back

    private func rebuild(_ version: UUID) throws -> URL {
        let records = try files(version)
        guard store.freeSpace > 200 << 20 + records.reduce(0, { $0 + ($1.pieces == nil ? 0 : $1.size) }) else { throw StrataError.diskAlmostFull }
        let stage = store.stage()
        do {
            if records.count == 1, records[0].path.isEmpty { try store.restore(records[0], to: stage) } else {
                try fs.createDirectory(at: stage, withIntermediateDirectories: false)
                for record in records where record.isFolder == true { try fs.createDirectory(at: inside(stage, record.path), withIntermediateDirectories: true) }
                for record in records where record.isFolder != true && record.link == nil {
                    let target = try inside(stage, record.path)
                    try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try store.restore(record, to: target)
                }
                // Links come last, so nothing is ever written through one.
                for record in records { if let link = record.link { try fs.createSymbolicLink(atPath: inside(stage, record.path).path, withDestinationPath: link) } }
            }
            return stage
        } catch {
            try? fs.removeItem(at: stage)
            throw error
        }
    }

    private func inside(_ folder: URL, _ path: String) throws -> URL {
        guard path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw StrataError.damaged("its list of files is wrong") }
        return folder.appending(path: path)
    }

    /// Writes a version as a new file beside the project, where its media
    /// links still work.
    public func copy(_ version: UUID) throws -> URL {
        let item = try self.version(version)
        let original = try resolve(document(item.document).path)
        let stage = try rebuild(version)
        defer { try? fs.removeItem(at: stage) }
        let folder = original.deletingLastPathComponent()
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        let stampText = item.date.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)", timeZone: .current, calendar: .init(identifier: .gregorian)))
        let tail = (item.label ?? stampText).map { "/:\\\n".contains($0) ? "-" : $0 }.prefix(60)
        let base = "\(original.deletingPathExtension().lastPathComponent) (\(String(tail)))"
        var target = folder.appending(path: base).appendingPathExtension(original.pathExtension), number = 2
        while fs.fileExists(atPath: target.path) {
            target = folder.appending(path: "\(base) \(number)").appendingPathExtension(original.pathExtension)
            number += 1
        }
        try fs.moveItem(at: stage, to: target)
        return target
    }

    /// Puts a version back in the project's own place. The state it replaces
    /// is kept first.
    @discardableResult
    public func restore(_ version: UUID) async throws -> URL {
        let item = try self.version(version), document = try document(item.document)
        return try await put(item, document, "Went back to \(item.title)", .restore)
    }

    /// Everything between keeping the current state and swapping the files
    /// happens without a pause, so nothing else in Strata can come between.
    private func put(_ item: Version, _ document: Document, _ note: String, _ origin: Version.Origin, variation: String? = nil) async throws -> URL {
        let target = try resolve(document.path)
        guard let app = try catalog.named(document.app) ?? catalog.app(for: target.lastPathComponent, isFolder: try files(item.id).first?.path.isEmpty == false, at: nil) else { throw StrataError.missingVersion }
        guard !Self.isOpenDatabase(target) else { throw StrataError.openInApp }
        let isThere = fs.fileExists(atPath: target.path)
        var pending: Kept?, current: String?
        if isThere {
            stamps[document.path] = nil
            pending = try keep(document.path, app: app, origin: document.isIgnored ? .restore : .save, isUrgent: true)
            current = stamps[document.path]
        }
        do { try swap(item, target, app, current) } catch {
            if let pending { await finish(pending) }
            throw error
        }
        stamps[document.path] = nil
        if let variation { try db.run("UPDATE documents SET variation=?2 WHERE id=?1", [.int(document.id), .text(variation)]) }
        let isNew = try variation.map { try newest(document.id, $0) == nil } ?? false
        let kept = try keep(document.path, app: app, origin: origin, note: note, base: isNew ? item : nil, isUrgent: true)
        for one in [pending, kept] { if let one { await finish(one) } }
        return target
    }

    /// Replaces the document with a version. `current` is the stamp of the
    /// state that is safely in the history, or nil when there is no file.
    private func swap(_ item: Version, _ target: URL, _ app: CatalogApp, _ current: String?) throws {
        let stage = try rebuild(item.id)
        defer { try? fs.removeItem(at: stage) }
        try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let current else {
            if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) != 0 { try fs.moveItem(at: stage, to: target) }
            return
        }
        // Finder tags, comments and permissions belong to the file's place.
        copyfile(target.path, stage.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL | COPYFILE_NOFOLLOW))
        guard try stamp(target, app) == current else { throw StrataError.changedDuringRestore }
        if renamex_np(stage.path, target.path, UInt32(RENAME_SWAP)) == 0 {
            // The old state is in the stage now. If the app saved in the last
            // instant, that save isn't in the history: put it back.
            if try stamp(stage, app) != current {
                _ = renamex_np(stage.path, target.path, UInt32(RENAME_SWAP))
                throw StrataError.changedDuringRestore
            }
        } else if errno == ENOTSUP || errno == EINVAL {
            let old = store.stage()
            try fs.moveItem(at: target, to: old)
            do {
                guard try stamp(old, app) == current else { throw StrataError.changedDuringRestore }
                try fs.moveItem(at: stage, to: target)
            } catch {
                try? fs.moveItem(at: old, to: target)
                throw error
            }
            try? fs.removeItem(at: old)
        } else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // MARK: - Variations

    public func variations(of document: Int) throws -> [String] {
        var names = try db.rows("SELECT variation, MIN(number) FROM versions WHERE document=?1 GROUP BY variation ORDER BY MIN(number)", [.int(document)]) { $0.text(0) ?? "" }
        names.removeAll { $0 == Self.mainVariation }
        return [Self.mainVariation] + names
    }

    /// Starts a separate line of versions from `version` and puts it in the
    /// file. The line being left stays as it is.
    public func startVariation(_ name: String, from version: UUID) async throws {
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let item = try self.version(version)
        guard !name.isEmpty, try !variations(of: item.document).contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { throw StrataError.nameTaken }
        _ = try await put(item, document(item.document), "Started \(name) from \(item.title)", .variation, variation: name)
    }

    /// Puts another variation's newest version in the file.
    public func switchVariation(_ document: Int, to name: String) async throws {
        let document = try self.document(document)
        guard document.variation != name else { return }
        guard let item = try newest(document.id, name) else { throw StrataError.missingVersion }
        _ = try await put(item, document, "Switched to \(name)", .variation, variation: name)
    }

    public func renameVariation(_ document: Int, _ old: String, to new: String) throws {
        let new = String(new.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard old != new else { return }
        guard !new.isEmpty, old != Self.mainVariation, try !variations(of: document).contains(where: { $0 != old && $0.caseInsensitiveCompare(new) == .orderedSame }) else { throw StrataError.nameTaken }
        try db.transaction {
            try db.run("UPDATE versions SET variation=?3 WHERE document=?1 AND variation=?2", [.int(document), .text(old), .text(new)])
            try db.run("UPDATE documents SET variation=?3 WHERE id=?1 AND variation=?2", [.int(document), .text(old), .text(new)])
        }
    }

    // MARK: - Making room

    public enum Keeping: String, CaseIterable, Sendable { case everything, smart }

    /// The versions `smart` would let go: beyond a week only the last of each
    /// day stays, and beyond three months the last of each week. Named
    /// versions, first versions and the newest of each variation always stay.
    static func spare(_ versions: [Version], now: Date = .now, calendar: Calendar = .current) -> [Version] {
        // `versions` is newest first, in the order they were kept.
        var result: [Version] = [], newest = Set<String>(), periods = Set<String>()
        for (index, version) in versions.enumerated() {
            let age = now.timeIntervalSince(version.date) / 86_400
            let isNewest = newest.insert(version.variation).inserted
            guard age > 7 else { continue }
            let parts = calendar.dateComponents([.year, .month, .day, .weekOfYear, .yearForWeekOfYear], from: version.date)
            let period = age > 90 ? "w\(parts.yearForWeekOfYear ?? 0).\(parts.weekOfYear ?? 0)" : "d\(parts.year ?? 0).\(parts.month ?? 0).\(parts.day ?? 0)"
            let isLastOfPeriod = periods.insert(version.variation + period).inserted
            if !isNewest, !isLastOfPeriod, version.label == nil, index != versions.count - 1 { result.append(version) }
        }
        return result
    }

    public func spareVersions() throws -> Int { try documents().reduce(0) { $0 + Self.spare(try versions(of: $1.id)).count } }

    /// Applies `smart` once. Returns the versions removed and bytes freed.
    @discardableResult
    public func thinOut() throws -> (versions: Int, bytes: Int) {
        let spare = try documents().flatMap { Self.spare(try versions(of: $0.id)) }
        guard !spare.isEmpty else { return (0, 0) }
        return (spare.count, try delete(spare.map(\.id)))
    }

    /// Deletes versions for good. Returns the bytes freed.
    @discardableResult
    public func delete(_ ids: [UUID]) throws -> Int {
        try db.transaction {
            var orphans = Set<UUID>()
            for id in ids {
                let text = Database.Value.text(id.uuidString)
                let parent = try db.rows("SELECT parent FROM versions WHERE id=?1", [text]) { $0.text(0) }.first ?? nil
                for child in try db.rows("SELECT id FROM versions WHERE parent=?1", [text], { $0.text(0).flatMap(UUID.init) }) { if let child { orphans.insert(child) } }
                try db.run("UPDATE versions SET parent=?2 WHERE parent=?1", [text, .maybe(parent)])
                try db.run("DELETE FROM copies WHERE version=?1", [text])
                try db.run("DELETE FROM versions WHERE id=?1", [text])
            }
            // The next version's list of changes now has to cover the gap.
            for id in orphans.subtracting(ids) {
                let child = try version(id)
                let changes = try child.parent.map { try self.changes(from: try version($0), to: try? info(id), child.size) } ?? []
                try db.run("UPDATE versions SET changes=?2 WHERE id=?1", [.text(id.uuidString), .blob(try Self.pack(changes))])
            }
        }
        return try sweep()
    }

    /// Forgets a document and all its versions. The file itself stays.
    @discardableResult
    public func forget(_ document: Int) throws -> Int {
        try db.transaction {
            try db.run("DELETE FROM copies WHERE version IN (SELECT id FROM versions WHERE document=?1)", [.int(document)])
            try db.run("DELETE FROM versions WHERE document=?1", [.int(document)])
            try db.run("DELETE FROM documents WHERE id=?1", [.int(document)])
        }
        return try sweep()
    }

    private func sweep() throws -> Int {
        var used = Set<String>(), media = Set<String>()
        for (files, kept) in try db.rows("SELECT files, media FROM versions", [], { ($0.blob(0), $0.blob(1)) }) {
            // If any list can't be read, delete nothing at all.
            for record in try Self.unpack([FileRecord].self, files) {
                used.insert(record.object ?? record.hash)
                used.formUnion(record.pieces ?? [])
            }
            if let kept { media.formUnion(try Self.unpack([KeptMedia].self, kept).map(\.key)) }
        }
        return store.sweep(keeping: used, media: media)
    }

    /// Reads everything back and compares checksums. Returns what is damaged.
    public func check() throws -> [UUID] {
        try db.rows("SELECT id FROM versions") { $0.text(0).flatMap(UUID.init) }.compactMap(\.self).filter { id in
            guard let stage = try? rebuild(id) else { return true }
            try? fs.removeItem(at: stage)
            return false
        }
    }
}
