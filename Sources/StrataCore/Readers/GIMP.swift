import Foundation

/// GIMP images: a header with addresses of layers, whose pixels are in tiles
/// of 64 by 64.
struct GIMP {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.count >= 26 else { throw ReadError.truncated }
        guard bytes.starts(with: "gimp xcf ") else { throw ReadError.damaged("not a GIMP image") }
        var image = GIMP(bytes: bytes, version: Int(try bytes.text(10, 3)) ?? 0)
        try image.read()
        try image.checkEnd()
        return Reading(info: image.info, preview: image.preview())
    }

    private struct Layer {
        var id = "", name = "", parent: String?, path: [Int] = [], width = 0, height = 0, type = 0, x = 0, y = 0
        var opacity = 1.0, mode = 28, isVisible = true, isLocked = false, isGroup = false, text: String?, look: String?
        var pixels = 0, mask = 0, hasMask = true
    }

    private let bytes: Bytes, version: Int
    private var info = ProjectInfo(), layers: [Layer] = []
    private var width = 0, height = 0, isEightBit = true, packing = 0, colors: [UInt8] = []

    private init(bytes: Bytes, version: Int) { self.bytes = bytes; self.version = version }

    private static let modes = [
        1: "dissolve", 2: "behind", 3: "multiply", 4: "screen", 5: "overlay", 6: "difference", 7: "addition", 8: "subtract", 9: "darken only", 10: "lighten only", 11: "hue", 12: "saturation", 13: "color", 14: "value", 15: "divide", 16: "dodge", 17: "burn", 18: "hard light", 19: "soft light",
        20: "grain extract", 21: "grain merge", 22: "color erase", 23: "overlay", 24: "LCh hue", 25: "LCh chroma", 26: "LCh color", 27: "LCh lightness", 29: "behind", 30: "multiply", 31: "screen", 32: "difference", 33: "addition", 34: "subtract", 35: "darken only", 36: "lighten only", 37: "hue", 38: "saturation",
        39: "color", 40: "value", 41: "divide", 42: "dodge", 43: "burn", 44: "hard light", 45: "soft light", 46: "grain extract", 47: "grain merge", 48: "vivid light", 49: "pin light", 50: "linear light", 51: "hard mix", 52: "exclusion", 53: "linear burn", 54: "luma darken only", 55: "luma lighten only",
        56: "luminance", 57: "color erase", 58: "erase", 59: "merge", 60: "split", 61: "pass through",
    ]

    private mutating func read() throws {
        var cursor = ByteCursor(bytes, big: true, at: 14)
        (width, height) = (try cursor.u32(), try cursor.u32())
        let type = try cursor.u32(), precision = version >= 4 ? try cursor.u32() : 150
        isEightBit = precision == 100 || precision == 150 || version < 4 && precision == 0
        info.fact("Size", Readers.size(width, height))
        info.fact("Color", ["RGB", "gray", "indexed"].indices.contains(type) ? ["RGB", "gray", "indexed"][type] : nil)
        info.fact("Precision", [100: "8-bit linear", 150: "8-bit", 200: "16-bit linear", 250: "16-bit", 300: "32-bit linear", 350: "32-bit", 500: "16-bit float linear", 550: "16-bit float", 600: "32-bit float linear", 650: "32-bit float"][precision].flatMap { precision == 150 ? nil : $0 })
        try properties(&cursor) { kind, cursor in
            switch kind {
            case 1: colors = Array(try cursor.take(min(try cursor.u32() * 3, cursor.left)).buffer)
            case 17: packing = try cursor.u8()
            case 18: info.marks = ["Guides": Readers.mark(cursor.bytes)]
            case 19: info.fact("Resolution", "\(Readers.number(try cursor.float())) ppi")
            default: break
            }
        }
        var top = 0
        while let place = try address(&cursor), layers.count < 10_000 {
            var layer = try layer(at: place)
            if layer.path.isEmpty { layer.path = [top] }
            if layer.path.count == 1 { top = layer.path[0] + 1 }
            layers.append(layer)
        }
        let ids = Dictionary(layers.map { ($0.path, $0.id) }, uniquingKeysWith: { first, _ in first })
        for index in layers.indices {
            layers[index].parent = layers[index].path.count > 1 ? ids[Array(layers[index].path.dropLast())] : nil
            add(layers[index])
        }
        while let place = try address(&cursor) {
            // Channels are like layers without a type.
            var channel = ByteCursor(bytes, big: true, at: place), id = ""
            try channel.skip(8)
            let name = try string(&channel)
            try properties(&channel) { kind, cursor in if kind == 20 { id = "channel \(try cursor.u32())" } }
            info.add(.init(id: id.isEmpty ? "channel \(name)" : id, kind: "channel", name: name))
        }
    }

    /// Addresses take eight bytes since version 11.
    private func address(_ cursor: inout ByteCursor) throws -> Int? {
        let place = version >= 11 ? try cursor.u64() : try cursor.u32()
        guard place < bytes.count else { throw ReadError.truncated }
        return place == 0 ? nil : place
    }

    private func string(_ cursor: inout ByteCursor) throws -> String {
        let length = try cursor.u32()
        return length == 0 ? "" : String(try cursor.text(length, .utf8).dropLast())
    }

    private func properties(_ cursor: inout ByteCursor, _ read: (Int, inout ByteCursor) throws -> Void) throws {
        while true {
            let kind = try cursor.u32(), length = try cursor.u32()
            if kind == 0 { return }
            var inside = ByteCursor(try cursor.take(length), big: true)
            // One that is too short says nothing.
            do { try read(kind, &inside) } catch ReadError.truncated {}
        }
    }

    private func layer(at place: Int) throws -> Layer {
        var cursor = ByteCursor(bytes, big: true, at: place), layer = Layer()
        (layer.width, layer.height, layer.type) = (try cursor.u32(), try cursor.u32(), try cursor.u32())
        layer.name = try string(&cursor)
        layer.id = "layer \(layer.name)"
        try properties(&cursor) { kind, cursor in
            switch kind {
            case 6: layer.opacity = Double(try cursor.u32()) / 255
            case 33: layer.opacity = try cursor.float()
            case 7: layer.mode = try cursor.u32()
            case 8: layer.isVisible = try cursor.u32() != 0
            case 11: layer.hasMask = try cursor.u32() != 0
            case 15: (layer.x, layer.y) = (try cursor.i32(), try cursor.i32())
            case 20: layer.id = String(try cursor.u32())
            case 28, 32: if try cursor.u32() != 0 { layer.isLocked = true }
            case 29: layer.isGroup = true
            case 30: while cursor.left >= 4 { layer.path.append(try cursor.u32()) }
            case 21: while cursor.left > 8 {
                let name = try string(&cursor)
                try cursor.skip(4)
                let content = try cursor.take(try cursor.u32())
                if name == "gimp-text-layer" { (layer.text, layer.look) = Self.text(try content.text(0, content.count, .utf8)) }
            }
            default: break
            }
        }
        layer.pixels = try address(&cursor) ?? 0
        layer.mask = try address(&cursor) ?? 0
        return layer
    }

    /// The text comes as `(text "Hello\nyou")`, among the settings.
    private static func text(_ settings: String) -> (String?, String) {
        let marker = settings.contains("(markup \"") ? "(markup \"" : "(text \""
        guard let start = settings.range(of: marker) else { return (nil, settings) }
        var text = "", rest = settings[start.upperBound...]
        while let letter = rest.popFirst(), letter != "\"" {
            guard letter == "\\", let next = rest.popFirst() else { text.append(letter); continue }
            text.append(next == "n" ? "\n" : next)
        }
        if marker.hasPrefix("(markup") { text = text.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression) }
        return (text, String(settings[..<start.lowerBound] + rest))
    }

    private mutating func add(_ layer: Layer) {
        var facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
        if let text = layer.text {
            Readers.add(text: text, to: &facts, &marks)
            marks["Text style"] = layer.look.map { Readers.mark($0) }
        }
        if !layer.isVisible { facts.append(.init("Hidden", "yes")) }
        if layer.isLocked { facts.append(.init("Locked", "yes")) }
        if layer.opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(layer.opacity))) }
        if let mode = Self.modes[layer.mode] { facts.append(.init("Blend mode", mode)) }
        if layer.mask != 0 { facts.append(.init("Mask", layer.hasMask ? "yes" : "off")) }
        // The pixels of a group are only what its layers look like, and those
        // of a text follow from the text.
        if !layer.isGroup, layer.text == nil { marks["Pixels"] = checksum(layer.pixels) }
        if layer.mask != 0 { marks["Mask"] = maskPixels(layer.mask).flatMap(checksum) }
        let settings = layer.isGroup ? nil : ["Position": "\(layer.x), \(layer.y)", "Dimensions": Readers.size(layer.width, layer.height)]
        info.add(.init(id: layer.id, kind: layer.isGroup ? "group" : layer.text == nil ? "layer" : "text layer", name: layer.name, parent: layer.parent, facts: facts, settings: settings, marks: marks))
    }

    // MARK: - Pixels

    private func maskPixels(_ place: Int) -> Int? {
        var cursor = ByteCursor(bytes, big: true, at: place)
        do {
            try cursor.skip(8)
            _ = try string(&cursor)
            try properties(&cursor) { _, _ in }
            return try address(&cursor)
        } catch { return nil }
    }

    /// Width, height and bytes per pixel, and where every tile begins.
    private func tiles(_ place: Int) throws -> (width: Int, height: Int, depth: Int, places: [Int]) {
        var cursor = ByteCursor(bytes, big: true, at: place)
        let width = try cursor.u32(), height = try cursor.u32(), depth = try cursor.u32()
        guard let level = try address(&cursor), depth <= 32 else { throw ReadError.damaged("tiles") }
        cursor = ByteCursor(bytes, big: true, at: level)
        try cursor.skip(8)
        var places: [Int] = []
        while let tile = try address(&cursor) { places.append(tile) }
        return (width, height, depth, places)
    }

    /// Nothing says how long a tile is, but the next one follows at once. The
    /// last has to be unpacked.
    private func checksum(_ place: Int) -> String? {
        guard place > 0, let layer = try? tiles(place) else { return nil }
        let order = layer.places.indices.sorted { layer.places[$0] < layer.places[$1] }
        var marks = Array(repeating: "", count: order.count)
        for (rank, index) in order.enumerated() {
            let start = layer.places[index]
            if rank + 1 < order.count { marks[index] = (try? bytes.slice(start, layer.places[order[rank + 1]] - start)).map { Readers.mark($0) } ?? "" } else {
                let size = Self.size(of: index, layer.width, layer.height)
                marks[index] = (try? tile(start, size.width * size.height, layer.depth)).map { Readers.mark(Data($0)) } ?? ""
            }
        }
        return Readers.mark("\(layer.width) \(layer.height) " + marks.joined(separator: " "))
    }

    private static func size(of tile: Int, _ width: Int, _ height: Int) -> (width: Int, height: Int) {
        let columns = max(1, (width + 63) / 64)
        return (max(0, min(64, width - tile % columns * 64)), max(0, min(64, height - tile / columns * 64)))
    }

    /// The bytes of a tile, pixel by pixel. Packed with runs, they come channel
    /// by channel.
    private func tile(_ place: Int, _ count: Int, _ depth: Int) throws -> [UInt8] {
        let total = count * depth, b = bytes.buffer
        if packing == 0 { return Array(try bytes.slice(place, total).buffer) }
        if packing == 2 {
            let data = try Inflate.raw(bytes.from(place + 2), expected: total, limit: total)
            guard data.count == total else { throw ReadError.damaged("tile") }
            return Array(data)
        }
        guard packing == 1 else { throw ReadError.unsupported("compression") }
        var out = [UInt8](repeating: 0, count: total), at = place
        for channel in 0..<depth {
            var pixel = 0
            while pixel < count {
                guard at + 3 <= b.count else { throw ReadError.truncated }
                // Below 128 one byte is repeated, else all of them follow. Runs
                // of 128 and more have two bytes for their length.
                let code = Int(b[at]), isRepeated = code < 128, isLong = code == 127 || code == 128
                let length = isLong ? Int(b[at + 1]) << 8 | Int(b[at + 2]) : isRepeated ? code + 1 : 256 - code
                at += isLong ? 3 : 1
                guard length > 0, length <= count - pixel else { throw ReadError.damaged("tile") }
                guard at + (isRepeated ? 1 : length) <= b.count else { throw ReadError.truncated }
                for step in 0..<length { out[(pixel + step) * depth + channel] = b[isRepeated ? at : at + step] }
                at += isRepeated ? 1 : length
                pixel += length
            }
        }
        return out
    }

    /// The tile with the highest address shows whether the end is missing.
    private func checkEnd() throws {
        var last: (place: Int, count: Int, depth: Int)?
        do {
            for place in layers.flatMap({ [$0.pixels, $0.mask == 0 ? 0 : maskPixels($0.mask) ?? 0] }) where place > 0 {
                let layer = try tiles(place)
                guard let highest = layer.places.indices.max(by: { layer.places[$0] < layer.places[$1] }), layer.places[highest] > last?.place ?? 0 else { continue }
                let size = Self.size(of: highest, layer.width, layer.height)
                last = (layer.places[highest], size.width * size.height, layer.depth)
            }
            if let last { _ = try tile(last.place, last.count, last.depth) }
        } catch ReadError.truncated { throw ReadError.truncated } catch {}
    }

    /// GIMP keeps no picture of the whole image.
    private func preview() -> Data? {
        let area = layers.reduce(0.0) { $0 + Double($1.width) * Double($1.height) }
        guard isEightBit, area < 150e6, let canvas = Canvas(width, height) else { return nil }
        let hidden = Set(layers.filter { !$0.isVisible }.map(\.path))
        for layer in layers.reversed() where !layer.isGroup && !(1...layer.path.count).contains(where: { hidden.contains(Array(layer.path.prefix($0))) }) {
            guard layer.pixels > 0, var pixels = pixels(layer.pixels) else { continue }
            if layer.mask != 0, layer.hasMask, let mask = maskPixels(layer.mask).flatMap(self.pixels), mask.count == pixels.count {
                for place in stride(from: 3, to: pixels.count, by: 4) { pixels[place] = UInt8(Int(pixels[place]) * Int(mask[place - 1]) / 255) }
            }
            canvas.draw(Data(pixels), layer.width, layer.height, x: layer.x, y: layer.y, opacity: layer.opacity, blend: Self.modes[layer.mode] ?? "normal")
        }
        return canvas.picture
    }

    private func pixels(_ place: Int) -> [UInt8]? {
        guard let layer = try? tiles(place), layer.width > 0, layer.height > 0, layer.width <= 50_000, layer.height <= 50_000, layer.width * layer.height <= 150_000_000, (1...4).contains(layer.depth) else { return nil }
        let columns = (layer.width + 63) / 64, isIndexed = !colors.isEmpty && layer.depth < 3
        guard layer.places.count >= columns * ((layer.height + 63) / 64) else { return nil }
        var out = [UInt8](repeating: 255, count: layer.width * layer.height * 4)
        for (index, start) in layer.places.enumerated() {
            let size = Self.size(of: index, layer.width, layer.height)
            guard size.width > 0, size.height > 0, let tile = try? tile(start, size.width * size.height, layer.depth) else { continue }
            for row in 0..<size.height {
                var to = ((index / columns * 64 + row) * layer.width + index % columns * 64) * 4, from = row * size.width * layer.depth
                for _ in 0..<size.width {
                    let value = Int(tile[from])
                    for channel in 0..<3 {
                        let place = value * 3 + channel
                        out[to + channel] = layer.depth >= 3 ? tile[from + channel] : isIndexed ? (place < colors.count ? colors[place] : 0) : tile[from]
                    }
                    if layer.depth % 2 == 0 { out[to + 3] = tile[from + layer.depth - 1] }
                    to += 4
                    from += layer.depth
                }
            }
        }
        return out
    }
}
