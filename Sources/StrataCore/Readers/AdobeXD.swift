import Foundation

/// Adobe XD documents: a ZIP file with one JSON file per artboard. Adobe
/// never described it, so anything unexpected is passed over.
struct AdobeXD {
    static func read(_ source: Source) throws -> Reading {
        let zip = try source.zip(), preview = zip.picture(["preview.png", "thumbnail.png"])
        guard let manifest = try? zip.json("manifest") else { return Reading(preview: preview) }
        var document = AdobeXD()
        document.info.savedBy = (try? zip.read("META-INF/metadata.xml")).flatMap { $0 }.flatMap { XMP($0) }?.savedBy
        let boards = manifest["children"].list.first { $0["path"].text == "artwork" }?["children"].list ?? []
        document.info.fact("Artboards", String(boards.count { $0["path"].text?.hasPrefix("artboard-") == true }))
        for board in boards {
            guard let path = board["path"].text else { continue }
            let isBoard = path.hasPrefix("artboard-"), size = board["uxdesign#bounds"], id = isBoard ? path : nil
            if let id {
                var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:]
                if let width = size["width"].number, let height = size["height"].number { facts.append(.init("Size", "\(Readers.number(width, 1)) × \(Readers.number(height, 1))")) }
                if let x = size["x"].number, let y = size["y"].number { settings["Position"] = "\(Readers.number(x, 1)), \(Readers.number(y, 1))" }
                document.info.add(.init(id: id, kind: "artboard", name: board["name"].text ?? "Artboard", facts: facts, settings: settings))
            }
            guard let content = try? zip.json("artwork/\(path)/graphics/graphicContent.agc") else { continue }
            for child in content["children"].list { for item in child["type"].text == "artboard" ? child["artboard"]["children"].list.reversed() : [child] { document.add(item, parent: id, depth: 0) } }
        }
        return Reading(info: document.info, preview: preview)
    }

    private var info = ProjectInfo()

    private mutating func add(_ item: JSON, parent: String?, depth: Int) {
        guard let type = item["type"].text, let id = item["id"].id ?? item["guid"].id, depth < 64 else { return }
        let kinds = ["text": "text layer", "syncRef": "component instance"], kind = kinds[type] ?? type
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        if let text = item["text"]["rawText"].text { Readers.add(text: text, to: &facts, &marks) }
        if item["visible"].bool == false { facts.append(.init("Hidden", "yes")) }
        if let opacity = item["style"]["opacity"].number, opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(opacity))) }
        if let x = item["transform"]["tx"].number, let y = item["transform"]["ty"].number { settings["Position"] = "\(Readers.number(x, 1)), \(Readers.number(y, 1))" }
        for (key, name) in [("fill", "Fill"), ("stroke", "Border"), ("filters", "Effects"), ("font", "Font"), ("textAttributes", "Text style")] where item["style"][key].exists { marks[name] = item["style"][key].mark }
        if item["shape"].exists { marks["Shape"] = item["shape"].mark }
        info.add(.init(id: id, kind: kind, name: item["name"].text ?? kind.prefix(1).uppercased() + kind.dropFirst(), parent: parent, facts: facts, settings: settings, marks: marks))
        for inner in item["group"]["children"].list.reversed() { add(inner, parent: id, depth: depth + 1) }
    }
}
