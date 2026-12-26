import CryptoKit
import Darwin
import Foundation
import zlib

public enum StrataError: LocalizedError, Equatable {
    case notAFolder, unsafePath, damaged(String), stillSaving, changedDuringRestore, database(String)
    case diskAlmostFull, inUse, tooBroad, missingVersion, readOnly, nameTaken, openInApp

    public var errorDescription: String? {
        switch self {
        case .notAFolder: "Choose a folder on this Mac or on a connected disk."
        case .unsafePath: "That file is outside the project folder, or is a link to somewhere else."
        case let .damaged(what): "This version is damaged: \(what)."
        case .stillSaving: "The project is still being saved. Try again in a moment."
        case .changedDuringRestore: "The project was saved again during the restore, so nothing was replaced. Close it in its app and try again."
        case let .database(message): "The history couldn't be read or written: \(message)"
        case .diskAlmostFull: "The disk is almost full, so new versions aren't being kept. Free some space, or thin out old versions."
        case .inUse: "Another copy of Strata is already using this folder."
        case .tooBroad: "That folder is too broad. Choose the folder that holds your projects."
        case .missingVersion: "That version no longer exists."
        case .nameTaken: "Give the variation a name that isn't used yet."
        case .openInApp: "The project is open in its app. Close it there first, then try again."
        case .readOnly: "Strata can't write to that folder, so it can't keep versions there."
        }
    }
}

/// One file of a saved project. A package has many, a plain file has one with
/// an empty path.
struct FileRecord: Codable, Equatable, Sendable {
    var path: String
    var size: Int
    /// SHA-256 of the contents. For a gzip file that is what's inside it, so
    /// packing the same project again doesn't count as a change.
    var hash: String
    /// The whole copy it is kept as.
    var object: String?
    /// The pieces it is kept as, when there is no whole copy.
    var pieces: [String]?
    /// Set when the pieces hold the inside of a gzip file.
    var gzip: Data?
    /// Media never goes into pieces.
    var isMedia: Bool?
    var link: String?
    var isFolder: Bool?
    var mode: UInt16
    /// Size, date and file number on disk when it was read. An unchanged stamp
    /// means the file needn't be read again.
    var stamp: String?

    var identity: String { "\(path)\u{0}\(hash)\u{0}\(link ?? "")\u{0}\(isFolder == true)" }
    /// A whole copy that should become pieces once the project moves on.
    var isUnsettled: Bool { object != nil && pieces == nil && isMedia != true }
}

/// Keeps file contents.
///
/// The newest version is an instant copy that shares its space with the
/// project itself, so a project nobody touches costs nothing. When the next
/// version arrives, the older copy is turned into pieces, and each different
/// piece is kept only once. Files are cut where their content says so, not at
/// fixed positions, so a change near the start doesn't shift every later piece.
/// A save then costs only what is new in it.
final class Store {
    let folder: URL
    private let pieces: URL, objects: URL
    let incoming: URL, media: URL
    private let fs = FileManager.default

    init(_ folder: URL) throws {
        self.folder = folder
        pieces = folder.appending(path: "pieces")
        objects = folder.appending(path: "objects")
        incoming = folder.appending(path: "incoming")
        media = folder.appending(path: "media")
        for place in [folder, pieces, objects, incoming, media] {
            guard !Self.isLink(place) else { throw StrataError.unsafePath }
            try fs.createDirectory(at: place, withIntermediateDirectories: true)
        }
        // Left over from a crash or a pulled-out disk.
        for name in (try? fs.contentsOfDirectory(atPath: incoming.path)) ?? [] { try? fs.removeItem(at: incoming.appending(path: name)) }
    }

    static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    // MARK: - Copying

    /// An instant copy that takes no space, or an ordinary one on disks that
    /// can't do that. True when it was instant.
    @discardableResult
    static func copy(_ from: URL, to: URL) throws -> Bool {
        let isInstant = clonefile(from.path, to.path, UInt32(CLONE_NOFOLLOW)) == 0
        if !isInstant { try FileManager.default.copyItem(at: from, to: to) }
        // A file locked in the Finder has a locked copy, which couldn't be
        // moved or deleted later.
        lchflags(to.path, 0)
        return isInstant
    }

    func stage() -> URL { incoming.appending(path: UUID().uuidString) }

    // MARK: - Saving

    /// Recorded sound, footage and pictures are already compressed and rarely
    /// edited, so a whole instant copy is better than pieces.
    static let mediaTypes: Set<String> = [
        "wav", "aif", "aiff", "aifc", "caf", "flac", "mp3", "m4a", "aac", "ogg", "opus", "w64", "rf64", "wma",
        "mov", "mp4", "m4v", "mxf", "avi", "mkv", "webm", "mts", "m2ts", "mpg", "mpeg", "braw", "r3d", "ari", "crm", "insv", "360", "wmv", "flv", "dv",
        "jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "webp", "gif", "bmp", "tga", "exr", "hdr", "dpx", "cin", "psd", "psb", "ai", "eps", "pdf", "svg",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
        "obj", "fbx", "abc", "usd", "usda", "usdc", "usdz", "gltf", "glb", "stl", "ply", "vdb", "3ds", "dae",
        "mid", "midi", "sf2", "sfz", "nki", "rex", "rx2", "asd", "cube", "3dl", "ttf", "otf", "srt", "vtt",
    ]

    /// Stores the staged copy of a file and returns how to get it back.
    /// `content` is the inside of a gzip file, when it is one.
    func save(_ staged: URL, path: String, isMedia: Bool, mode: UInt16, stamp: String?, gzip: (header: Data, content: Data)? = nil) throws -> FileRecord {
        let bytes = try Bytes(mapping: staged)
        return try withExtendedLifetime(bytes) {
            let whole = Self.hex(SHA256.hash(data: bytes.buffer))
            var record = FileRecord(path: path, size: bytes.count, hash: gzip.map { Self.hex(SHA256.hash(data: $0.content)) } ?? whole, isMedia: isMedia ? true : nil, mode: mode, stamp: stamp)
            if bytes.count > 64 << 10 {
                let object = objects.appending(path: whole)
                if fs.fileExists(atPath: object.path) || clonefile(staged.path, object.path, UInt32(CLONE_NOFOLLOW)) == 0 {
                    chmod(object.path, 0o600)
                    record.object = whole
                    return record
                }
            }
            try cut(&record, bytes, gzip)
            return record
        }
    }

    /// Turns a whole copy into pieces. The copy itself stays until nothing
    /// refers to it any more.
    func settle(_ record: FileRecord) throws -> FileRecord {
        guard record.isUnsettled, let name = record.object, Self.isHash(name) else { return record }
        let object = objects.appending(path: name)
        guard !Self.isLink(object), let bytes = try? Bytes(mapping: object) else { throw StrataError.damaged("a file is missing from the history") }
        return try withExtendedLifetime(bytes) {
            guard Self.hex(SHA256.hash(data: bytes.buffer)) == name else { throw StrataError.damaged("a file doesn't match its checksum") }
            var settled = record
            // Versions from Strata 0.1 are named after the packed file.
            let gzip = record.hash == name && Inflate.isGzip(bytes) ? nil : Inflate.wholeGzip(bytes)
            try cut(&settled, bytes, gzip)
            settled.object = nil
            return settled
        }
    }

    func removeObject(_ name: String) {
        if Self.isHash(name) { try? fs.removeItem(at: objects.appending(path: name)) }
    }

    /// Free space must stay above this for new pieces.
    static let lowSpace = 1 << 30

    private func cut(_ record: inout FileRecord, _ bytes: Bytes, _ gzip: (header: Data, content: Data)?) throws {
        guard freeSpace > Self.lowSpace + bytes.count else { throw StrataError.diskAlmostFull }
        if let gzip {
            let content = Bytes(gzip.content)
            record.gzip = gzip.header
            record.pieces = try withExtendedLifetime(content) { try savePieces(content.buffer) }
        } else { record.pieces = try savePieces(bytes.buffer) }
    }

    /// Bytes left on the disk, or a very large number when it doesn't tell.
    var freeSpace: Int {
        var info = statfs()
        guard statfs(folder.path, &info) == 0, info.f_blocks > 0 else { return .max / 2 }
        return Int(clamping: UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize)).partialValue)
    }

    private func savePieces(_ bytes: UnsafeRawBufferPointer) throws -> [String] {
        try Self.cuts(bytes).map { try savePiece(UnsafeRawBufferPointer(rebasing: bytes[$0])) }
    }

    private func savePiece(_ piece: UnsafeRawBufferPointer) throws -> String {
        let hash = Self.hex(SHA256.hash(data: piece))
        let file = pieces.appending(path: hash)
        guard !fs.fileExists(atPath: file.path) else { return hash }
        let plain = Data(piece)
        var body = Data([0]) + plain
        if piece.count > 256, let packed = try? (plain as NSData).compressed(using: .lzfse), packed.count < piece.count * 95 / 100 {
            body = Data([1]) + (packed as Data)
        }
        try Self.write(body, to: file, through: stage())
        return hash
    }

    /// Writes beside the target and swaps it in, so a crash or a pulled-out
    /// disk can't leave half a file under its final name.
    static func write(_ data: Data, to file: URL, through temporary: URL) throws {
        guard FileManager.default.createFile(atPath: temporary.path, contents: data), let handle = try? FileHandle(forWritingTo: temporary) else {
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fcntl(handle.fileDescriptor, F_BARRIERFSYNC)
        try? handle.close()
        guard rename(temporary.path, file.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    // MARK: - Reading back

    /// Writes a stored file to `target`, checking every byte on the way.
    func restore(_ record: FileRecord, to target: URL) throws {
        guard Self.isHash(record.hash) else { throw StrataError.damaged("its list of files is wrong") }
        if let names = record.pieces {
            guard fs.createFile(atPath: target.path, contents: nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var content = SHA256(), sum: UInt = 0, count = 0
            let packer = try record.gzip.map { header in
                try output.write(contentsOf: header)
                return try Deflate()
            }
            for name in names {
                let piece = try loadPiece(name)
                content.update(data: piece)
                if let packer {
                    sum = piece.withUnsafeBytes { crc32_z(sum, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
                    count += piece.count
                    try packer.add(piece, isLast: false) { try output.write(contentsOf: $0) }
                } else { try output.write(contentsOf: piece) }
            }
            if let packer {
                try packer.add(Data(), isLast: true) { try output.write(contentsOf: $0) }
                let tail = [UInt32(truncatingIfNeeded: sum), UInt32(truncatingIfNeeded: count)].flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
                try output.write(contentsOf: tail)
            }
            guard Self.hex(content.finalize()) == record.hash else { throw StrataError.damaged("a file doesn't match its checksum") }
            _ = fcntl(output.fileDescriptor, F_BARRIERFSYNC)
        } else {
            // Strata 0.1 kept only the checksum.
            let name = record.object ?? record.hash, object = objects.appending(path: name)
            guard Self.isHash(name), !Self.isLink(object), fs.fileExists(atPath: object.path) else { throw StrataError.damaged("a file is missing from the history") }
            try Self.copy(object, to: target)
            guard try Self.hash(target) == name else { throw StrataError.damaged("a file doesn't match its checksum") }
        }
        chmod(target.path, mode_t(record.mode & 0o777) | 0o600)
    }

    private func loadPiece(_ name: String) throws -> Data {
        guard Self.isHash(name) else { throw StrataError.damaged("its list of files is wrong") }
        let file = pieces.appending(path: name)
        guard !Self.isLink(file), let body = try? Data(contentsOf: file), let form = body.first else { throw StrataError.damaged("a piece is missing from the history") }
        let content = body.dropFirst()
        guard form < 2, let plain = form == 0 ? Data(content) : try? (Data(content) as NSData).decompressed(using: .lzfse) as Data,
              Self.hex(SHA256.hash(data: plain)) == name else { throw StrataError.damaged("a piece doesn't match its checksum") }
        return plain
    }

    // MARK: - Cleaning up

    /// Deletes contents no version needs any more. Returns the bytes freed.
    func sweep(keeping used: Set<String>, media usedMedia: Set<String>) -> Int {
        var freed = 0
        for (place, needed) in [(pieces, used), (objects, used), (media, usedMedia)] {
            for name in (try? fs.contentsOfDirectory(atPath: place.path)) ?? [] where !needed.contains(name) {
                let file = place.appending(path: name)
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if (try? fs.removeItem(at: file)) != nil { freed += size }
            }
        }
        return freed
    }

    /// Space the history takes. Instant copies are counted in full, although
    /// they cost nothing while the original is still there.
    func size() -> (pieces: Int, copies: Int) {
        func total(_ place: URL) -> Int {
            ((try? fs.contentsOfDirectory(at: place, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return (total(pieces), total(objects) + total(media))
    }

    // MARK: - Hashing and cutting

    static func hex(_ digest: SHA256.Digest) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: digest.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }

    static func isHash(_ text: String) -> Bool { text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }

    static func hash(_ file: URL) throws -> String {
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var hash = SHA256()
        while let data = try reader.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hex(hash.finalize())
    }

    /// 256 fixed random numbers. They decide where files are cut, so changing
    /// them would make every stored file look new.
    private static let gear: [UInt64] = {
        var state: UInt64 = 0x5374_7261_7461_2031
        return (0..<256).map { _ in
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }()

    static let smallest = 128 << 10, usual = 512 << 10, largest = 2 << 20

    /// Cuts where the last 64 bytes happen to match a pattern (FastCDC).
    static func cuts(_ bytes: UnsafeRawBufferPointer) -> [Range<Int>] {
        guard bytes.count > smallest else { return [0..<bytes.count] }
        // Harder to match before the usual size, easier after it.
        let strict = ~UInt64(0) << 43, loose = ~UInt64(0) << 47
        return gear.withUnsafeBufferPointer { gear in
            var result: [Range<Int>] = [], start = 0
            while start < bytes.count {
                let end = min(start + largest, bytes.count), middle = min(start + usual, bytes.count)
                var i = min(start + smallest, end), roll: UInt64 = 0, isCut = false
                while i < end {
                    roll = (roll << 1) &+ gear[Int(bytes[i])]
                    i += 1
                    if roll & (i < middle ? strict : loose) == 0 { isCut = true; break }
                }
                result.append(start..<(isCut ? i : end))
                start = isCut ? i : end
            }
            return result
        }
    }
}
