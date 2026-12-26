import Foundation

/// FL Studio projects: one long row of events. What an event belongs to
/// depends on the ones before it.
struct FLStudio {
    static func read(_ source: Source) throws -> Reading {
        var project = FLStudio(source: source)
        return try project.read()
    }

    private struct Event { let id: Int, value: Int, data: Bytes }
    /// A channel of the rack, or a slot of the mixer.
    private struct Machine {
        var type: Int?, own: String?, inner: String?, wrapped: String?, format: String?, sample: String?, state: String?
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], isOff = false
        var name: String? { [own, wrapped, inner, sample.map { (Readers.fileName($0) as NSString).deletingPathExtension }].compactMap(\.self).first { !$0.isEmpty } }
    }
    private struct Pattern { var name: String?, notes = 0, mark = "" }
    private struct Clip { let lane: Int, source: Int, start: Double, length: Double, own: Int?, cut: String }
    private struct Arrangement { let id: Int; var name: String?, clips: [Clip] = [], lanes: [Int: (name: String?, isOff: Bool)] = [:] }

    private let source: Source
    private var info = ProjectInfo(), isWide = false
    private var machines: [Int: Machine] = [:], order: [Int] = [], patterns: [Int: Pattern] = [:], arrangements: [Arrangement] = []

    private init(source: Source) { self.source = source }

    private mutating func read() throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: "FLhd") else { throw ReadError.damaged("not an FL Studio project") }
        guard try bytes.le32(4) == 6, try bytes.text(14, 4) == "FLdt" else { throw ReadError.damaged("header") }
        let ticks = Double(max(1, try bytes.le16(12))), size = try bytes.le32(18)
        guard size <= bytes.count - 22 else { throw ReadError.truncated }
        let body = try bytes.slice(22, size)
        // FL Studio 25 gave event 172 three bytes instead of four. Read the
        // wrong way, the row can still seem fine, so the version decides.
        let wide = Self.events(body, narrow: false)
        let narrow = wide.map { events in Self.version(events)[0] >= 25 && events.contains { $0.id == 172 } } ?? true ? Self.events(body, narrow: true) : nil
        guard let events = narrow ?? wide else { throw ReadError.damaged("events") }
        info.unit = .beats
        read(events, ticks: ticks)
        return Reading(info: info)
    }

    private static func events(_ body: Bytes, narrow: Bool) -> [Event]? {
        var events: [Event] = [], place = 0
        do {
            while place < body.count {
                let id = try body.u8(place)
                place += 1
                var length = id < 64 ? 1 : id < 128 ? 2 : id == 172 && narrow ? 3 : 4
                if id >= 192 {
                    length = 0
                    var shift = 0, byte = 0x80
                    while byte & 0x80 != 0 {
                        guard shift < 35 else { return nil }
                        byte = try body.u8(place)
                        length |= (byte & 0x7f) << shift
                        shift += 7
                        place += 1
                    }
                }
                let data = try body.slice(place, length)
                let value = switch id {
                case ..<64: try data.u8(0)
                case ..<128: try data.le16(0)
                case ..<192 where length == 4: try data.le32(0)
                default: 0
                }
                events.append(Event(id: id, value: value, data: data))
                place += length
            }
        } catch { return nil }
        // Out of step, the walk still often ends on the last byte.
        return events.contains { $0.id == 199 } ? events : nil
    }

    /// Such as [21, 0, 3, 3517]. Never empty.
    private static func version(_ events: [Event]) -> [Int] {
        let text = events.first { $0.id == 199 }.map { String(decoding: $0.data.buffer.prefix { $0 != 0 }, as: UTF8.self) } ?? ""
        let numbers = text.split(separator: ".").compactMap { Int($0) }
        return numbers.isEmpty ? [0] : numbers
    }

    private func text(_ event: Event) -> String {
        (String(data: event.data.data, encoding: isWide ? .utf16LittleEndian : .windowsCP1252) ?? "").trimmingCharacters(in: .init(charactersIn: "\0"))
    }

    private mutating func read(_ events: [Event], ticks: Double) {
        let version = Self.version(events)
        isWide = version[0] > 11 || (version[0] == 11 && version.count > 1 && version[1] >= 5)
        info.savedBy = "FL Studio \(version.map(String.init).joined(separator: "."))"
        // From here on, plug-in events are about the mixer.
        let mixerStart = events.firstIndex { $0.id == 236 } ?? events.count
        readSong(events, ticks: ticks)
        readRack(events[..<mixerStart])
        readPatterns(events)
        info.facts += [.init("Channels", String(order.count)), .init("Patterns", String(patterns.count))]
        readArrangements(events, ticks: ticks, version: version[0])
        addRack()
        addArrangements()
        readMixer(events[mixerStart...])
    }

    private mutating func readSong(_ events: [Event], ticks: Double) {
        func value(_ id: Int) -> Int? { events.first { $0.id == id }?.value }
        let tempo = value(156).map { Double($0) / 1000 } ?? value(66).map { Double($0) + Double(value(93) ?? 0) / 1000 }
        info.fact("Tempo", tempo.map(Readers.tempo))
        if let top = value(17), let bottom = value(18) { info.fact("Time signature", "\(top)/\(bottom)") }
        for (id, name) in [(194, "Title"), (207, "Artist"), (206, "Genre")] { info.fact(name, events.first { $0.id == id }.map(text)) }
        var marker: Int?, counter = Counter()
        for event in events {
            if event.id == 148 { marker = event.value & 0xff_ffff }
            if event.id == 205, let position = marker {
                let name = text(event)
                info.add(.init(id: counter.id("marker/\(name)"), kind: "marker", name: name, facts: [.init("Position", "beat \(Readers.number(Double(position) / ticks))")]))
                marker = nil
            }
        }
    }

    // MARK: - Channels and plug-ins

    /// Events that describe a plug-in the same way in the rack and the mixer.
    private func fill(_ machine: inout Machine, _ event: Event) {
        switch event.id {
        case 201: machine.inner = text(event)
        case 203, 192: machine.own = text(event)
        case 213:
            machine.state = Readers.mark(event.data)
            guard machine.inner == "Fruity Wrapper" else { return }
            // Plug-ins of other makers: numbered fields, each with its size.
            var place = 4
            while let id = try? event.data.le32(place), let size = try? event.data.le64(place + 4), let field = try? event.data.slice(place + 12, size) {
                if id == 54 { machine.wrapped = String(decoding: field.buffer.prefix { $0 != 0 }, as: UTF8.self) }
                if id == 53 { machine.state = Readers.mark(field) }
                if id == 55 {
                    let type = (Readers.fileName(String(decoding: field.buffer.prefix { $0 != 0 }, as: UTF8.self)) as NSString).pathExtension.lowercased()
                    machine.format = ["vst3": "VST3", "vst": "VST", "dll": "VST", "component": "Audio Unit", "clap": "CLAP"][type]
                }
                place += 12 + size
            }
        default: break
        }
    }

    private mutating func readRack(_ events: ArraySlice<Event>) {
        var current: Int?
        for event in events {
            if event.id == 64 {
                current = event.value
                if machines[event.value] == nil { machines[event.value] = Machine(); order.append(event.value) }
            }
            // Arrangements follow the channels.
            if event.id == 99 { current = nil }
            guard let id = current, var machine = machines[id] else { continue }
            switch event.id {
            case 0: machine.isOff = event.value == 0
            case 21: machine.type = event.value
            case 22, 104: machine.settings["Mixer track"] = event.value == 0xff || event.value == 0xffff ? "none" : event.value == 0 ? "Master" : String(event.value)
            case 196: machine.sample = text(event)
            case 219:
                if let pan = try? event.data.le32(0), let volume = try? event.data.le32(4), let pitch: Int32 = try? event.data.integer(8, big: false) {
                    machine.settings["Volume"] = "\(Readers.number(Double(volume) / 128, 0))%"
                    machine.settings["Pan"] = Readers.pan((Double(pan) - 6400) / 6400)
                    machine.settings["Pitch"] = "\(pitch) cents"
                }
            default: fill(&machine, event)
            }
            machines[id] = machine
        }
    }

    private static let kinds = [0: "sampler", 2: "audio clip", 3: "layer", 4: "instrument", 5: "automation clip"]

    private mutating func addRack() {
        for id in order {
            guard let machine = machines[id] else { continue }
            let kind = machine.type == 2 && machine.sample?.isEmpty != false ? "instrument" : machine.type.flatMap { Self.kinds[$0] } ?? "channel"
            add(machine, id: "channel/\(id)", kind: kind, parent: nil)
            if let sample = machine.sample, !sample.isEmpty, !sample.contains("%FLStudio"), !sample.contains("FL Studio.app/") { info.media.append(sample) }
        }
    }

    private mutating func add(_ machine: Machine, id: String, kind: String, parent: String?) {
        var facts: [ProjectInfo.Fact] = []
        let name = machine.name ?? "Unnamed", type = [machine.wrapped, machine.inner].compactMap(\.self).first { !$0.isEmpty }
        if let type, type != name { facts.append(.init("Type", type)) }
        if let format = machine.format { facts.append(.init("Format", format)) }
        if machine.isOff { facts.append(.init(kind == "plug-in" ? "Turned off" : "Muted", "yes")) }
        info.add(.init(id: id, kind: kind, name: name, parent: parent, facts: facts, settings: machine.settings, marks: machine.state.map { ["Plug-in settings": $0] }))
    }

    private mutating func readMixer(_ events: ArraySlice<Event>) {
        var insert = -1, names: [Int: String] = [:], plugins: [(insert: Int, slot: Int, machine: Machine)] = [], slot = Machine(), count = 0
        var levels: [Int: (volume: Double?, pan: Double?)] = [:], mixes: [String: Int] = [:], off: Set<String> = [], muted: Set<Int> = []
        for event in events {
            switch event.id {
            case 236:
                insert += 1
                (slot, count) = (Machine(), 0)
                if let flags = try? event.data.le32(4), flags & 8 == 0 { muted.insert(insert) }
            case 204: names[insert] = text(event)
            case 98:
                if slot.name != nil { plugins.append((insert, count, slot)) }
                (slot, count) = (Machine(), count + 1)
            case 225:
                for place in stride(from: 0, to: event.data.count - 11, by: 12) {
                    guard let id = try? event.data.u8(place + 4), let target = try? event.data.le16(place + 6), let value: Int32 = try? event.data.integer(place + 8, big: false) else { break }
                    let track = target >> 6 & 0x7f, key = "\(track)/\(target & 0x3f)"
                    switch id {
                    case 0 where value == 0: off.insert(key)
                    case 1: mixes[key] = Int(value)
                    case 192: levels[track, default: (nil, nil)].volume = Double(value) / 12_800
                    case 193: levels[track, default: (nil, nil)].pan = Double(value) / 6400
                    default: break
                    }
                }
            default: fill(&slot, event)
            }
        }
        // Dozens of tracks are always there. Those with a name or an effect
        // are in use, and so are those that were turned up or down.
        for track in 0..<max(0, insert + 1) {
            let level = levels[track], own = plugins.filter { $0.insert == track }
            var facts: [ProjectInfo.Fact] = []
            if let volume = level?.volume, abs(volume - 1) > 0.0001 { facts.append(.init("Volume", "\(Readers.number(volume * 100, 0))%")) }
            facts += Readers.mixer(pan: level?.pan, isMuted: muted.contains(track))
            guard track == 0 || !own.isEmpty || !facts.isEmpty || names[track]?.isEmpty == false else { continue }
            let id = "insert/\(track)"
            info.add(.init(id: id, kind: "mixer channel", name: names[track].flatMap { $0.isEmpty ? nil : $0 } ?? (track == 0 ? "Master" : "Insert \(track)"), facts: facts))
            for (_, slot, machine) in own {
                var machine = machine
                machine.isOff = off.contains("\(track)/\(slot)")
                machine.settings["Mix"] = mixes["\(track)/\(slot)"].map { "\(Readers.number(Double($0) / 128, 0))%" }
                add(machine, id: "\(id)/slot \(slot)", kind: "plug-in", parent: id)
            }
        }
    }

    // MARK: - Patterns and the playlist

    private mutating func readPatterns(_ events: [Event]) {
        var current = 0, marks: [Int: String] = [:]
        for event in events {
            switch event.id {
            case 65: current = event.value; patterns[current, default: Pattern()].name = patterns[current]?.name
            case 193: patterns[current, default: Pattern()].name = text(event)
            case 224, 223:
                if event.id == 224 { patterns[current, default: Pattern()].notes += event.data.count / 24 }
                marks[current, default: ""] += Readers.mark(event.data)
            default: break
            }
        }
        for (id, pattern) in patterns.sorted(by: { $0.key < $1.key }) {
            info.add(.init(id: "pattern/\(id)", kind: "pattern", name: pattern.name ?? "Pattern \(id)", facts: pattern.notes > 0 ? [.init("Notes", String(pattern.notes))] : [], marks: ["Notes": marks[id] ?? ""]))
        }
    }

    private mutating func readArrangements(_ events: [Event], ticks: Double, version: Int) {
        // Before FL Studio 12.9 there was one, and nothing said so.
        var current = Arrangement(id: 0), lane = 0, hasOwn = false
        for event in events {
            switch event.id {
            case 99:
                if hasOwn { arrangements.append(current) }
                current = Arrangement(id: event.value)
                (hasOwn, lane) = (true, 0)
            case 241: current.name = text(event)
            case 238:
                lane = (try? event.data.le32(0)) ?? lane + 1
                current.lanes[lane] = (nil, (try? event.data.u8(12)) == 0)
            case 239: current.lanes[lane, default: (nil, false)].name = text(event)
            case 233:
                let sizes = version >= 26 ? [88] : version == 25 ? [80] : version >= 21 ? [60, 32] : [32]
                guard let size = (sizes + [32, 60, 80, 88]).first(where: { event.data.count % $0 == 0 }) else { continue }
                for place in stride(from: 0, to: event.data.count, by: size) {
                    guard let clip = try? Self.clip(event.data.slice(place, size), ticks: ticks, rows: version > 0 && version < 12 ? 199 : 500) else { break }
                    current.clips.append(clip)
                }
                hasOwn = true
            default: break
            }
        }
        if hasOwn { arrangements.append(current) }
    }

    private static func clip(_ item: Bytes, ticks: Double, rows: Int) throws -> Clip {
        let own = item.count >= 60 ? try item.le32(32) : 0, start: Float = try item.float(24, big: false), end: Float = try item.float(28, big: false)
        return Clip(lane: rows - (try item.le16(12)), source: try item.le16(6), start: Double(try item.le32(0)) / ticks, length: Double(try item.le32(8)) / ticks,
                    own: own == 0 || own == 0xffff_ffff ? nil : own, cut: "\(start)-\(end)")
    }

    private mutating func addArrangements() {
        for arrangement in arrangements where !arrangement.clips.isEmpty || arrangements.count > 1 {
            let id = "arrangement/\(arrangement.id)", isOnly = arrangements.count == 1
            if !isOnly { info.add(.init(id: id, kind: "sequence", name: arrangement.name ?? "Arrangement \(arrangement.id + 1)")) }
            let used = Set(arrangement.clips.map(\.lane)).union(arrangement.lanes.filter { $0.value.name?.isEmpty == false || $0.value.isOff }.keys)
            for lane in used.sorted() {
                let known = arrangement.lanes[lane]
                info.add(.init(id: "\(id)/\(lane)", kind: "playlist track", name: known?.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Track \(lane)", parent: isOnly ? nil : id, facts: Readers.mixer(isMuted: known?.isOff == true)))
            }
            var counter = Counter()
            for clip in arrangement.clips {
                let isPattern = clip.source > 20_480, number = isPattern ? clip.source - 20_480 : clip.source
                let name = isPattern ? patterns[number]?.name ?? "Pattern \(number)" : machines[number]?.name ?? "Clip"
                // Older versions number no clips, so they go by what they play.
                let own = clip.own.map { "clip \($0)" } ?? counter.id("\(isPattern ? "pattern" : "channel") \(number)")
                info.add(.init(id: "\(id)/\(own)", kind: "clip", name: name, parent: "\(id)/\(clip.lane)", span: .init(at: clip.start, length: clip.length), marks: isPattern ? nil : ["Trim": clip.cut]))
            }
        }
    }
}
