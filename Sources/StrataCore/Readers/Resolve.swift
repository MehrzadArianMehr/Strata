import Foundation

/// DaVinci Resolve. Exported projects (.drp) and timelines (.drt) are ZIP
/// files with XML in them, project libraries keep the same in a database.
struct Resolve {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        var project = Resolve(source)
        // The switchers of the same maker save their recordings as ".drp" too.
        guard ZipFile.isZip(bytes) else { throw bytes.count < 4 ? ReadError.truncated : ReadError.damaged("not a Resolve project") }
        try project.read(ZipFile(bytes))
        return Reading(info: project.info)
    }

    private let source: Source
    private var info = ProjectInfo()
    /// What the timelines are called and how fast they run isn't in their own
    /// files but in the media pool.
    private struct Timeline { var name: String, bin: String?, facts: [ProjectInfo.Fact], rate: Double }
    private var timelines: [String: Timeline] = [:], clips: [ProjectInfo.Item] = []

    private init(_ source: Source) { self.source = source }

    private mutating func read(_ zip: ZipFile) throws {
        info.unit = .seconds
        var sequences: [ZipFile.Entry] = [], room = 768 << 20
        for entry in zip.entries.sorted(by: { ($0.name.count { $0 == "/" }, $0.name) < ($1.name.count { $0 == "/" }, $1.name) }) where entry.name.hasSuffix(".xml") {
            room -= entry.size
            guard room > 0 else { info.isPartial = true; break }
            if entry.name.contains("SeqContainer") { sequences.append(entry) }
            else if entry.name.hasSuffix("MpFolder.xml") { add(bin: try XMLTree.parse(zip.read(entry))) }
            else if entry.name.hasSuffix("project.xml") {
                let data = try zip.read(entry), text = String(decoding: data.prefix(1000), as: UTF8.self)
                info.savedBy = text.firstMatch(of: /DbAppVer="([0-9]+(?:\.[0-9]+){0,2})/).map { "\(source.app.name) \($0.1)" }
            }
        }
        guard !sequences.isEmpty || !info.items.isEmpty else { throw ReadError.damaged("no timelines") }
        info.fact("Timelines", String(sequences.count))
        for entry in sequences where info.items.count < ProjectInfo.itemLimit { add(timeline: try XMLTree.parse(zip.read(entry))) }
        for clip in clips { info.add(clip) }
    }

    // MARK: - Media pool

    private mutating func add(bin root: XMLNode) {
        guard let bin = root.name == "Sm2MpFolder" ? root : root.descendants("Sm2MpFolder").first, let id = bin["DbId"] else { return }
        info.add(.init(id: id, kind: "bin", name: bin.text("Name") ?? "Bin", parent: bin.text("MpFolder")))
        var rest = Array(bin.children.reversed())
        while let node = rest.popLast() {
            guard node.name.hasPrefix("Sm2Mp"), node.name != "Sm2MpFolder", let clip = node["DbId"] else { rest += node.children.reversed(); continue }
            let name = node.text("Name") ?? "Clip"
            if let sequence = node.descendants("Sm2Sequence").first, let inside = sequence["DbId"], node.name.contains("Timeline") || node.name.contains("Compound") || node.name.contains("Fusion") {
                add(sequence, id: inside, name: name, bin: id)
            } else { clips.append(.init(id: clip, kind: "source clip", name: name, parent: id)) }
        }
    }

    private mutating func add(_ sequence: XMLNode, id: String, name: String, bin: String) {
        var facts: [ProjectInfo.Fact] = []
        let size = Bytes(Data(hex: sequence.text("Resolution") ?? "")), rate = try? Bytes(Data(hex: sequence.text("FrameRate") ?? "")).double(0, big: false)
        if let width = try? size.be64(0), let height = try? size.be64(8), width > 0, height > 0, width < 1 << 20, height < 1 << 20 { facts.append(.init("Size", Readers.size(width, height))) }
        if let rate, rate > 0, rate < 1000 { facts.append(.init("Frame rate", Readers.rate(rate))) }
        timelines[id] = Timeline(name: name, bin: bin, facts: facts, rate: rate.flatMap { $0 > 0 && $0 < 1000 ? $0 : nil } ?? 24)
    }

    // MARK: - Timelines

    private mutating func add(timeline root: XMLNode) {
        let tracks = root.descendants("Sm2TiTrack")
        guard let id = tracks.compactMap({ $0.text("Sequence") }).first ?? root["DbId"] else { return }
        let timeline = timelines[id] ?? Timeline(name: "Timeline", bin: nil, facts: [], rate: 24)
        let items = tracks.map { track in (track.at("Items") ?? track.first("ItemVec") ?? track).children.compactMap { $0.name == "Element" ? $0.children.first : $0 }.filter { $0["DbId"] != nil && $0.text("Start") != nil } }
        // Timelines usually start at one hour, as tapes did.
        let first = items.joined().compactMap(Self.start).min() ?? 0, hour = timeline.rate.rounded() * 3600
        let offset = hour > 0 ? (first / hour).rounded(.down) * hour : 0
        func seconds(_ frames: Double) -> Double { (frames - offset) / timeline.rate }
        let end = items.joined().compactMap { clip in Self.start(clip).map { seconds($0 + (clip.text("Duration").flatMap(Double.init) ?? 0)) } }.max() ?? 0
        info.add(.init(id: id, kind: "sequence", name: timeline.name, parent: timeline.bin, facts: timeline.facts + (end > 0 ? [.init("Duration", Readers.duration(end))] : [])))
        var count: [String: Int] = [:]
        for (track, clips) in zip(tracks, items) {
            guard let own = track["DbId"] else { continue }
            let type = track.text("Type") ?? "0", (kind, letter) = type == "0" ? ("video track", "V") : type == "1" ? ("audio track", "A") : ("subtitle track", "S")
            count[letter, default: 0] += 1
            let flags = track.text("Flags").flatMap { Int($0) } ?? 0
            var facts: [ProjectInfo.Fact] = []
            if flags & 2 != 0 { facts.append(.init(type == "1" ? "Muted" : "Turned off", "yes")) }
            if flags & 1 != 0 { facts.append(.init("Locked", "yes")) }
            info.add(.init(id: own, kind: kind, name: track.text("UserDefinedName") ?? "\(letter)\(count[letter] ?? 1)", parent: id, facts: facts))
            for clip in clips {
                guard let place = Self.start(clip), let item = clip["DbId"] else { continue }
                let length = clip.text("Duration").flatMap(Double.init) ?? 0
                var settings: [String: String] = [:], marks: [String: String] = [:]
                if let start = clip.text("In").flatMap(Double.init) { settings["Starts in the source at"] = Readers.duration(start / timeline.rate) }
                marks["Speed"] = clip.text("MediaTimemapBA").map(Readers.mark)
                // The grade is packed. All that can be told is that it changed.
                let grade = clip.descendants("Body").map(\.text)
                if !grade.isEmpty { marks["Grade"] = Readers.mark(grade.joined(separator: " ")) }
                let isTransition = clip.name.contains("Transition"), span = ProjectInfo.Span(seconds(place), seconds(place + max(0, length)))
                info.add(.init(id: item, kind: isTransition ? "transition" : "clip", name: clip.text(isTransition ? "PrettyType" : "Name") ?? clip.text("Name") ?? (isTransition ? "Transition" : "Clip"), parent: own, span: span, settings: settings, marks: marks))
                if let path = clip.text("MediaFilePath"), let found = source.locate([path]) { info.media.append(found) }
            }
        }
    }

    private static func start(_ clip: XMLNode) -> Double? { clip.text("Start").flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }

    // MARK: - Project libraries

    /// `Project.db`, the project as it is while being worked on. Its tables
    /// are named after the elements above, and their columns differ from one
    /// version to the next, so each is looked up first.
    static func library(_ source: Source) throws -> Reading {
        let start = try source.bytes()
        guard start.starts(with: "SQLite format 3") else { throw start.count < 100 ? ReadError.truncated : ReadError.damaged("not a database") }
        let database = try Database(reading: source.file)
        var info = ProjectInfo()
        info.unit = .seconds
        for (table, kind) in [("Sm2MpFolder", "bin"), ("Sm2Timeline", "timeline"), ("Sm2MpMedia", "source clip"), ("Sm2TiItem", "clip")] {
            let columns = try database.rows("SELECT name FROM pragma_table_info(?)", [.text(table)]) { $0.text(0) ?? "" }
            guard let key = columns.first(where: { $0 == "\(table)_id" }) ?? columns.first(where: { $0 == "DbId" }), columns.contains("Name") else { continue }
            let path = columns.contains("MediaFilePath") ? "MediaFilePath" : "NULL"
            let rows = try database.rows("SELECT \"\(key)\", \"Name\", \(path == "NULL" ? path : "\"\(path)\"") FROM \"\(table)\" ORDER BY rowid LIMIT \(ProjectInfo.itemLimit)") { ($0.text(0), $0.text(1), $0.text(2)) }
            for (id, name, path) in rows {
                guard let id else { continue }
                info.add(.init(id: "\(table)/\(id)", kind: kind, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? kind.prefix(1).uppercased() + kind.dropFirst()))
                if let path, !path.isEmpty, let found = source.locate([path]) { info.media.append(found) }
            }
        }
        return Reading(info: info)
    }
}
