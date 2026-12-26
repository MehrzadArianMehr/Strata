import Foundation

/// Pixelmator Pro documents: a package with an SQLite database of the layers
/// and their pixels beside it.
struct Pixelmator {
    static func read(_ source: Source) throws -> Reading {
        let isPackage = (try? source.bytes("metadata.info")) != nil
        guard isPackage else { return try Pictured.read(source) }
        let preview = Pictured.package(source)
        guard let database = try? Database(reading: source.file.appending(path: "metadata.info")) else { return Reading(preview: preview) }
        var document = Pixelmator()
        do { try document.read(database, source) } catch { return Reading(preview: preview) }
        return Reading(info: document.info, preview: preview)
    }

    private var info = ProjectInfo()

    private mutating func read(_ database: Database, _ source: Source) throws {
        if let blob = try database.rows("SELECT value FROM document_info WHERE key = 'size'", [], { $0.blob(0) }).first ?? nil, let size = Value(blob).pair {
            info.fact("Size", "\(Readers.number(size.0)) × \(Readers.number(size.1))")
        }
        var details: [Int: [(String, Value)]] = [:]
        for (layer, key, value) in try database.rows("SELECT layer_id, key, value FROM layer_info LIMIT 1000000", [], { ($0.int(0), $0.text(1) ?? "", $0.blob(2)) }) {
            if let value { details[layer, default: []].append((key, Value(value))) }
        }
        let layers = try database.rows("SELECT id, identifier, parent_identifier, index_at_parent, type FROM document_layers ORDER BY index_at_parent DESC LIMIT 100000") { ($0.int(0), $0.text(1) ?? "", $0.text(2) ?? "", $0.int(4)) }
        let known = Set(layers.map(\.1)), inside = Dictionary(grouping: layers) { known.contains($0.2) ? $0.2 : "" }
        var open = Array((inside[""] ?? []).reversed()), done = Set<String>()
        while let (id, name, parent, type) = open.popLast() {
            guard !name.isEmpty, done.insert(name).inserted else { continue }
            add(details[id] ?? [], id: name, parent: known.contains(parent) ? parent : nil, type)
            open += (inside[name] ?? []).reversed()
        }
    }

    private mutating func add(_ details: [(String, Value)], id: String, parent: String?, _ type: Int) {
        let kind = [1: "layer", 2: "text layer", 3: "shape layer", 4: "group"][type] ?? "layer"
        var name = kind, facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        for (key, value) in details.sorted(by: { $0.0 < $1.0 }) {
            switch (key, value.type) {
            case ("name", _): name = value.text ?? name
            case (_, "LOpc"): if let opacity = try? value.content.be16(0), opacity < 100 { facts.append(.init("Opacity", "\(opacity)%")) }
            case ("flags", _):
                guard let flags = try? value.content.le32(0) else { continue }
                if flags & 1 == 0 { facts.append(.init("Hidden", "yes")) }
                if flags & 2 != 0 { facts.append(.init("Locked", "yes")) }
                if flags & 8 != 0 { facts.append(.init("Clipping mask", "yes")) }
            case ("position", _): settings["Position"] = value.pair.map { "\(Readers.number($0.0, 1)), \(Readers.number($0.1, 1))" }
            case ("size", _): settings["Dimensions"] = value.pair.map { "\(Readers.number($0.0, 1)) × \(Readers.number($0.1, 1))" }
            case (_, "Blnd"): marks["Blend mode"] = Readers.mark(value.content)
            default:
                // Several keys belong to each of these.
                let groups = ["text": "Text", "shape": "Shape", "style": "Styles", "color-adj": "Color adjustments", "effect": "Effects", "angle": "Rotation", "scale": "Scale"]
                if let group = groups.first(where: { key.hasPrefix($0.key) })?.value { marks[group] = Readers.mark((marks[group] ?? "") + key + Readers.mark(value.content)) }
            }
        }
        info.add(.init(id: id, kind: kind, name: name, parent: parent, facts: facts, settings: settings, marks: marks))
    }

    /// "4-tP", four letters backward for the type, a length, then the value.
    private struct Value {
        let type: String, content: Bytes

        init(_ data: Data) {
            let bytes = Bytes(data), isKnown = bytes.starts(with: "4-tP") && bytes.count >= 12
            type = isKnown ? String(((try? bytes.text(4, 4)) ?? "").reversed()) : ""
            content = isKnown ? (try? bytes.slice(12, min(bytes.le32(8), bytes.count - 12))) ?? bytes : bytes
        }

        var text: String? { (try? content.le32(0)).flatMap { try? content.text(4, min($0, content.count - 4), .utf8) } }
        var pair: (Double, Double)? { content.count < 16 ? nil : (try? content.double(0, big: false)).flatMap { first in (try? content.double(8, big: false)).map { (first, $0) } } }
    }
}
