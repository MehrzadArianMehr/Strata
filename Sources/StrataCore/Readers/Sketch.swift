import Foundation

/// Sketch documents: a ZIP file with one JSON file per page.
struct Sketch {
    static func read(_ source: Source) throws -> Reading {
        let zip = try source.zip(), preview = zip.picture(["previews/preview.png"])
        var sketch = Sketch()
        let meta = try? zip.json("meta.json"), document = try zip.json("document.json")
        if let version = meta?["appVersion"].text { sketch.info.savedBy = "Sketch \(version)" }
        let files = document["pages"].list.compactMap { $0["_ref"].text }
        sketch.info.fact("Pages", String(files.count))
        for file in files {
            guard let page = try? zip.json("\(file).json") else { sketch.info.isPartial = true; continue }
            sketch.add(page, parent: nil, depth: 0)
        }
        sketch.info.fact("Artboards", String(sketch.info.items.count { $0.kind == "artboard" }))
        var marks: [String: String] = [:]
        for (key, name) in [("layerStyles", "Layer styles"), ("layerTextStyles", "Text styles"), ("swatches", "Color variables")] { if document[key].exists { marks[name] = document[key].mark } }
        sketch.info.marks = marks
        return Reading(info: sketch.info, preview: preview)
    }

    private var info = ProjectInfo()

    private static let kinds = [
        "symbolMaster": "symbol", "symbolInstance": "symbol instance", "shapeGroup": "shape", "shapePath": "path", "triangle": "triangle", "text": "text layer", "bitmap": "picture", "MSImmutableHotspotLayer": "hotspot",
    ]

    private mutating func add(_ layer: JSON, parent: String?, depth: Int) {
        guard let type = layer["_class"].text, let id = layer["do_objectID"].text, depth < 64 else { return }
        let kind = Self.kinds[type] ?? type, frame = layer["frame"], style = layer["style"], context = style["contextSettings"]
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        if kind != "page", let width = frame["width"].number, let height = frame["height"].number {
            let size = "\(Readers.number(width, 1)) × \(Readers.number(height, 1))"
            if kind == "artboard" || kind == "symbol" { facts.append(.init("Size", size)) } else { settings["Dimensions"] = size }
            settings["Position"] = "\(Readers.number(frame["x"].number ?? 0, 1)), \(Readers.number(frame["y"].number ?? 0, 1))"
        }
        if let text = layer["attributedString"]["string"].text {
            Readers.add(text: text, to: &facts, &marks)
            // Ranges move with every letter typed, so only the looks count.
            marks["Text style"] = Readers.mark(layer["attributedString"]["attributes"].list.compactMap { $0["attributes"].mark }.joined(separator: " "))
        }
        if layer["isVisible"].bool == false { facts.append(.init("Hidden", "yes")) }
        if layer["isLocked"].bool == true { facts.append(.init("Locked", "yes")) }
        if let opacity = context["opacity"].number, opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(opacity))) }
        if let turn = layer["rotation"].number, abs(turn) > 0.05 { facts.append(.init("Rotation", "\(Readers.number(-turn, 1))°")) }
        for (key, name) in [("fills", "Fill"), ("borders", "Border"), ("shadows", "Shadow"), ("innerShadows", "Shadow"), ("blur", "Blur")] where style[key].exists { marks[name] = Readers.mark((marks[name] ?? "") + (style[key].mark ?? "")) }
        for (key, name) in [("points", "Shape"), ("image", "Picture"), ("overrideValues", "Overrides"), ("symbolID", "Symbol"), ("flow", "Prototype")] where layer[key].exists && !(key == "symbolID" && kind == "symbol") { marks[name] = layer[key].mark }
        info.add(.init(id: id, kind: kind, name: layer["name"].text ?? kind, parent: parent, facts: facts, settings: settings, marks: marks))
        // The Layers panel begins at the top, the file at the bottom.
        for inner in layer["layers"].list.reversed() { add(inner, parent: id, depth: depth + 1) }
    }
}
