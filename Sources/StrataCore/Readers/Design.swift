import Foundation

extension Readers {
    static let design: [String: Reader] = [
        "photoshop": Photoshop.read, "illustrator": Illustrator.read, "indesign": InDesign.read, "affinity": Affinity.read,
        "figma": Figma.read, "sketch": Sketch.read, "xd": AdobeXD.read,
        "krita": Krita.read, "gimp": GIMP.read, "procreate": Procreate.read, "clipstudio": ClipStudio.read, "pixelmator": Pixelmator.read, "aseprite": Aseprite.read,
        "picture": Pictured.read,
    ]

    /// Longer texts are cut in lists.
    private static let textLimit = 120

    /// Adds what a text says, on one line. When it is too long to show, its
    /// end becomes a checksum, so that no edit goes unnoticed.
    static func add(text: String, to facts: inout [ProjectInfo.Fact], _ marks: inout [String: String], as name: String = "Text") {
        let line = text.split { $0.isWhitespace || $0.isNewline || $0 == "\u{3}" }.joined(separator: " ")
        guard !line.isEmpty else { return }
        let start = line.prefix(textLimit)
        facts.append(.init(name, start.endIndex == line.endIndex ? line : start + "…"))
        if start.endIndex < line.endIndex { marks["Rest of the \(name.lowercased())"] = mark(String(line[start.endIndex...])) }
    }

    static func percent(_ share: Double) -> String { "\(number(share * 100, 0))%" }
}

extension Source {
    func zip() throws -> ZipFile {
        let bytes = try bytes()
        guard bytes.count > 0 else { throw ReadError.truncated }
        guard ZipFile.isZip(bytes) else { throw ReadError.damaged("not a ZIP file") }
        return try ZipFile(bytes)
    }
}

extension ZipFile {
    func xml(_ name: String, skipping: Set<String> = [], folding: Set<String> = []) throws -> XMLNode {
        guard let data = try read(name) else { throw ReadError.damaged("\(name) is missing") }
        return try XMLTree.parse(data, skipping: skipping, folding: folding)
    }

    func json(_ name: String) throws -> JSON {
        guard let data = try read(name) else { throw ReadError.damaged("\(name) is missing") }
        return try JSON(data)
    }

    /// The first of these pictures that is there.
    func picture(_ names: [String]) -> Data? { names.lazy.compactMap { try? read($0) }.first { !$0.isEmpty } }
}

/// Walks through bytes from front to back.
struct ByteCursor {
    let bytes: Bytes
    let isBig: Bool
    private(set) var place = 0

    init(_ bytes: Bytes, big: Bool, at place: Int = 0) { self.bytes = bytes; isBig = big; self.place = max(0, min(place, bytes.count)) }

    var left: Int { bytes.count - place }

    mutating func take(_ length: Int) throws -> Bytes {
        let part = try bytes.slice(place, length)
        place += length
        return part
    }

    mutating func skip(_ length: Int) throws { _ = try take(length) }
    /// Moves on to the next multiple of `size`, as far as there is one.
    mutating func align(_ size: Int) { place = min(bytes.count, (place + size - 1) / size * size) }

    mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let value = try bytes.integer(place, as: type, big: isBig)
        place += MemoryLayout<T>.size
        return value
    }

    mutating func u8() throws -> Int { Int(try integer(UInt8.self)) }
    mutating func u16() throws -> Int { Int(try integer(UInt16.self)) }
    mutating func i16() throws -> Int { Int(try integer(Int16.self)) }
    mutating func u32() throws -> Int { Int(try integer(UInt32.self)) }
    mutating func i32() throws -> Int { Int(try integer(Int32.self)) }
    mutating func u64() throws -> Int {
        guard let value = Int(exactly: try integer(UInt64.self)) else { throw ReadError.truncated }
        return value
    }
    mutating func float() throws -> Double { Double(Float(bitPattern: try integer(UInt32.self))) }
    mutating func double() throws -> Double { Double(bitPattern: try integer(UInt64.self)) }
    mutating func text(_ length: Int, _ encoding: String.Encoding = .isoLatin1) throws -> String { String(data: try take(length).data, encoding: encoding) ?? "" }

    /// A number in groups of seven bits, lowest first.
    mutating func varint() throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: UInt64(0), to: 70, by: 7) {
            let byte = UInt64(try u8())
            if shift < 64 { value |= (byte & 0x7f) << shift }
            if byte & 0x80 == 0 { return value }
        }
        throw ReadError.damaged("number")
    }
}
