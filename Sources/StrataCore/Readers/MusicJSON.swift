import Foundation

/// Music apps that write JSON.
enum MusicJSON {
    /// Max patches, and Max for Live devices with one inside.
    static func max(_ source: Source) throws -> Reading {
        var bytes = try source.bytes()
        if bytes.starts(with: "ampf") {
            // Devices that are sold or come with Live are often encrypted.
            if let secret = bytes.find("ciph"), secret < 256 { throw ReadError.damaged("encrypted Max device") }
            guard let place = bytes.find("ptch"), let size = try? bytes.le32(place + 4) else { throw ReadError.damaged("Max device") }
            bytes = try bytes.slice(place + 8, size)
            // A frozen device has its files behind the patch.
            if bytes.starts(with: "mx@c") { bytes = try bytes.slice(16, bytes.be32(12) &- 16) }
        }
        let text = Bytes(Data(bytes.buffer.prefix { $0 != 0 }))
        guard text.count > 0 else { throw ReadError.truncated }
        let patch = try JSON(text.data)["patcher"]
        guard patch.exists else { throw ReadError.damaged("not a patch") }
        var info = ProjectInfo()
        let version = patch["appversion"]
        if let major = version["major"].int { info.savedBy = "Max \(major).\(version["minor"].int ?? 0).\(version["revision"].int ?? 0)" }

        func add(_ patch: JSON, parent: String?, depth: Int) {
            for box in patch["boxes"].list.map({ $0["box"] }) {
                let type = box["maxclass"].text ?? "object", own = box["id"].id ?? ""
                let id = parent.map { "\($0)/\(own)" } ?? own
                let words = box["text"].text.flatMap { $0.isEmpty ? nil : $0 }, title = box["varname"].text ?? words ?? type
                let kind = ["comment": "comment", "message": "message", "newobj": "object"][type] ?? "control"
                // Where a box is and how it looks says little.
                var settings: [String: String] = [:]
                for key in box.keys where !["id", "maxclass", "text", "varname", "patcher", "patching_rect", "presentation_rect", "numinlets", "numoutlets", "outlettype"].contains(key) && settings.count < 400 {
                    settings[key] = box[key].id.map { String($0.prefix(60)) } ?? box[key].mark
                }
                info.add(.init(id: id, kind: kind, name: String(title.replacingOccurrences(of: "\n", with: " ").prefix(80)), parent: parent, facts: words.map { $0 == title ? [] : [.init("Text", String($0.prefix(80)))] } ?? [], settings: settings,
                               marks: box["patcher"].exists ? ["Connections": connections(box["patcher"])] : nil))
                if box["patcher"].exists, depth < 32 { add(box["patcher"], parent: id, depth: depth + 1) }
            }
        }
        add(patch, parent: nil, depth: 0)
        info.facts = [.init("Objects", String(info.items.count))]
        info.marks = ["Connections": connections(patch)]
        return Reading(info: info)
    }

    private static func connections(_ patch: JSON) -> String {
        Readers.mark(patch["lines"].list.map { line in
            let ends = [line["patchline"]["source"], line["patchline"]["destination"]]
            return ends.map { "\($0[0].id ?? "") \($0[1].id ?? "")" }.joined(separator: ">")
        }.sorted().joined(separator: ","))
    }

    /// Akai MPC projects: a few lines of text and then JSON, in a gzip file.
    static func mpc(_ source: Source) throws -> Reading {
        var bytes = try source.bytes()
        if Inflate.isGzip(bytes) { bytes = Bytes(try Inflate.gzip(bytes)) }
        guard bytes.starts(with: "ACVS"), let start = bytes.find("{", limit: 4096) else { throw ReadError.damaged("not an MPC project") }
        let data = try JSON(bytes.from(start).data)["data"]
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = "MPC \(try bytes.text(0, start).split(whereSeparator: \.isNewline).dropFirst().first ?? "")"
        info.fact("Tempo", data["masterTempo"].number.map(Readers.tempo))
        for (list, kind) in [("tracks", "track"), ("sequences", "pattern")] {
            for entry in data[list].list {
                // Sequences come as pairs of a number and the sequence.
                let entry = entry["value"].exists ? entry["value"] : entry, name = entry["name"].text ?? kind.capitalized
                var facts: [ProjectInfo.Fact] = []
                if let tempo = entry["bpm"].number { facts.append(.init("Tempo", Readers.tempo(tempo))) }
                if let bars = entry["lengthBars"].int { facts.append(.init("Bars", String(bars))) }
                info.add(.init(id: counter.id("\(kind)/\(name)"), kind: kind, name: name, facts: facts, marks: entry["trackClipMaps"].mark.map { ["Notes": $0] }))
            }
        }
        return Reading(info: info)
    }

    /// VCV Rack 1 patches. Version 2 packs them in a way macOS can't undo.
    static func rack(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        if bytes.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { throw ReadError.unsupported("zstd") }
        let patch = try source.json()
        var info = ProjectInfo()
        info.savedBy = patch["version"].text.map { "VCV Rack \($0)" }
        for module in patch["modules"].list {
            var settings: [String: String] = [:]
            for control in module["params"].list where settings.count < 400 { if let id = control["id"].id ?? control["paramId"].id { settings["Control \(id)"] = control["value"].number.map { Readers.number($0, 4) } } }
            info.add(.init(id: module["id"].id ?? "", kind: "module", name: module["model"].text ?? "Module", facts: module["plugin"].text.map { [.init("Maker", $0)] } ?? [], settings: settings, marks: module["data"].mark.map { ["Content": $0] }))
        }
        let cables = patch["cables"].exists ? patch["cables"] : patch["wires"]
        info.facts = [.init("Modules", String(patch["modules"].list.count)), .init("Cables", String(cables.list.count))]
        info.marks = ["Cables": Readers.mark(cables.list.map { cable in ["outputModuleId", "outputId", "inputModuleId", "inputId"].map { cable[$0].id ?? "" }.joined(separator: " ") }.sorted().joined(separator: ","))]
        return Reading(info: info)
    }
}
