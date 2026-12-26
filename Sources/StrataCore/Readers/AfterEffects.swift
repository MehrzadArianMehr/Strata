import Foundation

/// After Effects projects: chunks inside chunks, in big-endian RIFF. The XML
/// form (.aepx) holds the same chunks as elements, with their bytes in hex.
struct AfterEffects {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        var project = AfterEffects(source)
        if bytes.starts(with: "RIFX") {
            // What follows the chunks is metadata that grows with every save.
            let length = try bytes.be32(4)
            guard bytes.count >= 12, try bytes.text(8, 4) == "Egg!" else { throw ReadError.damaged("not an After Effects project") }
            project.read(Chunk(name: "", body: .chunks(try bytes.slice(12, length - 4))))
        } else {
            project.read(Chunk(name: "", body: .element(try source.xml())))
        }
        return Reading(info: project.info)
    }

    /// Reads one part of a project at a time, and only when asked to.
    struct Chunk {
        enum Body { case data(Bytes), chunks(Bytes), element(XMLNode) }
        let name: String, body: Body

        /// These hold chunks without being marked as lists.
        private static let holders: Set<String> = ["tdsn", "pdnm", "fnam", "vfdn", "RCom"]

        var children: [Chunk] {
            switch body {
            case .data: return []
            case .element(let node): return node.children.map { Chunk(name: $0.name == "string" ? "Utf8" : $0.name, body: .element($0)) }
            case .chunks(let bytes):
                var list: [Chunk] = [], place = 0
                while let name = try? bytes.text(place, 4), let length = try? bytes.be32(place + 4), let data = try? bytes.slice(place + 8, length) {
                    place += 8 + length + length % 2
                    if name == "LIST", let kind = try? data.text(0, 4), let rest = try? data.from(4) {
                        list.append(Chunk(name: kind.trimmingCharacters(in: .whitespaces), body: kind == "btdk" ? .data(rest) : .chunks(rest)))
                    } else { list.append(Chunk(name: name, body: Self.holders.contains(name) ? .chunks(data) : .data(data))) }
                }
                return list
            }
        }

        var data: Bytes {
            switch body {
            case .data(let bytes), .chunks(let bytes): bytes
            case .element(let node): Bytes(Data(hex: node["bdata"] ?? ""))
            }
        }

        var text: String {
            if case .element(let node) = body { return node.text }
            return String(decoding: data.buffer.prefix(1 << 16), as: UTF8.self)
        }

        func first(_ name: String) -> Chunk? { children.first { $0.name == name } }
    }

    private let source: Source
    private var info = ProjectInfo()
    private struct Material { var name: String, kind: String }
    private var materials: [Int: Material] = [:]
    /// Effects say what their settings are called where one is first used.
    private var controls: [String: (name: String, type: Int)] = [:]

    private init(_ source: Source) { self.source = source }

    private mutating func read(_ root: Chunk) {
        let chunks = root.children
        if let head = chunks.first(where: { $0.name == "head" })?.data, let word = try? head.be32(4) {
            info.savedBy = "\(source.app.name) \((word >> 26 & 31) * 8 + (word >> 19 & 7)).\(word >> 15 & 15).\(word >> 11 & 15)"
        }
        info.unit = .seconds
        if let depth = try? chunks.first(where: { $0.name == "nnhd" })?.data.u8(0x18), depth < 3 { info.fact("Color depth", "\([8, 16, 32][depth]) bit") }
        guard let items = chunks.first(where: { $0.name == "Fold" }) else { info.isPartial = true; return }
        name(items, depth: 0)
        add(items, parent: nil, depth: 0)
    }

    /// Layers can use items that come after them, so names are read first.
    private mutating func name(_ folder: Chunk, depth: Int) {
        for item in folder.children where item.name == "Item" {
            let chunks = item.children
            guard let header = chunks.first(where: { $0.name == "idta" })?.data, let type = try? header.be16(0), let id = try? header.be32(16) else { continue }
            var material = Material(name: chunks.first { $0.name == "Utf8" }?.text ?? "", kind: type == 4 ? "composition" : type == 1 ? "folder" : "footage")
            if type == 7, let pin = chunks.first(where: { $0.name == "Pin" }) {
                let solid = pin.first("opti")?.data
                if let solid, (try? solid.text(0, 4)) == "Soli" {
                    material.kind = "solid"
                    if material.name.isEmpty { material.name = (try? solid.cString(0x1a, limit: 256)) ?? "" }
                } else if material.name.isEmpty, let path = path(pin) { material.name = (path as NSString).lastPathComponent }
            }
            if material.name.isEmpty { material.name = material.kind.prefix(1).uppercased() + material.kind.dropFirst() }
            materials[id] = material
            if depth < 60, let inside = chunks.first(where: { $0.name == "Sfdr" }) { name(inside, depth: depth + 1) }
        }
    }

    private func path(_ pin: Chunk) -> String? {
        guard let link = pin.first("Als2") else { return nil }
        if let file = link.first("alas") { return (try? JSON(file.data.data))?["fullpath"].text }
        if case .element(let node)? = link.first("fileReference")?.body { return node["fullpath"] }
        return nil
    }

    private mutating func add(_ folder: Chunk, parent: String?, depth: Int) {
        for item in folder.children where item.name == "Item" {
            let chunks = item.children
            guard let header = chunks.first(where: { $0.name == "idta" })?.data, let number = try? header.be32(16), let material = materials[number] else { continue }
            let id = String(number)
            switch material.kind {
            case "folder":
                info.add(.init(id: id, kind: "folder", name: material.name, parent: parent))
                if depth < 60, let inside = chunks.first(where: { $0.name == "Sfdr" }) { add(inside, parent: id, depth: depth + 1) }
            case "composition": add(composition: chunks, id: id, name: material.name, parent: parent)
            default: add(footage: chunks, id: id, material, parent: parent)
            }
        }
    }

    private mutating func add(footage chunks: [Chunk], id: String, _ material: Material, parent: String?) {
        var facts: [ProjectInfo.Fact] = []
        let pins = chunks.filter { $0.name == "Pin" }
        if let pin = pins.first, let header = pin.first("sspc")?.data {
            if let width = try? header.be32(0x1e), let height = try? header.be32(0x22), width > 0, height > 0 { facts.append(.init("Size", Readers.size(width, height))) }
            if let length = Self.ratio(header, 0x26, 0x2a), length > 0 { facts.append(.init("Duration", Readers.duration(length))) }
        }
        if material.kind == "solid", let look = pins.first?.first("opti")?.data, let red = try? look.float(0xe, big: true), let green = try? look.float(0x12, big: true), let blue = try? look.float(0x16, big: true) {
            facts.append(.init("Color", Readers.color(Double(red), Double(green), Double(blue))))
        }
        // The first is the file itself. A second one is its proxy.
        if let path = pins.first.flatMap(path) {
            let file = (path as NSString).lastPathComponent
            if file != material.name { facts.append(.init("File", file)) }
            if let found = source.locate([path]) { info.media.append(found) }
        }
        info.add(.init(id: id, kind: material.kind, name: material.name, parent: parent, facts: facts))
    }

    private static func ratio(_ bytes: Bytes, _ above: Int, _ below: Int) -> Double? {
        guard let above = try? bytes.integer(above, as: Int32.self, big: true), let below = try? bytes.integer(below, as: UInt32.self, big: true), below > 0 else { return nil }
        return Double(above) / Double(below)
    }

    // MARK: - Compositions

    private mutating func add(composition chunks: [Chunk], id: String, name: String, parent: String?) {
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:]
        if let header = chunks.first(where: { $0.name == "cdta" })?.data {
            if let width = try? header.be16(0x8c), let height = try? header.be16(0x8e) { facts.append(.init("Size", Readers.size(width, height))) }
            if let rate = try? header.be32(0x9c), rate > 0 { facts.append(.init("Frame rate", Readers.rate(Double(rate) / 65536))) }
            if let length = Self.ratio(header, 0x2c, 0x30) { facts.append(.init("Duration", Readers.duration(length))) }
            if let color = try? header.slice(0x34, 3).buffer.map({ Double($0) / 255 }) { settings["Background color"] = Readers.color(color[0], color[1], color[2]) }
            if let flags = try? header.be32(0x88) { settings["Motion blur"] = flags & 8 != 0 ? "on" : "off" }
        }
        info.add(.init(id: id, kind: "composition", name: name, parent: parent, facts: facts, settings: settings))
        // The markers of the composition sit in a hidden layer of their own.
        if let hidden = chunks.first(where: { $0.name == "SecL" }) {
            for (index, marker) in markers(hidden.first("tdgp")).enumerated() {
                info.add(.init(id: "~\(id)/marker/\(marker.name)/\(index)", kind: "marker", name: marker.name, parent: id, facts: [.init("Position", Readers.duration(marker.time))]))
            }
        }
        let layers = chunks.filter { $0.name == "Layr" }.map(Layer.init)
        let names = Dictionary(layers.map { ($0.id, title(of: $0)) }, uniquingKeysWith: { first, _ in first })
        for layer in layers where info.items.count < ProjectInfo.itemLimit { add(layer, names, parent: id) }
    }

    private struct Layer {
        let header: Bytes, name: String, properties: Chunk?, id: Int, item: Int, kind: Int

        init(_ chunk: Chunk) {
            let chunks = chunk.children
            header = chunks.first { $0.name == "ldta" }?.data ?? Bytes(Data())
            name = chunks.first { $0.name == "Utf8" }?.text ?? ""
            properties = chunks.first { $0.name == "tdgp" }
            id = (try? header.be32(0)) ?? 0
            item = (try? header.be32(0x28)) ?? 0
            kind = (try? header.u8(0x83)) ?? 0
        }

        func has(_ byte: Int, _ bit: Int) -> Bool { ((try? header.u8(byte)) ?? 0) >> bit & 1 == 1 }
        /// The value of a group such as "ADBE Effect Parade".
        func group(_ name: String) -> Chunk? { AfterEffects.properties(properties).first { $0.name == name }?.value }
        var text: Document? { kind == 3 ? AfterEffects.properties(group("ADBE Text Properties")).first { $0.name == "ADBE Text Document" }?.value.first("btdk").map { Document($0.data) } : nil }
    }

    /// Layers without a name of their own show that of what they contain.
    private func title(of layer: Layer) -> String {
        if !layer.name.isEmpty { return Readers.line(layer.name) }
        if let item = materials[layer.item] { return Readers.line(item.name) }
        if let text = layer.text?.text, !text.isEmpty { return Readers.line(text) }
        return ["Layer", "Light", "Camera", "Text", "Shape"].indices.contains(layer.kind) ? ["Layer", "Light", "Camera", "Text", "Shape"][layer.kind] : "Layer"
    }

    private static let blendModes = [
        3: "Dissolve", 4: "Add", 5: "Multiply", 6: "Screen", 7: "Overlay", 8: "Soft Light", 9: "Hard Light", 10: "Darken", 11: "Lighten", 13: "Hue", 14: "Saturation", 15: "Color", 16: "Luminosity",
        25: "Exclusion", 26: "Difference", 27: "Color Dodge", 28: "Color Burn", 29: "Linear Dodge", 30: "Linear Burn", 37: "Subtract", 38: "Divide",
    ]

    private mutating func add(_ layer: Layer, _ names: [Int: String], parent: String) {
        let header = layer.header, id = String(layer.id)
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        let source = materials[layer.item]?.kind
        let kind = layer.has(0x26, 7) ? "null" : layer.has(0x26, 1) ? "adjustment" : [1: "light", 2: "camera", 3: "text", 4: "shape", 5: "3D model"][layer.kind] ?? source ?? "footage"
        if !layer.has(0x27, 0) { facts.append(.init("Hidden", "yes")) }
        if layer.has(0x25, 1) { facts.append(.init("Guide layer", "yes")) }
        if layer.has(0x26, 2), layer.kind != 1, layer.kind != 2 { facts.append(.init("3D", "yes")) }
        if let mode = try? header.u8(0x63), mode > 2 { facts.append(.init("Blend mode", Self.blendModes[mode] ?? "number \(mode)")) }
        if let matte = try? header.u8(0x6b), (1...4).contains(matte) {
            let other = (try? header.be32(0xa0)).flatMap { names[$0] }
            facts.append(.init("Track matte", ["alpha", "alpha inverted", "luma", "luma inverted"][matte - 1] + (other.map { " of \($0)" } ?? "")))
        }
        if let above = try? header.be32(0x84), above != 0, let name = names[above] { facts.append(.init("Attached to", name)) }
        let stretch = Self.ratio(header, 8, 0x6c) ?? 1
        if abs(stretch - 1) > 0.0001 { facts.append(.init("Time stretch", "\(Readers.number(stretch * 100))%")) }
        for (name, byte, bit) in [("Audio", 0x27, 1), ("Effects", 0x27, 2), ("Motion blur", 0x27, 3), ("Frame blending", 0x27, 4), ("Locked", 0x27, 5), ("Shy", 0x27, 6), ("Collapse transformations", 0x27, 7), ("Solo", 0x26, 3)] {
            settings[name] = layer.has(byte, bit) ? "on" : "off"
        }
        var span: ProjectInfo.Span?
        if let start = Self.ratio(header, 0xc, 0x10), let from = Self.ratio(header, 0x14, 0x18), let to = Self.ratio(header, 0x1c, 0x20) {
            let ends = [start + from * stretch, start + to * stretch].sorted()
            span = .init(ends[0], ends[1])
            settings["Starts at"] = Readers.duration(max(0, start))
        }
        let name = names[layer.id] ?? "Layer"
        if let text = layer.text {
            let words = Readers.line(text.text, limit: 300)
            if words != name { facts.append(.init("Text", words)) }
            settings.merge(text.settings) { first, _ in first }
            marks["Text style"] = text.style
        }
        var values = Values()
        for (name, value) in Self.properties(layer.properties) where !["ADBE Effect Parade", "ADBE Marker", "ADBE Layer Overrides"].contains(name) { gather(name, value, "", names, into: &values, depth: 0) }
        settings.merge(values.settings) { first, _ in first }
        marks.merge(values.marks) { first, _ in first }
        let notes = markers(layer.properties)
        if !notes.isEmpty { settings["Markers"] = notes.map { "\(Readers.duration($0.time)) \($0.name)" }.joined(separator: ", ") }
        info.add(.init(id: id, kind: kind + " layer", name: name, parent: parent, facts: facts, span: span, settings: settings, marks: marks))
        if let effects = layer.group("ADBE Effect Parade") { add(effects: effects, names, layer: id) }
    }

    private mutating func add(effects: Chunk, _ names: [Int: String], layer: String) {
        var count: [String: Int] = [:]
        for (match, effect) in Self.properties(effects) {
            let chunks = effect.children
            learn(chunks.first { $0.name == "parT" })
            let list = chunks.first { $0.name == "tdgp" }
            let own = list.flatMap(Self.ownName), name = own ?? chunks.first { $0.name == "fnam" }?.first("Utf8")?.text ?? match
            var values = Values()
            for (name, value) in Self.properties(list) where !name.hasSuffix("-0000") && name != "ADBE Effect Built In Params" { gather(name, value, "", names, into: &values, depth: 0, inEffect: true) }
            // Effects have no ID, so it is what they are and which of those.
            let key = "\(match)/\(own ?? "")"
            count[key, default: 0] += 1
            let isOff = (try? list?.first("tdsb")?.data.be32(0)).map { $0 & 1 == 0 } ?? false
            info.add(.init(id: "~\(layer)/\(key)/\(count[key] ?? 1)", kind: "effect", name: Readers.line(name), parent: layer, facts: isOff ? [.init("Turned off", "yes")] : [], settings: values.settings, marks: values.marks))
        }
    }

    private mutating func learn(_ list: Chunk?) {
        var match = ""
        for chunk in list?.children ?? [] {
            if chunk.name == "tdmn" { match = (try? chunk.data.cString(0, limit: 40)) ?? "" }
            if chunk.name == "pard", let type = try? chunk.data.u8(15), let name = try? chunk.data.cString(16, limit: 32) { controls[match] = (name, type) }
        }
    }

    private func markers(_ list: Chunk?) -> [(time: Double, name: String)] {
        guard let marker = Self.properties(list).first(where: { $0.name == "ADBE Marker" })?.value, let stream = marker.first("tdbs"),
              let scale = try? stream.first("tdb4")?.data.be32(12), scale > 0, let times = stream.first("list")?.first("ldat")?.data else { return [] }
        return (marker.first("mrky")?.children ?? []).filter { $0.name == "Nmrd" }.enumerated().compactMap { index, chunk in
            guard let time = try? times.integer(index * 16, as: Int32.self, big: true) else { return nil }
            let name = Readers.line(chunk.first("Utf8")?.text ?? "")
            return (Double(time) / Double(scale), name.isEmpty ? "Marker" : name)
        }
    }

    // MARK: - Properties

    /// Properties come as pairs: the name After Effects knows it by, which is
    /// the same in every language, and then the value.
    private static func properties(_ list: Chunk?) -> [(name: String, value: Chunk)] {
        var found: [(String, Chunk)] = [], name: String?
        for chunk in list?.children ?? [] {
            if chunk.name == "tdmn" { name = try? chunk.data.cString(0, limit: 40) } else if let match = name, match != "ADBE Group End" {
                found.append((match, chunk))
                name = nil
            }
        }
        return found
    }

    /// The name shown, if it isn't the one After Effects gives by itself.
    private static func ownName(_ list: Chunk) -> String? {
        guard let name = list.first("tdsn")?.first("Utf8")?.text, !name.isEmpty, name != "-_0_/-" else { return nil }
        return Readers.line(name)
    }

    private struct Values { var settings: [String: String] = [:], marks: [String: String] = [:] }

    private func gather(_ match: String, _ chunk: Chunk, _ prefix: String, _ names: [Int: String], into values: inout Values, depth: Int, inEffect: Bool = false) {
        guard values.settings.count < 300, depth < 40 else { return }
        if chunk.name == "tdgp" {
            // Groups with a name, such as "Rectangle 1", tell their contents apart.
            let own = Self.ownName(chunk).map { "\(prefix)\($0) " } ?? prefix
            for (name, value) in Self.properties(chunk) { gather(name, value, own, names, into: &values, depth: depth + 1, inEffect: inEffect) }
            return
        }
        let children = chunk.children
        // Most properties come alone, some next to the data that is theirs.
        let stream = chunk.name == "tdbs" ? children : children.first { $0.name == "tdbs" }?.children ?? []
        guard match != "ADBE Text Document", let flags = try? stream.first(where: { $0.name == "tdsb" })?.data.be32(0) else { return }
        var name = prefix + (inEffect ? controls[match]?.name ?? Self.readable(match) : Self.readable(match)), copy = 2
        while values.settings[name] != nil || values.marks[name] != nil { name = prefix + Self.readable(match) + " \(copy)"; copy += 1 }
        if let script = stream.last(where: { $0.name == "Utf8" || $0.name == "expr" }), !script.data.buffer.isEmpty || !script.text.isEmpty { values.marks["\(name) expression"] = Readers.mark(script.text) }
        if let keys = stream.first(where: { $0.name == "list" }) {
            values.settings[name] = "animated"
            values.marks["\(name) keyframes"] = Self.mark([keys] + (chunk.name == "tdbs" ? [] : children))
        } else if flags & 2 != 0 { return // Never changed from what it starts as.
        } else if let value = stream.first(where: { $0.name == "tdpi" })?.data, let layer = try? value.be32(0) {
            values.settings[name] = names[layer] ?? (layer == 0 ? "none" : "a layer")
        } else if chunk.name == "tdbs", let data = stream.first(where: { $0.name == "cdat" })?.data, let type = stream.first(where: { $0.name == "tdb4" })?.data, let size = try? type.be16(2), size > 0, size <= 4 {
            let numbers = (0..<size).compactMap { try? data.double($0 * 8, big: true) }
            if numbers.count == size { values.settings[name] = Self.readable(numbers, match, controls[match]?.type, inEffect) }
        } else { values.marks[name] = Self.mark(children) }
    }

    private static func readable(_ numbers: [Double], _ match: String, _ type: Int?, _ inEffect: Bool) -> String {
        // Alpha, red, green, blue.
        if numbers.count == 4 { return Readers.color(numbers[1] / 255, numbers[2] / 255, numbers[3] / 255) }
        // Two numbers are enough for layers that aren't in 3D.
        let shown = numbers.count == 3 && numbers[2] == (match == "ADBE Scale" ? 1 : 0) ? Array(numbers.prefix(2)) : numbers
        if match == "ADBE Scale" || match == "ADBE Opacity" || (inEffect && type == 6) { return shown.map { Readers.number($0 * 100) + "%" }.joined(separator: ", ") }
        if type == 4 { return numbers[0] == 0 ? "off" : "on" }
        if type == 3 || match.hasPrefix("ADBE Rotate") { return shown.map { Readers.number($0) + "°" }.joined() }
        return shown.map { Readers.number($0) }.joined(separator: ", ")
    }

    /// "ADBE Vector Fill Color" is "Fill Color".
    private static func readable(_ match: String) -> String {
        let known = ["ADBE Position_0": "X Position", "ADBE Position_1": "Y Position", "ADBE Position_2": "Z Position", "ADBE Rotate X": "X Rotation", "ADBE Rotate Y": "Y Rotation", "ADBE Rotate Z": "Rotation"]
        if let name = known[match] { return name }
        var name = Substring(match)
        for prefix in ["ADBE ", "Vector "] where name.hasPrefix(prefix) { name = name.dropFirst(prefix.count) }
        return String(name).replacingOccurrences(of: "/", with: " ")
    }

    /// A checksum over the contents of chunks, not over what surrounds them.
    private static func mark(_ chunks: [Chunk], depth: Int = 0) -> String {
        Readers.mark(chunks.map { chunk in
            if case .data = chunk.body { return ["ldat", "cdat", "Utf8", "otda", "aRbp", "shph"].contains(chunk.name) ? Readers.mark(chunk.data) : "" }
            let inside = chunk.children
            if inside.isEmpty { return Readers.mark(chunk.data) + chunk.text }
            return depth < 20 ? mark(inside, depth: depth + 1) : ""
        }.joined(separator: " "))
    }

    // MARK: - Text

    /// Text comes in the notation PDF files use. Keys are numbers.
    private struct Document {
        var text = "", settings: [String: String] = [:], style: String?

        init(_ bytes: Bytes) {
            var reader = Notation(bytes: bytes)
            let root = reader.dictionary(isRoot: true)
            guard let first = root["1"]["1"][0]["0"].dictionary else { return }
            text = (first["0"]?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let look = first["6"]?["0"][0]["0"]["0"]["6"]
            if let look {
                if let index = look["0"].number, index >= 0, index < 1e6 { settings["Font"] = root["0"]["1"]["0"][Int(index)]["0"]["0"]["0"].text }
                settings["Font size"] = look["1"].number.map { Readers.number($0) }
                let color = look["53"]["0"]["1"].list.compactMap(\.number)
                if color.count == 4 { settings["Text color"] = Readers.color(color[1], color[2], color[3]) }
            }
            style = Readers.mark([first["5"]?.source, first["6"]?.source].compactMap { $0.map(Readers.mark) }.joined(separator: " "))
        }
    }

    fileprivate struct Notation {
        struct Value {
            var dictionary: [String: Value]?, list: [Value] = [], text: String?, source: Bytes?
            var number: Double? { text.flatMap(Double.init) }
            subscript(_ key: String) -> Value { dictionary?[key] ?? Value() }
            subscript(_ index: Int) -> Value { list.indices.contains(index) ? list[index] : Value() }
        }

        let bytes: Bytes
        private var place = 0, depth = 0

        init(bytes: Bytes) { self.bytes = bytes }

        private func byte(_ offset: Int = 0) -> UInt8? { place + offset < bytes.count ? bytes.buffer[place + offset] : nil }
        private mutating func skipSpace() { while let next = byte(), next <= 32 { place += 1 } }

        mutating func dictionary(isRoot: Bool = false) -> Value {
            var found: [String: Value] = [:]
            while true {
                skipSpace()
                guard let next = byte(), next == 47 else { break } // "/"
                place += 1
                let key = word()
                found[key] = value()
            }
            return Value(dictionary: found)
        }

        private mutating func word() -> String {
            let start = place
            while let next = byte(), next > 32, ![40, 41, 47, 60, 62, 91, 93].contains(next) { place += 1 }
            return String(decoding: bytes.buffer[start..<place], as: UTF8.self)
        }

        private mutating func value() -> Value {
            skipSpace()
            let start = place
            var result = Value()
            depth += 1
            defer { depth -= 1 }
            guard let next = byte(), depth < 200 else { place = bytes.count; return result }
            switch next {
            case 60 where byte(1) == 60: // "<<"
                place += 2
                result = dictionary()
                if byte() == 62 { place += 2 }
            case 91: // "["
                place += 1
                while true {
                    skipSpace()
                    guard let next = byte(), next != 93 else { place += 1; break }
                    let before = place
                    result.list.append(value())
                    if place == before { place += 1 }
                }
            case 40: // "("
                place += 1
                var characters: [UInt8] = []
                while let next = byte(), next != 41 {
                    if next == 92 { place += 1 }
                    if let next = byte() { characters.append(next) }
                    place += 1
                }
                place += 1
                result.text = String(bytes: characters, encoding: characters.starts(with: [0xfe, 0xff]) ? .utf16 : .isoLatin1)
            case 47: place += 1; result.text = word()
            default: result.text = word()
            }
            place = min(place, bytes.count)
            result.source = try? bytes.slice(start, max(0, place - start))
            return result
        }
    }
}

extension Data {
    /// From pairs of hexadecimal digits. Stops at anything else.
    init(hex: String) {
        func digit(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 65...70: byte - 55
            case 97...102: byte - 87
            default: nil
            }
        }
        self.init(capacity: hex.utf8.count / 2)
        var high: UInt8?
        for byte in hex.utf8 {
            guard let value = digit(byte) else { return }
            if let first = high { append(first << 4 | value); high = nil } else { high = value }
        }
    }
}
