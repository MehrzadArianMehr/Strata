import Foundation

/// Cinema 4D scenes: values one after the other, each behind a byte that says
/// its type, grouped into numbered chunks.
///
/// Everything with a name starts with the same chunk, which also holds a
/// marker that stays through renaming and moving. That marker is the ID.
struct Cinema4D {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: "QC4DC4D6") else { throw bytes.count < 8 ? ReadError.truncated : ReadError.unsupported("old scene") }
        var reader = Cinema4D(source: source, bytes: bytes)
        try reader.walk()
        reader.finish()
        return Reading(info: reader.info)
    }

    private enum Part { static let start = 1, end = 2, memory = 0x80, text = 0x82, file = 0x83 }
    private enum Chunk { static let header = 110_050, settings = 132, place = 110_052, flags = 110_069, list = 110_100, scene = 110_059, time = 110_015, version = 110_024 }

    private struct Frame {
        let id: Int
        /// The thing the values in here belong to.
        var thing: Int
        var hasChildren = false
        /// The parameter that comes next in a list of settings.
        var parameter = 0, step = -1
    }

    private struct Thing {
        let type: Int, parent: Int, section: Int
        var name: String?, marker: String?
        var settings = Checksum(), content = Checksum()
        var values: [Int: Double] = [:], vectors: [[Double]] = [], isObject = false
    }

    private let source: Source, bytes: Bytes
    private var info = ProjectInfo()
    private var frames: [Frame] = [], things: [Thing] = [], sceneTimes: [Double] = [], sceneRate: Double?

    private init(source: Source, bytes: Bytes) { (self.source, self.bytes) = (source, bytes) }

    // MARK: - Walking

    private mutating func walk() throws {
        var place = 13, skipped = 0
        while place < bytes.count {
            let type = try bytes.u8(place)
            place += 1
            switch type {
            case Part.start:
                let id = try bytes.be32(place)
                place += 8
                guard frames.count < 1000 else { throw ReadError.damaged("chunks") }
                // Views and hidden helpers change by themselves.
                if skipped > 0 || Self.passing.contains(id) { skipped += 1 }
                if skipped > 0 { frames.append(Frame(id: id, thing: -1)) } else { open(id) }
            case Part.end:
                guard frames.popLast() != nil else { throw ReadError.damaged("chunks") }
                skipped = max(0, skipped - 1)
            default:
                var length = Self.lengths[type] ?? 0, start = place
                if type >= Part.memory, type <= Part.file, type != 0x81 { (length, start) = (try bytes.be32(place), place + 4) } else if length == 0 { throw ReadError.damaged("value \(type)") }
                guard length <= bytes.count - start else { throw ReadError.truncated }
                if skipped == 0 { try take(type, start, length) }
                place = start + length
            }
        }
        guard frames.isEmpty else { throw ReadError.truncated }
    }

    private mutating func open(_ id: Int) {
        let last = frames.count - 1
        if id == Chunk.header, last > 0, !frames[last].hasChildren, frames[last].id != Chunk.header, frames[last].id != Chunk.scene {
            // The chunk around this one is a thing of its own.
            let section = frames.dropFirst().first { $0.id != Chunk.scene }?.id ?? 0
            things.append(Thing(type: frames[last].id, parent: frames[last].thing, section: section))
            frames[last].thing = things.count - 1
        }
        if last >= 0 { frames[last].hasChildren = true }
        frames.append(Frame(id: id, thing: last >= 0 ? frames[last].thing : -1))
    }

    private mutating func take(_ type: Int, _ start: Int, _ length: Int) throws {
        guard let frame = frames.last else { return }
        let outer = frames.count > 1 ? frames[frames.count - 2].id : 0, slot = frames.count - 1
        if frame.thing < 0 {
            // Only the scene itself is left.
            if frame.id == Chunk.version, info.savedBy == nil, type == 0x0f { info.savedBy = "Cinema 4D \(Self.release(try bytes.be32(start)))" }
            if frame.id == Chunk.time {
                if type == 0x16 { sceneTimes.append(try time(start)) }
                if type == 0x0f { frames[slot].step += 1; if frame.step == 0 { sceneRate = Double(try bytes.be32(start)) } }
            }
            return
        }
        let thing = frame.thing
        switch frame.id {
        case Chunk.header:
            if type == Part.text, things[thing].name == nil { things[thing].name = try text(start, length) }
            // Links to other things come first and are shorter or named.
            if type == Part.memory, length == 16, things[thing].name != nil, things[thing].marker == nil { things[thing].marker = Readers.mark(try bytes.slice(start, length)) }
        case Chunk.settings where outer == Chunk.header:
            frames[slot].step += 1
            // After a first number come parameter, type and value.
            switch frame.step {
            case -1: break
            case 0 where type == 0x0f: frames[slot].parameter = Int(Int32(truncatingIfNeeded: try bytes.be32(start)))
            case 1 where type == 0x0f: break
            default:
                frames[slot].step = 0
                try add(setting: frame.parameter, type, start, length, to: thing)
            }
        case Chunk.place:
            if type == 0x17, things[thing].vectors.count < 3 { things[thing].vectors.append(try (0..<3).map { try bytes.double(start + $0 * 8, big: true) }) }
            things[thing].isObject = true
        case Chunk.flags, Chunk.list: break
        default:
            if type == Part.file { addFile(try text(start, length)) }
            things[thing].content.add(try bytes.slice(start, length))
        }
    }

    private mutating func add(setting: Int, _ type: Int, _ start: Int, _ length: Int, to thing: Int) throws {
        let content = try bytes.slice(start, length)
        switch type {
        case 0x0f: things[thing].values[setting] = Double(Int32(truncatingIfNeeded: try bytes.be32(start)))
        case 0x13: things[thing].values[setting] = try bytes.double(start, big: true)
        case 0x16: things[thing].values[setting] = try time(start)
        case Part.file, Part.memory:
            // Links hold addresses that change with every start.
            if content.starts(with: "agoal") || content.starts(with: "alias") { return }
            let path = try text(start, length)
            if path.contains("."), path.contains("/") || path.contains("\\") || type == Part.file { addFile(path) }
        default: break
        }
        // These are told in words.
        guard things[thing].type != Self.renderSetting || ![5002, 5008, 5009, 5017, 5018, 5020].contains(setting) else { return }
        things[thing].settings.add(setting)
        things[thing].settings.add(content)
    }

    private func time(_ start: Int) throws -> Double {
        let below = try bytes.double(start + 8, big: true)
        return below == 0 ? 0 : try bytes.double(start, big: true) / below
    }

    private func text(_ start: Int, _ length: Int) throws -> String {
        guard length > 0 else { return "" }
        // File names are kept in both ways.
        let isWide = try length % 2 == 0 && bytes.u8(start) == 0
        return try bytes.text(start, length, isWide ? .utf16BigEndian : .utf8).trimmingCharacters(in: .controlCharacters)
    }

    private mutating func addFile(_ path: String) {
        // Files that come with Cinema 4D start this way.
        guard !path.isEmpty, !path.hasPrefix("./resource"), !path.hasPrefix("preset:"), !path.hasPrefix("asset:"), path.count < 2000 else { return }
        let isPlain = !path.contains("/") && !path.contains("\\")
        if let found = source.locate([path, isPlain ? "tex/\(path)" : nil]) { info.media.append(found) }
    }

    // MARK: - Result

    private mutating func finish() {
        if sceneTimes.count >= 2 { info.fact("Length", Readers.duration(sceneTimes[1] - sceneTimes[0])) }
        info.fact("Frame rate", sceneRate.map { Readers.rate($0) })
        // Keyframes and points belong to the thing around them.
        var keys: [Int: Checksum] = [:], meshes: [Int: Checksum] = [:], isAnimated = Set<Int>()
        for thing in things {
            guard thing.parent >= 0, let owner = owner(of: thing.parent) else { continue }
            if Self.tracks.contains(thing.type) {
                var sum = keys[owner] ?? Checksum()
                sum.add(thing.content)
                sum.add(thing.settings)
                keys[owner] = sum
                isAnimated.insert(owner)
            } else if Self.points.contains(thing.type) {
                var sum = meshes[owner] ?? Checksum()
                sum.add(thing.content)
                meshes[owner] = sum
            }
        }
        let materials = Set(things.filter { $0.type == 5703 }.map(\.section))
        for (index, thing) in things.enumerated() where !Self.tracks.contains(thing.type) && !Self.points.contains(thing.type) {
            let owner = owner(of: thing.parent), kind = kind(thing, owner, materials), name = thing.name.flatMap { $0.isEmpty ? nil : $0 } ?? Self.types[thing.type] ?? kind.capitalized
            var item = ProjectInfo.Item(id: id(index), kind: kind, name: name, parent: owner.map(id))
            if kind == "render setting" { item.facts = render(thing.values) }
            var marks = ["Settings": thing.settings.text]
            if isAnimated.contains(index) {
                // Animated values are those of the current frame.
                marks = ["Keyframes": keys[index]?.text ?? ""]
            } else if thing.vectors.count == 3 {
                func list(_ numbers: [Double], _ scale: Double = 1) -> String { "(\(numbers.map { Readers.number($0 * scale) }.joined(separator: ", ")))" }
                item.settings = ["Position": list(thing.vectors[0]), "Scale": list(thing.vectors[1]), "Rotation": list(thing.vectors[2], 180 / .pi)]
            }
            if let mesh = meshes[index] { marks["Mesh"] = mesh.text }
            item.marks = marks
            info.add(item)
        }
    }

    private func id(_ index: Int) -> String { things[index].marker ?? "\(things[index].type)/\(things[index].name ?? "")" }

    private func owner(of index: Int) -> Int? {
        var index = index
        while index >= 0, Self.tracks.contains(things[index].type) || Self.points.contains(things[index].type) { index = things[index].parent }
        return index < 0 ? nil : index
    }

    private func kind(_ thing: Thing, _ owner: Int?, _ materials: Set<Int>) -> String {
        if thing.type == Self.renderSetting { return "render setting" }
        if thing.type == 110_066 { return "render effect" }
        if thing.isObject { return [5102: "light", 5103: "camera", 5140: "null object", 5100: "mesh", 5101: "spline"][thing.type] ?? "object" }
        if let owner { return things[owner].isObject ? "tag" : materials.contains(thing.section) ? "shader" : "scene element" }
        return materials.contains(thing.section) ? "material" : "scene element"
    }

    private func render(_ values: [Int: Double]) -> [ProjectInfo.Fact] {
        var facts: [ProjectInfo.Fact] = []
        if let width = values[5008], let height = values[5009], width >= 1, height >= 1, width < 1e6, height < 1e6 { facts.append(.init("Size", Readers.size(Int(width), Int(height)))) }
        if let rate = values[5020] { facts.append(.init("Frame rate", Readers.rate(rate))) }
        if let from = values[5017], let to = values[5018], to > from { facts.append(.init("Range", "\(Readers.duration(from))–\(Readers.duration(to))")) }
        if let quality = values[5002].flatMap({ [0: "none", 1: "geometry", 2: "best"][$0] }) { facts.append(.init("Antialiasing", quality)) }
        return facts
    }

    /// 16027 is R16.027 and 2024000 is 2024.0.0.
    private static func release(_ version: Int) -> String { version < 1_000_000 ? "R\(version / 1000)" : "\(version / 1000).\(version / 100 % 10).\(version % 100)" }

    // MARK: - Tables

    private static let lengths = [0x0b: 1, 0x0c: 1, 0x0d: 2, 0x0e: 2, 0x0f: 4, 0x10: 4, 0x11: 8, 0x12: 8, 0x13: 8, 0x14: 4, 0x15: 1, 0x16: 16, 0x17: 24, 0x19: 96]
    private static let passing: Set<Int> = [110_123, 110_125, 110_023, 110_421]
    private static let renderSetting = 110_304
    private static let tracks: Set<Int> = [5350, 5351, 5352]
    private static let points: Set<Int> = [5600, 5604, 5617, 5672]

    /// What things are called when nobody named them.
    private static let types = [
        5100: "Polygon", 5101: "Spline", 5102: "Light", 5103: "Camera", 5104: "Floor", 5105: "Sky", 5140: "Null", 5159: "Cube", 5160: "Sphere", 5162: "Cone", 5163: "Torus", 5164: "Disc", 5168: "Plane", 5170: "Cylinder",
        5612: "Phong", 5616: "Texture", 5629: "Protection", 5637: "Compositing", 5671: "UVW", 5673: "Polygon selection", 5674: "Point selection", 5676: "Target", 5682: "Vertex map", 5701: "Edge selection", 5703: "Material",
    ]
}

/// One checksum over many small pieces.
struct Checksum {
    private var state: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ number: Int) {
        state = (state ^ UInt64(bitPattern: Int64(number))) &* 0x0000_0100_0000_01b3
        state ^= state >> 29
    }

    mutating func add(_ bytes: Bytes) {
        add(bytes.count)
        withExtendedLifetime(bytes) {
            var place = 0
            while place + 8 <= bytes.count {
                add(Int(truncatingIfNeeded: bytes.buffer.loadUnaligned(fromByteOffset: place, as: UInt64.self)))
                place += 8
            }
            while place < bytes.count { add(Int(bytes.buffer[place])); place += 1 }
        }
    }

    mutating func add(_ other: Checksum) { add(Int(bitPattern: UInt(other.state))) }

    var text: String { String(state, radix: 36) }
}
