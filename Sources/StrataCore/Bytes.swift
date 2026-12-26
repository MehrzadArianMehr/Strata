import Compression
import Foundation
import zlib

/// Why a project's contents couldn't be read. The version is kept anyway.
enum ReadError: Error, Equatable { case truncated, damaged(String), tooLarge, unsupported(String) }

/// Bounds-checked access to a file's bytes. Every read either succeeds or
/// throws, so a damaged file can't crash the app.
struct Bytes: @unchecked Sendable {
    // NSData keeps its bytes at one address for as long as it lives.
    private let owner: NSData
    private let start: Int
    let count: Int

    init(_ data: Data) { owner = data as NSData; start = 0; count = data.count }

    /// Maps the file instead of loading it. Only for files nobody else can
    /// shorten meanwhile, such as Strata's own copies.
    init(mapping file: URL) throws { self.init(try Data(contentsOf: file, options: .alwaysMapped)) }

    private init(owner: NSData, start: Int, count: Int) { self.owner = owner; self.start = start; self.count = count }

    var buffer: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: count == 0 ? nil : owner.bytes + start, count: count) }

    func slice(_ offset: Int, _ length: Int) throws -> Bytes {
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else { throw ReadError.truncated }
        return Bytes(owner: owner, start: start + offset, count: length)
    }

    func from(_ offset: Int) throws -> Bytes { try slice(offset, count - offset) }

    func integer<T: FixedWidthInteger>(_ offset: Int, as type: T.Type = T.self, big: Bool) throws -> T {
        guard offset >= 0, offset <= count - MemoryLayout<T>.size else { throw ReadError.truncated }
        let value = buffer.loadUnaligned(fromByteOffset: offset, as: T.self)
        return big ? T(bigEndian: value) : T(littleEndian: value)
    }

    func u8(_ offset: Int) throws -> Int { Int(try integer(offset, as: UInt8.self, big: true)) }
    func be16(_ offset: Int) throws -> Int { Int(try integer(offset, as: UInt16.self, big: true)) }
    func be32(_ offset: Int) throws -> Int { Int(try integer(offset, as: UInt32.self, big: true)) }
    func le16(_ offset: Int) throws -> Int { Int(try integer(offset, as: UInt16.self, big: false)) }
    func le32(_ offset: Int) throws -> Int { Int(try integer(offset, as: UInt32.self, big: false)) }
    /// A 64-bit size or position. Anything beyond the file is an error.
    func be64(_ offset: Int) throws -> Int { try Self.plain(integer(offset, as: UInt64.self, big: true)) }
    func le64(_ offset: Int) throws -> Int { try Self.plain(integer(offset, as: UInt64.self, big: false)) }
    private static func plain(_ value: UInt64) throws -> Int {
        guard let value = Int(exactly: value) else { throw ReadError.truncated }
        return value
    }

    func double(_ offset: Int, big: Bool) throws -> Double { Double(bitPattern: try integer(offset, as: UInt64.self, big: big)) }
    func float(_ offset: Int, big: Bool) throws -> Float { Float(bitPattern: try integer(offset, as: UInt32.self, big: big)) }

    func text(_ offset: Int, _ length: Int, _ encoding: String.Encoding = .isoLatin1) throws -> String {
        String(data: try slice(offset, length).data, encoding: encoding) ?? ""
    }

    /// Text up to the first zero byte, at most `limit` bytes.
    func cString(_ offset: Int, limit: Int) throws -> String {
        let field = try slice(offset, min(limit, max(0, count - offset)))
        let end = field.buffer.firstIndex(of: 0) ?? field.count
        return String(decoding: field.buffer[..<end], as: UTF8.self)
    }

    func starts(with prefix: [UInt8]) -> Bool { count >= prefix.count && buffer.prefix(prefix.count).elementsEqual(prefix) }
    func starts(with prefix: String) -> Bool { starts(with: Array(prefix.utf8)) }

    /// The next place `pattern` occurs at or after `offset`.
    func find(_ pattern: String, from offset: Int = 0, limit: Int = .max) -> Int? {
        let pattern = Array(pattern.utf8)
        guard offset >= 0, offset < count, !pattern.isEmpty, let base = buffer.baseAddress else { return nil }
        let length = min(count - offset, limit)
        guard let hit = memmem(base + offset, length, pattern, pattern.count) else { return nil }
        return UnsafeRawPointer(hit) - base
    }

    var data: Data { Data(buffer) }
}

enum Inflate {
    /// More than any real project, and little enough to stay in memory.
    static let limit = 768 << 20

    static func isGzip(_ bytes: Bytes) -> Bool { bytes.starts(with: [0x1f, 0x8b, 8]) }

    static func gzip(_ bytes: Bytes, limit: Int = limit) throws -> Data {
        let result = try raw(bytes.from(try gzipHeader(bytes)), limit: limit)
        // The last four bytes hold the size, which a cut-off file gets wrong.
        guard try bytes.le32(bytes.count - 4) == result.count & 0xffff_ffff else { throw ReadError.truncated }
        return result
    }

    /// Unpacks a file that is one intact gzip member and nothing else, or
    /// nil. `header` is what comes before the packed data.
    static func wholeGzip(_ bytes: Bytes, limit: Int = limit) -> (header: Data, content: Data)? {
        guard let length = try? gzipHeader(bytes), length <= 1024, let body = try? bytes.slice(length, bytes.count - length - 8),
              let content = try? raw(body, limit: limit), (try? bytes.le32(bytes.count - 4)) == content.count & 0xffff_ffff,
              (try? bytes.le32(bytes.count - 8)) == Int(checksum(content)), let header = try? bytes.slice(0, length).data else { return nil }
        return (header, content)
    }

    static func checksum(_ data: Data) -> UInt32 { data.withUnsafeBytes { UInt32(truncatingIfNeeded: crc32_z(0, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)) } }

    /// Length of the gzip header.
    private static func gzipHeader(_ bytes: Bytes) throws -> Int {
        guard isGzip(bytes), bytes.count > 18 else { throw ReadError.damaged("not gzip") }
        let flags = try bytes.u8(3)
        var offset = 10
        if flags & 4 != 0 { offset += 2 + (try bytes.le16(offset)) }
        for flag in [8, 16] where flags & flag != 0 {
            while try bytes.u8(offset) != 0 { offset += 1 }
            offset += 1
        }
        if flags & 2 != 0 { offset += 2 }
        return offset
    }

    /// Two header bytes, then deflate.
    static func zlib(_ bytes: Bytes, limit: Int = limit) throws -> Data { try raw(bytes.from(2), limit: limit) }

    static func raw(_ bytes: Bytes, expected: Int = 0, limit: Int = limit) throws -> Data {
        guard bytes.count > 0, let source = bytes.buffer.bindMemory(to: UInt8.self).baseAddress else { throw ReadError.truncated }
        var stream = compression_stream(dst_ptr: UnsafeMutablePointer(bitPattern: 1)!, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw ReadError.damaged("deflate") }
        defer { compression_stream_destroy(&stream) }
        let room = 1 << 18
        let block = UnsafeMutablePointer<UInt8>.allocate(capacity: room)
        defer { block.deallocate() }
        stream.src_ptr = source
        stream.src_size = bytes.count
        var result = Data()
        result.reserveCapacity(min(max(expected, bytes.count * 4), limit))
        while true {
            stream.dst_ptr = block
            stream.dst_size = room
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let made = room - stream.dst_size
            guard result.count + made <= limit else { throw ReadError.tooLarge }
            result.append(block, count: made)
            switch status {
            case COMPRESSION_STATUS_END: return result
            case COMPRESSION_STATUS_OK where made > 0: continue
            default: throw ReadError.truncated
            }
        }
    }
}

/// Reads members out of a ZIP file, the container of many project formats.
struct ZipFile {
    struct Entry { let name: String, method: Int, packed: Int, size: Int, offset: Int, crc: UInt32 }
    let entries: [Entry]
    private let bytes: Bytes

    static func isZip(_ bytes: Bytes) -> Bool { bytes.starts(with: [0x50, 0x4b, 3, 4]) }

    init(_ bytes: Bytes) throws {
        self.bytes = bytes
        // The directory's address is in a record at the end, before a comment
        // of at most 65,535 bytes.
        var end = bytes.count - 22
        let stop = max(0, end - 65_535)
        while end >= stop, try bytes.le32(end) != 0x0605_4b50 { end -= 1 }
        guard end >= stop, end >= 0 else { throw ReadError.truncated }
        var total = try bytes.le16(end + 10), directory = try bytes.le32(end + 16)
        if total == 0xffff || directory == 0xffff_ffff, end >= 20, try bytes.le32(end - 20) == 0x0706_4b50 {
            let large = try bytes.le64(end - 12)
            guard try bytes.le32(large) == 0x0606_4b50 else { throw ReadError.damaged("zip64") }
            total = try bytes.le64(large + 32)
            directory = try bytes.le64(large + 48)
        }
        var found: [Entry] = [], place = directory
        for _ in 0..<min(total, 200_000) {
            guard try bytes.le32(place) == 0x0201_4b50 else { throw ReadError.damaged("zip directory") }
            let nameLength = try bytes.le16(place + 28), extraLength = try bytes.le16(place + 30), commentLength = try bytes.le16(place + 32)
            var packed = try bytes.le32(place + 20), size = try bytes.le32(place + 24), offset = try bytes.le32(place + 42)
            let name = String(decoding: try bytes.slice(place + 46, nameLength).buffer, as: UTF8.self)
            var extra = place + 46 + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let id = try bytes.le16(extra), length = try bytes.le16(extra + 2)
                if id == 1 {
                    var field = extra + 4
                    if size == 0xffff_ffff { size = try bytes.le64(field); field += 8 }
                    if packed == 0xffff_ffff { packed = try bytes.le64(field); field += 8 }
                    if offset == 0xffff_ffff { offset = try bytes.le64(field) }
                }
                extra += 4 + length
            }
            found.append(Entry(name: name, method: try bytes.le16(place + 10), packed: packed, size: size, offset: offset, crc: try bytes.integer(place + 16, as: UInt32.self, big: false)))
            place = extraEnd + commentLength
        }
        entries = found
    }

    func entry(_ name: String) -> Entry? { entries.first { $0.name == name } ?? entries.first { $0.name.lowercased() == name.lowercased() } }

    func read(_ name: String, limit: Int = 256 << 20) throws -> Data? { try entry(name).map { try read($0, limit: limit) } }

    func read(_ entry: Entry, limit: Int = 256 << 20) throws -> Data {
        guard entry.size <= limit else { throw ReadError.tooLarge }
        guard try bytes.le32(entry.offset) == 0x0403_4b50 else { throw ReadError.damaged("zip member") }
        let start = entry.offset + 30 + (try bytes.le16(entry.offset + 26)) + (try bytes.le16(entry.offset + 28))
        let packed = try bytes.slice(start, entry.packed)
        switch entry.method {
        case 0: return packed.data
        case 8: return entry.size == 0 ? Data() : try Inflate.raw(packed, expected: entry.size, limit: limit)
        default: throw ReadError.unsupported("zip method \(entry.method)")
        }
    }
}
