import Foundation

/// REAPER projects: text, where `<TAG` opens a block and `>` closes it.
struct Reaper {
    static func read(_ source: Source) throws -> Reading {
        var project = Reaper(source: source)
        return try project.read()
    }

    /// A block, or a single line without anything inside.
    private final class Block {
        let words: Bytes
        var children: [Block] = []
        init(_ words: Bytes) { self.words = words }

        /// The first word.
        lazy var tag = String(decoding: words.buffer.prefix { $0 != 32 }, as: UTF8.self)
        /// The words after the tag, without their quotes.
        lazy var values = Reaper.split(words)
        func first(_ tag: String) -> Block? { children.first { $0.tag == tag } }
        func text(_ tag: String, _ index: Int = 0) -> String? { first(tag).flatMap { $0.values.indices.contains(index) ? $0.values[index] : nil } }
        func number(_ tag: String, _ index: Int = 0) -> Double? { text(tag, index).flatMap(Double.init) }
        /// A checksum of the lines inside.
        func mark(where isWanted: (Block) -> Bool = { _ in true }) -> String {
            Readers.mark(children.filter(isWanted).map { $0.children.isEmpty ? Readers.mark($0.words) : Readers.mark($0.words) + $0.mark() }.joined(separator: ","))
        }
    }

    private let source: Source
    private var info = ProjectInfo()

    private init(source: Source) { self.source = source }

    private static func split(_ line: Bytes) -> [String] {
        let text = line.buffer
        var words: [String] = [], i = 0
        while i < text.count {
            if text[i] == 32 { i += 1; continue }
            // Whichever quote the text itself doesn't contain.
            let quote: UInt8 = [34, 39, 96].contains(text[i]) ? text[i] : 32
            let start = quote == 32 ? i : i + 1
            let end = text[start...].firstIndex(of: quote) ?? text.count
            words.append(String(decoding: text[start..<end], as: UTF8.self))
            i = end + 1
        }
        return Array(words.dropFirst())
    }

    private static func parse(_ bytes: Bytes) throws -> Block {
        let text = bytes.buffer
        guard let base = text.baseAddress else { throw ReadError.truncated }
        var stack: [Block] = [], place = 0
        while place < text.count {
            var start = place
            let end = memchr(base + place, 10, text.count - place).map { UnsafeRawPointer($0) - base } ?? text.count
            place = end + 1
            var stop = end
            while start < stop, text[start] == 32 || text[start] == 9 { start += 1 }
            while stop > start, text[stop - 1] == 13 || text[stop - 1] == 32 { stop -= 1 }
            guard start < stop else { continue }
            if text[start] == 62, stop - start == 1 {
                guard let block = stack.popLast() else { throw ReadError.damaged("blocks") }
                if stack.isEmpty { return block }
                continue
            }
            let opens = text[start] == 60
            let block = Block(try bytes.slice(opens ? start + 1 : start, stop - start - (opens ? 1 : 0)))
            stack.last?.children.append(block)
            if opens {
                guard stack.count < 64 else { throw ReadError.damaged("blocks") }
                stack.append(block)
            }
        }
        throw ReadError.truncated
    }

    private mutating func read() throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: "<REAPER_PROJECT") else { throw ReadError.damaged("not a REAPER project") }
        let project = try Self.parse(bytes)
        if project.values.count > 1 { info.savedBy = "REAPER \(project.values[1].prefix { $0 != "/" })" }
        info.unit = .seconds
        info.fact("Tempo", project.number("TEMPO").map(Readers.tempo))
        if let top = project.text("TEMPO", 1), let bottom = project.text("TEMPO", 2) { info.fact("Time signature", "\(top)/\(bottom)") }
        if project.text("SAMPLERATE", 1) == "1" { info.fact("Sample rate", project.number("SAMPLERATE").map(Readers.sampleRate)) }
        info.fact("Title", project.text("TITLE"))
        info.fact("Author", project.text("AUTHOR"))
        let tracks = project.children.filter { $0.tag == "TRACK" }
        info.fact("Tracks", String(tracks.count))
        info.marks = ["Tempo map": project.first("TEMPOENVEX")?.mark { $0.tag == "PT" } ?? "", "Project notes": project.first("NOTES")?.mark() ?? ""]

        // A folder track says that it opens one, a later one how many it closes.
        var folders: [String] = []
        for (index, track) in tracks.enumerated() {
            let id = add(track, index, parent: folders.last)
            let depth = track.number("ISBUS", 1) ?? 0
            if depth > 0, folders.count < 256 { folders.append(id) } else if depth < 0 { folders.removeLast(min(folders.count, Int(min(-depth, 256)))) }
        }
        let master = project.first("MASTERFXLIST"), level = Readers.mixer(gain: project.number("MASTER_VOLUME"), pan: project.number("MASTER_VOLUME", 1))
        if master != nil || !level.isEmpty {
            info.add(.init(id: "master", kind: "main track", name: "Master", facts: level))
            if let master { add(effects: master, parent: "master") }
        }
        addMarkers(project)
        return Reading(info: info)
    }

    private mutating func addMarkers(_ project: Block) {
        // A region is two lines with the same number, the second its end.
        var open: [String: (name: String, start: Double)] = [:]
        for marker in project.children where marker.tag == "MARKER" {
            let words = marker.values
            guard words.count > 1, let time = Double(words[1]) else { continue }
            let isRegion = words.count > 3 && (Int(words[3]) ?? 0) & 1 == 1, name = words.count > 2 && !words[2].isEmpty ? words[2] : words[0]
            guard isRegion else {
                info.add(.init(id: "marker/\(words[0])", kind: "marker", name: name, facts: [.init("Position", Readers.duration(time))]))
                continue
            }
            guard let start = open.removeValue(forKey: words[0]) else { open[words[0]] = (name, time); continue }
            info.add(.init(id: "region/\(words[0])", kind: "region", name: start.name, facts: [.init("Start", Readers.duration(start.start)), .init("End", Readers.duration(time))]))
        }
    }

    private mutating func add(_ track: Block, _ index: Int, parent: String?) -> String {
        let id = track.values.first ?? track.text("TRACKID") ?? "track \(index)"
        let name = track.text("NAME").flatMap { $0.isEmpty ? nil : $0 } ?? "Track \(index + 1)"
        var facts = Readers.mixer(gain: track.number("VOLPAN"), pan: track.number("VOLPAN", 1), isMuted: track.text("MUTESOLO") == "1")
        if track.text("FREEZE") != nil || track.first("FREEZE") != nil { facts.append(.init("Frozen", "yes")) }
        let envelopes = track.children.filter { $0.tag.hasSuffix("ENV") || $0.tag.hasSuffix("ENV2") }
        var marks: [String: String] = [:]
        for envelope in envelopes { marks["Automation", default: ""] += envelope.tag + envelope.mark { $0.tag == "PT" } }
        info.add(.init(id: id, kind: (track.number("ISBUS", 1) ?? 0) > 0 ? "folder track" : "track", name: name, parent: parent, facts: facts, marks: marks))
        for chain in track.children where chain.tag == "FXCHAIN" { add(effects: chain, parent: id) }
        for (number, item) in track.children.filter({ $0.tag == "ITEM" }).enumerated() { add(item: item, number, parent: id) }
        return id
    }

    /// Lines about a plug-in stand before and after its block.
    private mutating func add(effects chain: Block, parent: String) {
        var isOff = false, waiting: ProjectInfo.Item?, count = 0
        for line in chain.children {
            switch line.tag {
            case "BYPASS":
                if let item = waiting { info.add(item) }
                (waiting, isOff) = (nil, line.values.first == "1")
            case "VST", "AU", "JS", "CLAP", "DX", "LV2", "VIDEO_EFFECT", "CONTAINER":
                if let item = waiting { info.add(item) }
                count += 1
                let words = line.values, (name, format) = Self.plugin(words.first ?? "", line.tag)
                let own = ["VST": 3, "AU": 2, "CLAP": 2, "JS": 1][line.tag].flatMap { words.indices.contains($0) ? words[$0] : nil } ?? ""
                var facts = [ProjectInfo.Fact("Format", format)]
                if !own.isEmpty { facts.insert(.init("Type", name), at: 0) }
                if isOff { facts.append(.init("Turned off", "yes")) }
                waiting = .init(id: "\(parent)/plug-in \(count)", kind: "plug-in", name: own.isEmpty ? name : own, parent: parent, facts: facts, marks: ["Plug-in settings": line.mark()])
            case "PRESETNAME": waiting?.facts.append(.init("Preset", line.values.first ?? ""))
            case "FXID": if let own = line.values.first { waiting?.id = own }
            case "PARMENV": waiting?.marks?["Automation", default: ""] += line.mark { $0.tag == "PT" }
            default: break
            }
        }
        if let item = waiting { info.add(item) }
    }

    /// "VST3i: Pro-Q 3 (FabFilter)" is a name behind a format.
    private static func plugin(_ text: String, _ tag: String) -> (String, String) {
        let parts = text.components(separatedBy: ": ")
        let kinds = ["VST": "VST", "VSTi": "VST", "VST3": "VST3", "VST3i": "VST3", "AU": "Audio Unit", "AUi": "Audio Unit", "CLAP": "CLAP", "CLAPi": "CLAP", "JS": "JS", "DX": "DirectX", "DXi": "DirectX", "LV2": "LV2", "LV2i": "LV2"]
        guard parts.count > 1, let kind = kinds[parts[0]] else { return (text.isEmpty ? tag : text, kinds[tag] ?? tag.capitalized) }
        return (parts.dropFirst().joined(separator: ": "), kind)
    }

    private mutating func add(item: Block, _ number: Int, parent: String) {
        var takes = 1, notes: String?, files: [String] = [], count = 0
        func look(_ source: Block, _ depth: Int = 0) {
            if let file = source.text("FILE") { files.append(file) }
            let events = source.children.filter { $0.tag.lowercased() == "e" || $0.tag.lowercased() == "em" }
            if !events.isEmpty {
                // A small letter only means that the note is selected.
                notes = (notes ?? "") + Readers.mark(events.map { $0.values.joined(separator: " ") }.joined(separator: ","))
                count += events.filter { $0.values.count > 3 && $0.values[1].hasPrefix("9") && $0.values[3] != "00" }.count
            }
            if depth < 16 { for inner in source.children where inner.tag == "SOURCE" { look(inner, depth + 1) } }
        }
        for line in item.children {
            if line.tag == "TAKE" { takes += 1 }
            if line.tag == "SOURCE" { look(line) }
        }
        for file in files { if let path = source.locate([file]) { info.media.append(path) } }
        var facts = Readers.mixer(gain: item.number("VOLPAN"), pan: item.number("VOLPAN", 1), isMuted: item.text("MUTE") == "1")
        if notes != nil { facts.append(.init("Notes", String(count))) }
        if takes > 1 { facts.append(.init("Takes", String(takes))) }
        var settings: [String: String] = [:]
        for (name, tag, index) in [("Offset", "SOFFS", 0), ("Speed", "PLAYRATE", 0), ("Pitch", "PLAYRATE", 2), ("Fade in", "FADEIN", 1), ("Fade out", "FADEOUT", 1), ("Loop", "LOOP", 0)] {
            settings[name] = item.number(tag, index).map { Readers.number($0, 3) }
        }
        let name = item.text("NAME").flatMap { $0.isEmpty ? nil : $0 } ?? files.first.map(Readers.fileName) ?? (notes == nil ? "Item" : "MIDI item")
        info.add(.init(id: item.text("IGUID") ?? "\(parent)/item \(number)", kind: "item", name: name, parent: parent, facts: facts, span: .init(at: item.number("POSITION") ?? 0, length: item.number("LENGTH") ?? 0), settings: settings, marks: notes.map { ["Notes": $0] }))
    }
}
