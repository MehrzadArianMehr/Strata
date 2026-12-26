import Foundation

/// Local copies of Figma, FigJam and Figma Slides files: a ZIP file with a
/// picture and the document, which is packed twice. The document brings a
/// description of its own fields, since they change all the time.
struct Figma {
    static func read(_ source: Source) throws -> Reading {
        var bytes = try source.bytes(), preview: Data?
        if ZipFile.isZip(bytes) {
            let zip = try ZipFile(bytes)
            preview = zip.picture(["thumbnail.png"])
            guard let canvas = try zip.read("canvas.fig", limit: Inflate.limit / 2) else { throw ReadError.damaged("canvas.fig is missing") }
            bytes = Bytes(canvas)
        }
        guard bytes.count > 12 else { throw ReadError.truncated }
        guard try bytes.text(0, 4) == "fig-" else { throw ReadError.damaged("not a Figma file") }
        var figma = Figma()
        // Without the tree there is still the picture.
        do { try figma.read(bytes) } catch ReadError.truncated where preview == nil { throw ReadError.truncated } catch { return Reading(preview: preview) }
        return Reading(info: figma.info, preview: preview)
    }

    private struct Node {
        var id = "", parent = "", position = "", type = "", name = "", text = ""
        var width = 0.0, height = 0.0, x = 0.0, y = 0.0, opacity = 1.0, blend = ""
        var isVisible = true, isLocked = false, isInternal = false, isGroup = false, isSet = false
        var network: Int?, marks: [String: String] = [:]
    }

    private var info = ProjectInfo()

    private mutating func read(_ bytes: Bytes) throws {
        var cursor = ByteCursor(bytes, big: false, at: 12)
        func block() throws -> Bytes {
            let packed = try cursor.take(try cursor.u32()), limit = Inflate.limit / 2
            return Bytes(Zstandard.isPacked(packed) ? try Zstandard.unpack(packed, limit: limit) : try Inflate.raw(packed, limit: limit))
        }
        let schema = try Kiwi(schema: try block())
        var reader = Reader(schema: schema, cursor: ByteCursor(try block(), big: false))
        try reader.message("Message") { reader, field in
            switch field.name {
            case "nodeChanges": for _ in 0..<(try reader.count()) { try reader.node(field.type) }
            case "blobs": for _ in 0..<(try reader.count()) {
                let start = reader.cursor.place
                try reader.skip(field.type)
                reader.blobs.append(try reader.cursor.bytes.slice(start, reader.cursor.place - start))
            }
            default: try reader.skip(field)
            }
        }
        add(reader.nodes, reader.blobs)
    }

    // MARK: - Tree

    private static let kinds = [
        "CANVAS": "page", "SYMBOL": "component", "ROUNDED_RECTANGLE": "rectangle", "REGULAR_POLYGON": "polygon", "BOOLEAN_OPERATION": "combined shape", "SHAPE_WITH_TEXT": "shape", "CODE_BLOCK": "code block",
        "TEXT": "text layer", "STAMP": "stamp", "STICKY": "sticky note",
    ]

    private mutating func add(_ nodes: [Node], _ blobs: [Bytes]) {
        let children = Dictionary(grouping: nodes.filter { $0.type != "DOCUMENT" }, by: \.parent)
        guard let root = nodes.first(where: { $0.type == "DOCUMENT" }) else { return }
        let pages = (children[root.id] ?? []).filter { $0.type == "CANVAS" && !$0.isInternal }.sorted { $0.position.utf8.lexicographicallyPrecedes($1.position.utf8) }
        info.fact("Pages", String(pages.count))
        // Big files are read down to the level that still fits.
        var level = pages, all: [String: [Node]] = [:], count = 0, known = Set<String>()
        while !level.isEmpty {
            count += level.count
            guard count <= ProjectInfo.itemLimit else { info.isPartial = true; break }
            var next: [Node] = []
            for node in level where known.insert(node.id).inserted {
                // Later means higher, and the Layers panel begins at the top.
                all[node.id] = (children[node.id] ?? []).sorted { $1.position.utf8.lexicographicallyPrecedes($0.position.utf8) }
                next += all[node.id] ?? []
            }
            level = next
        }
        info.fact("Layers", String(max(0, known.count - pages.count)))
        var open: [(Node, String?)] = pages.reversed().map { ($0, nil) }
        while let (node, parent) = open.popLast() {
            guard known.remove(node.id) != nil else { continue }
            add(node, parent: parent, blobs)
            open += (all[node.id] ?? []).reversed().map { ($0, node.id) }
        }
    }

    private mutating func add(_ node: Node, parent: String?, _ blobs: [Bytes]) {
        var kind = Self.kinds[node.type] ?? node.type.lowercased().replacingOccurrences(of: "_", with: " "), facts: [ProjectInfo.Fact] = [], marks = node.marks, settings: [String: String] = [:]
        if node.isGroup { kind = "group" } else if node.isSet { kind = "component set" }
        if node.type != "CANVAS", node.width > 0 || node.height > 0 {
            let size = "\(Readers.number(node.width, 1)) × \(Readers.number(node.height, 1))"
            if ["frame", "component", "slide", "section"].contains(kind) { facts.append(.init("Size", size)) } else { settings["Dimensions"] = size }
            settings["Position"] = "\(Readers.number(node.x, 1)), \(Readers.number(node.y, 1))"
        }
        Readers.add(text: node.text, to: &facts, &marks)
        if !node.isVisible { facts.append(.init("Hidden", "yes")) }
        if node.isLocked { facts.append(.init("Locked", "yes")) }
        if node.opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(node.opacity))) }
        if !["", "PASS_THROUGH", "NORMAL"].contains(node.blend) { facts.append(.init("Blend mode", node.blend.lowercased().replacingOccurrences(of: "_", with: " "))) }
        if let network = node.network, blobs.indices.contains(network) { marks["Shape"] = Readers.mark(blobs[network]) }
        info.add(.init(id: node.id, kind: kind, name: node.name.isEmpty ? kind : node.name, parent: parent, facts: facts, settings: settings, marks: marks))
    }

    // MARK: - Reading

    /// Goes through the document once and keeps only what counts.
    private struct Reader {
        let schema: Kiwi
        var cursor: ByteCursor
        var nodes: [Node] = [], blobs: [Bytes] = []

        /// Fields whose bytes can be compared as they are. The outline isn't
        /// among them: it points into a list that is numbered anew.
        private static let compared = [
            "fillPaints": "Fill", "strokePaints": "Stroke", "strokeWeight": "Stroke width", "effects": "Effects", "fontName": "Font", "fontSize": "Font size", "lineHeight": "Line height", "letterSpacing": "Letter spacing",
            "cornerRadius": "Corner radius", "symbolID": "Component", "prototypeInteractions": "Prototype", "textAlignHorizontal": "Text alignment", "stackMode": "Auto layout", "stackSpacing": "Auto layout",
        ]

        init(schema: Kiwi, cursor: ByteCursor) { self.schema = schema; self.cursor = cursor }

        mutating func count() throws -> Int {
            // Every entry takes at least one byte.
            guard let count = Int(exactly: try cursor.varint()), count <= cursor.left else { throw ReadError.damaged("count") }
            return count
        }

        mutating func message(_ name: String, _ read: (inout Reader, Kiwi.Field) throws -> Void) throws {
            guard let type = schema.definitions.firstIndex(where: { $0.name == name }) else { throw ReadError.damaged("\(name) is missing") }
            try fields(of: type, read)
        }

        /// Messages number their fields and end with zero, structs have all
        /// of them in order.
        mutating func fields(of type: Int, _ read: (inout Reader, Kiwi.Field) throws -> Void) throws {
            guard schema.definitions.indices.contains(type) else { throw ReadError.damaged("type") }
            let definition = schema.definitions[type]
            if definition.kind == 1 { for field in definition.fields { try read(&self, field) }; return }
            while true {
                let id = try cursor.varint()
                if id == 0 { return }
                guard let field = definition.byID[id] else { throw ReadError.damaged("field") }
                try read(&self, field)
            }
        }

        mutating func skip(_ field: Kiwi.Field, depth: Int = 0) throws {
            guard field.isArray else { return try skip(field.type, depth: depth) }
            let count = try count()
            if field.type == -2 { return try cursor.skip(count) }
            for _ in 0..<count { try skip(field.type, depth: depth) }
        }

        mutating func skip(_ type: Int, depth: Int = 0) throws {
            switch type {
            case -1, -2: try cursor.skip(1)
            case -3, -4, -7, -8: _ = try cursor.varint()
            case -5: _ = try float()
            case -6: _ = try string()
            default:
                guard schema.definitions.indices.contains(type), depth < 60 else { throw ReadError.damaged("type") }
                if schema.definitions[type].kind == 0 { _ = try cursor.varint(); return }
                try fields(of: type) { reader, field in try reader.skip(field, depth: depth + 1) }
            }
        }

        mutating func string() throws -> String {
            let rest = try cursor.bytes.from(cursor.place)
            guard let end = rest.buffer.firstIndex(of: 0) else { throw ReadError.truncated }
            let text = String(decoding: rest.buffer[..<end], as: UTF8.self)
            try cursor.skip(end + 1)
            return text
        }

        /// The sign and exponent are turned to the front, so that zero takes
        /// one byte.
        mutating func float() throws -> Double {
            if try cursor.bytes.u8(cursor.place) == 0 { try cursor.skip(1); return 0 }
            let bits = try cursor.integer(UInt32.self), value = Double(Float(bitPattern: bits << 23 | bits >> 9))
            return value.isFinite ? value : 0
        }

        private mutating func name(of type: Int) throws -> String {
            let value = try cursor.varint()
            return schema.definitions.indices.contains(type) ? schema.definitions[type].byID[value]?.name ?? "" : ""
        }

        /// Two numbers out of a small group such as a size.
        private mutating func pair(_ type: Int, _ first: String, _ second: String) throws -> (Double, Double) {
            var pair = (0.0, 0.0)
            try fields(of: type) { reader, field in
                guard !field.isArray, field.name == first || field.name == second, field.type == -5 || field.type == -4 else { return try reader.skip(field) }
                let value = field.type == -5 ? try reader.float() : Double(try reader.cursor.varint())
                if field.name == first { pair.0 = value } else { pair.1 = value }
            }
            return pair
        }

        private mutating func id(_ type: Int) throws -> String {
            let (session, local) = try pair(type, "sessionID", "localID")
            return "\(UInt64(exactly: session) ?? 0):\(UInt64(exactly: local) ?? 0)"
        }

        mutating func node(_ type: Int) throws {
            var node = Node(), isRemoved = false
            try fields(of: type) { reader, field in
                let start = reader.cursor.place
                switch field.name {
                case "guid": node.id = try reader.id(field.type)
                case "phase": isRemoved = try reader.name(of: field.type) == "REMOVED"
                case "parentIndex": try reader.fields(of: field.type) { reader, field in
                    switch field.name {
                    case "guid": node.parent = try reader.id(field.type)
                    case "position": node.position = try reader.string()
                    default: try reader.skip(field)
                    }
                }
                case "type": node.type = try reader.name(of: field.type)
                case "name": node.name = try reader.string()
                case "visible": node.isVisible = try reader.cursor.u8() != 0
                case "locked": node.isLocked = try reader.cursor.u8() != 0
                case "internalOnly": node.isInternal = try reader.cursor.u8() != 0
                case "resizeToFit": node.isGroup = try reader.cursor.u8() != 0
                case "isStateGroup": node.isSet = try reader.cursor.u8() != 0
                case "opacity": node.opacity = try reader.float()
                case "blendMode": node.blend = try reader.name(of: field.type)
                case "size": (node.width, node.height) = try reader.pair(field.type, "x", "y")
                case "transform": (node.x, node.y) = try reader.pair(field.type, "m02", "m12")
                case "textData": try reader.fields(of: field.type) { reader, field in
                    if field.name == "characters" { node.text = try reader.string() } else { try reader.skip(field) }
                }
                case "vectorData": try reader.fields(of: field.type) { reader, field in
                    if field.name == "vectorNetworkBlob" { node.network = Int(truncatingIfNeeded: try reader.cursor.varint()) } else { try reader.skip(field) }
                }
                case "symbolData": try reader.fields(of: field.type) { reader, field in
                    let start = reader.cursor.place
                    try reader.skip(field)
                    if field.name == "symbolID" || field.name == "symbolOverrides" { node.marks[field.name == "symbolID" ? "Component" : "Overrides"] = try reader.mark(since: start) }
                }
                default:
                    try reader.skip(field)
                    if let name = Self.compared[field.name] { node.marks[name] = Readers.mark("\(node.marks[name] ?? "")\(try reader.mark(since: start))") }
                }
            }
            if !isRemoved { nodes.append(node) }
        }

        private func mark(since start: Int) throws -> String { Readers.mark(try cursor.bytes.slice(start, cursor.place - start)) }
    }
}

/// The description of a Kiwi document: which types there are, and what each
/// field is called.
private struct Kiwi {
    struct Field { let name: String, type: Int, isArray: Bool, id: UInt64 }
    struct Definition { let name: String, kind: Int, fields: [Field], byID: [UInt64: Field] }
    private(set) var definitions: [Definition] = []

    init(schema: Bytes) throws {
        var cursor = ByteCursor(schema, big: false)
        func text() throws -> String {
            let text = try schema.cString(cursor.place, limit: 1000)
            try cursor.skip(text.utf8.count + 1)
            return text
        }
        for _ in 0..<(try cursor.varint()) {
            let name = try text(), kind = try cursor.u8()
            var fields: [Field] = []
            for _ in 0..<(try cursor.varint()) {
                let name = try text(), raw = Int(truncatingIfNeeded: try cursor.varint())
                // Below zero stands for the basic types, bool being -1.
                fields.append(Field(name: name, type: raw & 1 == 0 ? raw >> 1 : ~(raw >> 1), isArray: try cursor.u8() & 1 == 1, id: try cursor.varint()))
            }
            definitions.append(Definition(name: name, kind: kind, fields: fields, byID: Dictionary(fields.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })))
        }
    }
}
