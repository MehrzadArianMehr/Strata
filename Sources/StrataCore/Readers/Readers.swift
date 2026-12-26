import Foundation

/// What a reader found in one saved project.
struct Reading {
    var info: ProjectInfo?
    /// A picture stored in the project itself: PNG, JPEG or anything else
    /// macOS can open.
    var preview: Data?
    /// The file ends too early, so its app may still be writing it.
    var isCutOff = false
}

/// The file or package a reader looks at. It is Strata's own copy, so nobody
/// changes it meanwhile.
struct Source {
    /// Strata's copy. Its name means nothing.
    let file: URL
    /// The inside of a gzip file that is already unpacked.
    let content: Data?
    /// Where the project really is. Only for its name, and for finding files
    /// beside it.
    let original: URL
    let app: CatalogApp

    var name: String { original.deletingPathExtension().lastPathComponent }
    var type: String { original.pathExtension.lowercased() }

    /// The first of these paths that leads to a file, or else the first one.
    /// Projects often store both a full path and one from their own folder.
    func locate(_ paths: [String?]) -> String? {
        let paths = paths.compactMap(\.self).filter { !$0.isEmpty }
        let folder = original.deletingLastPathComponent()
        return paths.first { FileManager.default.fileExists(atPath: History.locate($0, from: folder).path) } ?? paths.first
    }

    func bytes() throws -> Bytes { try content.map { Bytes($0) } ?? Bytes(mapping: file) }

    /// A member of a package, as bytes. Throws when it isn't there.
    func bytes(_ member: String) throws -> Bytes {
        let place = file.appending(path: member)
        var info = stat()
        guard lstat(place.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ReadError.damaged("\(member) is missing") }
        return try Bytes(mapping: place)
    }

    /// The document as XML, unpacked first when it is a gzip file.
    func xml(skipping: Set<String> = [], folding: Set<String> = []) throws -> XMLNode {
        var bytes = try bytes()
        if Inflate.isGzip(bytes) { bytes = Bytes(try Inflate.gzip(bytes)) }
        return try XMLTree.parse(bytes.data, skipping: skipping, folding: folding)
    }

    func json() throws -> JSON {
        let bytes = try bytes()
        guard bytes.count > 0 else { throw ReadError.truncated }
        return try JSON(bytes.data)
    }
}

/// Reads the projects of one app or one family of formats.
typealias Reader = @Sendable (Source) throws -> Reading

enum Readers {
    /// Goes up when readers understand more, so that older versions are read
    /// again before they are compared with new ones.
    static let generation = 1

    /// Readers by the name the catalog gives them.
    static let all = [music, video, threeD, design].reduce(into: [:]) { $0.merge($1) { first, _ in first } }

    /// Never fails: a project nobody can look into is still worth keeping.
    static func read(_ file: URL, content: Data? = nil, original: URL, app: CatalogApp) -> Reading {
        guard let name = app.reader, let reader = all[name] else { return Reading() }
        do {
            var reading = try reader(Source(file: file, content: content, original: original, app: app))
            reading.info?.finish()
            if reading.info?.isEmpty == true { reading.info = nil }
            return reading
        } catch ReadError.truncated { return Reading(isCutOff: true) } catch { return Reading() }
    }

    // MARK: - Wording

    static func tempo(_ value: Double) -> String { "\(number(value)) BPM" }

    /// At most `digits` decimals, and never "-0".
    static func number(_ value: Double, _ digits: Int = 2) -> String {
        guard value.isFinite else { return "–" }
        // Large projects need a million of these, and formatting is slow.
        let scale = [1.0, 10, 100, 1000][min(max(digits, 0), 3)], scaled = (value * scale).rounded()
        if digits <= 3, abs(scaled) < 1e15 {
            let whole = Int(abs(scaled)) / Int(scale), rest = Int(abs(scaled)) % Int(scale)
            let sign = scaled < 0 ? "-" : ""
            if rest == 0 { return "\(sign)\(whole)" }
            var decimals = String(rest + Int(scale)).dropFirst()
            while decimals.last == "0" { decimals.removeLast() }
            return "\(sign)\(whole).\(decimals)"
        }
        let text = value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never).locale(Locale(identifier: "en_US_POSIX")))
        return text == "-0" ? "0" : text
    }

    /// "1:02:03.5" from seconds.
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "–" }
        let tenths = Int((seconds * 10).rounded()), whole = tenths / 10, rest = tenths % 10
        let minutes = whole / 60 % 60, tail = String(format: "%02d", whole % 60) + (rest > 0 ? ".\(rest)" : "")
        return whole >= 3600 ? "\(whole / 3600):\(String(format: "%02d", minutes)):\(tail)" : "\(minutes):\(tail)"
    }

    /// "-3.2 dB" from a linear gain.
    static func decibels(_ gain: Double) -> String { gain <= 0.0003 ? "-∞ dB" : "\(number(20 * log10(gain), 1)) dB" }

    static func size(_ width: Int, _ height: Int) -> String { "\(width) × \(height)" }

    static func rate(_ frames: Double) -> String { "\(number(frames, 3)) fps" }

    static func count(_ number: Int, _ thing: String) -> String { "\(number) \(number == 1 ? thing : ProjectInfo.plural(thing))" }

    // MARK: - Checksums

    /// A short checksum that stays the same from one run to the next.
    static func mark(_ bytes: Bytes) -> String { withExtendedLifetime(bytes) { mark(bytes.buffer) } }
    static func mark(_ data: Data) -> String { data.withUnsafeBytes { mark($0) } }
    static func mark(_ text: String) -> String { mark(Data(text.utf8)) }

    /// FNV-1a over eight bytes at a time.
    static func mark(_ buffer: UnsafeRawBufferPointer) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ UInt64(buffer.count), i = 0
        while i + 8 <= buffer.count {
            hash = (hash ^ UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: i, as: UInt64.self))) &* 0x0000_0100_0000_01b3
            hash ^= hash >> 29
            i += 8
        }
        while i < buffer.count {
            hash = (hash ^ UInt64(buffer[i])) &* 0x0000_0100_0000_01b3
            i += 1
        }
        hash ^= hash >> 32
        return String(hash, radix: 36)
    }
}

extension Bytes {
    /// How often `pattern` occurs.
    func occurrences(of pattern: String) -> Int {
        var count = 0, place = 0
        while let hit = find(pattern, from: place) {
            count += 1
            place = hit + pattern.utf8.count
        }
        return count
    }
}

/// JSON without the casting.
struct JSON {
    private let value: Any?

    init(_ data: Data) throws {
        do { value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) } catch {
            // A file cut off in the middle ends without its closing bracket.
            let last = data.last { $0 > 32 }
            throw last == UInt8(ascii: "}") || last == UInt8(ascii: "]") ? ReadError.damaged("JSON") : ReadError.truncated
        }
    }

    private init(any: Any?) { value = any }

    subscript(_ key: String) -> JSON { JSON(any: (value as? [String: Any])?[key]) }
    subscript(_ index: Int) -> JSON { list.indices.contains(index) ? list[index] : JSON(any: nil) }
    var exists: Bool { value != nil && !(value is NSNull) }
    var list: [JSON] { (value as? [Any])?.map { JSON(any: $0) } ?? [] }
    var keys: [String] { (value as? [String: Any])?.keys.sorted() ?? [] }
    var text: String? { value as? String }
    /// A number, also when it is written as text.
    var number: Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        return (value as? String).flatMap(Double.init)
    }
    var int: Int? { number.flatMap { $0.isFinite ? Int(exactly: $0.rounded()) : nil } }
    var bool: Bool? { (value as? NSNumber)?.boolValue }
    /// Text, or a number as text. For IDs, which may be either.
    var id: String? { text ?? (value as? NSNumber).map(\.stringValue) }
    /// A checksum of everything inside.
    var mark: String? {
        guard let value, let data = try? JSONSerialization.data(withJSONObject: [value], options: .sortedKeys) else { return nil }
        return Readers.mark(data)
    }
}
