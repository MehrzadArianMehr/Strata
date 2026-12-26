import Foundation

/// Audacity projects: XML up to version 2, and from 3 on the same elements
/// in a short binary form inside a SQLite database.
struct Audacity {
    static func read(_ source: Source) throws -> Reading {
        let start = try source.bytes()
        guard start.starts(with: "SQLite format 3\0") else { return Reading(info: try info(source.xml(), source)) }
        // The database says how many pages it has.
        let page = try start.be16(16) == 1 ? 65_536 : start.be16(16), pages = try start.be32(28)
        guard page * pages <= start.count else { throw ReadError.truncated }
        let database = try Database(reading: source.file)
        // Work that wasn't saved yet is in "autosave", which isn't read.
        guard let (names, body) = try database.rows("SELECT dict, doc FROM project WHERE id = 1", [], { ($0.blob(0) ?? Data(), $0.blob(1) ?? Data()) }).first else { throw ReadError.damaged("no project") }
        return Reading(info: try info(tree(Bytes(names + body)), source))
    }

    /// Undoes Audacity's packing: a row of marks, each followed by what it
    /// needs, with names given as numbers.
    private static func tree(_ bytes: Bytes) throws -> XMLNode {
        var place = 0, names: [Int: String] = [:], saved: [[Int: String]] = [], stack: [XMLNode] = [], root: XMLNode?, encoding = String.Encoding.utf32LittleEndian
        func text(_ length: Int) throws -> String {
            defer { place += length }
            return try bytes.text(place, length, encoding)
        }
        func name() throws -> String {
            defer { place += 2 }
            return names[try bytes.le16(place)] ?? ""
        }
        func set(_ name: String, _ value: String, _ length: Int) {
            stack.last?.attributes[name] = value
            place += length
        }
        while place < bytes.count {
            let mark = try bytes.u8(place)
            place += 1
            switch mark {
            case 0:
                encoding = try [1: .utf8, 2: .utf16LittleEndian][bytes.u8(place)] ?? .utf32LittleEndian
                place += 1
            case 1:
                let node = XMLNode(try name())
                guard stack.count < 256 else { throw ReadError.damaged("depth") }
                stack.last?.children.append(node)
                if root == nil { root = node }
                stack.append(node)
            case 2: _ = try name(); _ = stack.popLast()
            case 3:
                let key = try name(), length = try bytes.le32(place)
                place += 4
                stack.last?.attributes[key] = try text(length)
            case 4, 6: let key = try name(); set(key, String(try bytes.integer(place, as: Int32.self, big: false)), 4)
            case 5: let key = try name(); set(key, String(try bytes.u8(place)), 1)
            case 7: let key = try name(); set(key, String(try bytes.integer(place, as: Int64.self, big: false)), 8)
            case 8: let key = try name(); set(key, String(try bytes.le32(place)), 4)
            case 9: let key = try name(); set(key, String(try bytes.float(place, big: false)), 8)
            case 10: let key = try name(); set(key, String(try bytes.double(place, big: false)), 12)
            case 11, 12: place += 4 + (try bytes.le32(place))
            case 13: saved.append(names)
            case 14: names = saved.popLast() ?? names
            case 15:
                let id = try bytes.le16(place), length = try bytes.le16(place + 2)
                place += 4
                names[id] = try text(length)
            default: throw ReadError.unsupported("Audacity document")
            }
        }
        guard let root else { throw ReadError.damaged("empty document") }
        return root
    }

    private static func info(_ root: XMLNode, _ source: Source) throws -> ProjectInfo {
        guard root.name == "project" || root.name == "audacityproject" else { throw ReadError.damaged("not an Audacity project") }
        var info = ProjectInfo(), counter = Counter(), isSecondHalf = false
        func number(_ node: XMLNode, _ name: String) -> Double? { node[name].flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }
        info.savedBy = root["audacityversion"].map { "Audacity \($0)" }
        info.unit = .seconds
        let rate = number(root, "rate") ?? 44_100
        info.fact("Sample rate", Readers.sampleRate(rate))
        for tag in root.first("tags")?.children ?? [] { if let name = ["TITLE": "Title", "ARTIST": "Artist", "ALBUM": "Album"][tag["name"]?.uppercased() ?? ""] { info.fact(name, tag["value"]) } }
        for track in root.children where ["wavetrack", "labeltrack", "timetrack", "notetrack"].contains(track.name) {
            // The right side of a stereo track is a track of its own.
            let isRight = isSecondHalf
            isSecondHalf = track.name == "wavetrack" && track["linked"] == "1" && !isRight
            if isRight { continue }
            let name = track["name"].flatMap { $0.isEmpty ? nil : $0 } ?? "Track", kind = ["wavetrack": "audio track", "labeltrack": "label track", "timetrack": "time track"][track.name] ?? "note track"
            let id = counter.id("\(kind)/\(name)"), curve = track.name == "timetrack" ? track.descendants("controlpoint") : []
            var facts = Readers.mixer(gain: number(track, "gain"), pan: number(track, "pan"), isMuted: track["mute"] == "1")
            if isSecondHalf { facts.append(.init("Channels", "stereo")) }
            info.add(.init(id: id, kind: kind, name: name, facts: facts, marks: curve.isEmpty ? nil : ["Curve": points(curve)]))
            for effect in track.first("effects")?.all("effect") ?? [] {
                // "Effect_VST3_Maker_Name_/path"
                let parts = (effect["id"] ?? "").split(separator: "_").map(String.init)
                guard parts.count > 3 else { continue }
                info.add(.init(id: counter.id("\(id)/\(parts[3])"), kind: "effect", name: parts[3], parent: id, facts: effect["active"] == "0" ? [.init("Turned off", "yes")] : []))
            }
            for clip in track.all("waveclip") {
                let sequence = clip.first("sequence"), blocks = sequence?.children ?? [], own = track["rate"].flatMap(Double.init) ?? rate
                let title = clip["name"].flatMap { $0.isEmpty ? nil : $0 } ?? name, left = number(clip, "trimLeft") ?? 0
                let whole = own > 0 ? (sequence.flatMap { number($0, "numsamples") } ?? 0) / own * (number(clip, "clipStretchRatio") ?? 1) : 0
                info.add(.init(id: counter.id("\(id)/\(title)"), kind: "clip", name: title, parent: id, span: .init(at: (number(clip, "offset") ?? 0) + left, length: whole - left - (number(clip, "trimRight") ?? 0)),
                               marks: ["Sound": Readers.mark(blocks.map { "\($0["start"] ?? "") \($0["blockid"] ?? $0.children.first?["filename"] ?? "")" }.joined(separator: ",")), "Volume curve": points(clip.first("envelope")?.all("controlpoint") ?? [])]))
            }
            for label in track.all("label") {
                let title = label["title"] ?? "", start = number(label, "t") ?? 0
                info.add(.init(id: counter.id("\(id)/\(title)"), kind: "label", name: title.isEmpty ? "Label" : title, parent: id, span: .init(at: start, length: (number(label, "t1") ?? start) - start)))
            }
        }
        for file in root.children where file.name == "import" { if let path = file["filename"] { info.media.append(path) } }
        return info
    }

    private static func points(_ list: [XMLNode]) -> String { Readers.mark(list.map { "\($0["t"] ?? "") \($0["val"] ?? "")" }.joined(separator: ",")) }
}
