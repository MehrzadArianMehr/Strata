import Foundation

/// Logic Pro and GarageBand 10 projects: a package with a summary for the
/// Finder, a picture of the window, and the song itself in `ProjectData`, a
/// long row of records nobody outside Apple has a description of. Only what
/// several people found out independently is read from it.
struct Logic {
    static func read(_ source: Source) throws -> Reading {
        var project = try Logic(source: source)
        return try project.read()
    }

    private let source: Source
    /// GarageBand for iPhone and iPad packs the same folder into a ZIP file.
    private let zip: ZipFile?
    private var info = ProjectInfo()

    private init(source: Source) throws {
        self.source = source
        let isFolder = (try? source.file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        zip = isFolder ? nil : try ZipFile(source.bytes())
    }

    private func member(_ path: String) -> Bytes? {
        guard let zip else { return try? source.bytes(path) }
        guard let entry = zip.entry(path) ?? zip.entries.first(where: { $0.name.hasSuffix("/" + path) }) else { return nil }
        return (try? zip.read(entry)).map { Bytes($0) }
    }

    private func list(_ path: String) -> [String: Any] {
        guard let bytes = member(path), let list = try? PropertyListSerialization.propertyList(from: bytes.data, format: nil) else { return [:] }
        return list as? [String: Any] ?? [:]
    }

    private mutating func read() throws -> Reading {
        let project = list("Resources/ProjectInformation.plist")
        info.savedBy = project["LastSavedFrom"] as? String
        info.unit = .beats
        let active = (project["ActiveVariant"] as? NSNumber)?.intValue ?? 0
        let folder = "Alternatives/" + String(format: "%03d", max(0, min(active, 999)))
        if let names = project["VariantNames"] as? [String: String], names.count > 1 {
            info.fact("Alternative", names[String(active)])
            info.fact("Alternatives", String(names.count))
        }

        let summary = list(folder + "/MetaData.plist")
        func number(_ key: String) -> Double? { (summary[key] as? NSNumber)?.doubleValue }
        let song = try member(folder + "/ProjectData").map { try Song($0) }
        // Logic 9 and GarageBand 6 had another layout.
        guard song != nil || !project.isEmpty || !summary.isEmpty else { throw ReadError.unsupported("old project") }
        let tempo = song?.tempos.first ?? number("BeatsPerMinute")
        info.fact("Tempo", tempo.map(Readers.tempo))
        if let changes = song?.tempos.count, changes > 1 { info.fact("Tempo changes", String(changes - 1)) }
        if let top = number("SongSignatureNumerator"), let bottom = number("SongSignatureDenominator") { info.fact("Time signature", "\(Readers.number(top, 0))/\(Readers.number(bottom, 0))") }
        if let key = summary["SongKey"] as? String, !key.isEmpty { info.fact("Key", [key, summary["SongGenderKey"] as? String].compactMap(\.self).joined(separator: " ")) }
        info.fact("Tracks", number("NumberOfTracks").map { Readers.number($0, 0) })
        info.fact("Sample rate", number("SampleRate").map(Readers.sampleRate))
        if let song { add(song, tempo: tempo ?? 120, rate: number("SampleRate") ?? 44_100) }

        for path in summary["AudioFiles"] as? [String] ?? [] {
            // Most are inside the package, and so in Strata's copy already.
            if path.hasPrefix("/") { info.media.append(path) } else { info.add(.init(id: "file/\(path)", kind: "audio file", name: Readers.fileName(path))) }
        }
        return Reading(info: info, preview: member(folder + "/WindowImage.jpg")?.data)
    }

    private mutating func add(_ song: Song, tempo: Double, rate: Double) {
        for (index, track) in song.tracks.enumerated() {
            info.add(.init(id: track.id, kind: "track", name: track.name ?? "Track \(index + 1)"))
        }
        for region in song.regions {
            info.add(.init(id: region.id, kind: "region", name: region.name, parent: song.tracks.indices.contains(region.track) ? song.tracks[region.track].id : nil, span: .init(at: region.start, seconds: region.frames / max(1, rate), tempo: tempo)))
        }
        for strip in song.strips {
            info.add(.init(id: strip.id, kind: "channel strip", name: strip.name, facts: Readers.mixer(gain: strip.gain, pan: strip.pan, isMuted: strip.isMuted)))
            for plugin in strip.plugins {
                info.add(.init(id: "\(strip.id)/plug-in \(plugin.slot)", kind: "plug-in", name: plugin.name, parent: strip.id, facts: plugin.setting.isEmpty || plugin.setting.hasPrefix("#") ? [] : [.init("Setting", plugin.setting)]))
            }
        }
    }
}

/// The parts of `ProjectData` that are understood.
private struct Song {
    struct Track { let id: String, name: String? }
    struct Region { let id: String, name: String, track: Int, start: Double, frames: Double }
    struct Plugin { let slot: Int, name: String, setting: String }
    struct Strip { let id: String, name: String, gain: Double, pan: Double, isMuted: Bool; var plugins: [Plugin] }
    private struct Record { let tag: String, header: Bytes, body: Bytes, index: Int }

    private(set) var tempos: [Double] = [], tracks: [Track] = [], regions: [Region] = [], strips: [Strip] = []

    init(_ bytes: Bytes) throws {
        guard bytes.starts(with: [0x23, 0x47, 0xc0, 0xab]) else { return }
        guard try bytes.le32(16) <= bytes.count - 24 else { throw ReadError.truncated }
        var records: [Record] = [], place = 24
        while place < bytes.count {
            // Another layout than the known one: the summary has to do.
            guard let header = try? bytes.slice(place, 36), let size = try? header.le64(28), let body = try? bytes.slice(place + 36, size), records.count < 1_000_000 else { return }
            records.append(Record(tag: try header.text(0, 4), header: header, body: body, index: try header.le32(8)))
            place += 36 + size
        }
        readTempos(records)
        readStrips(records)
        readTracks(records)
        readRegions(records)
    }

    /// Text after its own length, nil when it can't be text.
    private static func name(_ body: Bytes, _ offset: Int) -> String? {
        guard let length = try? body.le16(offset), length > 0, length < 1024, let data = try? body.slice(offset + 2, length).data else { return nil }
        let text = (String(data: data, encoding: .utf8) ?? String(data: data, encoding: .macOSRoman) ?? "").trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "\0")))
        return text.isEmpty || text.unicodeScalars.contains { $0.value < 32 } ? nil : text
    }

    private mutating func readTempos(_ records: [Record]) {
        guard let list = records.first(where: { $0.tag == "qSvE" && (try? $0.header.le16(6)) == 3 })?.body else { return }
        for place in stride(from: 0, to: list.count - 31, by: 32) {
            guard (try? list.le32(place)) == 0x60, let value = try? list.le32(place + 16), (50_000...9_990_000).contains(value) else { break }
            tempos.append(Double(value) / 10_000)
        }
    }

    private mutating func readStrips(_ records: [Record]) {
        var places: [Int: Int] = [:]
        for record in records where record.tag == "OCuA" {
            let body = record.body
            guard let kind = try? body.u8(4), [0x40, 0x43, 0x45, 0x46].contains(kind), let order = try? record.header.le32(12) >> 16, places[order] == nil,
                  let fader = try? body.le32(116), let pan = try? body.u8(89), let mute = try? body.u8(90), let name = try? body.cString(60, limit: 16).trimmingCharacters(in: .whitespaces), !name.isEmpty else { continue }
            places[order] = strips.count
            // 90 on the fader is 0 dB. The scale is 40 dB for every tenfold.
            let gain = pow(Double(fader) / Double(90 << 24), 2)
            strips.append(Strip(id: "strip/\(order)", name: name, gain: gain, pan: pan == 64 ? 0 : max(-1, (Double(pan) - 64) / 63), isMuted: mute & 1 == 1, plugins: []))
        }
        for record in records where record.tag == "UCuA" {
            guard let order = try? record.header.le32(12) >> 16, let place = places[order], let slot = try? record.header.le16(18),
                  let name = try? record.body.cString(120, limit: 12), !name.isEmpty, let setting = try? record.body.cString(14, limit: 64) else { continue }
            strips[place].plugins.append(Plugin(slot: slot, name: name, setting: (setting as NSString).deletingPathExtension))
        }
    }

    /// Rows of the main window. They lead to an object that has the name.
    private mutating func readTracks(_ records: [Record]) {
        var names: [Int: String] = [:]
        for record in records where record.tag == "ivnE" { names[record.index] = Self.name(record.body, 158) }
        var counter = Counter()
        for record in records where record.tag == "karT" && record.index == 0x4_0000 && (try? record.header.le16(20)) == 0 {
            guard (try? record.body.le32(0)) != 3, let object = try? record.body.le32(8) else { continue }
            tracks.append(Track(id: counter.id("track/\(object)"), name: names[object] ?? names[object << 18]))
        }
        // Without a single name this can't be the list it was taken for.
        if tracks.allSatisfy({ $0.name == nil }) { tracks = [] }
    }

    /// Audio regions, where the arrangement places them.
    private mutating func readRegions(_ records: [Record]) {
        var sounds: [Int: Record] = [:]
        for record in records where record.tag == "gRuA" { sounds[record.index >> 18] = record }
        for list in records where list.tag == "qSvE" && list.index == 0x4_0000 {
            for place in stride(from: 0, to: list.body.count - 47, by: 16) {
                guard (try? list.body.le32(place)) == 0x24, let position = try? list.body.le32(place + 4), position >= 34_560, let row = try? list.body.u8(place + 20), tracks.indices.contains(row - 1),
                      let link = try? list.body.le32(place + 44), let body = sounds[link >> 2]?.body, let name = Self.name(body, 0x4a), let frames = try? body.le32(0x16) else { continue }
                let tail = 0x4c + ((try? body.le16(0x4a)) ?? 0)
                let own = (try? body.slice(tail + tail % 2 + 0x56, 16)).map { $0.buffer.map { String(format: "%02x", $0) }.joined() }
                regions.append(Region(id: "region/\(own ?? String(link >> 2))", name: name, track: row - 1, start: Double(position - 34_560) / 960, frames: Double(frames)))
            }
        }
    }
}
