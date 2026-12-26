import Foundation
import ImageIO

/// Photoshop documents, .psd and the larger .psb. All numbers are big-endian.
struct Photoshop {
    static func read(_ source: Source) throws -> Reading {
        var document = Photoshop(bytes: try source.bytes(), source: source)
        return try document.read()
    }

    private struct Layer {
        var top = 0, left = 0, bottom = 0, right = 0
        var channels: [(id: Int, length: Int)] = []
        var blend = "norm", opacity = 255, isClipped = false, isHidden = false, name = ""
        var mask: Bytes?, blocks: [String: Bytes] = [:], pixels: [Int: Bytes] = [:]
        /// 1 or 2 for a group, 3 for the mark at its bottom end.
        var section = 0

        var isEmpty: Bool { right <= left || bottom <= top }
    }
    private struct Linked { var name: String, path: String?, content: String? }

    private let bytes: Bytes, source: Source
    private var isLarge = false
    private var info = ProjectInfo()
    private var linked: [String: Linked] = [:]

    private init(bytes: Bytes, source: Source) { self.bytes = bytes; self.source = source }

    private static let adjustments = [
        "levl": "Levels", "curv": "Curves", "hue2": "Hue/Saturation", "hue ": "Hue/Saturation", "brit": "Brightness/Contrast", "CgEd": "Brightness/Contrast", "blnc": "Color Balance",
        "blwh": "Black & White", "phfl": "Photo Filter", "mixr": "Channel Mixer", "clrL": "Color Lookup", "nvrt": "Invert", "post": "Posterize", "thrs": "Threshold",
        "grdm": "Gradient Map", "selc": "Selective Color", "vibA": "Vibrance", "expA": "Exposure",
    ]
    private static let fills = ["SoCo": "Color", "GdFl": "Gradient", "PtFl": "Pattern"]
    private static let blends = [
        "pass": "pass through", "norm": "normal", "diss": "dissolve", "dark": "darken", "mul ": "multiply", "idiv": "color burn", "lbrn": "linear burn", "dkCl": "darker color", "lite": "lighten",
        "scrn": "screen", "div ": "color dodge", "lddg": "linear dodge", "lgCl": "lighter color", "over": "overlay", "sLit": "soft light", "hLit": "hard light", "vLit": "vivid light",
        "lLit": "linear light", "pLit": "pin light", "hMix": "hard mix", "diff": "difference", "smud": "exclusion", "fsub": "subtract", "fdiv": "divide", "hue ": "hue", "sat ": "saturation",
        "colr": "color", "lum ": "luminosity",
    ]
    private static let effects = [
        "DrSh": "Drop Shadow", "IrSh": "Inner Shadow", "OrGl": "Outer Glow", "IrGl": "Inner Glow", "ebbl": "Bevel & Emboss", "ChFX": "Satin", "SoFi": "Color Overlay", "GrFl": "Gradient Overlay",
        "patternFill": "Pattern Overlay", "FrFX": "Stroke", "dropShadowMulti": "Drop Shadow", "innerShadowMulti": "Inner Shadow", "solidFillMulti": "Color Overlay",
        "gradientFillMulti": "Gradient Overlay", "frameFXMulti": "Stroke",
    ]
    private static let labels = [1: "red", 2: "orange", 3: "yellow", 4: "green", 5: "blue", 6: "violet", 7: "gray"]

    private mutating func read() throws -> Reading {
        guard bytes.starts(with: "8BPS") else { throw bytes.count < 26 ? ReadError.truncated : .damaged("not a Photoshop file") }
        isLarge = try bytes.be16(4) == 2
        let channels = try bytes.be16(12), height = try bytes.be32(14), width = try bytes.be32(18), depth = try bytes.be16(22)
        let modes = [0: "Bitmap", 1: "Grayscale", 2: "Indexed", 3: "RGB", 4: "CMYK", 7: "Multichannel", 8: "Duotone", 9: "Lab"]
        guard let mode = modes[try bytes.be16(24)] else { throw ReadError.damaged("color mode") }

        var all = ByteCursor(bytes, big: true, at: 26)
        try all.skip(try all.u32())
        let resources = resources(try all.take(try all.u32()))
        let section = try all.take(try length(&all))
        try checkEnd(&all, rows: channels * height)

        info.savedBy = resources[1060].flatMap { XMP($0.data) }?.savedBy
        info.fact("Size", Readers.size(width, height))
        if let density = resources[1005].flatMap({ try? $0.be32(0) }) { info.fact("Resolution", "\(Readers.number(Double(density) / 65536)) ppi") }
        info.fact("Color", "\(mode), \(depth) bit")
        info.fact("Color profile", resources[1039].flatMap(Self.profile))
        if let guides = resources[1032], let count = try? guides.be32(12), count > 0 { info.marks = ["Guides": Readers.mark(guides)] }

        // Layers are the part worth the most, but the rest stands without them.
        do { try addLayers(section) } catch { info.isPartial = true }
        if let comps = resources[1065] { addComps(comps) }
        return Reading(info: info, preview: preview(resources, width, height))
    }

    /// Larger files count in 64 bits where the others need 32.
    private func length(_ cursor: inout ByteCursor) throws -> Int { isLarge ? try cursor.u64() : try cursor.u32() }

    /// The flat picture comes last, so it shows whether the file is whole.
    private func checkEnd(_ all: inout ByteCursor, rows: Int) throws {
        guard try all.u16() == 1 else { return }
        let table = try all.take(rows * (isLarge ? 4 : 2))
        var size = 0
        for row in 0..<rows { size += isLarge ? try table.be32(row * 4) : try table.be16(row * 2) }
        guard size <= all.left else { throw ReadError.truncated }
    }

    private func resources(_ section: Bytes) -> [Int: Bytes] {
        var found: [Int: Bytes] = [:], cursor = ByteCursor(section, big: true)
        while cursor.left > 12, (try? cursor.skip(4)) != nil, let id = try? cursor.u16(), let name = try? cursor.u8() {
            guard (try? cursor.skip(name | 1)) != nil, let size = try? cursor.u32(), let data = try? cursor.take(size) else { break }
            found[id] = found[id] ?? data
            if size % 2 == 1 { try? cursor.skip(1) }
        }
        return found
    }

    /// The name inside a color profile.
    private static func profile(_ data: Bytes) -> String? {
        guard let count = try? data.be32(128), count < 100 else { return nil }
        for index in 0..<count {
            let entry = 132 + index * 12
            guard (try? data.text(entry, 4)) == "desc", let place = try? data.be32(entry + 4), let type = try? data.text(place, 4) else { continue }
            if type == "desc" { return try? data.cString(place + 12, limit: 200) }
            guard type == "mluc", let length = try? data.be32(place + 20), let start = try? data.be32(place + 24), length < 1000 else { return nil }
            return try? data.text(place + start, length, .utf16BigEndian)
        }
        return nil
    }

    /// The flat picture when the file has a good one that isn't enormous, or
    /// else the small JPEG beside it.
    private func preview(_ resources: [Int: Bytes], _ width: Int, _ height: Int) -> Data? {
        let small = resources[1036].flatMap { try? $0.from(28).data }
        let isDrawn = resources[1057].flatMap { try? $0.u8(4) } != 0
        guard isDrawn || small == nil, width * height <= 60_000_000, let data = try? Data(contentsOf: source.file, options: .alwaysMapped),
              let picture = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceCopyPropertiesAtIndex(picture, 0, nil) != nil else { return small }
        return data
    }

    // MARK: - Layers

    private mutating func addLayers(_ section: Bytes) throws {
        var cursor = ByteCursor(section, big: true)
        guard cursor.left > 0 else { return }
        var layers = try readLayers(try cursor.take(try length(&cursor)))
        if cursor.left >= 4 { try cursor.skip(try cursor.u32()) }
        for (key, data) in blocks(&cursor) {
            switch key {
            // With 16 or 32 bits per channel the layers are kept here.
            case "Lr16", "Lr32": if layers.isEmpty { layers = try readLayers(data) }
            case "lnkD", "lnk2", "lnk3", "lnkE": addLinked(data)
            default: break
            }
        }
        info.fact("Layers", String(layers.count { $0.section == 0 }))
        // The file goes from bottom to top, the Layers panel from top to
        // bottom. That way a group comes before what is in it.
        var groups: [String] = []
        for (index, layer) in layers.enumerated().reversed() {
            if layer.section == 3 { _ = groups.popLast(); continue }
            let id = "layer \((try? layer.blocks["lyid"]?.be32(0)).map(String.init) ?? "\(layer.name)/\(index)")"
            add(layer, id: id, parent: groups.last)
            if layer.section != 0 { groups.append(id) }
        }
    }

    private func readLayers(_ data: Bytes) throws -> [Layer] {
        guard data.count >= 2 else { return [] }
        var cursor = ByteCursor(data, big: true)
        let count = abs(try cursor.i16())
        var layers: [Layer] = []
        for _ in 0..<count { layers.append(try readLayer(&cursor)) }
        for index in layers.indices {
            for channel in layers[index].channels { layers[index].pixels[channel.id] = try cursor.take(channel.length) }
        }
        return layers
    }

    private func readLayer(_ cursor: inout ByteCursor) throws -> Layer {
        var layer = Layer()
        layer.top = try cursor.i32()
        layer.left = try cursor.i32()
        layer.bottom = try cursor.i32()
        layer.right = try cursor.i32()
        for _ in 0..<(try cursor.u16()) { layer.channels.append((try cursor.i16(), try length(&cursor))) }
        guard try cursor.text(4) == "8BIM" else { throw ReadError.damaged("layer") }
        layer.blend = try cursor.text(4)
        layer.opacity = try cursor.u8()
        layer.isClipped = try cursor.u8() == 1
        layer.isHidden = try cursor.u8() & 2 != 0
        try cursor.skip(1)
        var extra = ByteCursor(try cursor.take(try cursor.u32()), big: true)
        layer.mask = try extra.take(try extra.u32())
        try extra.skip(try extra.u32())
        let nameLength = try extra.u8()
        layer.name = try extra.text(nameLength, .macOSRoman)
        try extra.skip((4 - (nameLength + 1) % 4) % 4)
        layer.blocks = Dictionary(blocks(&extra), uniquingKeysWith: { first, _ in first })
        if let name = layer.blocks["luni"], let text = try? Self.unicode(name, 0) { layer.name = text }
        if let divider = layer.blocks["lsct"] ?? layer.blocks["lsdk"] {
            layer.section = (try? divider.be32(0)) ?? 0
            if divider.count >= 12, let blend = try? divider.text(8, 4) { layer.blend = blend }
        }
        return layer
    }

    /// Everything newer than Photoshop 4 sits in blocks with a name.
    private func blocks(_ cursor: inout ByteCursor) -> [(String, Bytes)] {
        let long: Set<String> = ["LMsk", "Lr16", "Lr32", "Layr", "Mt16", "Mt32", "Mtrn", "Alph", "FMsk", "lnk2", "lnk3", "lnkE", "FEid", "FXid", "PxSD", "pths", "extd", "extn", "cinf", "artd"]
        var found: [(String, Bytes)] = [], strayed = 0
        while cursor.left >= 12, strayed < 4, let sign = try? cursor.text(4) {
            guard sign == "8BIM" || sign == "8B64" else {
                // Some writers fill up to a multiple of four, some don't.
                cursor = ByteCursor(cursor.bytes, big: true, at: cursor.place - 3)
                strayed += 1
                continue
            }
            strayed = 0
            guard let key = try? cursor.text(4), let size = try? isLarge && long.contains(key) ? cursor.u64() : cursor.u32(), let data = try? cursor.take(size) else { break }
            found.append((key, data))
        }
        return found
    }

    private static func unicode(_ bytes: Bytes, _ place: Int) throws -> String {
        try bytes.text(place + 4, try bytes.be32(place) * 2, .utf16BigEndian).trimmingCharacters(in: ["\0"])
    }

    private mutating func add(_ layer: Layer, id: String, parent: String?) {
        var kind = "layer", facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        let blocks = layer.blocks, pixels = Readers.mark(layer.pixels.filter { $0.key >= -1 }.sorted { $0.key < $1.key }.map { "\($0.key) \(Readers.mark($0.value))" }.joined())
        if layer.section != 0 {
            kind = blocks["artb"] == nil && blocks["artd"] == nil ? "group" : "artboard"
        } else if let text = blocks["TySh"] {
            kind = "text layer"
            if let style = PhotoshopText(text) {
                Readers.add(text: style.text, to: &facts, &marks)
                if let font = style.font { facts.append(.init("Font", font)) }
                marks["Text style"] = style.mark
            }
        } else if let placed = blocks["SoLd"] ?? blocks["SoLE"], let values = Descriptor(placed, at: 12) {
            kind = "smart object"
            let file = values["Idnt"]?.text.flatMap { linked[$0] }
            if let name = file?.name, !name.isEmpty { facts.append(.init("Contents", name)) }
            if let path = file?.path { info.media.append(path) }
            marks["Contents"] = file?.content ?? (file == nil ? pixels : nil)
            // Four corners, starting at the top left.
            let corners = values["Trnf"]?.list.compactMap(\.number) ?? []
            if corners.count == 8 { settings["Rotation"] = "\(Readers.number(atan2(corners[3] - corners[1], corners[2] - corners[0]) * 180 / .pi, 1))°" }
            if values["filterFX"] != nil { facts.append(.init("Smart filters", "yes")) }
        } else if blocks["PlLd"] != nil {
            kind = "smart object"
            marks["Contents"] = pixels
        } else if let (key, type) = Self.adjustments.sorted(by: { $0.key < $1.key }).first(where: { blocks[$0.key] != nil }) {
            kind = "adjustment layer"
            facts.append(.init("Type", type))
            // Photoshop keeps the newer settings beside an outdated block.
            marks["Settings"] = Readers.mark((key == "brit" ? blocks["CgEd"] : nil) ?? blocks[key]!)
        } else if let (key, type) = Self.fills.first(where: { blocks[$0.key] != nil }) {
            let shape = blocks["vmsk"] ?? blocks["vsms"]
            kind = shape == nil ? "fill layer" : "shape layer"
            let color = Descriptor(blocks[key]!, at: 4)?["Clr "]?.object.flatMap(Self.color)
            facts.append(.init("Fill", color ?? type.lowercased()))
            if color == nil { marks["Fill"] = Readers.mark(blocks[key]!) }
            if let shape { marks["Shape"] = Readers.mark(shape) }
        } else { marks["Pixels"] = layer.isEmpty ? "" : pixels }

        if !layer.isEmpty, layer.section == 0, kind != "adjustment layer" {
            settings["Position"] = "\(layer.left), \(layer.top)"
            settings["Dimensions"] = Readers.size(layer.right - layer.left, layer.bottom - layer.top)
        }
        if kind == "artboard", let area = (blocks["artb"] ?? blocks["artd"]).flatMap({ Descriptor($0, at: 4) })?["artboardRect"]?.object {
            let side = { (name: String) in area[name]?.number ?? 0 }
            facts.append(.init("Size", "\(Readers.number(side("Rght") - side("Left"), 0)) × \(Readers.number(side("Btom") - side("Top "), 0))"))
            settings["Position"] = "\(Readers.number(side("Left"), 0)), \(Readers.number(side("Top "), 0))"
        }
        if layer.isHidden { facts.append(.init("Hidden", "yes")) }
        if layer.blend != "norm", layer.blend != "pass" || layer.section == 0 { facts.append(.init("Blend mode", Self.blends[layer.blend] ?? layer.blend)) }
        if layer.opacity < 255 { facts.append(.init("Opacity", Readers.percent(Double(layer.opacity) / 255))) }
        if let fill = blocks["iOpa"].flatMap({ try? $0.u8(0) }), fill < 255 { facts.append(.init("Fill opacity", Readers.percent(Double(fill) / 255))) }
        if layer.isClipped { facts.append(.init("Clipped to the layer below", "yes")) }
        if let lock = blocks["lspf"].flatMap({ try? $0.be32(0) }), lock & 0x8000_0006 != 0 { facts.append(.init("Locked", "yes")) }
        if let label = blocks["lclr"].flatMap({ try? $0.be16(0) }), let color = Self.labels[label] { facts.append(.init("Label", color)) }

        // The mask of a shape may also be there as pixels, which is flag 8.
        if let mask = layer.mask, mask.count >= 18, let flags = try? mask.u8(17), flags & 8 == 0, let drawn = layer.pixels[-2] ?? layer.pixels[-3] {
            // Adjustments always come with one.
            if kind != "adjustment layer" || flags & 2 != 0 { facts.append(.init("Mask", flags & 2 == 0 ? "on" : "off")) }
            marks["Mask"] = Readers.mark("\((try? mask.slice(0, 17)).map(Readers.mark) ?? "") \(Readers.mark(drawn))")
        }
        if kind != "shape layer", let mask = blocks["vmsk"] ?? blocks["vsms"], mask.count > 8, let flags = try? mask.be32(4) {
            facts.append(.init("Vector mask", flags & 4 == 0 ? "on" : "off"))
            marks["Vector mask"] = Readers.mark(mask)
        }
        if let style = blocks["lmfx"] ?? blocks["lfx2"], let values = Descriptor(style, at: 8) {
            let isOn = values["masterFXSwitch"]?.number != 0
            var names = values.items.filter { _, value in ([value] + value.list).contains { ($0.object?["enab"]?.number ?? 0) != 0 } }.compactMap { Self.effects[$0.0] }
            names = names.enumerated().filter { names.firstIndex(of: $1) == $0 }.map(\.element)
            if !names.isEmpty {
                facts.append(.init("Effects", names.joined(separator: ", ") + (isOn ? "" : " (off)")))
                marks["Effects"] = Readers.mark(style)
            }
        }
        info.add(.init(id: id, kind: kind, name: layer.name, parent: parent, facts: facts, settings: settings, marks: marks))
    }

    private static func color(_ color: Descriptor) -> String? {
        guard let red = color["Rd  "]?.number, let green = color["Grn "]?.number, let blue = color["Bl  "]?.number else { return nil }
        let part = { (value: Double) in value.isFinite ? Int(max(0, min(255, value.rounded()))) : 0 }
        return String(format: "#%02x%02x%02x", part(red), part(green), part(blue))
    }

    /// Files inside smart objects, and those linked from outside.
    private mutating func addLinked(_ data: Bytes) {
        var cursor = ByteCursor(data, big: true)
        while cursor.left > 8, let size = try? cursor.u64(), let item = try? cursor.take(size) {
            cursor.align(4)
            guard let (id, file) = try? linkedFile(item) else { continue }
            linked[id] = file
        }
    }

    private func linkedFile(_ item: Bytes) throws -> (String, Linked) {
        var cursor = ByteCursor(item, big: true)
        let type = try cursor.text(4), version = try cursor.u32()
        let id = try cursor.text(try cursor.u8())
        let name = try cursor.text(try cursor.u32() * 2, .utf16BigEndian).trimmingCharacters(in: ["\0"])
        try cursor.skip(8)
        let size = try cursor.u64()
        if try cursor.u8() == 1 { try cursor.skip(4); _ = try Descriptor(&cursor) }
        guard type == "liFE" else { return (id, Linked(name: name, path: nil, content: type == "liFD" ? Readers.mark(try cursor.take(size)) : nil)) }
        try cursor.skip(4)
        let place = try Descriptor(&cursor)
        let paths = [place["fullPath"], place["originalPath"], place["relPath"]].map { $0?.text.flatMap(Self.path) }
        var changed = ""
        if version > 3 { changed = Readers.mark(try cursor.take(24)) }
        return (id, Linked(name: name, path: source.locate(paths), content: changed))
    }

    private static func path(_ text: String) -> String? { text.hasPrefix("file:") ? URL(string: text)?.path ?? text : text }

    private mutating func addComps(_ data: Bytes) {
        guard let list = Descriptor(data, at: 4)?["list"]?.list else { return }
        for comp in list.compactMap(\.object) {
            guard let name = comp["Nm  "]?.text, let id = comp["compID"]?.number else { continue }
            var facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
            if let note = comp["comment"]?.text { Readers.add(text: note, to: &facts, &marks, as: "Note") }
            info.add(.init(id: "comp \(Readers.number(id, 0))", kind: "layer comp", name: name, facts: facts, marks: marks))
        }
    }
}

/// The words of a text layer and how they look.
private struct PhotoshopText {
    var text = "", font: String?
    /// Fonts, sizes, colors and warp, but not the words.
    var mark: String?

    init?(_ block: Bytes) {
        // Two bytes, six numbers for the place and turn, two versions.
        guard let values = Descriptor(block, at: 56), let words = values["Txt "]?.text else { return nil }
        text = words
        guard let engine = values["EngineData"]?.data else { return }
        // Runs say how many letters look alike, which any typing changes.
        // What the letters look like comes after that.
        var looks: [String] = []
        for key in ["/Font ", "/FontSize ", "/FillColor", "/Tracking ", "/Leading ", "/HorizontalScale ", "/VerticalScale ", "/Justification ", "/FauxBold ", "/FauxItalic "] {
            var place = 0
            while let hit = engine.find(key, from: place), looks.count < 2000 {
                let isColor = key == "/FillColor"
                let end = engine.find(isColor ? ">>" : "\n", from: hit, limit: 400) ?? hit + key.utf8.count
                looks.append((try? engine.text(hit, end - hit))?.filter { !$0.isWhitespace } ?? "")
                place = max(end, hit + 1)
            }
        }
        mark = Readers.mark(looks.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }.joined(separator: " "))
        font = Self.fonts(engine, looks.first { $0.hasPrefix("/Font") }.flatMap { Int($0.dropFirst(5)) } ?? 0)
    }

    /// The font set is a list of names in UTF-16 between brackets.
    private static func fonts(_ engine: Bytes, _ index: Int) -> String? {
        guard var place = engine.find("/FontSet") else { return nil }
        for step in 0...max(0, min(index, 200)) {
            guard let hit = engine.find("/Name", from: place), let start = engine.find("(", from: hit, limit: 16), let end = engine.find(")", from: start, limit: 300) else { return nil }
            if step == index { return try? engine.text(start + 1, end - start - 1, .utf16) }
            place = end
        }
        return nil
    }
}

/// Photoshop's way to write down named values.
struct Descriptor {
    indirect enum Value {
        case number(Double), text(String), object(Descriptor), list([Value]), data(Bytes)

        var number: Double? { if case let .number(value) = self { value } else { nil } }
        var text: String? { if case let .text(value) = self { value } else { nil } }
        var object: Descriptor? { if case let .object(value) = self { value } else { nil } }
        var list: [Value] { if case let .list(value) = self { value } else { [] } }
        var data: Bytes? { if case let .data(value) = self { value } else { nil } }
    }

    private(set) var items: [(String, Value)] = []

    subscript(_ key: String) -> Value? { items.first { $0.0 == key }?.1 }

    init?(_ bytes: Bytes, at place: Int) {
        var cursor = ByteCursor(bytes, big: true, at: place)
        guard let read = try? Descriptor(&cursor) else { return nil }
        self = read
    }

    init(_ cursor: inout ByteCursor, depth: Int = 0) throws {
        guard depth < 40 else { throw ReadError.damaged("descriptor") }
        _ = try Self.unicode(&cursor)
        _ = try Self.key(&cursor)
        for _ in 0..<(try cursor.u32()) { items.append((try Self.key(&cursor), try Self.value(&cursor, try cursor.text(4), depth))) }
    }

    private static func unicode(_ cursor: inout ByteCursor) throws -> String { try cursor.text(try cursor.u32() * 2, .utf16BigEndian).trimmingCharacters(in: ["\0"]) }

    /// Four letters, or a longer name with its length before it.
    private static func key(_ cursor: inout ByteCursor) throws -> String {
        let length = try cursor.u32()
        return try cursor.text(length == 0 ? 4 : length)
    }

    private static func value(_ cursor: inout ByteCursor, _ type: String, _ depth: Int) throws -> Value {
        switch type {
        case "Objc", "GlbO": return .object(try Descriptor(&cursor, depth: depth + 1))
        case "VlLs":
            guard depth < 40 else { throw ReadError.damaged("descriptor") }
            var list: [Value] = []
            for _ in 0..<(try cursor.u32()) { list.append(try value(&cursor, try cursor.text(4), depth + 1)) }
            return .list(list)
        case "doub": return .number(try cursor.double())
        case "UntF": try cursor.skip(4); return .number(try cursor.double())
        case "UnFl":
            try cursor.skip(4)
            return .data(try cursor.take(try cursor.u32() * 8))
        case "TEXT": return .text(try unicode(&cursor))
        case "enum": _ = try key(&cursor); return .text(try key(&cursor))
        case "long": return .number(Double(try cursor.i32()))
        case "comp": return .number(Double(try cursor.integer(Int64.self)))
        case "bool": return .number(Double(try cursor.u8()))
        case "type", "GlbC": _ = try unicode(&cursor); return .text(try key(&cursor))
        case "alis", "tdta", "Pth ": return .data(try cursor.take(try cursor.u32()))
        case "ObAr":
            try cursor.skip(4)
            return .object(try Descriptor(&cursor, depth: depth + 1))
        case "obj ":
            for _ in 0..<(try cursor.u32()) {
                let form = try cursor.text(4)
                if form != "Idnt", form != "indx" { _ = try unicode(&cursor); _ = try key(&cursor) }
                switch form {
                case "prop": _ = try key(&cursor)
                case "Enmr": _ = try key(&cursor); _ = try key(&cursor)
                case "rele", "Idnt", "indx": try cursor.skip(4)
                case "name": _ = try unicode(&cursor)
                default: break
                }
            }
            return .list([])
        default: throw ReadError.unsupported("descriptor value \(type)")
        }
    }
}
