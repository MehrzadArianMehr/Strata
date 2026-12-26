import Foundation

/// A binary property list whose objects point to each other, as Apple's
/// archiver writes it. Foundation reads the list, but hides the pointers.
struct KeyedArchive {
    /// An object, or nothing. Pointers are followed on the way.
    struct Value {
        fileprivate let archive: KeyedArchive?, object: Any?

        subscript(_ key: String) -> Value { Value(archive: archive, object: archive?.follow((object as? [String: Any])?[key])) }
        var list: [Value] { ((object as? [Any]) ?? (self["NS.objects"].object as? [Any]) ?? []).map { Value(archive: archive, object: archive?.follow($0)) } }
        var text: String? { (object as? String ?? self["NS.string"].object as? String).flatMap { $0 == "$null" ? nil : $0 } }
        var number: Double? { object as? Double }
        var isTrue: Bool { (number ?? 0) != 0 }
        var data: Data? { object as? Data ?? self["NS.data"].object as? Data }
        /// The name of the object's class.
        var type: String? { self["$class"]["$classname"].text }
    }

    private struct Pointer { let index: Int }

    private let bytes: Bytes
    private var objects: [Any] = [], width = 1, places: [Int] = []

    /// Starts at the object the archive is about.
    static func root(_ data: Data) throws -> Value {
        var archive = KeyedArchive(bytes: Bytes(data))
        guard let list = try archive.readList() as? [String: Any], let objects = list["$objects"] as? [Any], let top = list["$top"] as? [String: Any] else { throw ReadError.damaged("archive") }
        archive.objects = objects
        return Value(archive: archive, object: archive.follow(top["root"] ?? top.values.first))
    }

    private init(bytes: Bytes) { self.bytes = bytes }

    private func follow(_ object: Any?) -> Any? {
        guard let pointer = object as? Pointer else { return object }
        return objects.indices.contains(pointer.index) ? objects[pointer.index] : nil
    }

    // MARK: - Reading the list

    /// The last 32 bytes tell where a table with the place of each object is.
    private mutating func readList() throws -> Any? {
        guard bytes.starts(with: "bplist0") else { throw ReadError.damaged("not a property list") }
        let end = bytes.count - 32, size = try bytes.u8(end + 6), count = try bytes.be64(end + 8), top = try bytes.be64(end + 16), table = try bytes.be64(end + 24)
        width = Int(try bytes.u8(end + 7))
        guard count <= bytes.count, top < count else { throw ReadError.damaged("property list") }
        places = try (0..<count).map { try number(table + $0 * Int(size), Int(size)) }
        return try object(top, depth: 0)
    }

    private func number(_ place: Int, _ length: Int) throws -> Int {
        guard (1...8).contains(length) else { throw ReadError.damaged("property list") }
        let value = try bytes.slice(place, length).buffer.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int(truncatingIfNeeded: value)
    }

    private func object(_ index: Int, depth: Int) throws -> Any? {
        guard places.indices.contains(index), depth < 40 else { throw ReadError.damaged("property list") }
        var place = places[index]
        let marker = Int(try bytes.u8(place)), kind = marker >> 4
        var length = marker & 15
        place += 1
        if length == 15, kind >= 4, kind != 8 {
            // A longer length is a number of its own.
            let size = 1 << (Int(try bytes.u8(place)) & 15)
            length = try number(place + 1, size)
            place += 1 + size
        }
        guard length >= 0, length <= bytes.count else { throw ReadError.damaged("property list") }
        switch kind {
        case 0: return marker == 9 ? 1.0 : marker == 8 ? 0.0 : nil
        case 1: return Double(try number(length == 4 ? place + 8 : place, length == 4 ? 8 : 1 << length))
        case 2, 3: return length == 2 ? Double(try bytes.float(place, big: true)) : try bytes.double(place, big: true)
        case 4: return try bytes.slice(place, length).data
        case 5: return String(decoding: try bytes.slice(place, length).buffer, as: UTF8.self)
        case 6: return try bytes.text(place, length * 2, .utf16BigEndian)
        case 8: return Pointer(index: try number(place, length + 1))
        case 10, 12: return try (0..<length).map { try object(try number(place + $0 * width, width), depth: depth + 1) ?? Double.nan }
        case 13:
            var values: [String: Any] = [:]
            for entry in 0..<length {
                guard let key = try object(try number(place + entry * width, width), depth: depth + 1) as? String else { continue }
                values[key] = try object(try number(place + (length + entry) * width, width), depth: depth + 1)
            }
            return values
        default: throw ReadError.damaged("property list")
        }
    }
}
