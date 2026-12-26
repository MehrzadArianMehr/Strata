import Foundation

/// The container of a .blend file: pieces of Blender's memory, one after the
/// other, and near the end a description of every structure in them (the
/// "DNA"). Names and places of values come from there, so that one reader
/// does for all versions.
final class BlendFile {
    struct Block { let code: UInt32, shape: Int, count: Int, address: UInt64, start: Int, length: Int, owner: Int }
    struct Field { let name: String, type: String, offset: Int, size: Int, count: Int, pointers: Int }
    final class Shape {
        let name: String, size: Int, fields: [Field]
        private let places: [String: Int]
        init(name: String, size: Int, fields: [Field]) {
            (self.name, self.size, self.fields) = (name, size, fields)
            places = Dictionary(fields.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { first, _ in first })
        }
        subscript(_ name: String) -> Field? { places[name].map { fields[$0] } }
    }

    let bytes: Bytes, isBig: Bool, wide: Bool
    /// 405 is Blender 4.5.
    let version: Int
    private(set) var blocks: [Block] = []
    /// The blocks that begin a named thing, such as an object. What belongs
    /// to it follows directly.
    private(set) var things: [Int] = []
    private(set) var shapes: [Shape] = []
    private var shapeNumbers: [String: Int] = [:]
    private var places: [UInt64: Int] = [:]
    /// Addresses that were used again for something else.
    private var twins: [UInt64: [Int]] = [:]

    static func isBlend(_ bytes: Bytes) -> Bool { bytes.starts(with: "BLENDER") }

    init(_ bytes: Bytes) throws {
        guard Self.isBlend(bytes) else { throw ReadError.damaged("not a Blender file") }
        self.bytes = bytes
        // Blender 5 made room for larger blocks. Its header tells its length.
        let isNew = (48...57).contains(try bytes.u8(7))
        wide = try isNew || bytes.u8(7) == 45
        isBig = try !isNew && bytes.u8(8) == 86
        guard let version = Int(try bytes.text(isNew ? 13 : 9, isNew ? 4 : 3)), let start = isNew ? Int(try bytes.text(7, 2)) : 12 else { throw ReadError.damaged("Blender version") }
        self.version = version
        try readBlocks(start, isNew)
        guard let dna = blocks.last(where: { $0.code == Self.code("DNA1") }) else { throw ReadError.truncated }
        try readShapes(bytes.slice(dna.start, dna.length))
    }

    static func code(_ text: String) -> UInt32 { text.utf8.enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) } }

    private func readBlocks(_ start: Int, _ isNew: Bool) throws {
        var place = start, owner = -1
        let end = Self.code("ENDB"), other = Self.code("DATA")
        while true {
            let code = try bytes.integer(place, as: UInt32.self, big: false)
            if code == end { return }
            let shape: Int, count: Int, address: UInt64, length: Int
            if isNew {
                (shape, address) = (try bytes.le32(place + 4), try bytes.integer(place + 8, big: false))
                (length, count) = (try bytes.le64(place + 16), try bytes.le64(place + 24))
                place += 32
            } else {
                let size = wide ? 8 : 4
                (length, shape, count) = (try word(place + 4), try word(place + 8 + size), try word(place + 12 + size))
                address = try wide ? bytes.integer(place + 8, big: isBig) : UInt64(try bytes.integer(place + 8, as: UInt32.self, big: isBig))
                place += 16 + size
            }
            guard length <= bytes.count - place else { throw ReadError.truncated }
            let index = blocks.count
            if code != other {
                // Named things have two letters, helper blocks have four.
                owner = code >> 16 == 0 ? index : -1
                if owner >= 0 { things.append(index) }
            }
            let block = Block(code: code, shape: shape, count: count, address: address, start: place, length: length, owner: owner)
            blocks.append(block)
            if let first = places[block.address] { twins[block.address, default: [first]].append(index) } else { places[block.address] = index }
            place += length
        }
    }

    private func word(_ place: Int) throws -> Int { try isBig ? bytes.be32(place) : bytes.le32(place) }

    // MARK: - DNA

    private func readShapes(_ dna: Bytes) throws {
        var place = 4
        func number() throws -> Int { defer { place += 4 }; return try isBig ? dna.be32(place) : dna.le32(place) }
        func half() throws -> Int { defer { place += 2 }; return try isBig ? dna.be16(place) : dna.le16(place) }
        func section(_ name: String) throws {
            place = (place + 3) & ~3
            guard try dna.text(place, 4) == name else { throw ReadError.damaged("Blender DNA") }
            place += 4
        }
        func texts() throws -> [String] {
            try (0..<checked(number(), 1)).map { _ in
                let text = try dna.cString(place, limit: 512)
                place += text.utf8.count + 1
                return text
            }
        }
        func checked(_ count: Int, _ size: Int) throws -> Int {
            guard count <= (dna.count - place) / size else { throw ReadError.damaged("Blender DNA") }
            return count
        }
        try section("NAME")
        let names = try texts().map(Self.parse)
        try section("TYPE")
        let types = try texts()
        try section("TLEN")
        let sizes = try types.map { _ in try half() }
        try section("STRC")
        let pointer = wide ? 8 : 4
        for index in 0..<(try checked(number(), 4)) {
            let type = try half(), count = try checked(half(), 4)
            guard types.indices.contains(type) else { throw ReadError.damaged("Blender DNA") }
            var fields: [Field] = [], offset = 0
            fields.reserveCapacity(count)
            for _ in 0..<count {
                let type = try half(), name = try half()
                guard types.indices.contains(type), names.indices.contains(name) else { throw ReadError.damaged("Blender DNA") }
                let (text, count, pointers) = names[name], size = (pointers > 0 ? pointer : sizes[type]) * count
                fields.append(Field(name: text, type: types[type], offset: offset, size: size, count: count, pointers: pointers))
                offset += size
            }
            shapes.append(Shape(name: types[type], size: sizes[type], fields: fields))
            shapeNumbers[types[type]] = index
        }
    }

    /// "*mat[4]" is four pointers called mat.
    private static func parse(_ name: String) -> (String, Int, Int) {
        let pointers = name.hasPrefix("(") ? 1 : name.prefix { $0 == "*" }.count
        let parts = name.drop { $0 == "*" || $0 == "(" }.split(separator: "[")
        let count = parts.dropFirst().reduce(1) { min($0 * min(Int($1.dropLast()) ?? 1, 0xffff), 0xffff) }
        return (String((parts.first ?? "").prefix { $0 != ")" }), count, pointers)
    }

    // MARK: - Finding things

    /// The block that was at an address, near `owner` when there are several.
    func find(_ address: UInt64, near owner: Int) -> Int? {
        guard address != 0, let place = places[address] else { return nil }
        return twins[address]?.first { blocks[$0].owner == owner } ?? place
    }

    func shape(_ name: String) -> Shape? { shapeNumbers[name].map { shapes[$0] } }
    func shape(of block: Int) -> Shape? { shapes.indices.contains(blocks[block].shape) ? shapes[blocks[block].shape] : nil }

    /// The first record in a block, or the one at `index`. `type` helps with
    /// files that don't say what is in the block.
    func record(_ block: Int, _ index: Int = 0, as type: String? = nil) -> BlendRecord? {
        let place = blocks[block]
        var shape = shape(of: block)
        if let type, place.shape == 0 || shape == nil, let known = self.shape(type) { shape = known }
        guard let shape, shape.size > 0, index >= 0, index < place.length / shape.size else { return nil }
        return BlendRecord(file: self, shape: shape, start: place.start + index * shape.size, owner: place.owner)
    }

    /// What belongs to a named thing, by structure.
    func parts(of thing: Int) -> [String: [Int]] {
        var parts: [String: [Int]] = [:], index = thing + 1
        while index < blocks.count, blocks[index].owner == thing {
            parts[shape(of: index)?.name ?? "", default: []].append(index)
            index += 1
        }
        return parts
    }

    func content(_ block: Int) -> Bytes? { try? bytes.slice(blocks[block].start, blocks[block].length) }

    // MARK: - Checksums

    /// A checksum of the values called `names` in all records of a block, or
    /// of the whole block when it is plain data.
    func mark(_ block: Int, _ names: [String]? = nil) -> String {
        guard let content = content(block) else { return "" }
        guard let names, let shape = shape(of: block), shape.size > 0 else { return Readers.mark(content) }
        let ranges = names.compactMap { shape[$0] }.map { ($0.offset, $0.size) }.filter { $0.0 + $0.1 <= shape.size }
        let size = ranges.reduce(0) { $0 + $1.1 }, count = content.count / shape.size
        guard size > 0, count > 0, let source = content.buffer.baseAddress else { return "" }
        return withExtendedLifetime(content) {
            Readers.mark(Data(count: size * count) { target in
                var to = 0
                for index in 0..<count {
                    for (offset, size) in ranges {
                        memcpy(target + to, source + index * shape.size + offset, size)
                        to += size
                    }
                }
            })
        }
    }

    /// Never worth a "changed": links back, what the screen shows, and values
    /// that follow the current frame.
    private static let unimportant: Set<String> = ["prev", "parent", "scene", "runtime", "framenr", "lastframe", "iuser", "sharing_info", "table", "premultable", "changed_timestamp", "cache", "select", "hidden"]

    /// A checksum of a record and all that only it leads to.
    func deepMark(_ address: UInt64, near owner: Int) -> String {
        var seen = Set<Int>(), state = "", waiting = [address]
        while let address = waiting.popLast(), seen.count < 100_000 {
            guard let block = find(address, near: owner), blocks[block].owner == owner, block != owner, seen.insert(block).inserted else { continue }
            guard let shape = shape(of: block), blocks[block].shape != 0 else { state += mark(block) + ","; continue }
            // Pointers differ after every start of Blender.
            let names = shape.fields.filter { $0.pointers == 0 && !$0.name.hasPrefix("_pad") && !$0.name.hasPrefix("pad") && !Self.unimportant.contains($0.name) }
            state += mark(block, names.map(\.name)) + ","
            for index in 0..<min(blocks[block].length / max(shape.size, 1), 10_000) {
                if let record = record(block, index) { waiting += record.pointers(skipping: Self.unimportant).reversed() }
            }
        }
        return Readers.mark(state)
    }
}

extension Data {
    /// `count` bytes that `fill` writes completely.
    fileprivate init(count: Int, _ fill: (UnsafeMutableRawPointer) -> Void) {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: Swift.max(count, 1), alignment: 16)
        fill(memory)
        self.init(bytesNoCopy: memory, count: count, deallocator: .custom { memory, _ in memory.deallocate() })
    }
}

/// One structure in a .blend file. Values that this version doesn't have, or
/// that lie outside the file, are nil.
struct BlendRecord {
    let file: BlendFile, shape: BlendFile.Shape, start: Int, owner: Int

    func number(_ name: String, _ index: Int = 0) -> Double? { shape[name].flatMap { number($0, index) } }

    func number(_ field: BlendFile.Field, _ index: Int = 0) -> Double? { try? value(field, index) }

    private func value(_ field: BlendFile.Field, _ index: Int) throws -> Double? {
        guard field.pointers == 0, index >= 0, index < field.count else { return nil }
        let place = start + field.offset + index * (field.size / field.count), bytes = file.bytes, big = file.isBig
        switch field.type {
        case "float": return try Double(bytes.float(place, big: big))
        case "double": return try bytes.double(place, big: big)
        case "int", "long": return try Double(bytes.integer(place, as: Int32.self, big: big))
        case "ulong", "uint32_t": return try Double(bytes.integer(place, as: UInt32.self, big: big))
        case "short": return try Double(bytes.integer(place, as: Int16.self, big: big))
        case "ushort": return try Double(bytes.integer(place, as: UInt16.self, big: big))
        case "char", "uchar": return try Double(bytes.integer(place, as: UInt8.self, big: big))
        case "int8_t": return try Double(bytes.integer(place, as: Int8.self, big: big))
        case "int64_t", "uint64_t": return try Double(bytes.integer(place, as: Int64.self, big: big))
        default: return nil
        }
    }

    func int(_ name: String, _ index: Int = 0) -> Int? { number(name, index).flatMap { Int(exactly: $0.rounded()) } }
    func flag(_ name: String, _ bit: Int) -> Bool { (int(name) ?? 0) & bit != 0 }

    /// Several numbers, such as a colour or a place.
    func numbers(_ name: String, _ count: Int) -> [Double]? {
        let numbers = (0..<count).compactMap { number(name, $0) }
        return numbers.count == count ? numbers : nil
    }

    func text(_ name: String) -> String? {
        guard let field = shape[name], field.pointers == 0, field.type == "char" else { return nil }
        return (try? file.bytes.cString(start + field.offset, limit: field.size)).flatMap { $0.isEmpty ? nil : $0 }
    }

    func inside(_ name: String, _ index: Int = 0) -> BlendRecord? {
        guard let field = shape[name], field.pointers == 0, index >= 0, index < field.count, let inner = file.shape(field.type) else { return nil }
        return BlendRecord(file: file, shape: inner, start: start + field.offset + index * inner.size, owner: owner)
    }

    func pointer(_ name: String, _ index: Int = 0) -> UInt64 { shape[name].map { pointer($0, index) } ?? 0 }

    private func pointer(_ field: BlendFile.Field, _ index: Int) -> UInt64 {
        guard field.pointers > 0, index < field.count else { return 0 }
        return file.pointer(start + field.offset + index * (file.wide ? 8 : 4))
    }

    /// All pointers of the record, also those in structures inside it.
    func pointers(skipping: Set<String>, depth: Int = 0) -> [UInt64] {
        shape.fields.filter { !skipping.contains($0.name) }.flatMap { field -> [UInt64] in
            if field.pointers == 1 { return (0..<field.count).map { pointer(field, $0) } }
            guard field.pointers == 0, depth < 4, field.size > 7, field.type.first?.isUppercase == true || field.type.first == "b", field.count <= 64 else { return [] }
            return (0..<field.count).flatMap { inside(field.name, $0)?.pointers(skipping: skipping, depth: depth + 1) ?? [] }
        }
    }

    /// What a pointer leads to.
    func target(_ name: String, _ index: Int = 0) -> BlendRecord? {
        file.find(pointer(name, index), near: owner).flatMap { file.record($0, as: shape[name]?.type) }
    }

    /// The number of the named thing a pointer leads to.
    func thing(_ name: String, _ index: Int = 0) -> Int? { file.thing(pointer(name, index)) }

    /// Text that a pointer leads to.
    func targetText(_ name: String, limit: Int = 4096) -> String? {
        guard let block = file.find(pointer(name), near: owner), let content = file.content(block) else { return nil }
        return try? content.cString(0, limit: limit)
    }

    /// The things that a pointer to a row of pointers leads to.
    func row(_ name: String, _ count: Int) -> [Int?] {
        guard let block = file.find(pointer(name), near: owner) else { return [] }
        let size = file.wide ? 8 : 4, place = file.blocks[block]
        return (0..<max(0, min(count, place.length / size))).map { file.thing(file.pointer(place.start + $0 * size)) }
    }

    /// The members of a linked list.
    func list(_ name: String) -> [BlendRecord] {
        var members: [BlendRecord] = [], next = inside(name)?.pointer("first") ?? 0, seen = Set<Int>()
        while let block = file.find(next, near: owner), seen.insert(block).inserted, let record = file.record(block) {
            members.append(record)
            // Every structure in a list starts with the next one's address.
            next = record.shape["next"] != nil ? record.pointer("next") : file.pointer(record.start)
        }
        return members
    }
}

extension BlendFile {
    fileprivate func pointer(_ place: Int) -> UInt64 {
        (wide ? try? bytes.integer(place, as: UInt64.self, big: isBig) : (try? bytes.integer(place, as: UInt32.self, big: isBig)).map(UInt64.init)) ?? 0
    }

    func thing(_ address: UInt64) -> Int? {
        guard let block = find(address, near: -1) else { return nil }
        if blocks[block].owner == block { return block }
        return twins[address]?.first { blocks[$0].owner == $0 }
    }
}
