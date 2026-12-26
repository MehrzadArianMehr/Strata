import Foundation

/// Drafts of CapCut and JianYing: one JSON file in a folder per draft.
struct CapCut {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes(), cover = Readers.beside(source, "draft_cover.jpg")
        guard let first = bytes.buffer.first else { throw ReadError.truncated }
        // JianYing encrypts its drafts since version 6.
        guard first == 123 else { return Reading(preview: cover) }
        let draft = try source.json()
        guard draft["tracks"].exists else { throw ReadError.damaged("not a draft") }
        var project = CapCut(source)
        project.read(draft)
        return Reading(info: project.info, preview: cover)
    }

    private let source: Source
    private var info = ProjectInfo()
    private struct Material { var name: String?, kind: String, value: JSON }
    private var materials: [String: Material] = [:]

    private init(_ source: Source) { self.source = source }

    /// All times are in millionths of a second.
    private static func seconds(_ value: JSON) -> Double { (value.number ?? 0) / 1_000_000 }

    private mutating func read(_ draft: JSON) {
        info.unit = .seconds
        let platform = draft["platform"]
        info.savedBy = platform["app_version"].text.map { "\(["lv", "jy"].contains(platform["app_source"].text) ? "JianYing" : "CapCut") \($0)" }
        let canvas = draft["canvas_config"]
        if let width = canvas["width"].int, let height = canvas["height"].int, width > 0, height > 0 { info.fact("Size", Readers.size(width, height)) }
        info.fact("Frame rate", draft["fps"].number.map(Readers.rate))
        if let length = draft["duration"].number, length > 0 { info.fact("Duration", Readers.duration(length / 1_000_000)) }
        for group in draft["materials"].keys {
            for value in draft["materials"][group].list {
                guard let id = value["id"].text else { continue }
                materials[id] = Material(name: name(value), kind: String(group.hasSuffix("s") ? group.dropLast() : Substring(group)).replacingOccurrences(of: "_", with: " "), value: value)
                if ["videos", "audios"].contains(group), let path = value["path"].text, !path.isEmpty {
                    // A placeholder stands for the folder of the draft.
                    let place = path.hasPrefix("##_draftpath_placeholder") ? path.range(of: "_##/").map { source.original.deletingLastPathComponent().path + "/" + path[$0.upperBound...] } : path
                    if let found = source.locate([place]) { info.media.append(found) }
                }
            }
        }
        var count: [String: Int] = [:]
        for track in draft["tracks"].list {
            guard let id = track["id"].text else { continue }
            let kind = track["type"].text ?? "", type = kind.isEmpty ? "Track" : kind.prefix(1).uppercased() + kind.dropFirst()
            count[type, default: 0] += 1
            let name = track["name"].text.flatMap { $0.isEmpty ? nil : $0 } ?? "\(type) \(count[type] ?? 1)"
            info.add(.init(id: id, kind: kind.isEmpty ? "track" : "\(kind) track", name: name))
            for segment in track["segments"].list { add(segment, track: id, type: kind) }
        }
    }

    private func name(_ value: JSON) -> String? {
        // Texts hold JSON of their own.
        if let content = value["content"].text, !content.isEmpty {
            let words = (try? JSON(Data(content.utf8)))?["text"].text ?? content
            if !words.isEmpty { return words }
        }
        return [value["material_name"], value["name"]].compactMap(\.text).first { !$0.isEmpty } ?? value["path"].text.map { ($0 as NSString).lastPathComponent }
    }

    private mutating func add(_ segment: JSON, track: String, type: String) {
        guard let id = segment["id"].text else { return }
        let material = segment["material_id"].text.flatMap { materials[$0] }
        let place = segment["target_timerange"], start = Self.seconds(place["start"]), length = Self.seconds(place["duration"])
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        if let speed = segment["speed"].number, abs(speed - 1) > 0.0001 { facts.append(.init("Speed", "\(Readers.number(speed * 100))%")) }
        if segment["reverse"].bool == true { facts.append(.init("Reversed", "yes")) }
        if segment["visible"].bool == false { facts.append(.init("Hidden", "yes")) }
        if let volume = segment["volume"].number { settings["Volume"] = Readers.decibels(volume) }
        if segment["source_timerange"]["start"].exists { settings["Starts in the source at"] = Readers.duration(Self.seconds(segment["source_timerange"]["start"])) }
        let look = segment["clip"]
        for (name, value) in [("Opacity", look["alpha"].number.map { "\(Readers.number($0 * 100))%" }), ("Rotation", look["rotation"].number.map { "\(Readers.number($0))°" }), ("Scale", pair(look["scale"])), ("Position", pair(look["transform"]))] { settings[name] = value }
        let keys = segment["common_keyframes"].list
        if !keys.isEmpty { marks["Keyframes"] = Readers.mark(keys.map { "\($0["property_type"].text ?? "") " + $0["keyframe_list"].list.map { "\($0["time_offset"].number ?? 0) \($0["values"].list.compactMap(\.number))" }.joined(separator: " ") }.joined(separator: ",")) }
        let name = Readers.line(material?.name ?? type.capitalized)
        if type == "text", let words = material?.name.map({ Readers.line($0, limit: 300) }), words != name { facts.append(.init("Text", words)) }
        info.add(.init(id: id, kind: ["text", "sticker", "effect", "filter"].contains(type) ? type : "clip", name: name.isEmpty ? "Clip" : name, parent: track, facts: facts, span: .init(start, start + max(0, length)), settings: settings, marks: marks))
        // Transitions and animations are materials that a clip points at.
        for (index, extra) in segment["extra_material_refs"].list.enumerated() {
            guard let id = extra.text, let material = materials[id], let name = material.name, ["transition", "video effect", "effect", "audio effect", "mask", "common mask"].contains(material.kind) else { continue }
            info.add(.init(id: "\(segment["id"].text ?? "")/\(id)/\(index == 0 ? "" : material.kind)", kind: material.kind, name: Readers.line(name), parent: segment["id"].text))
        }
    }

    private func pair(_ value: JSON) -> String? {
        value["x"].number.flatMap { x in value["y"].number.map { "\(Readers.number(x, 3)), \(Readers.number($0, 3))" } }
    }
}
