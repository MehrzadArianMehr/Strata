import CoreGraphics
import Foundation

/// Blender projects of all versions, plain, gzip or Zstandard.
///
/// Blender keeps no permanent IDs: addresses change with every start. Names
/// are unique among things of one kind, so they serve as IDs, and a renamed
/// object is a removed and an added one.
struct Blender {
    static func read(_ source: Source) throws -> Reading {
        var bytes = try source.bytes()
        if Inflate.isGzip(bytes) { bytes = Bytes(try Inflate.gzip(bytes)) } else if Zstandard.isPacked(bytes) { bytes = Bytes(try Zstandard.unpack(bytes)) }
        var blender = Blender(source: source, file: try BlendFile(bytes))
        blender.read()
        return Reading(info: blender.info, preview: blender.preview())
    }

    private let source: Source, file: BlendFile
    private var info = ProjectInfo()
    /// Things by their two letters.
    private var things: [String: [Int]] = [:]
    private var placed = Set<Int>(), described = Set<Int>()

    private init(source: Source, file: BlendFile) {
        (self.source, self.file) = (source, file)
        for thing in file.things {
            let code = file.blocks[thing].code
            things[String(decoding: [UInt8(code & 255), UInt8(code >> 8 & 255)], as: UTF8.self), default: []].append(thing)
        }
    }

    // MARK: - Names

    private func name(_ thing: Int) -> String { file.record(thing).map(name) ?? "" }

    /// The first two letters only say what kind of thing it is.
    private func name(_ record: BlendRecord) -> String {
        let name = (record.inside("id") ?? record).text("name") ?? ""
        return String(name.dropFirst(2))
    }

    private func id(_ thing: Int) -> String {
        let code = file.blocks[thing].code
        // Something from another file is only mentioned.
        let kind = code == BlendFile.code("ID") ? file.record(thing)?.text("name").map { String($0.prefix(2)) } ?? "ID" : String(decoding: [UInt8(code & 255), UInt8(code >> 8 & 255)], as: UTF8.self)
        return "\(kind)/\(name(thing))"
    }

    private func names(_ things: [Int?]) -> String? {
        let names = things.compactMap { $0 }.map(name)
        return names.isEmpty ? nil : ProjectInfo.list(names)
    }

    // MARK: - Reading

    private mutating func read() {
        info.savedBy = "Blender \(file.version / 100).\(file.version % 100)"
        let scenes = things["SC"] ?? [], objects = things["OB"] ?? []
        info.fact("Scenes", scenes.count > 1 ? String(scenes.count) : nil)
        info.fact("Objects", String(objects.count))
        for scene in scenes { add(scene: scene) }
        for collection in things["GR"] ?? [] where !placed.contains(collection) { add(collection: collection, parent: nil) }
        for object in objects where !placed.contains(object) { add(object: object, parent: nil) }
        for material in things["MA"] ?? [] { add(material, "material") }
        for world in things["WO"] ?? [] { add(world, "world") }
        for group in things["NT"] ?? [] { add(group, "node group") }
        for action in things["AC"] ?? [] { add(action: action) }
        for script in things["TX"] ?? [] { add(script: script) }
        addMedia()
    }

    private mutating func add(scene: Int) {
        guard let record = file.record(scene) else { return }
        let id = id(scene), animated = animated(scene)
        var item = ProjectInfo.Item(id: id, kind: "scene", name: name(record)), settings: [String: String] = [:]
        if let render = record.inside("r") {
            if let width = render.int("xsch"), let height = render.int("ysch") {
                let scale = render.int("size") ?? 100
                item.facts.append(.init("Size", Readers.size(width, height) + (scale == 100 ? "" : " at \(scale)%")))
            }
            if let start = render.int("sfra"), let end = render.int("efra") { item.facts.append(.init("Frames", "\(start)–\(end)")) }
            if let rate = render.number("frs_sec"), let base = render.number("frs_sec_base"), base > 0 { item.facts.append(.init("Frame rate", Readers.rate(rate / base))) }
            if let engine = render.text("engine") { item.facts.append(.init("Renderer", Self.engines[engine] ?? engine)) }
            settings["Output"] = render.text("pic")
        }
        if let camera = record.thing("camera"), !animated.contains("camera") { item.facts.append(.init("Camera", name(camera))) }
        if let world = record.thing("world") { item.facts.append(.init("World", name(world))) }
        if let view = record.inside("view_settings") {
            for (label, field) in [("View transform", "view_transform"), ("Look", "look")] { settings[label] = view.text(field) }
            for (label, field) in [("Exposure", "exposure"), ("Gamma", "gamma")] where !animated.contains("view_settings.\(field)") { settings[label] = view.number(field).map { Readers.number($0) } }
        }
        for (label, value) in values(record.inside("eevee")) { settings["EEVEE " + label.lowercased()] = value }
        for (label, value) in properties(record.inside("id")?.target("system_properties") ?? record.inside("id")?.target("properties")) { settings[label] = value }
        item.settings = settings
        // The compositor, inside the scene until Blender 5.
        if let tree = record.target("nodetree") { nodes(tree, &item, animated) }
        info.add(item)

        for marker in record.list("markers") {
            let name = marker.text("name") ?? "Marker"
            info.add(.init(id: "\(id)/marker \(name)", kind: "marker", name: name, parent: id, facts: [.init("Position", "frame \(marker.int("frame") ?? 0)")]))
        }
        if let root = record.target("master_collection") { add(members: root, parent: id) } else {
            // Before Blender 2.8 objects were in the scene itself.
            for base in record.list("base") { if let object = base.thing("object") { place(object, parent: id) } }
        }
        addEdit(record, id, name(record))
    }

    // MARK: - Collections and objects

    private mutating func add(members record: BlendRecord, parent: String?) {
        for member in record.list("gobject") { if let object = member.thing("ob") { place(object, parent: parent) } }
        for member in record.list("children") { if let child = member.thing("collection"), !placed.contains(child) { add(collection: child, parent: parent) } }
    }

    private mutating func add(collection: Int, parent: String?) {
        guard placed.insert(collection).inserted, let record = file.record(collection) else { return }
        guard file.blocks[collection].code != BlendFile.code("ID") else { return add(linked: collection, parent: parent) }
        var facts: [ProjectInfo.Fact] = []
        if record.flag("flag", 1) { facts.append(.init("Hidden", "yes")) }
        if record.flag("flag", 8) { facts.append(.init("Hidden in renders", "yes")) }
        info.add(.init(id: id(collection), kind: "collection", name: name(record), parent: parent, facts: facts))
        add(members: record, parent: id(collection))
    }

    /// An object may be in several collections. The first one has it here.
    private mutating func place(_ object: Int, parent: String?) {
        guard !placed.contains(object) else { return }
        placed.insert(object)
        file.blocks[object].code == BlendFile.code("ID") ? add(linked: object, parent: parent) : add(object: object, parent: parent)
    }

    private mutating func add(linked thing: Int, parent: String?) {
        info.add(.init(id: id(thing), kind: "linked \(id(thing).hasPrefix("GR") ? "collection" : "object")", name: name(thing), parent: parent))
    }

    private mutating func add(object: Int, parent: String?) {
        guard let record = file.record(object) else { return }
        let id = id(object), animated = animated(object)
        var item = ProjectInfo.Item(id: id, kind: Self.kinds[record.int("type") ?? 0] ?? "object", name: name(record), parent: parent)
        var settings: [String: String] = [:], marks: [String: String] = [:]
        let data = record.thing("data")
        if let data {
            if item.kind == "light" { item.facts += light(data) } else { item.facts += self.data(data, item.kind) }
            // Several objects may share their data. One line is enough then.
            if described.insert(data).inserted { describe(data, &settings, &marks) }
        }
        if let group = record.thing("dup_group") { item.facts.append(.init("Instance of", name(group))) }
        if let owner = record.thing("parent") { item.facts.append(.init("Parent", name(owner))) }
        let slots = record.int("totcol") ?? 0
        if slots > 0, slots < 32_768 {
            let own = record.row("mat", slots), shared = data.flatMap { file.record($0) }.map { $0.row($0.shape["mat"] == nil ? "material_array" : "mat", slots) } ?? []
            let used = (0..<slots).map { slot in own.indices.contains(slot) ? own[slot] ?? (shared.indices.contains(slot) ? shared[slot] : nil) : nil }
            if let names = names(used) { item.facts.append(.init("Materials", names)) }
        }
        if let action = action(of: record) { item.facts.append(.init("Action", name(action))) }
        let hidden = record.int("restrictflag") ?? 0
        if hidden & 1 != 0 { item.facts.append(.init("Hidden", "yes")) }
        if hidden & 4 != 0 { item.facts.append(.init("Hidden in renders", "yes")) }

        // What is animated has the value of the current frame.
        settings["Location"] = animated.contains("location") ? "animated" : record.numbers("loc", 3).map(Self.list)
        settings["Scale"] = animated.contains("scale") ? "animated" : record.numbers("size", 3).map(Self.list)
        if animated.contains(where: { $0.hasPrefix("rotation") }) { settings["Rotation"] = "animated" } else {
            let mode = record.int("rotmode").map { $0 > 32_767 ? $0 - 65_536 : $0 } ?? 1
            settings["Rotation"] = switch mode {
            case 0: record.numbers("quat", 4).map { Self.list($0) }
            case ..<0: record.numbers("rotAxis", 3).map { "\(Self.degrees(record.number("rotAngle") ?? 0)) around \(Self.list($0))" }
            default: record.numbers("rot", 3).map { "(\($0.map(Self.degrees).joined(separator: ", ")))" }
            }
        }
        (item.settings, item.marks) = (settings.isEmpty ? nil : settings, marks.isEmpty ? nil : marks)
        info.add(item)

        for modifier in record.list("modifiers") + record.list("greasepencil_modifiers") {
            guard let head = modifier.inside("modifier") ?? modifier.inside("gp_modifier") else { continue }
            add(modifier, head.text("name"), kind: "modifier", parent: id, isAnimated: animated.contains { $0.hasPrefix("modifiers[") && $0.contains(head.text("name") ?? "\u{1}") },
                facts: (head.int("mode") ?? 3) & 1 == 0 ? [.init("Turned off", "yes")] : [])
        }
        for constraint in record.list("constraints") {
            add(constraint, constraint.text("name"), kind: "constraint", parent: id, isAnimated: animated.contains { $0.hasPrefix("constraints[") && $0.contains(constraint.text("name") ?? "\u{1}") },
                facts: constraint.flag("flag", 512) ? [.init("Turned off", "yes")] : [])
        }
    }

    private mutating func add(_ record: BlendRecord, _ name: String?, kind: String, parent: String, isAnimated: Bool, facts: [ProjectInfo.Fact]) {
        let values = kind == "constraint" ? record.target("data").map { self.values($0) } : self.values(record)
        var facts = facts, settings = isAnimated ? [:] : values ?? [:]
        for (label, field) in [("Object", "object"), ("Target", "tar"), ("Nodes", "node_group"), ("Mirror object", "mirror_ob")] {
            if let thing = (kind == "constraint" ? record.target("data") ?? record : record).thing(field) { facts.append(.init(label, self.name(thing))) }
        }
        if !isAnimated {
            // What geometry nodes ask for, under the names they show.
            for (label, value) in properties(record.inside("settings")?.target("properties"), names: record.thing("node_group").map(socketNames) ?? [:]) { settings[label] = value }
            if kind == "constraint", let amount = record.number("enforce"), amount < 1 { settings["Influence"] = Readers.number(amount, 3) }
        }
        let name = name ?? kind.capitalized
        info.add(.init(id: "\(parent)/\(kind) \(name)", kind: kind, name: name, parent: parent, facts: facts, settings: settings))
    }

    // MARK: - What objects are made of

    private func light(_ thing: Int) -> [ProjectInfo.Fact] {
        guard let light = file.record(thing) else { return [] }
        let animated = animated(thing), type = light.int("type") ?? 0
        var facts = [ProjectInfo.Fact("Type", [0: "point", 1: "sun", 2: "spot", 3: "hemi", 4: "area"][type] ?? "other")]
        if let power = light.number("energy"), !animated.contains("energy") { facts.append(.init(type == 1 ? "Strength" : "Power", Readers.number(power, 3) + (type == 1 || file.version < 280 ? "" : " W"))) }
        if let color = ["r", "g", "b"].map({ light.number($0) }) as? [Double], !animated.contains("color"), color != [1, 1, 1] { facts.append(.init("Color", Self.color(color))) }
        return facts
    }

    private func data(_ thing: Int, _ kind: String) -> [ProjectInfo.Fact] {
        guard let data = file.record(thing) else { return [] }
        let animated = animated(thing)
        switch kind {
        case "mesh":
            let faces = data.int("totpoly").flatMap { $0 > 0 ? $0 : nil } ?? data.int("totface")
            return [data.int("totvert").map { .init("Vertices", String($0)) }, faces.map { .init("Faces", String($0)) }, data.thing("key").flatMap { file.record($0) }.map { .init("Shape keys", String($0.list("block").count)) }].compactMap(\.self)
        case "camera":
            let isFlat = data.int("type") == 1
            guard let value = data.number(isFlat ? "ortho_scale" : "lens"), !animated.contains(isFlat ? "ortho_scale" : "lens") else { return [] }
            return [isFlat ? .init("Width", "\(Readers.number(value)) m, without perspective") : .init("Focal length", "\(Readers.number(value)) mm")]
        case "text": return data.targetText("str").map { [.init("Text", String($0.prefix(80)).replacingOccurrences(of: "\n", with: " "))] } ?? []
        case "armature": return [.init("Bones", String(file.parts(of: thing)["Bone"]?.reduce(0) { $0 + max(1, file.blocks[$1].count) } ?? 0))]
        default: return []
        }
    }

    /// Settings and checksums of a mesh, curve, camera and so on.
    private func describe(_ thing: Int, _ settings: inout [String: String], _ marks: inout [String: String]) {
        guard let data = file.record(thing) else { return }
        let parts = file.parts(of: thing), animated = animated(thing)
        geometry(parts, data, &marks)
        for (label, shapes) in Self.drawn {
            let state = shapes.compactMap { shape in parts[shape.name].map { $0.map { file.mark($0, shape.values) }.joined(separator: ",") } }.joined(separator: ";")
            if !state.isEmpty { marks[label] = Readers.mark(state) }
        }
        switch data.shape.name {
        case "Camera":
            for (label, field) in [("Clip start", "clipsta"), ("Clip end", "clipend"), ("Shift X", "shiftx"), ("Shift Y", "shifty"), ("Sensor width", "sensor_x")] { settings[label] = data.number(field).map { Readers.number($0, 3) } }
            if let blur = data.inside("dof"), blur.flag("flag", 1) {
                if !animated.contains("dof.focus_distance") { settings["Focus distance"] = blur.number("focus_distance").map { Readers.number($0, 3) } }
                if !animated.contains("dof.aperture_fstop") { settings["Aperture"] = blur.number("aperture_fstop").map { "f/" + Readers.number($0) } }
            }
        case "Curve":
            for (label, field) in [("Extrude", "ext1"), ("Bevel", "ext2"), ("Text size", "fsize"), ("Resolution", "resolu"), ("Letter spacing", "spacing"), ("Line spacing", "linedist")] { settings[label] = data.number(field).map { Readers.number($0, 3) } }
        case "Lamp", "Light":
            for (label, field) in [("Radius", "area_size"), ("Angle", "sun_angle"), ("Spot size", "spotsize"), ("Spot blend", "spotblend")] { settings[label] = data.number(field).map { Readers.number($0, 3) } }
            var item = ProjectInfo.Item(id: "", kind: "", name: "")
            if let tree = data.target("nodetree") { nodes(tree, &item, animated) }
            settings.merge(item.settings ?? [:]) { first, _ in first }
            marks.merge(item.marks ?? [:]) { first, _ in first }
        default: break
        }
        if let key = data.thing("key"), let record = file.record(key) {
            let animated = self.animated(key)
            for shape in record.list("block") {
                guard let name = shape.text("name"), !animated.contains("key_blocks[\"\(name)\"].value") else { continue }
                settings["Shape key \(name)"] = shape.number("curval").map { Readers.number($0, 3) }
            }
            marks["Shape keys"] = Readers.mark(record.list("block").map { shape in (shape.text("name") ?? "") + (file.find(shape.pointer("data"), near: key).map { file.mark($0) } ?? "") }.joined(separator: ","))
        }
    }

    /// Points, faces and what is painted on them, wherever this version of
    /// Blender keeps them.
    private func geometry(_ parts: [String: [Int]], _ data: BlendRecord, _ marks: inout [String: String]) {
        var state: [String: [String]] = [:]
        let main = ["GreasePencil": "Drawing", "Curves": "Hair", "PointCloud": "Points"][data.shape.name] ?? "Mesh"
        func add(_ name: String, _ kind: Int, _ address: UInt64) {
            // Selected and hidden parts are not an edit.
            guard !name.hasPrefix(".") || [".edge_verts", ".corner_vert", ".corner_edge", ".sculpt_mask", ".sculpt_face_set"].contains(name) else { return }
            guard let block = file.find(address, near: data.owner) else { return }
            let shape = file.blocks[block].shape == 0 ? "" : file.shape(of: block)?.name ?? ""
            let label = switch shape {
            case "MDeformVert": "Vertex weights"
            case "MLoopUV", "MTFace": "UVs"
            case "MLoopCol", "MCol": "Colors"
            default: [49: "UVs", 17: "Colors", 47: "Colors"][kind] ?? main
            }
            state[label, default: []].append(name + (Self.points[shape].map { file.mark(block, $0) } ?? (shape == "MDisps" ? file.deepMark(address, near: data.owner) : file.mark(block))))
        }
        for block in parts["CustomDataLayer"] ?? [] {
            for index in 0..<min(file.blocks[block].count, 1000) {
                guard let layer = file.record(block, index) else { break }
                add(layer.text("name") ?? "", layer.int("type") ?? 0, layer.pointer("data"))
            }
        }
        for block in parts["Attribute"] ?? [] {
            for index in 0..<min(file.blocks[block].count, 1000) {
                guard let layer = file.record(block, index), let values = layer.target("data") else { break }
                // Kinds have other numbers here than in the older lists.
                add(layer.targetText("name") ?? "", [6: 49, 11: 17, 10: 47][layer.int("data_type") ?? 0] ?? 0, values.pointer("data"))
            }
        }
        if parts["CustomDataLayer"] == nil, parts["Attribute"] == nil {
            for shape in ["MVert", "MEdge", "MFace"] { for block in parts[shape] ?? [] { state["Mesh", default: []].append(file.mark(block, Self.points[shape])) } }
        }
        for field in ["poly_offset_indices", "curve_offsets"] { if let block = file.find(data.pointer(field), near: data.owner) { state[main, default: []].append(file.mark(block)) } }
        if let weights = parts["MDeformWeight"] { state["Vertex weights", default: []] += weights.map { file.mark($0, ["def_nr", "weight"]) } }
        for (label, list) in state { marks[label] = Readers.mark(list.sorted().joined(separator: ",")) }
    }

    // MARK: - Nodes

    private mutating func add(_ thing: Int, _ kind: String) {
        guard let record = file.record(thing) else { return }
        var item = ProjectInfo.Item(id: id(thing), kind: kind, name: name(record))
        let animated = animated(thing)
        if let tree = kind == "node group" ? record : record.target("nodetree"), kind == "node group" || record.int("use_nodes") != 0 { nodes(tree, &item, animated) } else if let style = record.target("gp_style") {
            if let color = style.numbers("stroke_rgba", 3) { item.facts.append(.init("Color", Self.color(color))) }
        } else if !animated.contains("diffuse_color"), !animated.contains("color") {
            if let color = (kind == "world" ? ["horr", "horg", "horb"] : ["r", "g", "b"]).map({ record.number($0) }) as? [Double] { item.facts.append(.init("Color", Self.color(color))) }
        }
        info.add(item)
    }

    /// The values typed into nodes become settings. How nodes are chosen and
    /// connected is one checksum, without where they are on the screen.
    private func nodes(_ tree: BlendRecord, _ item: inout ProjectInfo.Item, _ animated: Set<String>) {
        var settings = item.settings ?? [:], state: [String] = [], linked = Set<UInt64>(), names: [Int: String] = [:]
        let nodes = tree.list("nodes")
        for link in tree.list("links") {
            linked.insert(link.pointer("tosock"))
            func end(_ node: String, _ socket: String) -> String { "\(link.target(node)?.text("name") ?? "")/\(link.target(socket).map { $0.text("identifier") ?? $0.text("name") ?? "" } ?? "")" }
            state.append(end("fromnode", "fromsock") + ">" + end("tonode", "tosock"))
        }
        for node in nodes {
            let name = node.text("name") ?? "", type = node.text("idname") ?? ""
            names[node.start] = name
            // Frames and dots only tidy up.
            guard type != "NodeFrame" else { continue }
            let used = node.thing("id")
            let custom = ["custom1", "custom2", "custom3", "custom4"].map { node.number($0).map { Readers.number($0, 4) } ?? "" }.joined(separator: " ")
            state.append("\(name) \(type) \(used.map(self.name) ?? "") \(custom) \(node.flag("flag", 512)) \(file.deepMark(node.pointer("storage"), near: tree.owner))")
            guard settings.count < 400 else { continue }
            let title = node.text("label") ?? name
            for (index, socket) in node.list("inputs").enumerated() {
                guard let block = file.find(socket.pointer(socket.shape["default_value"] == nil ? "ns" : "default_value"), near: tree.owner), !linked.contains(file.blocks[self.block(socket)].address),
                      !animated.contains(where: { $0.contains("nodes[\"\(name)\"].inputs[\(index)]") }), let value = file.record(block).flatMap(Self.value) else { continue }
                settings["\(title) \((socket.text("name") ?? "").lowercased())"] = value
            }
        }
        if !nodes.isEmpty { item.facts.append(.init("Nodes", String(nodes.count))) }
        item.settings = settings.isEmpty ? nil : settings
        item.marks = (item.marks ?? [:]).merging(["Nodes": Readers.mark(state.sorted().joined(separator: "\n"))]) { first, _ in first }
    }

    /// The block a record of a list is in.
    private func block(_ record: BlendRecord) -> Int {
        var low = 0, high = file.blocks.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if file.blocks[middle].start <= record.start { low = middle } else { high = middle - 1 }
        }
        return low
    }

    private static func value(_ record: BlendRecord) -> String? {
        guard let field = record.shape["value"], field.pointers == 0 else { return nil }
        if field.type == "char", field.count > 1 { return record.text("value") ?? "" }
        if record.shape.name.contains("Boolean") { return record.int("value") == 0 ? "off" : "on" }
        let numbers = record.numbers("value", min(field.count, 4)) ?? []
        return numbers.count == 1 ? Readers.number(numbers[0], 3) : numbers.isEmpty ? nil : record.shape.name.contains("RGBA") ? color(numbers) : list(numbers)
    }

    // MARK: - Animation, scripts and files

    private func action(of record: BlendRecord) -> Int? { (record.target("adt") ?? record.inside("id")?.target("adt"))?.thing("action") }

    /// Paths of everything that keyframes, drivers or the like move.
    private func animated(_ thing: Int) -> Set<String> {
        let parts = file.parts(of: thing)
        guard let data = parts["AnimData"]?.first.flatMap({ file.record($0) }) else { return [] }
        let actions = [data.thing("action")] + (parts["NlaStrip"] ?? []).map { file.record($0)?.thing("act") }
        var paths = Set<String>()
        for owner in [thing] + actions.compactMap(\.self) {
            for curve in (owner == thing ? parts : file.parts(of: owner))["FCurve"] ?? [] { if let path = file.record(curve)?.targetText("rna_path") { paths.insert(path) } }
        }
        return paths
    }

    private mutating func add(action: Int) {
        guard let record = file.record(action) else { return }
        var state: [String] = [], first = Double.infinity, last = -Double.infinity
        let parts = file.parts(of: action), curves = (parts["FCurve"] ?? []).compactMap { file.record($0) }
        for curve in curves {
            guard let block = file.find(curve.pointer("bezt"), near: action) else { continue }
            state.append("\(curve.targetText("rna_path") ?? "") \(curve.int("array_index") ?? 0) \(file.mark(block, Self.points["BezTriple"]))")
            // The middle one of three points is the keyframe.
            if let key = file.record(block)?.number("vec", 3) { first = min(first, key) }
            if let key = file.record(block, (curve.int("totvert") ?? 1) - 1)?.number("vec", 3) { last = max(last, key) }
        }
        var facts = [ProjectInfo.Fact("Channels", String(curves.count))]
        if first <= last { facts.append(.init("Frames", "\(Readers.number(first))–\(Readers.number(last))")) }
        info.add(.init(id: id(action), kind: "action", name: name(record), facts: facts, marks: ["Keyframes": Readers.mark(state.sorted().joined(separator: "\n"))]))
    }

    private mutating func add(script: Int) {
        guard let record = file.record(script) else { return }
        let lines = record.list("lines").map { $0.targetText("line", limit: 65_536) ?? "" }
        info.add(.init(id: id(script), kind: "script", name: name(record), facts: [.init("Lines", String(lines.count))], marks: ["Text": Readers.mark(lines.joined(separator: "\n"))]))
        addMedia(record, "name")
    }

    private mutating func addMedia() {
        for library in things["LI"] ?? [] {
            guard let record = file.record(library), let path = record.text("name") else { continue }
            info.add(.init(id: "LI/\(path)", kind: "linked file", name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension))
            addMedia(record, "name")
        }
        for image in things["IM"] ?? [] {
            guard let record = file.record(image) else { continue }
            let parts = file.parts(of: image)
            // Packed pictures live in the project, others beside it.
            guard let packed = parts["PackedFile"], !packed.isEmpty else { addMedia(record, "name"); continue }
            let content = packed.compactMap { file.record($0) }.compactMap { file.find($0.pointer("data"), near: image) }
            info.add(.init(id: id(image), kind: "image", name: name(record), facts: [.init("Packed", "yes")], marks: ["Picture": Readers.mark(content.map { file.mark($0) }.joined())]))
        }
        for kind in ["SO", "MC", "VF", "VO", "CF"] {
            for thing in things[kind] ?? [] { if let record = file.record(thing), file.parts(of: thing)["PackedFile"] == nil { addMedia(record, record.shape["filepath"] == nil ? "name" : "filepath") } }
        }
    }

    private mutating func addMedia(_ record: BlendRecord, _ field: String) {
        guard let path = record.text(field), !path.hasPrefix("<") else { return }
        // Two slashes stand for the project's folder.
        let plain = path.hasPrefix("//") ? String(path.dropFirst(2)) : path
        // Large pictures may be cut into numbered tiles.
        if let found = source.locate([plain.replacingOccurrences(of: "<UDIM>", with: "1001")]) { info.media.append(found) }
    }

    // MARK: - Video editor

    private mutating func addEdit(_ scene: BlendRecord, _ sceneID: String, _ name: String) {
        guard let edit = scene.target("ed"), let render = scene.inside("r"), let rate = render.number("frs_sec"), rate > 0 else { return }
        let strips = edit.list("seqbase"), frames = rate / max(render.number("frs_sec_base") ?? 1, 0.001), id = "\(sceneID)/edit"
        guard !strips.isEmpty else { return }
        info.unit = .seconds
        info.add(.init(id: id, kind: "sequence", name: "\(name) video edit", facts: [.init("Strips", String(strips.count))]))
        for channel in Set(strips.compactMap { $0.int("machine") }).sorted(by: >) { info.add(.init(id: "\(id)/\(channel)", kind: "track", name: "Channel \(channel)", parent: id)) }
        for strip in strips {
            let start = strip.number("start") ?? 0, length = strip.number("len") ?? 0
            // Stills are how older versions made a picture longer.
            let from = start + (strip.number("startofs") ?? 0) - (strip.number("startstill") ?? 0), to = start + length - (strip.number("endofs") ?? 0) + (strip.number("endstill") ?? 0)
            let name = strip.text("name").map { String($0.dropFirst(2)) } ?? "Strip"
            info.add(.init(id: "\(id)/strip \(name)", kind: "clip", name: name, parent: "\(id)/\(strip.int("machine") ?? 0)", facts: strip.flag("flag", 8) ? [.init("Muted", "yes")] : [], span: .init(from / frames, max(from, to) / frames)))
            if let place = strip.target("strip"), let folder = place.text("dir"), let first = place.target("stripdata")?.text("name") {
                let path = folder + (folder.hasSuffix("/") ? "" : "/") + first
                if let found = source.locate([path.hasPrefix("//") ? String(path.dropFirst(2)) : path]) { info.media.append(found) }
            }
        }
    }

    // MARK: - Values

    /// All plain values of a structure under readable names.
    private func values(_ record: BlendRecord?) -> [String: String] {
        guard let record else { return [:] }
        var values: [String: String] = [:]
        for field in record.shape.fields where field.pointers == 0 && field.count <= 4 && !field.name.contains("pad") && !Self.passing.contains(field.name) {
            let numbers = (0..<field.count).compactMap { record.number(field, $0) }
            if numbers.count == field.count, values.count < 400 { values[readable(field.name)] = numbers.count == 1 ? Readers.number(numbers[0], 3) : Self.list(numbers) }
        }
        return values
    }

    /// Settings that add-ons and node groups keep, such as those of Cycles.
    private func properties(_ group: BlendRecord?, _ prefix: String = "", names: [String: String] = [:], depth: Int = 0) -> [String: String] {
        guard let group, depth < 4 else { return [:] }
        var values: [String: String] = [:]
        for property in group.inside("data")?.list("group") ?? [] {
            guard values.count < 400, let key = property.text("name"), let data = property.inside("data") else { continue }
            let name = names[key] ?? key
            let title = prefix + (prefix.isEmpty ? name.prefix(1).uppercased() + name.dropFirst() : name).replacingOccurrences(of: "_", with: " ")
            switch property.int("type") {
            case 0: values[title] = data.targetText("pointer", limit: 200)
            case 1, 10: values[title] = data.int("val").map(String.init)
            case 2: values[title] = (try? file.bytes.float(data.start + (data.shape["val"]?.offset ?? 0), big: file.isBig)).map { Readers.number(Double($0), 4) }
            case 6: values.merge(properties(property, title + " ", depth: depth + 1)) { first, _ in first }
            case 8:
                let place = data.start + (data.shape["val"]?.offset ?? 0)
                values[title] = (try? file.bytes.double(place, big: file.isBig)).map { Readers.number($0, 4) }
            default: break
            }
        }
        return values
    }

    private func socketNames(_ group: Int) -> [String: String] {
        let sockets = (file.parts(of: group)["bNodeTreeInterfaceSocket"] ?? []).compactMap { file.record($0) }.map { ($0.targetText("identifier"), $0.targetText("name")) }
        let older = file.record(group)?.list("inputs").map { ($0.text("identifier"), $0.text("name")) } ?? []
        return Dictionary((sockets + older).compactMap { pair in pair.0.flatMap { id in pair.1.map { (id, $0) } } }, uniquingKeysWith: { first, _ in first })
    }

    private static func list(_ numbers: [Double]) -> String { "(\(numbers.map { Readers.number($0, 3) }.joined(separator: ", ")))" }
    private static func degrees(_ angle: Double) -> String { Readers.number(angle * 180 / .pi, 1) + "°" }
    private static func color(_ parts: [Double]) -> String { "(\(parts.prefix(3).map { Readers.number($0, 3) }.joined(separator: ", ")))" }

    // MARK: - Picture

    /// A small picture that Blender stores from the bottom up.
    private func preview() -> Data? {
        guard let block = file.blocks.first(where: { $0.code == BlendFile.code("TEST") }), let content = try? file.bytes.slice(block.start, block.length),
              let width = try? content.integer(0, as: Int32.self, big: file.isBig), let height = try? content.integer(4, as: Int32.self, big: file.isBig),
              width > 0, height > 0, width <= 4096, height <= 4096, let pixels = try? content.slice(8, Int(width) * Int(height) * 4) else { return nil }
        return Picture.fromPixels(pixels.data, Int(width), Int(height), isUpsideDown: true)
    }

    // MARK: - Tables

    /// Values that follow the screen or the current frame.
    private static let passing: Set<String> = ["flag", "ui_expand_flag", "error", "execution_time", "bake_target", "runtime", "current_frame", "last_eval_frame", "time", "layout_panel_open_flag", "persistent_uid", "reserved1", "reserved2"]

    private static let engines = ["BLENDER_EEVEE": "EEVEE", "BLENDER_EEVEE_NEXT": "EEVEE", "CYCLES": "Cycles", "BLENDER_WORKBENCH": "Workbench", "BLENDER_RENDER": "Blender Render", "BLENDER_GAME": "Blender Game"]

    private static let kinds = [
        0: "empty object", 1: "mesh", 2: "curve", 3: "surface", 4: "text", 5: "metaball", 10: "light", 11: "camera", 12: "speaker", 13: "light probe", 22: "lattice", 25: "armature",
        26: "grease pencil drawing", 27: "hair", 28: "point cloud", 29: "volume", 30: "grease pencil drawing",
    ]

    /// What counts as an edit in points. The rest says what is selected.
    private static let points: [String: [String]] = [
        "MVert": ["co"], "MEdge": ["v1", "v2", "crease", "bweight"], "MPoly": ["loopstart", "totloop", "mat_nr"], "MLoop": ["v", "e"], "MLoopUV": ["uv"], "MTFace": ["uv"],
        "MFace": ["v1", "v2", "v3", "v4", "mat_nr"], "MDeformVert": ["totweight"], "BezTriple": ["vec", "alfa", "weight", "radius", "ipo", "h1", "h2"], "BPoint": ["vec", "alfa", "weight", "radius"],
    ]

    /// Things that are drawn or built from other structures.
    private static let drawn: [(String, [(name: String, values: [String])])] = [
        ("Curve", [("BezTriple", points["BezTriple"]!), ("BPoint", points["BPoint"]!)]),
        ("Drawing", [("bGPDspoint", ["x", "y", "z", "pressure", "strength"])]),
        ("Bones", [("Bone", ["name", "head", "tail", "roll"])]),
        ("Metaball", [("MetaElem", ["type", "x", "y", "z", "expx", "expy", "expz", "rad", "s"])]),
    ]
}
