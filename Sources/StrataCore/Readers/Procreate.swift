import Foundation

/// Procreate artwork: a ZIP file with an archive that lists the layers, and
/// a folder of tiles for each of them.
struct Procreate {
    static func read(_ source: Source) throws -> Reading {
        let zip = try source.zip(), preview = zip.picture(["QuickLook/Thumbnail.png"]) ?? Pictured.member(of: zip)
        guard let archive = try zip.read("Document.archive"), let document = try? KeyedArchive.root(archive) else { return Reading(preview: preview) }
        var artwork = Procreate(zip: zip)
        artwork.info.fact("Size", document["size"].text.map { $0.filter { !"{} ".contains($0) }.split(separator: ",") }.flatMap { size in
            size.count == 2 ? Double(size[0]).flatMap { width in Double(size[1]).map { "\(Readers.number(width, 0)) × \(Readers.number($0, 0))" } } : nil
        })
        artwork.info.fact("Resolution", document["SilicaDocumentArchiveDPIKey"].number.map { "\(Readers.number($0)) ppi" })
        artwork.info.fact("Strokes", document["strokeCount"].number.map { Readers.number($0, 0) })
        artwork.info.fact("Time drawn", document["SilicaDocumentTrackedTimeKey"].number.map { Readers.duration($0.rounded()) })
        if document["backgroundHidden"].isTrue { artwork.info.fact("Background", "hidden") }
        artwork.info.marks = document["backgroundColor"].data.map { ["Background color": Readers.mark($0)] }
        for layer in document["unwrappedLayers"].list { artwork.add(layer, parent: nil, depth: 0) }
        return Reading(info: artwork.info, preview: preview)
    }

    private let tiles: [Substring: [ZipFile.Entry]]
    private var info = ProjectInfo(), known = Set<String>()

    private init(zip: ZipFile) { tiles = Dictionary(grouping: zip.entries.filter { $0.name.contains("/") }) { $0.name.prefix { $0 != "/" } } }

    private static let modes = [
        1: "multiply", 2: "screen", 3: "add", 4: "lighten", 5: "exclusion", 6: "difference", 7: "subtract", 8: "linear burn", 9: "color dodge", 10: "color burn", 11: "overlay", 12: "hard light", 13: "color", 14: "luminosity", 15: "hue", 16: "saturation", 17: "soft light", 19: "darken",
        20: "hard mix", 21: "vivid light", 22: "linear light", 23: "pin light", 24: "lighter color", 25: "darker color", 26: "divide",
    ]

    private mutating func add(_ layer: KeyedArchive.Value, parent: String?, depth: Int) {
        guard depth < 32, let type = layer.type else { return }
        let isGroup = type == "SilicaGroup", name = layer["name"].text ?? (isGroup ? "Group" : "Layer")
        // Groups have no number of their own.
        var id = isGroup ? "\(parent ?? "~group")/\(name)" : layer["UUID"].text ?? "\(parent ?? "~layer")/\(name)"
        while !known.insert(id).inserted { id += "+" }
        var facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
        if layer[isGroup ? "isHidden" : "hidden"].isTrue { facts.append(.init("Hidden", "yes")) }
        if layer[isGroup ? "isLocked" : "locked"].isTrue { facts.append(.init("Locked", "yes")) }
        if let opacity = layer["opacity"].number, opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(opacity))) }
        if let mode = (layer["extendedBlend"].number ?? layer["blend"].number).flatMap({ Int(exactly: $0) }).flatMap({ Self.modes[$0] }) { facts.append(.init("Blend mode", mode)) }
        if layer["clipped"].isTrue { facts.append(.init("Clipping mask", "yes")) }
        if layer["preserve"].isTrue { facts.append(.init("Alpha lock", "yes")) }
        if let mask = layer["mask"]["UUID"].text {
            facts.append(.init("Mask", layer["mask"]["hidden"].isTrue ? "off" : "yes"))
            marks["Mask"] = pixels(mask)
        }
        if !isGroup, let uuid = layer["UUID"].text { marks["Pixels"] = pixels(uuid) }
        info.add(.init(id: id, kind: isGroup ? "group" : "layer", name: name, parent: parent, facts: facts, marks: marks))
        for inner in layer["children"].list { add(inner, parent: id, depth: depth + 1) }
    }

    /// The ZIP file has a checksum of every tile already.
    private func pixels(_ id: String) -> String { Readers.mark((tiles[id[...]] ?? []).map { "\($0.name) \($0.crc)" }.sorted().joined(separator: "\n")) }
}
