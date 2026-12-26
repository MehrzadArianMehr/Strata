import Foundation

/// Aseprite sprites: frames with chunks for layers, tags and the pixels of
/// each layer in each frame.
struct Aseprite {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.count >= 128 else { throw ReadError.truncated }
        guard try bytes.le16(4) == 0xa5e0 else { throw ReadError.damaged("not an Aseprite sprite") }
        guard try bytes.le32(0) <= bytes.count else { throw ReadError.truncated }
        var sprite = Aseprite()
        try sprite.read(bytes)
        sprite.finish()
        return Reading(info: sprite.info, preview: sprite.preview())
    }

    private struct Cel { let x: Int, y: Int, opacity: Double, z: Int, width: Int, height: Int, pixels: Bytes, isPacked: Bool }
    private struct Layer { var flags = 0, type = 0, level = 0, mode = 0, opacity = 1.0, name = "", uuid: String?, places: [String] = [], looks: [String] = [], first: Cel? }

    private var info = ProjectInfo(), layers: [Layer] = [], colors: [UInt8] = []
    private var width = 0, height = 0, depth = 32, clear = 0

    private static let modes = [1: "multiply", 2: "screen", 3: "overlay", 4: "darken", 5: "lighten", 6: "color dodge", 7: "color burn", 8: "hard light", 9: "soft light", 10: "difference", 11: "exclusion", 12: "hue", 13: "saturation", 14: "color", 15: "luminosity", 16: "addition", 17: "subtract", 18: "divide"]

    private mutating func read(_ bytes: Bytes) throws {
        let count = try bytes.le16(6), flags = try bytes.le32(14)
        (width, height, depth, clear) = (try bytes.le16(8), try bytes.le16(10), try bytes.le16(12), Int(try bytes.u8(28)))
        var place = 128, time = 0, palette: [String] = []
        for frame in 0..<count {
            let size = try bytes.le32(place), content = try bytes.slice(place, size)
            guard size >= 16, try content.le16(4) == 0xf1fa else { throw ReadError.damaged("frame") }
            time += try content.le16(8)
            var chunk = 16
            while chunk + 6 <= size {
                let length = try content.le32(chunk), type = try content.le16(chunk + 4)
                guard length >= 6 else { throw ReadError.damaged("chunk") }
                var cursor = ByteCursor(try content.slice(chunk + 6, length - 6), big: false)
                switch type {
                case 0x2004: layers.append(try layer(&cursor, flags))
                case 0x2005: try cel(&cursor, frame)
                case 0x2018: try tags(&cursor)
                case 0x2019:
                    palette.append(Readers.mark(cursor.bytes))
                    if frame == 0 { try readColors(&cursor) }
                default: break
                }
                chunk += length
            }
            place += size
        }
        info.facts = [.init("Size", Readers.size(width, height)), .init("Frames", String(count))]
        if count > 1 { info.fact("Duration", Readers.duration(Double(time) / 1000)) }
        info.fact("Color", [32: "RGBA", 16: "gray", 8: "indexed"][depth])
        if !palette.isEmpty { info.marks = ["Palette": Readers.mark(palette.joined(separator: " "))] }
    }

    private func layer(_ cursor: inout ByteCursor, _ flags: Int) throws -> Layer {
        var layer = Layer()
        (layer.flags, layer.type, layer.level) = (try cursor.u16(), try cursor.u16(), try cursor.u16())
        try cursor.skip(4)
        layer.mode = try cursor.u16()
        let opacity = Double(try cursor.u8()) / 255
        // Whether opacity counts is in the header, for groups on its own.
        if flags & (layer.type == 1 ? 2 : 1) != 0 { layer.opacity = opacity } else if layer.type == 1 { layer.mode = 0 }
        try cursor.skip(3)
        layer.name = try cursor.text(try cursor.u16(), .utf8)
        if layer.type == 2 { try cursor.skip(4) }
        if flags & 4 != 0 { layer.uuid = try cursor.take(16).buffer.map { String(format: "%02x", $0) }.joined() }
        return layer
    }

    private mutating func cel(_ cursor: inout ByteCursor, _ frame: Int) throws {
        let index = try cursor.u16(), x = try cursor.i16(), y = try cursor.i16(), opacity = Double(try cursor.u8()) / 255, type = try cursor.u16(), z = try cursor.i16()
        guard layers.indices.contains(index) else { return }
        try cursor.skip(5)
        layers[index].places.append("\(frame): \(x), \(y)")
        layers[index].looks.append("\(frame) \(opacity) \(type) \(Readers.mark(try cursor.bytes.from(cursor.place)))")
        if frame == 0, type == 0 || type == 2 {
            let width = try cursor.u16(), height = try cursor.u16()
            layers[index].first = Cel(x: x, y: y, opacity: opacity, z: z, width: width, height: height, pixels: try cursor.take(cursor.left), isPacked: type == 2)
        }
    }

    private mutating func tags(_ cursor: inout ByteCursor) throws {
        let count = try cursor.u16()
        try cursor.skip(8)
        var known: [String: Int] = [:]
        for _ in 0..<count {
            let from = try cursor.u16(), to = try cursor.u16(), direction = try cursor.u8(), times = try cursor.u16()
            try cursor.skip(10)
            let name = try cursor.text(try cursor.u16(), .utf8)
            known[name, default: 0] += 1
            var facts = [ProjectInfo.Fact("Frames", from == to ? String(from + 1) : "\(from + 1)–\(to + 1)")]
            if let way = [1: "reverse", 2: "ping-pong", 3: "ping-pong reverse"][direction] { facts.append(.init("Direction", way)) }
            if times > 0 { facts.append(.init("Repeats", String(times))) }
            info.add(.init(id: "~tag/\(name)\(String(repeating: "+", count: (known[name] ?? 1) - 1))", kind: "tag", name: name, facts: facts))
        }
    }

    private mutating func readColors(_ cursor: inout ByteCursor) throws {
        _ = try cursor.u32()
        let first = try cursor.u32(), last = try cursor.u32()
        guard last < 1024, first <= last else { return }
        try cursor.skip(8)
        colors = [UInt8](repeating: 0, count: (last + 1) * 4)
        for index in first...last {
            let hasName = try cursor.u16() & 1 == 1
            for channel in 0..<4 { colors[index * 4 + channel] = UInt8(try cursor.u8()) }
            if hasName { try cursor.skip(try cursor.u16()) }
        }
    }

    /// The file begins with the lowest layer and says how deep each one is.
    private mutating func finish() {
        var ids: [String] = [], parents: [String?] = [], open: [String] = [], known = Set<String>()
        for layer in layers {
            open = Array(open.prefix(layer.level))
            let parent = open.last
            var id = layer.uuid ?? "\(parent ?? "~layer")/\(layer.name)"
            while !known.insert(id).inserted { id += "+" }
            ids.append(id)
            parents.append(parent)
            open.append(id)
        }
        let inside = Dictionary(grouping: layers.indices) { parents[$0] ?? "" }
        var next = inside[""] ?? [], items: [ProjectInfo.Item] = []
        while let index = next.popLast() {
            let layer = layers[index], kind = layer.type == 1 ? "group" : layer.type == 2 ? "tilemap" : "layer"
            var facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
            if layer.flags & 1 == 0 { facts.append(.init("Hidden", "yes")) }
            if layer.flags & 2 == 0 { facts.append(.init("Locked", "yes")) }
            if layer.flags & 64 != 0 { facts.append(.init("Reference", "yes")) }
            if layer.opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(layer.opacity))) }
            if let mode = Self.modes[layer.mode] { facts.append(.init("Blend mode", mode)) }
            if kind != "group" { marks = ["Position": Readers.mark(layer.places.joined(separator: "\n")), "Pixels": Readers.mark(layer.looks.joined(separator: "\n"))] }
            items.append(.init(id: ids[index], kind: kind, name: layer.name, parent: parents[index], facts: facts, marks: marks))
            next += inside[ids[index]] ?? []
        }
        let tags = info.items
        info.items = []
        for item in items + tags { info.add(item) }
    }

    /// The first frame.
    private func preview() -> Data? {
        guard let canvas = Canvas(width, height) else { return nil }
        var hidden: Int?
        for layer in layers {
            if let level = hidden, layer.level > level { continue }
            hidden = layer.flags & 1 == 0 ? layer.level : nil
            guard hidden == nil, layer.flags & 64 == 0, let cel = layer.first, let pixels = pixels(cel) else { continue }
            canvas.draw(pixels, cel.width, cel.height, x: cel.x, y: cel.y, opacity: cel.opacity * layer.opacity, blend: Self.modes[layer.mode] ?? "normal")
        }
        return canvas.picture
    }

    private func pixels(_ cel: Cel) -> Data? {
        let count = cel.width * cel.height, size = count * depth / 8
        guard size > 0, count <= 64 << 20, let raw = cel.isPacked ? try? Inflate.zlib(cel.pixels, limit: size) : cel.pixels.data, raw.count >= size else { return nil }
        if depth == 32 { return raw }
        let bytes = [UInt8](raw)
        var out = [UInt8](repeating: 0, count: count * 4)
        for pixel in 0..<count {
            if depth == 16 {
                for channel in 0..<3 { out[pixel * 4 + channel] = bytes[pixel * 2] }
                out[pixel * 4 + 3] = bytes[pixel * 2 + 1]
            } else {
                let color = Int(bytes[pixel])
                guard color != clear, color * 4 + 3 < colors.count else { continue }
                for channel in 0..<4 { out[pixel * 4 + channel] = colors[color * 4 + channel] }
            }
        }
        return Data(out)
    }
}
