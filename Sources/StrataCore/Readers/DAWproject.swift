import Foundation

/// The open exchange format of Bitwig, Studio One, Cubase and others: XML in
/// a ZIP file. IDs are given out anew with each export, so tracks go by name.
struct DAWproject {
    static func read(_ source: Source) throws -> Reading {
        let zip = try ZipFile(source.bytes())
        guard let data = try zip.read("project.xml") else { throw ReadError.damaged("not a DAWproject") }
        var project = DAWproject(zip: zip)
        return Reading(info: project.read(try XMLTree.parse(data)))
    }

    private static let plugins = ["Vst2Plugin": "VST", "Vst3Plugin": "VST3", "ClapPlugin": "CLAP", "AuPlugin": "Audio Unit"]
    private let zip: ZipFile
    private var info = ProjectInfo(), counter = Counter(), tracks: [String: String] = [:], tempo = 120.0

    private init(zip: ZipFile) { self.zip = zip }

    private mutating func read(_ root: XMLNode) -> ProjectInfo {
        if let app = root.first("Application"), let name = app["name"] { info.savedBy = [name, app["version"]].compactMap(\.self).joined(separator: " ") }
        info.unit = .beats
        if let value = root.at("Transport/Tempo")?["value"].flatMap(Double.init) { tempo = value; info.fact("Tempo", Readers.tempo(value)) }
        if let signature = root.at("Transport/TimeSignature"), let top = signature["numerator"], let bottom = signature["denominator"] { info.fact("Time signature", "\(top)/\(bottom)") }
        if let about = (try? zip.read("metadata.xml")).flatMap({ $0 }).flatMap({ try? XMLTree.parse($0) }) {
            for name in ["Title", "Artist", "Album", "Composer", "Genre", "Year"] { info.fact(name, about.text(name)) }
        }
        for track in root.first("Structure")?.children ?? [] { add(track, parent: nil) }
        if let arrangement = root.first("Arrangement") {
            for marker in arrangement.first("Markers")?.children ?? [] {
                let name = marker["name"] ?? "Marker"
                info.add(.init(id: counter.id("marker/\(name)"), kind: "marker", name: name, facts: [.init("Position", "beat \(Readers.number(marker["time"].flatMap(Double.init) ?? 0))")]))
            }
            for lanes in arrangement.all("Lanes") { add(lanes: lanes, unit: arrangement["timeUnit"] ?? "beats", track: nil, depth: 0) }
        }
        return info
    }

    private mutating func add(_ track: XMLNode, parent: String?, depth: Int = 0) {
        // A channel may stand alone, without a track.
        guard track.name == "Track" || track.name == "Channel", depth < 64 else { return }
        let channel = track.name == "Channel" ? track : track.first("Channel"), name = track["name"] ?? "Track"
        let id = counter.id("\(parent ?? "track")/\(name)")
        if let own = track["id"] { tracks[own] = id }
        func value(_ name: String) -> Double? { channel?.first(name)?["value"].flatMap(Double.init) }
        let role = channel?["role"], content = track["contentType"] ?? ""
        let kind = role == "master" ? "main track" : role == "effect" ? "return track" : track.first("Track") != nil ? "group track" : content.contains("notes") ? "MIDI track" : content.contains("audio") ? "audio track" : "track"
        let pan = value("Pan").map { channel?.first("Pan")?["unit"] == "normalized" ? $0 * 2 - 1 : $0 }
        info.add(.init(id: id, kind: kind, name: name, parent: parent, facts: Readers.mixer(gain: value("Volume"), pan: pan, isMuted: channel?.first("Mute")?["value"] == "true")))
        for device in channel?.first("Devices")?.children ?? [] {
            let name = device["deviceName"] ?? device["name"] ?? device.name, format = Self.plugins[device.name]
            var facts = format.map { [ProjectInfo.Fact("Format", $0)] } ?? []
            if device.first("Enabled")?["value"] == "false" { facts.append(.init("Turned off", "yes")) }
            var settings: [String: String] = [:]
            for parameter in device.first("Parameters")?.children ?? [] where settings.count < 400 { if let name = parameter["name"], let value = parameter["value"] { settings[name] = Double(value).map { Readers.number($0, 4) } ?? value } }
            let state = device.first("State")?["path"].flatMap { try? zip.read($0) }.flatMap { $0 }
            info.add(.init(id: counter.id("\(id)/\(name)"), kind: format == nil ? "device" : "plug-in", name: name, parent: id, facts: facts, settings: settings, marks: state.map { ["Plug-in settings": Readers.mark($0)] }))
        }
        for inner in track.all("Track") { add(inner, parent: id, depth: depth + 1) }
    }

    /// Lanes sit inside lanes, and each may name the track and the unit for
    /// all below it.
    private mutating func add(lanes: XMLNode, unit: String, track: String?, depth: Int) {
        guard depth < 64 else { return }
        let unit = lanes["timeUnit"] ?? unit, track = lanes["track"] ?? track
        for child in lanes.children {
            if child.name == "Lanes" { add(lanes: child, unit: unit, track: track, depth: depth + 1) }
            guard child.name == "Clips", let parent = (child["track"] ?? track).flatMap({ tracks[$0] }) else { continue }
            let isSeconds = (child["timeUnit"] ?? unit) == "seconds", scale = isSeconds ? tempo / 60 : 1
            for clip in child.all("Clip") {
                let notes = clip.descendants("Note"), files = clip.descendants("File")
                for file in files where file["external"] == "true" { if let path = file["path"] { info.media.append(path) } }
                let name = clip["name"] ?? files.first?["path"].map(Readers.fileName) ?? "Clip"
                let length = clip["duration"].flatMap(Double.init) ?? 0
                var span = ProjectInfo.Span(at: (clip["time"].flatMap(Double.init) ?? 0) * scale, length: length * scale)
                if isSeconds { span.seconds = length }
                let marks = notes.isEmpty ? nil : ["Notes": Readers.mark(notes.map { note in ["time", "duration", "key", "channel", "vel", "rel"].map { note[$0] ?? "" }.joined(separator: " ") }.joined(separator: ","))]
                info.add(.init(id: counter.id("\(parent)/clip \(name)"), kind: "clip", name: name, parent: parent, facts: (notes.isEmpty ? [] : [.init("Notes", String(notes.count))]) + Readers.mixer(isMuted: clip["enable"] == "false"),
                               span: span, marks: marks))
            }
        }
    }
}
