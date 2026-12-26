import Foundation

/// Krita documents: a ZIP file with the layers as XML and their pixels in a
/// file each.
struct Krita {
    static func read(_ source: Source) throws -> Reading {
        let zip = try source.zip(), preview = zip.picture(["mergedimage.png", "preview.png"])
        let root = try zip.xml("maindoc.xml")
        guard let image = root.first("IMAGE") else { throw ReadError.damaged("not a Krita document") }
        var document = Krita(zip: zip)
        document.info.savedBy = root["kritaVersion"].map { "Krita \($0)" }
        if let width = image["width"].flatMap(Int.init), let height = image["height"].flatMap(Int.init) { document.info.fact("Size", Readers.size(width, height)) }
        document.info.fact("Resolution", image["x-res"].flatMap(Double.init).map { "\(Readers.number($0)) ppi" })
        document.info.fact("Color", image["colorspacename"])
        document.info.fact("Color profile", image["profile"])
        if let layers = image.first("layers") { document.add(layers, parent: nil, depth: 0) }
        document.info.media += document.linked.compactMap { source.locate([$0]) }
        return Reading(info: document.info, preview: preview)
    }

    private let zip: ZipFile
    /// Files by the layer they belong to: "layer3", "layer3.f1", "layer3.icc".
    private let files: [String: [ZipFile.Entry]]
    private var info = ProjectInfo(), linked: [String] = []

    private init(zip: ZipFile) {
        self.zip = zip
        files = Dictionary(grouping: zip.entries.filter { $0.name.contains("/layers/") }) { entry in
            let name = entry.name.components(separatedBy: "/layers/").last ?? ""
            return String(name.prefix { $0 != "." && $0 != "/" })
        }
    }

    private static let kinds = [
        "paintlayer": "paint layer", "grouplayer": "group", "shapelayer": "vector layer", "filelayer": "file layer", "clonelayer": "clone layer", "adjustmentlayer": "filter layer", "generatorlayer": "fill layer",
        "transparencymask": "transparency mask", "filtermask": "filter mask", "transformmask": "transform mask", "selectionmask": "selection", "colorizemask": "colorize mask",
    ]

    /// The topmost layer is the first.
    private mutating func add(_ list: XMLNode, parent: String?, depth: Int) {
        for layer in list.children where layer.name == "layer" || layer.name == "mask" {
            guard let id = layer["uuid"], depth < 64 else { continue }
            let kind = layer["nodetype"].map { Self.kinds[$0] ?? $0 } ?? "layer"
            var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
            if layer["visible"] == "0" { facts.append(.init("Hidden", "yes")) }
            if layer["locked"] == "1" { facts.append(.init("Locked", "yes")) }
            if let opacity = layer["opacity"].flatMap(Double.init), opacity < 255 { facts.append(.init("Opacity", Readers.percent(opacity / 255))) }
            if let mode = layer["compositeop"], mode != "normal", !mode.isEmpty { facts.append(.init("Blend mode", mode.replacingOccurrences(of: "_", with: " "))) }
            if layer["passthrough"] == "1" { facts.append(.init("Pass through", "yes")) }
            if let filter = layer["filtername"] ?? layer["generatorname"] { facts.append(.init("Filter", filter)) }
            if let file = layer["source"], kind == "file layer" {
                facts.append(.init("File", (file as NSString).lastPathComponent))
                linked.append(file)
            }
            if let x = layer["x"], let y = layer["y"] { settings["Position"] = "\(x), \(y)" }
            for entry in layer["filename"].flatMap({ files[$0] }) ?? [] {
                let rest = entry.name.components(separatedBy: "/layers/").last?.drop { $0 != "." && $0 != "/" } ?? ""
                // ".f2" is the second frame of an animation.
                let name = rest.isEmpty || rest.hasPrefix(".f") && rest.dropFirst(2).allSatisfy(\.isNumber) || rest == ".pixelselection" ? "Pixels" : rest.hasSuffix(".svg") ? "Shapes" : rest.hasPrefix(".filterconfig") ? "Filter settings" : rest.hasPrefix(".keyframes") ? "Keyframes" : nil
                guard let name, let data = try? zip.read(entry) else { continue }
                marks[name] = Readers.mark((marks[name] ?? "") + (name == "Pixels" ? Self.pixels(Bytes(data)) : Readers.mark(data)))
            }
            info.add(.init(id: id, kind: kind, name: layer["name"] ?? kind, parent: parent, facts: facts, settings: settings, marks: marks))
            for inner in layer.children where inner.name == "masks" || inner.name == "layers" { add(inner, parent: id, depth: depth + 1) }
        }
    }

    /// Tiles come in no fixed order, each after a line like "64,0,LZF,812".
    private static func pixels(_ bytes: Bytes) -> String {
        guard var place = bytes.find("DATA ", limit: 200).flatMap({ bytes.find("\n", from: $0, limit: 20) }) else { return Readers.mark(bytes) }
        var tiles: [String] = []
        while let end = bytes.find("\n", from: place + 1, limit: 80), let line = try? bytes.text(place + 1, end - place - 1), let length = line.split(separator: ",").last.flatMap({ Int($0) }), let tile = try? bytes.slice(end + 1, length) {
            tiles.append("\(line) \(Readers.mark(tile))")
            place = end + length
        }
        return Readers.mark(tiles.sorted().joined(separator: "\n"))
    }
}
