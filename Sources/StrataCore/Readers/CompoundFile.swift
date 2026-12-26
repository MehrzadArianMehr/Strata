import Foundation

/// A compound file: one file that holds folders and streams, as Microsoft
/// invented it for Office and many Windows programs still use it.
struct CompoundFile {
    struct Entry {
        /// Folders and name, with slashes between.
        let path: String
        let start: Int, size: Int, isFolder: Bool
    }

    static let sign: [UInt8] = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]
    static func isOne(_ bytes: Bytes) -> Bool { bytes.starts(with: sign) }

    private(set) var entries: [Entry] = []
    private let bytes: Bytes, sector: Int, small: Int, limit: Int
    private var table: [UInt32] = [], smallTable: [UInt32] = [], smallContent = Data()

    init(_ bytes: Bytes) throws {
        guard Self.isOne(bytes) else { throw bytes.count < 8 ? ReadError.truncated : ReadError.damaged("not a compound file") }
        self.bytes = bytes
        let shift = try bytes.le16(30), smallShift = try bytes.le16(32)
        guard shift == 9 || shift == 12, smallShift == 6 else { throw ReadError.damaged("sector size") }
        (sector, small, limit) = (1 << shift, 1 << smallShift, try bytes.le32(56))

        // The first 109 sectors of the table are in the header, the rest in a chain.
        var parts = try (0..<109).map { try bytes.le32(76 + $0 * 4) }, next = try bytes.le32(68), seen = 0
        while next < Self.last, seen < bytes.count / sector {
            let place = try place(of: next)
            parts += try (0..<sector / 4 - 1).map { try bytes.le32(place + $0 * 4) }
            next = try bytes.le32(place + sector - 4)
            seen += 1
        }
        table.reserveCapacity(bytes.count / sector + sector / 4)
        for part in parts where part < Self.last {
            guard table.count < bytes.count / sector + sector / 4 else { break }
            let place = try place(of: part)
            for index in 0..<sector / 4 { table.append(try bytes.integer(place + index * 4, big: false)) }
        }

        let folder = Bytes(try chain(try bytes.le32(48), size: nil))
        try readFolder(folder)
        guard let root = folder.count >= 128 ? Entry(path: "", start: try folder.le32(116), size: try folder.le32(120), isFolder: true) : nil else { throw ReadError.truncated }
        if root.size > 0 {
            smallContent = try chain(root.start, size: root.size)
            let list = Bytes(try chain(try bytes.le32(60), size: nil))
            smallTable = try (0..<list.count / 4).map { try list.integer($0 * 4, big: false) }
        }
    }

    /// Numbers from here on mean the end, an empty sector and so on.
    private static let last = 0xffff_fffa

    private func place(of sector: Int) throws -> Int {
        let place = (sector + 1) * self.sector
        guard place + self.sector <= bytes.count else { throw ReadError.truncated }
        return place
    }

    /// The content of a chain of sectors.
    private func chain(_ start: Int, size: Int?, limit: Int = Inflate.limit) throws -> Data {
        guard (size ?? 0) <= min(bytes.count, limit) else { throw (size ?? 0) > limit ? ReadError.tooLarge : ReadError.truncated }
        var result = Data(capacity: size ?? sector), next = start, seen = 0
        while next < Self.last, size.map({ result.count < $0 }) ?? true {
            guard next < table.count, seen <= table.count else { throw ReadError.damaged("sector chain") }
            // The last sector of the file may be shorter than the others.
            let place = (next + 1) * sector, length = min(sector, (size ?? .max) - result.count, max(0, bytes.count - place))
            guard length > 0 else { throw ReadError.truncated }
            result.append(try bytes.slice(place, length).data)
            next = Int(table[next])
            seen += 1
        }
        if let size, result.count < size { throw ReadError.damaged("sector chain") }
        return result
    }

    private mutating func readFolder(_ folder: Bytes) throws {
        let count = folder.count / 128
        // Every folder is a tree of its own, sorted by name.
        var open: [(index: Int, parent: String)] = [], seen = Set<Int>()
        guard count > 0 else { return }
        open.append((try folder.le32(76), ""))
        while let (index, parent) = open.popLast() {
            guard index < count, seen.insert(index).inserted, parent.count < 2000 else { continue }
            let place = index * 128, length = min(64, try folder.le16(place + 64)), type = try folder.u8(place + 66)
            let name = try folder.text(place, max(0, length - 2), .utf16LittleEndian), path = parent.isEmpty ? name : "\(parent)/\(name)"
            open.append((try folder.le32(place + 68), parent))
            open.append((try folder.le32(place + 72), parent))
            if type == 1 { open.append((try folder.le32(place + 76), path)) }
            if type == 1 || type == 2 { entries.append(Entry(path: path, start: try folder.le32(place + 116), size: sector == 512 ? try folder.le32(place + 120) : try folder.le64(place + 120), isFolder: type == 1)) }
        }
        entries.sort { $0.path < $1.path }
    }

    /// The stream with this name, or nil when there is none.
    func read(_ path: String, limit: Int = 256 << 20) throws -> Bytes? { try entries.first { $0.path == path && !$0.isFolder }.map { try read($0, limit: limit) } }

    func read(_ entry: Entry, limit: Int = 256 << 20) throws -> Bytes {
        guard entry.size < self.limit else { return Bytes(try chain(entry.start, size: entry.size, limit: limit)) }
        // Short streams share the sectors of one long one.
        let content = Bytes(smallContent)
        var result = Data(capacity: entry.size), next = entry.start
        while result.count < entry.size {
            guard next < smallTable.count else { throw ReadError.damaged("sector chain") }
            result.append(try content.slice(next * small, min(small, entry.size - result.count)).data)
            next = Int(smallTable[next])
        }
        return Bytes(result)
    }
}

/// Title, author, preview and so on, as many Windows programs keep them.
struct PropertySet {
    enum Value { case text(String), number(Double), data(Bytes), list([Value]) }

    /// Values by number, for each section by its ID.
    private(set) var sections: [String: [Int: Value]] = [:]
    /// The values of the first section.
    private(set) var first: [Int: Value] = [:]

    init(_ bytes: Bytes) throws {
        guard try bytes.le16(0) == 0xfffe else { throw ReadError.damaged("properties") }
        let count = min(try bytes.le32(24), 16)
        for index in 0..<count {
            let head = 28 + index * 20, start = try bytes.le32(head + 16)
            let id = try (0..<16).map { String(format: "%02x", try bytes.u8(head + $0)) }.joined()
            let pairs = min(try bytes.le32(start + 4), 4096)
            var places: [Int: Int] = [:]
            for pair in 0..<pairs { places[try bytes.le32(start + 8 + pair * 8)] = start + (try bytes.le32(start + 12 + pair * 8)) }
            // The first value says how text is written.
            let page = places[1].flatMap { try? bytes.le16($0 + 4) } ?? 1252
            var values: [Int: Value] = [:]
            for (number, place) in places where number > 1 { if let value = try? Self.value(bytes, place, page) { values[number] = value.value } }
            sections[id] = values
            if index == 0 { first = values }
        }
    }

    private static func value(_ bytes: Bytes, _ place: Int, _ page: Int, type: Int? = nil, depth: Int = 0) throws -> (value: Value, end: Int) {
        let kind = try type ?? bytes.le16(place), start = type == nil ? place + 4 : place
        guard depth < 4 else { throw ReadError.damaged("properties") }
        // A list has its length first.
        if kind & 0x1000 != 0 {
            var place = start + 4, values: [Value] = []
            for _ in 0..<min(try bytes.le32(start), 100_000) {
                let next = try value(bytes, place, page, type: kind & 0xfff == 12 ? nil : kind & 0xfff, depth: depth + 1)
                values.append(next.value)
                place = next.end
            }
            return (.list(values), place)
        }
        switch kind {
        case 2: return (.number(Double(Int16(truncatingIfNeeded: try bytes.le16(start)))), start + 4)
        case 3: return (.number(Double(Int32(truncatingIfNeeded: try bytes.le32(start)))), start + 4)
        case 5: return (.number(try bytes.double(start, big: false)), start + 8)
        case 11: return (.number(try bytes.le16(start) == 0 ? 0 : 1), start + 4)
        case 19: return (.number(Double(try bytes.le32(start))), start + 4)
        case 30:
            let length = try bytes.le32(start), content = try bytes.slice(start + 4, length)
            // In lists, texts follow each other without gaps.
            return (.text(text(content, page)), start + 4 + (depth > 0 && type != nil ? length : (length + 3) & ~3))
        case 31:
            let length = try bytes.le32(start) * 2
            return (.text(try bytes.text(start + 4, length, .utf16LittleEndian).trimmingCharacters(in: ["\0"])), start + 4 + (length + 3) & ~3)
        case 71:
            let length = try bytes.le32(start)
            return (.data(try bytes.slice(start + 4, length)), start + 4 + length)
        default: throw ReadError.unsupported("property type")
        }
    }

    private static func text(_ bytes: Bytes, _ page: Int) -> String {
        let data = bytes.data.prefix { $0 != 0 || page == 1200 }
        let encoding = page == 65001 ? String.Encoding.utf8 : page == 1200 ? .utf16LittleEndian : String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringConvertWindowsCodepageToEncoding(UInt32(page))))
        return (String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)).trimmingCharacters(in: ["\0"])
    }

    func text(_ number: Int, in section: String? = nil) -> String? {
        guard case .text(let text) = (section.map { sections[$0] ?? [:] } ?? first)[number], !text.isEmpty else { return nil }
        return text
    }

    /// The picture that the Windows desktop shows for the file.
    var preview: Data? {
        for section in [first] + sections.values { if case .data(let content) = section[17], let picture = Picture.find(in: content) { return picture } }
        return nil
    }

    /// What a document consists of, by headings such as "Objects".
    var contents: [(heading: String, names: [String])] {
        guard case .list(let headings) = first[12], case .list(let names) = first[13] else { return [] }
        var place = 0, result: [(String, [String])] = []
        for index in stride(from: 0, to: headings.count - 1, by: 2) {
            guard case .text(let heading) = headings[index], case .number(let count) = headings[index + 1], count >= 0, count <= Double(names.count - place) else { break }
            result.append((heading, names[place..<place + Int(count)].compactMap { if case .text(let name) = $0 { name } else { nil } }))
            place += Int(count)
        }
        return result
    }
}
