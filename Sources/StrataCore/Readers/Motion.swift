import Foundation

/// Apple Motion projects and the templates it makes for Final Cut Pro: plain
/// XML that writes down every value, also those nobody has touched.
struct Motion {
    static func read(_ source: Source) throws -> Reading {
        let root = try source.xml(skipping: ["viewer", "projectPanel", "timelinePanel", "curveeditor", "audioEditor", "publishSettings", "exportSettings"])
        guard root.name == "ozml" else { throw ReadError.damaged("not a Motion project") }
        guard let scene = root.first("scene") else { throw ReadError.damaged("no scene") }
        var project = Motion(source)
        project.read(root, scene)
        // Templates have their picture beside them.
        return Reading(info: project.info, preview: source.type == "motn" ? nil : Readers.beside(source, "large.png"))
    }

    private let source: Source
    private var info = ProjectInfo()

    private init(_ source: Source) { self.source = source }

    private mutating func read(_ root: XMLNode, _ scene: XMLNode) {
        info.unit = .seconds
        info.savedBy = root.text("displayversion").map { "\(source.app.name) \($0)" }
        let settings = scene.first("sceneSettings") ?? scene
        if let width = settings.text("width").flatMap({ Int($0) }), let height = settings.text("height").flatMap({ Int($0) }) { info.fact("Size", Readers.size(width, height)) }
        if let rate = settings.text("frameRate").flatMap(Double.init), rate > 0 {
            info.fact("Frame rate", Readers.rate(rate))
            if let frames = settings.text("duration").flatMap(Double.init), frames > 0 { info.fact("Duration", Readers.duration(frames / rate)) }
        }
        for node in scene.children { add(node, parent: nil, depth: 0) }
        for node in scene.descendants("pathURL") {
            let path = URL(string: node.text)?.path(percentEncoded: false) ?? node.text
            if !path.isEmpty, let found = source.locate([path]) { info.media.append(found) }
        }
    }

    private mutating func add(_ node: XMLNode, parent: String?, depth: Int) {
        guard let kind = ["layer": "group", "scenenode": "layer", "behavior": "behavior", "filter": "filter", "audio": "audio layer", "footage": "footage"][node.name], let id = node["id"] else { return }
        var settings: [String: String] = [:], marks: [String: String] = [:], facts: [ProjectInfo.Fact] = []
        for part in node.children where part.name == "parameter" { gather(part, "", &settings, &marks, depth: 0) }
        if let text = node.text("text") { facts.append(.init("Text", Readers.line(text, limit: 300))) }
        var span: ProjectInfo.Span?
        if let timing = node.first("timing"), let start = Self.seconds(timing["in"]), let end = Self.seconds(timing["out"]), end >= start { span = .init(start, end) }
        info.add(.init(id: id, kind: kind, name: node["name"] ?? kind.capitalized, parent: parent, facts: facts, span: kind.hasSuffix("layer") ? span : nil, settings: settings, marks: marks))
        guard depth < 60 else { return }
        for part in node.children { add(part, parent: id, depth: depth + 1) }
    }

    /// "Transform Position X" for everything that isn't at its default.
    private func gather(_ node: XMLNode, _ prefix: String, _ settings: inout [String: String], _ marks: inout [String: String], depth: Int) {
        guard depth < 40, settings.count < 400, let own = node["name"] else { return }
        // The outermost groups are called "Properties" and "Object".
        let name = depth == 0 && node["value"] == nil ? "" : prefix + own
        if let curve = node.first("curve"), !curve.descendants("keypoint").isEmpty {
            settings[name] = "animated"
            marks["\(name) keyframes"] = Readers.mark(curve.descendants("keypoint").flatMap(\.children).map(\.text).joined(separator: " "))
            return
        }
        if let value = node["value"], value != node["default"] { settings[name] = Double(value).map { Readers.number($0, 3) } ?? Readers.line(value) }
        for part in node.children where part.name == "parameter" { gather(part, name.isEmpty ? "" : name + " ", &settings, &marks, depth: depth + 1) }
    }

    /// "153600 30000 1 0" is a number of units and how many there are in a second.
    private static func seconds(_ text: String?) -> Double? {
        guard let parts = text?.split(separator: " ").prefix(2).compactMap({ Double($0) }), parts.count == 2, parts[1] > 0, (parts[0] / parts[1]).isFinite else { return nil }
        return parts[0] / parts[1]
    }
}
