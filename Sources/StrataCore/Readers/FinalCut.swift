import Foundation

/// Final Cut Pro. The XML it exports tells everything about an edit. In its
/// libraries only the names of events and projects can be read.
struct FinalCut {
    static func read(_ source: Source) throws -> Reading {
        let isFolder = (try? source.file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let root = isFolder ? try XMLTree.parse(source.bytes("Info.fcpxml").data) : try source.xml()
        guard root.name == "fcpxml" else { throw ReadError.damaged("not a Final Cut Pro document") }
        var project = FinalCut(source)
        project.read(root)
        return Reading(info: project.info)
    }

    private let source: Source
    private var info = ProjectInfo()
    private struct Format { var size: String?, rate: String? }
    private var formats: [String: Format] = [:]
    /// Files and effects by the number they have in this document. Their
    /// UIDs, where there are any, are the same in the next one.
    private struct Resource { var name: String, uid: String }
    private var resources: [String: Resource] = [:]

    private init(_ source: Source) { self.source = source }

    private mutating func read(_ root: XMLNode) {
        info.unit = .seconds
        for node in root.first("resources")?.children ?? [] {
            guard let id = node["id"] else { continue }
            resources[id] = Resource(name: node["name"] ?? node.name, uid: node["uid"] ?? node["name"] ?? id)
            if node.name == "format" {
                let step = Self.seconds(node["frameDuration"])
                formats[id] = Format(size: node["width"].flatMap { Int($0) }.flatMap { width in node["height"].flatMap { Int($0) }.map { Readers.size(width, $0) } }, rate: step.flatMap { $0 > 0 ? Readers.rate(1 / $0) : nil })
            } else if node.name == "asset" {
                // Proxies come after the file itself.
                let link = node["src"] ?? node.all("media-rep").first { $0["kind"] != "proxy-media" }?["src"]
                if let path = link.flatMap({ URL(string: $0)?.path(percentEncoded: false) }), let found = source.locate([path]) { info.media.append(found) }
            }
        }
        let library = root.first("library") ?? root
        info.fact("Library", root.first("library")?["location"].flatMap { URL(string: $0)?.deletingPathExtension().lastPathComponent })
        for node in library.children {
            if node.name == "event" { add(event: node) } else { add(node, event: nil) }
        }
        for node in root.first("resources")?.all("media") ?? [] {
            guard let resource = node["id"].flatMap({ resources[$0] }) else { continue }
            if let sequence = node.first("sequence") { add(sequence, id: "compound/\(resource.uid)", name: resource.name, parent: nil) }
            if node.first("multicam") != nil { info.add(.init(id: "multicam/\(resource.uid)", kind: "multicam clip", name: resource.name)) }
        }
    }

    private mutating func add(event: XMLNode) {
        let name = event["name"] ?? "Event", id = "event/\(event["uid"] ?? name)"
        info.add(.init(id: id, kind: "event", name: name))
        for node in event.children { add(node, event: id) }
    }

    private mutating func add(_ node: XMLNode, event: String?) {
        let name = node["name"] ?? "Untitled"
        switch node.name {
        case "project":
            if let sequence = node.first("sequence") { add(sequence, id: "project/\(node["uid"] ?? name)", name: name, parent: event) }
        case "asset-clip", "clip", "ref-clip", "sync-clip", "mc-clip":
            let uid = node["ref"].flatMap { resources[$0]?.uid } ?? name
            info.add(.init(id: "~\(event ?? "")/\(uid)/\(node["start"] ?? "")", kind: "source clip", name: name, parent: event))
        default: break
        }
    }

    /// "1001/30000s" or "5s".
    private static func seconds(_ text: String?) -> Double? {
        guard let parts = text?.dropLast(text?.hasSuffix("s") == true ? 1 : 0).split(separator: "/"), let above = parts.first.flatMap({ Double($0) }) else { return nil }
        guard parts.count > 1 else { return above.isFinite ? above : nil }
        guard let below = Double(parts[1]), below != 0, (above / below).isFinite else { return nil }
        return above / below
    }

    // MARK: - Timelines

    /// Final Cut Pro has no tracks but one storyline, and lanes around it.
    private struct Cut { var lanes: [Int: [ProjectInfo.Item]] = [:], markers: [ProjectInfo.Item] = [], end = 0.0, start = 0.0 }

    private mutating func add(_ sequence: XMLNode, id: String, name: String, parent: String?) {
        let format = sequence["format"].flatMap { formats[$0] }
        var cut = Cut(start: Self.seconds(sequence["tcStart"]) ?? 0)
        if let spine = sequence.first("spine") { add(spine, at: 0, from: cut.start, lane: 0, sequence: id, to: &cut, depth: 0) }
        var facts: [ProjectInfo.Fact] = []
        if let size = format?.size { facts.append(.init("Size", size)) }
        if let rate = format?.rate { facts.append(.init("Frame rate", rate)) }
        if let length = Self.seconds(sequence["duration"]) ?? (cut.end > 0 ? cut.end : nil) { facts.append(.init("Duration", Readers.duration(length))) }
        info.add(.init(id: id, kind: "sequence", name: name, parent: parent, facts: facts))
        for marker in cut.markers { info.add(marker) }
        for (lane, items) in cut.lanes.sorted(by: { $0.key > $1.key }) {
            info.add(.init(id: "\(id)/lane \(lane)", kind: "track", name: lane == 0 ? "Storyline" : "Lane \(lane)", parent: id))
            for item in items { info.add(item) }
        }
    }

    /// A storyline that starts at `place`. Its clips count from `from`.
    private func add(_ spine: XMLNode, at place: Double, from: Double, lane: Int, sequence: String, to cut: inout Cut, depth: Int) {
        var next = from
        for node in spine.children {
            let start = Self.seconds(node["offset"]) ?? next, length = Self.seconds(node["duration"]) ?? 0
            add(node, at: place + start - from, length, lane: lane, sequence: sequence, to: &cut, depth: depth)
            if node.name != "transition" { next = start + length }
        }
    }

    private func add(_ outer: XMLNode, at place: Double, _ length: Double, lane: Int, sequence: String, to cut: inout Cut, depth: Int) {
        // The first clip of an audition is the one in use.
        let node = outer.name == "audition" ? outer.children.first ?? outer : outer
        let kinds = ["asset-clip": "clip", "clip": "clip", "video": "clip", "audio": "clip", "sync-clip": "clip", "ref-clip": "compound clip", "mc-clip": "multicam clip", "title": "title", "caption": "caption", "transition": "transition"]
        guard depth < 40, node.name == "gap" || kinds[node.name] != nil else { return }
        let resource = node["ref"].flatMap { resources[$0] }, name = node["name"] ?? resource?.name ?? node.name, start = Self.seconds(node["start"]) ?? 0
        if let kind = kinds[node.name] {
            // Clips have no ID, so it is the file and where in it this begins.
            let id = "~\(sequence)/\(node.name)/\(resource?.uid ?? name)/\(node["start"] ?? "")"
            var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
            if node["enabled"] == "0" { facts.append(.init("Turned off", "yes")) }
            let words = node.all("text").flatMap(\.children).map(\.text).joined()
            if !words.isEmpty { facts.append(.init("Text", Readers.line(words, limit: 300))) }
            if start != 0 { settings["Starts in the source at"] = Readers.duration(max(0, start)) }
            settings["Audio role"] = node["audioRole"] ?? node["role"]
            settings["Video role"] = node["videoRole"]
            marks["Speed"] = node.first("timeMap").map { Self.mark($0) }
            for part in node.children where part.name.hasPrefix("adjust-") {
                let what = part.name.dropFirst(7).prefix(1).uppercased() + part.name.dropFirst(8)
                for (key, value) in part.attributes { settings["\(what) \(key)"] = value }
                if !part.children.isEmpty { marks[what] = Self.mark(part) }
            }
            Self.values(of: node.all("param"), &settings, &marks)
            cut.lanes[lane, default: []].append(.init(id: id, kind: kind, name: Readers.line(name), parent: "\(sequence)/lane \(lane)", facts: facts, span: .init(place, place + max(0, length)), settings: settings, marks: marks))
            var count: [String: Int] = [:]
            for effect in node.children where kind != "transition" && effect.name.hasPrefix("filter-") {
                let uid = effect["ref"].flatMap { resources[$0]?.uid } ?? "", name = effect["name"] ?? effect["ref"].flatMap { resources[$0]?.name } ?? "Effect"
                count[uid, default: 0] += 1
                var settings: [String: String] = [:], marks: [String: String] = [:]
                Self.values(of: effect.descendants("param"), &settings, &marks)
                for data in effect.all("data") { marks[data["key"] ?? "Data"] = Readers.mark(data.text) }
                cut.lanes[lane, default: []].append(.init(id: "\(id)/\(uid)/\(count[uid] ?? 1)", kind: "effect", name: name, parent: id, facts: effect["enabled"] == "0" ? [.init("Turned off", "yes")] : [], settings: settings, marks: marks))
            }
        }
        if lane == 0, node.name != "transition" { cut.end = max(cut.end, place + length) }
        for part in node.children {
            // What is attached to a clip counts in the time of that clip.
            let time = place + (Self.seconds(part["offset"]) ?? start) - start
            if part.name == "marker" || part.name == "chapter-marker" {
                let text = part["value"] ?? "", at = place + (Self.seconds(part["start"]) ?? start) - start
                cut.markers.append(.init(id: "~\(sequence)/marker/\(text)/\(part["start"] ?? "")", kind: part.name == "marker" ? "marker" : "chapter marker", name: text.isEmpty ? "Marker" : Readers.line(text), parent: sequence, facts: [.init("Position", Readers.duration(max(0, at)))]))
            } else if let other = part["lane"].flatMap({ Int($0) }), other != 0, abs(other) < 10_000 {
                if part.name == "spine" { add(part, at: time, from: 0, lane: other, sequence: sequence, to: &cut, depth: depth + 1) }
                else { add(part, at: time, Self.seconds(part["duration"]) ?? 0, lane: other, sequence: sequence, to: &cut, depth: depth + 1) }
            }
        }
    }

    private static func values(of parameters: [XMLNode], _ settings: inout [String: String], _ marks: inout [String: String]) {
        for value in parameters.prefix(400) {
            guard let key = value["name"] else { continue }
            if value.first("keyframeAnimation") != nil {
                settings[key] = "animated"
                marks["\(key) keyframes"] = mark(value)
            } else if let text = value["value"] { settings[key] = Readers.line(text) }
        }
    }

    private static func mark(_ node: XMLNode, depth: Int = 0) -> String {
        let own = node.name + node.text + node.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return Readers.mark(own + (depth < 20 ? node.children.map { mark($0, depth: depth + 1) }.joined(separator: " ") : ""))
    }

    // MARK: - Libraries

    /// Each event of a library is a folder, and so is each project in it.
    static func library(_ source: Source) throws -> Reading {
        var info = ProjectInfo()
        func folders(_ place: URL, with file: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).filter { FileManager.default.fileExists(atPath: place.appending(path: $0).appending(path: file).path) }.sorted()
        }
        guard FileManager.default.fileExists(atPath: source.file.appending(path: "CurrentVersion.flexolibrary").path) else { throw ReadError.damaged("not a library") }
        for event in folders(source.file, with: "CurrentVersion.fcpevent") {
            info.add(.init(id: event, kind: "event", name: event))
            for project in folders(source.file.appending(path: event), with: "CurrentVersion.fcpevent") { info.add(.init(id: "\(event)/\(project)", kind: "project", name: project, parent: event)) }
        }
        return Reading(info: info)
    }
}
