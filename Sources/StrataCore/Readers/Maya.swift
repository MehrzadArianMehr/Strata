import Foundation

/// Maya scenes, as text (.ma) and binary (.mb). Both are a list of nodes with
/// attributes and the connections between them.
struct Maya {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        var maya = Maya(source: source)
        if bytes.starts(with: "FOR4") || bytes.starts(with: "FOR8") { try maya.readBinary(bytes) } else if bytes.starts(with: "//Maya") { try maya.readText(bytes) } else {
            throw bytes.count < 8 ? ReadError.truncated : ReadError.unsupported("not a Maya scene")
        }
        maya.finish()
        return Reading(info: maya.info)
    }

    /// One node. Short attribute names are as Maya writes them.
    private struct Node {
        let type: String, name: String, parent: String?
        var uuid: String?
        var values: [String: String] = [:], data: [String: Checksum] = [:]
    }

    private let source: Source
    private var info = ProjectInfo()
    private var nodes: [Node] = [], current = -1, special: [String: Int] = [:]
    private var links: [(from: String, to: String)] = [], plugins: [String] = [], references: [(id: String, path: String)] = []
    private var version: String?, timeUnit = "film", playback: (first: Double, last: Double)?

    private init(source: Source) { self.source = source }

    // MARK: - Text

    private mutating func readText(_ bytes: Bytes) throws {
        try withExtendedLifetime(bytes) {
            let text = bytes.buffer, count = text.count
            var place = 0
            while place < count {
                let letter = text[place]
                if letter <= 32 { place += 1; continue }
                if letter == UInt8(ascii: "/"), place + 1 < count, text[place + 1] == UInt8(ascii: "/") {
                    while place < count, text[place] != 10 { place += 1 }
                    continue
                }
                let start = place
                var isQuoted = false
                while place < count {
                    let letter = text[place]
                    if letter == UInt8(ascii: "\\") { place += 1 } else if letter == UInt8(ascii: "\"") { isQuoted.toggle() } else if letter == UInt8(ascii: ";"), !isQuoted { break }
                    place += 1
                }
                guard place < count else { throw ReadError.truncated }
                statement(bytes, text, start, place)
                place += 1
            }
        }
    }

    private mutating func statement(_ bytes: Bytes, _ text: UnsafeRawBufferPointer, _ start: Int, _ end: Int) {
        var line = Words(text, from: start, to: end)
        guard let command = line.next() else { return }
        if command.text == "setAttr" { return setAttribute(bytes, line) }
        let words = line.rest()
        func value(_ flag: String) -> String? { words.firstIndex { $0.is(flag) }.flatMap { words.indices.contains($0 + 1) ? words[$0 + 1].text : nil } }
        switch command.text {
        case "createNode":
            guard let type = words.first?.text else { return }
            open(Node(type: type, name: value("-n") ?? type, parent: value("-p")))
        case "rename":
            if current >= 0, words.first?.text == "-uid" { nodes[current].uuid = words.last?.text }
        case "select": select(words.last?.text ?? "")
        case "connectAttr":
            let ends = words.filter(\.isQuoted)
            if ends.count >= 2, links.count < 2_000_000 { links.append((ends[0].text, ends[1].text)) }
        case "requires":
            let quoted = words.filter(\.isQuoted)
            if words.first?.text != "maya", quoted.count >= 2 { plugins.append(quoted[quoted.count - 2].text) }
        case "currentUnit": timeUnit = value("-t") ?? value("-time") ?? timeUnit
        case "fileInfo": if words.count >= 2, words[0].text == "version" { version = words[1].text }
        case "file":
            // Every reference is listed twice, first of all with its order.
            guard let path = words.last, path.isQuoted, words.contains(where: { $0.text == "-r" || $0.text == "-reference" }) else { return }
            references.append((value("-rfn") ?? value("-ns") ?? path.text, path.text))
        default: break
        }
    }

    private mutating func setAttribute(_ bytes: Bytes, _ line: Words) {
        guard current >= 0 else { return }
        var line = line, attribute: String?, type: String?
        // Flags with a value, up to the attribute and its type.
        while let word = line.peek() {
            if attribute == nil, word.isQuoted {
                attribute = word.text
                line.skip(to: word.end)
                continue
            }
            guard !word.isQuoted, word.text.hasPrefix("-"), Double(word.text) == nil else { break }
            line.skip(to: word.end)
            if ["-type", "-typ"].contains(word.text) { type = line.next()?.text } else if let next = line.peek(), !next.isQuoted, !next.text.hasPrefix("-") { line.skip(to: next.end) }
        }
        let place = line.place, end = line.end
        guard let attribute, attribute.hasPrefix(".") else { return }
        let key = String(attribute.dropFirst())
        guard end - place <= 400, !key.contains(":"), !Self.lists.contains(type ?? "") else {
            if let content = try? bytes.slice(place, end - place) { add(data: key, content) }
            return
        }
        let words = line.rest()
        guard !words.isEmpty else { return }
        // "2 -1 0 0" for lists of numbers starts with how many there are.
        add(value: key, words.map { $0.isQuoted ? $0.text : Self.plain($0.text) })
    }

    // MARK: - Binary

    /// Nested chunks, each with four letters and a size. The newer kind has
    /// sizes of eight bytes and rounds places up to eight as well.
    private mutating func readBinary(_ bytes: Bytes) throws {
        let isWide = bytes.starts(with: "FOR8"), head = isWide ? 16 : 8, step = isWide ? 8 : 4
        func size(_ place: Int) throws -> Int { try isWide ? bytes.be64(place + 8) : bytes.be32(place + 4) }
        func round(_ place: Int) -> Int { (place + step - 1) / step * step }
        let whole = try size(0)
        guard try bytes.text(head, 4) == "Maya" else { throw ReadError.damaged("form type") }
        guard whole <= bytes.count - head else { throw ReadError.truncated }

        func group(_ start: Int, _ end: Int, _ depth: Int, _ visit: (String, Int, Int) throws -> Void) throws {
            var place = start
            while place + head <= end {
                let tag = try bytes.text(place, 4), length = try size(place), content = place + head
                guard length <= end - content else { throw ReadError.damaged("chunk size") }
                try visit(tag, content, length)
                place = round(content + length)
            }
        }
        try group(round(head + 4), head + whole, 0) { tag, start, length in
            guard tag == "FOR4" || tag == "FOR8" || tag == "LIS4" || tag == "LIS8", length >= 4 else { return }
            let kind = try bytes.text(start, 4), inside = round(start + 4), end = start + length
            guard kind != "CONN" && kind != "CONS" else {
                return try group(inside, end, 1) { tag, start, length in
                    guard tag == "CWFL" else { return }
                    let ends = try strings(bytes, start, length).map { $0.trimmingCharacters(in: .controlCharacters) }.filter { $0.contains(".") }
                    if ends.count >= 2 { links.append((ends[0], ends[1])) }
                }
            }
            try group(inside, end, 1) { tag, start, length in try chunk(kind, tag, bytes, start, length) }
        }
    }

    private func strings(_ bytes: Bytes, _ start: Int, _ length: Int) throws -> [String] {
        try bytes.text(start, min(length, 65_536), .utf8).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
    }

    private mutating func chunk(_ kind: String, _ tag: String, _ bytes: Bytes, _ start: Int, _ length: Int) throws {
        switch (kind, tag) {
        case ("HEAD", "VERS"): version = try strings(bytes, start, length).first
        case ("HEAD", "TUNI"): timeUnit = try strings(bytes, start, length).first ?? timeUnit
        case ("HEAD", "PLUG"): if let name = try strings(bytes, start, length).first { plugins.append(name) }
        case ("HEAD", "FINF"):
            let pair = try strings(bytes, start, length)
            if pair.count >= 2, pair[0] == "version" { version = pair[1] }
        case ("FREF", "FREF"): if let path = try strings(bytes, start, length).first(where: { $0.contains(".") }) { references.append((path, path)) }
        case (_, "CREA"):
            let names = try strings(bytes, start + 1, max(0, length - 1))
            open(Node(type: Self.tags[kind] ?? kind.trimmingCharacters(in: .whitespaces), name: names.first ?? "", parent: names.count > 1 && !names[1].isEmpty ? names[1] : nil))
        case (_, "SLCT"): select(try strings(bytes, start, length).last { !$0.isEmpty } ?? "")
        default:
            guard current >= 0, kind != "HEAD", let name = try? bytes.cString(start, limit: min(length, 512)), !name.isEmpty else { return }
            let place = start + name.utf8.count + 2, rest = start + length - place
            guard rest > 0 else { return }
            let width = ["DBLE": 8, "DBL2": 8, "DBL3": 8, "FLT2": 4, "FLT3": 4, "LNG2": 4, "LNG3": 4][tag] ?? 0
            if tag == "STR " { add(value: name, [try strings(bytes, place, rest).first ?? ""]) } else if width > 0, rest / width <= 4, rest >= width {
                let numbers = try (0..<rest / width).map { index in
                    tag.hasPrefix("DBL") ? try bytes.double(place + index * 8, big: true) : tag.hasPrefix("FLT") ? Double(try bytes.float(place + index * 4, big: true)) : Double(Int32(truncatingIfNeeded: try bytes.be32(place + index * 4)))
                }
                add(value: name, numbers.map { Readers.number($0, 4) })
            } else if !["FLGS", "ATTR"].contains(tag) { add(data: name, try bytes.slice(place, rest)) }
        }
    }

    // MARK: - Nodes

    private mutating func open(_ node: Node) {
        guard nodes.count < 1_000_000 else { info.isPartial = true; current = -1; return }
        nodes.append(node)
        current = nodes.count - 1
    }

    /// Nodes that every scene has are only selected, not made.
    private mutating func select(_ name: String) {
        guard name.hasPrefix(":") else { current = -1; return }
        if special[name] == nil {
            open(Node(type: "", name: name, parent: nil))
            special[name] = current
        }
        current = special[name] ?? -1
    }

    private mutating func add(value key: String, _ words: [String]) {
        guard nodes[current].values.count < 2000 else { return }
        if nodes[current].type == "script", key == "b", let text = words.first { readPlayback(text) }
        nodes[current].values[key] = words.count == 1 ? words[0] : "(\(words.joined(separator: ", ")))"
    }

    private mutating func add(data key: String, _ content: Bytes) {
        guard !Self.passing.contains(where: { key.hasPrefix($0) }) else { return }
        let label = key.hasPrefix("uvst") ? "UVs" : key.hasPrefix("clst") ? "Colors" : key.hasPrefix("wl") ? "Weights" : "Data"
        nodes[current].data[label, default: Checksum()].add(Bytes(Data(key.utf8)))
        nodes[current].data[label, default: Checksum()].add(content)
    }

    /// The timeline's range is in a script that runs when the scene opens.
    private mutating func readPlayback(_ text: String) {
        guard let start = text.range(of: "playbackOptions ") else { return }
        let words = text[start.upperBound...].prefix { $0 != ";" }.split(separator: " ")
        func value(_ flag: String) -> Double? { words.firstIndex(of: Substring(flag)).flatMap { words.indices.contains($0 + 1) ? Double(words[$0 + 1].trimmingCharacters(in: .whitespacesAndNewlines)) : nil } }
        if let first = value("-ast") ?? value("-min"), let last = value("-aet") ?? value("-max") { playback = (first, last) }
    }

    // MARK: - Result

    private mutating func finish() {
        info.savedBy = version.map { "Maya \($0)" } ?? "Maya"
        let resolution = special[":defaultResolution"].map { nodes[$0].values } ?? [:], render = special[":defaultRenderGlobals"].map { nodes[$0].values } ?? [:]
        if let width = resolution["w"].flatMap(Double.init), let height = resolution["h"].flatMap(Double.init), width < 1e6, height < 1e6, width >= 1, height >= 1 { info.fact("Render size", Readers.size(Int(width), Int(height))) }
        if let playback { info.fact("Frames", "\(Readers.number(playback.first))–\(Readers.number(playback.last))") }
        info.fact("Frame rate", (Self.rates[timeUnit] ?? Double(timeUnit.replacingOccurrences(of: "fps", with: ""))).map(Readers.rate))
        info.fact("Renderer", render["ren"].map { Self.renderers[$0] ?? $0 })
        let plugins = Set(plugins).subtracting(Self.commonPlugins).sorted()
        info.fact("Plug-ins", plugins.isEmpty ? nil : ProjectInfo.list(plugins, limit: 8))

        // Paths, as nodes and connections use them.
        var byName: [Substring: [Int]] = [:], owners: [Int?] = [], paths: [String] = []
        func find(_ name: Substring) -> Int? {
            let last = name.split(separator: "|").last ?? name
            guard let places = byName[last] else { return nil }
            return name.contains("|") ? places.last { paths[$0].hasSuffix(name) } ?? places.last : places.last
        }
        for (index, node) in nodes.enumerated() {
            let owner = node.parent.flatMap { find(Substring($0)) }
            let name = node.name.split(separator: "|").last ?? Substring(node.name)
            owners.append(owner)
            // Nobody nests this deep, but a damaged file could.
            paths.append((owner.map { paths[$0].utf8.count < 4000 ? paths[$0] : "" } ?? "") + "|\(name)")
            byName[name, default: []].append(index)
        }

        // What is connected where.
        var keys: [Int: [String]] = [:], incoming: [Int: Set<String>] = [:], shaders: [Int: String] = [:], groups: [(shape: Int, group: Int)] = []
        for link in links {
            let from = link.from.split(separator: ".", maxSplits: 1), to = link.to.split(separator: ".", maxSplits: 1)
            guard from.count == 2, to.count == 2, let target = find(to[0]) else { continue }
            incoming[target, default: []].insert(String(to[1]))
            guard let start = find(from[0]) else { continue }
            if nodes[start].type.hasPrefix("animCurve") { keys[target, default: []].append("\(to[1]) \(nodes[start].data.mapValues(\.text).sorted { $0.key < $1.key }) \(nodes[start].values.sorted { $0.key < $1.key })") }
            if nodes[target].type == "shadingEngine", to[1] == "ss" { shaders[target] = nodes[start].name }
            if nodes[target].type == "shadingEngine", to[1].hasPrefix("dsm") { groups.append((start, target)) }
        }
        var materials: [Int: [String]] = [:]
        for link in groups { if let name = shaders[link.group] { materials[link.shape, default: []].append(name) } }

        // An object is a transform and the shapes under it.
        var shapes: [Int: [Int]] = [:]
        for (index, node) in nodes.enumerated() { if let owner = owners[index], Self.shapes[node.type] != nil { shapes[owner, default: []].append(index) } }
        func id(_ index: Int) -> String { nodes[index].uuid ?? "\(nodes[index].type) \(paths[index])" }
        for (index, node) in nodes.enumerated() {
            let views: Set = ["persp", "top", "front", "side", "bottom", "back", "left"]
            guard !node.type.isEmpty, Self.shapes[node.type] == nil || owners[index] == nil, !Self.hidden.contains(node.type), !node.type.hasPrefix("animCurve"), !node.name.hasPrefix("default"), !node.name.hasSuffix("ConfigurationScriptNode") else { continue }
            // Views are cameras too, and move all the time.
            if node.type == "transform", owners[index] == nil, views.contains(node.name) { continue }
            let shapes = (shapes[index] ?? []).filter { nodes[$0].values["io"] != "on" }
            var item = ProjectInfo.Item(id: id(index), kind: kind(node, shapes.first.map { nodes[$0] }), name: node.name, parent: owners[index].map(id))
            var settings: [String: String] = [:], marks: [String: String] = [:]
            for part in [index] + shapes {
                let names = Self.names[Self.shapes[nodes[part].type] ?? item.kind] ?? [:], connected = incoming[part] ?? []
                for (key, value) in nodes[part].values where !Self.passing.contains(where: { key.hasPrefix($0) }) && settings.count < 400 {
                    // The value of something connected is that of the current frame.
                    guard !connected.contains(key), !["t", "r", "s"].contains(key) || !connected.contains(where: { $0.count == 2 && $0.hasPrefix(key) }) else { continue }
                    settings[names[key] ?? Self.common[key] ?? "Attribute \(key)"] = value.count > 200 ? String(value.prefix(200)) + "…" : value
                }
                for (label, sum) in nodes[part].data { marks[label == "Data" && Self.shapes[nodes[part].type] == "mesh" ? "Mesh" : label] = sum.text }
            }
            if let keys = ([index] + shapes).compactMap({ keys[$0] }).first { marks["Keyframes"] = Readers.mark(keys.sorted().joined(separator: "\n")) }
            if let names = shapes.compactMap({ materials[$0] }).first { item.facts.append(.init("Materials", ProjectInfo.list(names))) }
            if ["material", "node", "modeling step", "deformer", "constraint"].contains(item.kind) { item.facts.append(.init("Type", node.type)) }
            if node.type == "script" || node.type == "expression" { (settings, marks) = ([:], ["Text": Readers.mark(node.values.sorted { $0.key < $1.key }.map { "\($0)" }.joined())]) }
            if let key = ["ftn", "fn", "f"].first(where: { node.values[$0] != nil }), let path = node.values[key], node.type == "file" || path.contains("/") || path.contains("\\") {
                settings[Self.common[key] ?? "Attribute \(key)"] = nil
                // A project keeps scenes in one folder and pictures in another.
                if let found = source.locate([path, "../\(path)"]) { info.media.append(found) }
            }
            item.settings = settings.isEmpty ? nil : settings
            item.marks = marks.isEmpty ? nil : marks
            info.add(item)
        }
        for reference in references {
            info.add(.init(id: "reference \(reference.id)", kind: "reference", name: ((reference.path as NSString).lastPathComponent as NSString).deletingPathExtension))
            if let found = source.locate([reference.path, "../\(reference.path)"]) { info.media.append(found) }
        }
    }

    private func kind(_ node: Node, _ shape: Node?) -> String {
        if let kind = Self.shapes[shape?.type ?? node.type] { return kind }
        let type = node.type
        if let kind = Self.kinds[type] { return kind }
        if type.hasSuffix("Constraint") { return "constraint" }
        if type.hasPrefix("poly") { return "modeling step" }
        return type.hasSuffix("Surface") || type.hasSuffix("Mtl") || type.hasSuffix("Shader") || type.hasSuffix("Material") ? "material" : "node"
    }

    /// "no" and "1.0000000001" as people write them.
    private static func plain(_ word: String) -> String { ["yes": "on", "no": "off"][word] ?? Double(word).map { Readers.number($0, 4) } ?? word }

    // MARK: - Tables

    private static let shapes = [
        "mesh": "mesh", "nurbsCurve": "curve", "nurbsSurface": "surface", "subdiv": "surface", "camera": "camera", "locator": "locator", "bezierCurve": "curve", "gpuCache": "cache", "imagePlane": "image plane",
        "ambientLight": "light", "directionalLight": "light", "pointLight": "light", "spotLight": "light", "areaLight": "light", "volumeLight": "light", "aiAreaLight": "light", "aiSkyDomeLight": "light", "aiPhotometricLight": "light",
        "aiMeshLight": "light", "RedshiftPhysicalLight": "light", "RedshiftDomeLight": "light", "VRayLightRectShape": "light", "VRayLightDomeShape": "light", "nParticle": "particles", "fluidShape": "fluid", "lattice": "lattice", "annotationShape": "note",
    ]
    private static let kinds = [
        "transform": "group", "joint": "joint", "ikHandle": "IK handle", "file": "texture", "displayLayer": "layer", "renderLayer": "render layer", "script": "script", "expression": "expression", "audio": "sound", "objectSet": "set",
        "lambert": "material", "blinn": "material", "phong": "material", "phongE": "material", "anisotropic": "material", "rampShader": "material", "RedshiftArchitectural": "material",
        "skinCluster": "deformer", "blendShape": "deformer", "cluster": "deformer", "ffd": "deformer", "wrap": "deformer", "nonLinear": "deformer", "deltaMush": "deformer", "wire": "deformer", "sculpt": "deformer",
    ]
    /// Bookkeeping, and nodes that only remember the interface.
    private static let hidden: Set<String> = [
        "shadingEngine", "materialInfo", "groupId", "groupParts", "lightLinker", "displayLayerManager", "renderLayerManager", "shapeEditorManager", "poseInterpolatorManager", "nodeGraphEditorInfo", "hyperGraphInfo", "hyperLayout", "hyperView",
        "dagPose", "tweak", "reference", "timeEditorEvalManager", "sequenceManager", "defaultRenderingList", "partition", "unitConversion", "animLayer", "aiOptions", "aiAOVDriver", "aiAOVFilter", "aiImagerDenoiserOidn",
    ]
    /// Attributes that change without an edit: selections, caches and views.
    private static let passing = ["iog", "ciog", "cuvs", "dcc", "covm", "cdvm", "vnm", "cvd", "coi", "tp", "imn", "den", "man", "hc", "ovdt", "ove", "nts", "ihi", "fcl", "cch", "ebs", "uopa", "ai_translator", "is", "tw", "pv", "bbx", "bnr", "ccls", "dmb", "dr", "dsm"]
    private static let lists: Set<String> = ["mesh", "polyFaces", "nurbsCurve", "nurbsSurface", "componentList", "matrix", "doubleArray", "Int32Array", "vectorArray", "pointArray", "float2Array", "dataPolyComponent", "attributeAlias"]

    private static let common = [
        "t": "Position", "r": "Rotation", "s": "Scale", "tx": "Position X", "ty": "Position Y", "tz": "Position Z", "rx": "Rotation X", "ry": "Rotation Y", "rz": "Rotation Z", "sx": "Scale X", "sy": "Scale Y", "sz": "Scale Z",
        "v": "Visible", "rp": "Rotation center", "sp": "Scale center", "sh": "Shear", "ro": "Rotation order", "ftn": "File", "do": "Order", "env": "Envelope", "dv": "Divisions", "w": "Width", "h": "Height", "d": "Depth", "cuv": "UVs",
    ]
    private static let names = [
        "camera": ["fl": "Focal length", "cap": "Film size", "ncp": "Near clip", "fcp": "Far clip", "ow": "Width", "o": "Without perspective", "dof": "Depth of field", "fd": "Focus distance", "fs": "Aperture"],
        "light": ["in": "Intensity", "cl": "Color", "ca": "Cone angle", "pa": "Penumbra", "de": "Decay", "us": "Shadows", "ai_exposure": "Exposure", "exposure": "Exposure", "intensity": "Intensity"],
        "material": ["c": "Color", "dc": "Diffuse", "it": "Transparency", "ic": "Incandescence", "sc": "Specular color", "ec": "Eccentricity", "sro": "Specular roll-off", "cp": "Cosine power", "rfl": "Reflectivity", "bc": "Base color", "b": "Base", "sr": "Roughness", "s": "Specular", "m": "Metalness", "base_color": "Base color", "metalness": "Metalness", "specular_roughness": "Roughness"],
    ]
    private static let rates = ["game": 15.0, "film": 24, "pal": 25, "ntsc": 30, "show": 48, "palf": 50, "ntscf": 60]
    private static let renderers = ["arnold": "Arnold", "mayaSoftware": "Maya Software", "mayaHardware2": "Maya Hardware", "vray": "V-Ray", "redshift": "Redshift", "renderman": "RenderMan"]
    /// Plug-ins that Maya always loads.
    private static let commonPlugins: Set<String> = ["maya", "stereoCamera"]

    /// The four letters that stand for a type in binary scenes.
    private static let tags = [
        "XFRM": "transform", "DMSH": "mesh", "DCAM": "camera", "JOIN": "joint", "NCRV": "nurbsCurve", "NSRF": "nurbsSurface", "RTFT": "file", "RLAM": "lambert", "RBLN": "blinn", "RPHO": "phong", "SHAD": "shadingEngine", "DIRL": "directionalLight",
        "POIT": "pointLight", "SPTL": "spotLight", "ARLT": "areaLight", "AMBL": "ambientLight", "REFN": "reference", "AUDI": "audio", "SCRP": "script", "DSPL": "displayLayer", "LOCT": "locator",
    ]
}
