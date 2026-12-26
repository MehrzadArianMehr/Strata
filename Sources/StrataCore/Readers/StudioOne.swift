import Foundation

/// Studio One and Fender Studio Pro songs: XML in a ZIP file.
enum StudioOne {
    static func read(_ source: Source) throws -> Reading {
        let zip = try ZipFile(source.bytes())
        func xml(_ name: String) -> XMLNode? { (try? zip.read(name)).flatMap { $0 }.flatMap { try? XMLTree.parse($0) } }
        guard let about = xml("metainfo.xml") else { throw ReadError.damaged("not a Studio One song") }
        var info = ProjectInfo(), facts: [String: String] = [:]
        for entry in about.descendants("Attribute") { if let id = entry["id"] { facts[id] = entry["value"] } }
        info.savedBy = facts["Document:Generator"]?.replacingOccurrences(of: "/", with: " ")
        info.unit = .beats

        let song = xml("Song/song.xml")
        let segment = song?.descendants("TempoMapSegment").first
        // Stored as seconds for one beat.
        let beat = segment?["tempo"].flatMap(Double.init).flatMap { $0 > 0.001 && $0 < 100 ? $0 : nil } ?? 0.5
        if segment != nil { info.fact("Tempo", Readers.tempo(60 / beat)) }
        if let signature = song?.descendants("TimeSignatureMapSegment").first, let top = signature["numerator"], let bottom = signature["denominator"] { info.fact("Time signature", "\(top)/\(bottom)") }
        let rate = facts["Media:SampleRate"].flatMap(Double.init) ?? 0
        info.fact("Sample rate", rate > 0 ? Readers.sampleRate(rate) : nil)
        for (id, name) in [("Document:Title", "Title"), ("Media:Artist", "Artist")] { info.fact(name, facts[id]) }
        info.marks = ["Tempo map": Readers.mark((song?.descendants("TempoMapSegment").dropFirst() ?? []).map { "\($0["start"] ?? "") \($0["tempo"] ?? "")" }.joined(separator: ",")),
                      "Song notes": (try? zip.read("notes.txt")).flatMap { $0 }.map(Readers.mark) ?? ""]

        /// The format counts in seconds, samples or beats, and says which.
        func beats(_ value: String?, _ format: String?) -> Double {
            let value = value.flatMap(Double.init) ?? 0
            return switch format {
            case "0": value / beat
            case "1": rate > 0 ? value / rate / beat : 0
            default: value
            }
        }

        var channels: [String: XMLNode] = [:], used = Set<String>()
        let mixer = (xml("Devices/audiomixer.xml")?.descendantsWithID ?? []) + (xml("Devices/audiosynthfolder.xml")?.descendantsWithID ?? [])
        for (id, node) in mixer where channels[id] == nil { channels[id] = node }

        func addChannel(_ node: XMLNode, to id: String) {
            for slot in node.child(id: "Inserts")?.children ?? [] where slot.name == "Attributes" {
                guard let name = slot.child(id: "deviceData")?["name"] ?? slot.child(id: "ghostData")?.child(id: "classInfo")?["name"] ?? slot.child(id: "classInfo")?["name"] else { continue }
                let own = slot.child(id: "uniqueID")?["uid"] ?? "\(id)/\(slot["name"] ?? name)"
                let preset = slot.child(id: "presetPath")?["text"]
                info.add(.init(id: own, kind: "plug-in", name: name, parent: id, marks: preset.flatMap { try? zip.read($0) }.flatMap { $0 }.map { ["Plug-in settings": Readers.mark($0)] }))
            }
        }
        func level(_ node: XMLNode?) -> [ProjectInfo.Fact] {
            Readers.mixer(gain: node?["gain"].flatMap(Double.init), pan: node?["pan"].flatMap(Double.init).map { $0 * 2 - 1 }, isMuted: node?["mute"] == "1")
        }

        let list = song?.descendants("List").first { $0["x:id"] == "Tracks" }?.children ?? []
        for (index, track) in list.enumerated() where track.name.hasSuffix("Track") {
            let id = track["trackID"] ?? "track \(index)", channelID = track.child(id: "channelID")?["uid"], channel = channelID.flatMap { channels[$0] }
            if let channelID { used.insert(channelID) }
            let kind = track.name == "FolderTrack" ? "folder track" : track["mediaType"] == "Music" ? "instrument track" : track["mediaType"] == "Audio" ? "audio track" : "track"
            var marks: [String: String] = [:]
            let curves = track.descendants("AutomationRegion").compactMap { $0.child(id: "path")?["text"] ?? $0.child(id: "path")?["url"] }
            if !curves.isEmpty { marks["Automation"] = Readers.mark(curves.compactMap { try? zip.read(member($0)) }.map(Readers.mark).joined(separator: ",")) }
            info.add(.init(id: id, kind: kind, name: track["name"] ?? "Track \(index + 1)", parent: track["parentFolder"].flatMap { $0.isEmpty ? nil : $0 }, facts: level(channel), marks: marks))
            if let channel { addChannel(channel, to: id) }
            var counter = Counter()
            for event in track.descendants("List").first(where: { $0["x:id"] == "Events" })?.children ?? [] {
                guard event["start"] != nil || event["length"] != nil else { continue }
                let clip = event["clipID"] ?? "", name = event["name"] ?? "Event"
                // Events have no number of their own. What they play is the
                // best there is.
                let format = event["timeFormat"] ?? track["timeFormat"], length = beats(event["length"], format)
                var span = ProjectInfo.Span(at: beats(event["start"], track["timeFormat"]), length: length)
                if format == "0" || format == "1" { span.seconds = length * beat }
                info.add(.init(id: counter.id("\(id)/\(event.name) \(clip.isEmpty ? name : clip)"), kind: event.name == "MusicPart" ? "part" : "event", name: name, parent: id, facts: Readers.mixer(isMuted: event["mute"] == "1"), span: span))
            }
        }
        // Buses and the main output are only in the mixer.
        for (id, node) in mixer where !used.contains(id) && node.name.hasSuffix("Channel") {
            used.insert(id)
            info.add(.init(id: id, kind: "mixer channel", name: node["label"] ?? node["name"] ?? "Channel", facts: level(node)))
            addChannel(node, to: id)
        }

        for clip in (xml("Song/mediapool.xml") ?? XMLNode("")).descendants("AudioClip") {
            guard let url = clip.child(id: "path")?["url"], !url.hasPrefix("package:") else { continue }
            info.media.append(url.hasPrefix("file:") ? URL(string: url)?.path(percentEncoded: false) ?? url : url)
        }
        return Reading(info: info)
    }

    private static func member(_ path: String) -> String { path.hasPrefix("package:///") ? String(path.dropFirst(11)) : path }
}

private extension XMLNode {
    /// The child that plays this role. Studio One names them so.
    func child(id: String) -> XMLNode? { children.first { $0["x:id"] == id } }

    /// Every mixer channel by its permanent ID.
    var descendantsWithID: [(String, XMLNode)] {
        var found: [(String, XMLNode)] = [], stack = [self]
        while let node = stack.popLast() {
            if node.name.hasSuffix("Channel") || node["label"] != nil, let id = node.child(id: "uniqueID")?["uid"] { found.append((id, node)) }
            stack.append(contentsOf: node.children.reversed())
        }
        return found
    }
}
