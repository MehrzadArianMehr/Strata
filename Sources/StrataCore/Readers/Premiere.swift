import Foundation

/// Premiere Pro projects: gzip around XML, one long list of objects that point
/// at each other. Large projects hold a million of them, so only their places
/// are noted, and each is read when something points at it.
struct Premiere {
    static func read(_ source: Source) throws -> Reading {
        var project = try Premiere(source)
        return project.read()
    }

    private static let ticks = 254_016_000_000.0
    /// Media types of the track groups, with the letter their tracks have.
    private static let groups = [
        ("228cda18-3625-4d2d-951e-348879e4ed93", "video track", "V"), ("80b8e3d5-6dca-4195-aefb-cb5f407ab009", "audio track", "A"), ("d8143ffe-eec4-4d2a-a909-d5f7bf094dc5", "caption track", "C"),
    ]

    private let source: Source, bytes: Bytes
    private var info = ProjectInfo()
    /// Numbers are given out anew at every save, UIDs stay.
    private var numbered: [Int: Range<Int>] = [:], named: [String: Range<Int>] = [:]
    private var project: Range<Int>?, root: Range<Int>?, media: [Range<Int>] = [], sequences: [Range<Int>] = []
    /// The bin each sequence is in, and the clips of all bins.
    private var bins: [String: String] = [:], clips: [ProjectInfo.Item] = [], visited: Set<String> = []
    /// Texts of captions by the checksum of their data, which is only written
    /// where it occurs first.
    private var blocks: [Range<Int>] = [], captions: [String: String] = [:]

    private init(_ source: Source) throws {
        self.source = source
        let packed = try source.bytes()
        bytes = Inflate.isGzip(packed) ? Bytes(try Inflate.gzip(packed)) : packed
        guard bytes.find("<PremiereData", limit: 1000) != nil else { throw bytes.count < 100 ? ReadError.truncated : ReadError.damaged("not a Premiere project") }
        guard bytes.find("</PremiereData>", from: max(0, bytes.count - 200)) != nil else { throw ReadError.truncated }
        index()
    }

    /// Premiere writes each object of the list on its own lines, one tab in.
    private mutating func index() {
        let b = bytes.buffer, count = b.count
        guard let base = b.baseAddress else { return }
        var i = 0, open: Int?
        while i < count, let hit = memchr(base + i, 10, count - i) {
            let line = UnsafeRawPointer(hit) - base
            i = line + 1
            guard line + 3 < count, b[line + 1] == 9, b[line + 2] == 60 else { continue }
            let isEnd = b[line + 3] == 47
            if let open { note(open..<(isEnd ? memchr(base + line, 62, count - line).map { UnsafeRawPointer($0) - base + 1 } ?? count : line)) }
            open = isEnd ? nil : line + 2
        }
    }

    private mutating func note(_ range: Range<Int>) {
        let b = bytes.buffer
        guard let space = b[range].prefix(80).firstIndex(of: 32), let quote = b[space..<range.upperBound].prefix(20).firstIndex(of: 34) else { return }
        let value = b[(quote + 1)..<range.upperBound].prefix(64).prefix { $0 != 34 }
        switch quote - space {
        case 10: // ObjectID="
            guard let number = Int(String(decoding: value, as: UTF8.self)) else { return }
            numbered[number] = range
            let name = b[(range.lowerBound + 1)..<space]
            if name.elementsEqual("Block".utf8) { blocks.append(range) } else if project == nil, name.elementsEqual("Project".utf8) { project = range }
        case 11: // ObjectUID="
            named[String(decoding: value, as: UTF8.self)] = range
            switch String(decoding: b[(range.lowerBound + 1)..<space], as: UTF8.self) {
            case "Media": media.append(range)
            case "Sequence": sequences.append(range)
            case "RootProjectItem": root = range
            default: break
            }
        default: break
        }
    }

    // MARK: - Following references

    private func place(_ reference: XMLNode?) -> Range<Int>? {
        reference?["ObjectRef"].flatMap { Int($0) }.flatMap { numbered[$0] } ?? reference?["ObjectURef"].flatMap { named[$0] }
    }

    /// The object at `range`, read now.
    private func object(_ range: Range<Int>?) -> XMLNode? {
        range.flatMap { try? bytes.slice($0.lowerBound, $0.count) }.flatMap { try? XMLTree.parse($0.data) }
    }

    private func object(_ reference: XMLNode?) -> XMLNode? { object(place(reference)) }

    private static func seconds(_ text: String?) -> Double? { text.flatMap(Double.init).map { $0 / ticks } }

    // MARK: - Reading

    private mutating func read() -> Reading {
        // "24.3.0x36 - Tue Feb 20 17:08:50 2024"
        let version = object(project)?.text("Node/Properties/MZ.BuildVersion.Modified")?.prefix { $0 != "x" && $0 != " " }
        info.savedBy = version.map { "\(source.app.name) \($0)" }
        info.unit = .seconds
        info.fact("Sequences", String(sequences.count))
        if let root = object(root) { add(itemsOf: root, parent: nil, depth: 0) }
        for block in blocks.prefix(ProjectInfo.itemLimit) {
            guard let text = object(block)?.first("FormattedTextData"), let hash = text["BinaryHash"], let data = Data(base64Encoded: text.text, options: .ignoreUnknownCharacters), !data.isEmpty else { continue }
            captions[hash] = Self.lastText(Bytes(data))
        }
        for sequence in sequences { if let sequence = object(sequence) { add(sequence: sequence) } }
        for clip in clips { info.add(clip) }
        for range in media { addMedia(range) }
        return Reading(info: info)
    }

    private mutating func add(itemsOf bin: XMLNode, parent: String?, depth: Int) {
        for reference in bin.at("ProjectItemContainer/Items")?.children ?? [] {
            guard let id = reference["ObjectURef"], visited.insert(id).inserted, let item = object(reference) else { continue }
            let name = item.text("ProjectItem/Name")
            if item.name == "BinProjectItem" {
                info.add(.init(id: id, kind: "bin", name: name ?? "Bin", parent: parent))
                if depth < 60 { add(itemsOf: item, parent: id, depth: depth + 1) }
            } else if let master = object(item.first("MasterClip")) {
                // The name in the bin's own entry is out of date after a rename.
                add(master: master, id: id, name: master.text("Name") ?? name ?? "Clip", parent: parent)
            } else {
                clips.append(.init(id: id, kind: item.name == "StyleProjectItem" ? "text style" : "project item", name: name ?? "Item", parent: parent))
            }
        }
    }

    private mutating func add(master: XMLNode, id: String, name: String, parent: String?) {
        var facts: [ProjectInfo.Fact] = []
        for reference in master.at("Clips")?.children ?? [] {
            let content = object(object(reference)?.at("Clip/Source"))
            if let sequence = content?.at("SequenceSource/Sequence")?["ObjectURef"] {
                bins[sequence] = parent
                return
            }
            guard let file = object(content?.at("MediaSource/Media")) else { continue }
            if let path = Self.path(file), (path as NSString).lastPathComponent != name { facts.append(.init("File", (path as NSString).lastPathComponent)) }
            if let stream = object(file.first("VideoStream")) {
                if let (width, height) = Self.size(stream) { facts.append(.init("Size", Readers.size(width, height))) }
                if let length = Self.seconds(stream.text("Duration")), length > 0, length < 1e6, stream.text("IsStill") != "true" { facts.append(.init("Duration", Readers.duration(length))) }
            }
            break
        }
        clips.append(.init(id: id, kind: "source clip", name: name, parent: parent, facts: facts))
    }

    /// Colour mattes and titles have a number instead of a path.
    private static func path(_ media: XMLNode) -> String? {
        [media.text("ActualMediaFilePath"), media.text("FilePath")].compactMap(\.self).first { !$0.allSatisfy(\.isNumber) }
    }

    /// "left,top,width,height"
    private static func size(_ node: XMLNode) -> (Int, Int)? {
        guard let sides = node.text("FrameRect")?.split(separator: ",").compactMap({ Int($0) }), sides.count == 4, sides[2] > 0, sides[3] > 0 else { return nil }
        return (sides[2], sides[3])
    }

    private mutating func addMedia(_ range: Range<Int>) {
        guard let file = object(range), file.text("IsProxy") != "true", let path = Self.path(file) else { return }
        if let found = source.locate([path, file.text("FilePath"), file.text("RelativePath")]), !found.contains(".app/Contents/"), !found.contains("Adobe Premiere Pro Video Previews") { info.media.append(found) }
    }

    // MARK: - Sequences

    private mutating func add(sequence: XMLNode) {
        guard let id = sequence["ObjectUID"], info.items.count < ProjectInfo.itemLimit else { return }
        let place = info.items.count
        var frame = (0, 0), end = 0.0, facts: [ProjectInfo.Fact] = [], tracks: [(XMLNode, String, String)] = []
        let groups = sequence.first("TrackGroups")?.children ?? []
        for (type, kind, letter) in Self.groups {
            guard let content = object(groups.first { $0.text("First") == type }?.first("Second")) else { continue }
            if kind == "video track" {
                if let size = Self.size(content) { frame = size; facts.append(.init("Size", Readers.size(size.0, size.1))) }
                if let step = Self.seconds(content.text("TrackGroup/FrameRate")), step > 0 { facts.append(.init("Frame rate", Readers.rate(1 / step))) }
            }
            for (index, track) in (content.at("TrackGroup/Tracks")?.children ?? []).enumerated() { tracks.append((track, kind, "\(letter)\(index + 1)")) }
        }
        info.add(.init(id: id, kind: "sequence", name: sequence.text("Name") ?? "Sequence", parent: bins[id]))
        for (track, kind, name) in tracks { end = max(end, add(track: track, kind: kind, name: name, sequence: id, frame)) }
        if end > 0 { facts.append(.init("Duration", Readers.duration(end))) }
        if info.items.indices.contains(place) { info.items[place].facts = facts }
        for entry in object(sequence.at("MarkerOwner/Markers"))?.first("Markers")?.children ?? [] {
            guard let text = object(entry.first("Second"))?.text("DVAMarker"), let marker = try? JSON(Data(text.utf8))["DVAMarker"], let id = marker["mMarkerID"].text else { continue }
            var facts = [ProjectInfo.Fact("Position", Readers.duration((marker["mStartTime"]["ticks"].number ?? 0) / Self.ticks))]
            if let length = marker["mDuration"]["ticks"].number, length > 0 { facts.append(.init("Duration", Readers.duration(length / Self.ticks))) }
            if let comment = marker["mComment"].text, !comment.isEmpty { facts.append(.init("Comment", Readers.line(comment))) }
            info.add(.init(id: id, kind: "marker", name: marker["mName"].text.flatMap { $0.isEmpty ? nil : $0 } ?? "Marker", parent: sequence["ObjectUID"], facts: facts))
        }
    }

    /// Returns where the track's last clip ends.
    private mutating func add(track reference: XMLNode, kind: String, name: String, sequence: String, _ frame: (Int, Int)) -> Double {
        guard let track = object(reference), let id = track["ObjectUID"], let content = track.descendants("ClipTrack").first else { return 0 }
        var facts: [ProjectInfo.Fact] = []
        if content.text("Track/IsMuted") == "true" { facts.append(.init(kind == "audio track" ? "Muted" : "Hidden", "yes")) }
        if content.text("Track/IsLocked") == "true" { facts.append(.init("Locked", "yes")) }
        let effects = effects(track.at("AudioTrack/ComponentOwner/Components"))
        if let volume = volume(effects) { facts.append(.init("Volume", volume)) }
        info.add(.init(id: id, kind: kind, name: content.text("Track/Node/Properties/MZ.TrackName") ?? name, parent: sequence, facts: facts))
        add(effects, parent: id, frame)
        var end = 0.0, places: [(id: String, span: ProjectInfo.Span)] = []
        for item in content.at("ClipItems/TrackItems")?.children ?? [] {
            guard let clip = object(item), let span = Self.span(clip) else { continue }
            end = max(end, span.end)
            places.append((add(clip: clip, span, track: id, sequence: sequence, frame), span))
        }
        for item in content.at("TransitionItems/TrackItems")?.children ?? [] {
            guard let transition = object(item), let span = Self.span(transition) else { continue }
            // Known by the clip it leads into, or else by the one it ends.
            let owner = places.first { $0.span.start >= span.start && $0.span.start <= span.end }.map { "\($0.id)/in" } ?? places.last { $0.span.end >= span.start && $0.span.end <= span.end }.map { "\($0.id)/out" }
            info.add(.init(id: "\(owner ?? "~\(id)/\(span.start)") transition", kind: "transition", name: transition.descendants("DisplayName").first?.text ?? "Transition", parent: id, span: span))
        }
        return end
    }

    /// The start is left out when it is 0.
    private static func span(_ item: XMLNode) -> ProjectInfo.Span? {
        guard let place = item.descendants("TrackItem").first, let end = seconds(place.text("End")) else { return nil }
        let start = seconds(place.text("Start")) ?? 0
        return .init(start, max(start, end))
    }

    private mutating func add(clip item: XMLNode, _ span: ProjectInfo.Span, track: String, sequence: String, _ frame: (Int, Int)) -> String {
        let part = object(item.descendants("SubClip").first), clip = object(part?.first("Clip"))?.first("Clip")
        let start = clip?.text("InPoint")
        var facts: [ProjectInfo.Fact] = [], kind = "clip", name = part?.text("Name") ?? "Clip"
        // Clips have no ID that lasts: their ClipID is a new one after every
        // save. What stays is the clip in the bin and where in it this begins.
        var id = "~\(sequence)/\(part?.first("MasterClip")?["ObjectURef"] ?? name)/\(start ?? "0")"
        if item.name.hasPrefix("Caption") {
            kind = "caption"
            name = item.descendants("BlockVectorItem").compactMap { object($0)?.first("FormattedTextData")?["BinaryHash"].flatMap { captions[$0] } }.first ?? "Caption"
            id = "~\(sequence)/\(Readers.mark(name))"
        } else if object(clip?.first("Source"))?.name.hasSuffix("SequenceSource") == true { kind = "nested sequence" }
        if let speed = clip?.text("PlaybackSpeed").flatMap(Double.init), abs(speed - 1) > 0.0001 { facts.append(.init("Speed", "\(Readers.number(speed * 100))%")) }
        if clip?.text("PlayBackwards") == "true" { facts.append(.init("Reversed", "yes")) }
        if item.descendants("IsMuted").first?.text == "true" { facts.append(.init("Turned off", "yes")) }
        info.add(.init(id: id, kind: kind, name: Readers.line(name), parent: track, facts: facts, span: span, settings: start.flatMap(Self.seconds).map { ["Starts in the source at": Readers.duration($0)] }))
        if info.items.count < ProjectInfo.itemLimit { add(effects(item.descendants("Components").first), parent: id, frame) }
        return id
    }

    /// A FlatBuffer with the text at its end: the length, the text, a zero byte.
    private static func lastText(_ bytes: Bytes) -> String? {
        for place in stride(from: (min(bytes.count, 1 << 20) - 5) & ~3, through: 0, by: -4) {
            guard let length = try? bytes.le32(place), length > 0, length < bytes.count - place - 4, (try? bytes.u8(place + 4 + length)) == 0,
                  let slice = try? bytes.slice(place + 4, length), !slice.buffer.contains(where: { $0 < 9 }), let text = String(data: slice.data, encoding: .utf8) else { continue }
            return text
        }
        return nil
    }

    // MARK: - Effects

    /// An element inside an object: its tag and the text up to the next tag.
    private struct Element {
        let tag: Slice<UnsafeRawBufferPointer>, value: Slice<UnsafeRawBufferPointer>
        var text: String {
            let text = String(decoding: value, as: UTF8.self)
            return value.contains(38) ? XMLTree.unescape(text) : text
        }
        func isNamed(_ name: StaticString) -> Bool {
            let count = name.utf8CodeUnitCount
            guard tag.count >= count, tag.count == count || tag[tag.startIndex + count] == 32 else { return false }
            return tag.prefix(count).elementsEqual(UnsafeBufferPointer(start: name.utf8Start, count: count))
        }
        /// The last attribute, which is the one that says something.
        var last: Slice<UnsafeRawBufferPointer>? {
            guard let end = tag.lastIndex(of: 34), let start = tag[..<end].lastIndex(of: 34) else { return nil }
            return tag[(start + 1)..<end]
        }
    }

    /// Large projects have millions of effects and settings, so these are
    /// read without building a tree.
    private func elements(_ range: Range<Int>, _ body: (Element) -> Void) {
        let b = bytes.buffer
        guard let base = b.baseAddress else { return }
        func find(_ byte: Int32, _ from: Int) -> Int? {
            from < range.upperBound ? memchr(base + from, byte, range.upperBound - from).map { UnsafeRawPointer($0) - base } : nil
        }
        var i = range.lowerBound + 1
        while let open = find(60, i), let close = find(62, open) {
            i = close + 1
            guard b[open + 1] != 47, let end = find(60, i) else { continue }
            body(Element(tag: b[(open + 1)..<close], value: b[i..<end]))
        }
    }

    private struct Effect {
        var type = "", id: String?, match: String?, name: String?, layer: String?, isOff = false, settings: [Range<Int>] = []
    }

    private func effects(_ chain: XMLNode?) -> [Effect] {
        (object(chain)?.at("ComponentChain/Components")?.children ?? []).compactMap(place).map { range in
            var effect = Effect(type: String(decoding: bytes.buffer[(range.lowerBound + 1)..<range.upperBound].prefix(60).prefix { $0 != 32 }, as: UTF8.self))
            elements(range) { element in
                if element.isNamed("Param") {
                    if let place = element.last.flatMap({ Int(String(decoding: $0, as: UTF8.self)) }).flatMap({ numbered[$0] }) { effect.settings.append(place) }
                } else if element.isNamed("ID") { effect.id = element.text }
                else if element.isNamed("MatchName") { effect.match = element.text }
                else if element.isNamed("DisplayName") { effect.name = element.text }
                else if element.isNamed("InstanceName") { effect.layer = Self.unescaped(element.text) }
                else if element.isNamed("Bypass") { effect.isOff = element.text == "true" }
            }
            return effect
        }
    }

    private struct Setting {
        var name = "", type: String?, unit: String?
        /// "time,value,…"
        var start: String?
        /// Checksums of all keyframes, and of data that isn't a plain value.
        var keyframes: String?, data: String?
        var isAnimated = false
    }

    private func setting(_ range: Range<Int>) -> Setting {
        var setting = Setting()
        elements(range) { element in
            if element.isNamed("Name") { setting.name = element.text }
            else if element.isNamed("ParameterControlType") { setting.type = element.text }
            else if element.isNamed("UnitsString") { setting.unit = element.text }
            else if element.isNamed("StartKeyframe") { setting.start = element.text }
            else if element.isNamed("IsTimeVarying") { setting.isAnimated = setting.isAnimated || element.text == "true" }
            // The data itself is only written where it occurs first. Later
            // ones just repeat this checksum of it.
            else if element.isNamed("StartKeyframeValue") { setting.data = element.last.map { String(decoding: $0, as: UTF8.self) } }
            else if element.isNamed("Keyframes"), !element.value.isEmpty {
                setting.isAnimated = true
                setting.keyframes = Readers.mark(UnsafeRawBufferPointer(rebasing: element.value))
            }
        }
        return setting
    }

    /// Premiere escapes the "&" of layer names once more at every save.
    private static func unescaped(_ name: String) -> String {
        name.utf8.contains(38) ? XMLTree.unescape(name.replacing(/&(?:amp;)+/, with: "&")) : name
    }

    /// What a track's fader is set to, unless it is where it starts out.
    private func volume(_ effects: [Effect]) -> String? {
        for setting in effects.first(where: { $0.type == "AudioFader" })?.settings.map(setting) ?? [] where setting.unit == "dB" {
            guard let value = setting.start?.split(separator: ",").dropFirst().first.flatMap({ Double($0) }) else { continue }
            return abs(value - 1) < 0.0001 ? nil : Readers.decibels(value)
        }
        return nil
    }

    private mutating func add(_ effects: [Effect], parent: String, _ frame: (Int, Int)) {
        let kinds = ["AE.ADBE Text": "text", "AE.ADBE Shape": "shape", "AE.ADBE Graphic SubGroup": "graphics group"]
        for (index, effect) in effects.enumerated() where effect.type != "AudioFader" && effect.type != "AudioMeter" && info.items.count < ProjectInfo.itemLimit {
            var settings: [String: String] = [:], marks: [String: String] = [:]
            for setting in effect.settings.prefix(1000).map(setting) {
                let name = setting.name
                // Types 11 and 12 are where a group of settings starts and ends.
                guard !name.isEmpty, setting.type != "11", setting.type != "12" else { continue }
                if setting.isAnimated {
                    settings[name] = "animated"
                    marks["\(name) keyframes"] = setting.keyframes
                } else if let start = setting.start {
                    if let text = Self.readable(start, type: setting.type, name: name, frame) { settings[name] = text } else { marks[name] = Readers.mark(start) }
                } else if let data = setting.data { marks[name == "Source Text" ? "Text" : name] = data }
            }
            let name = [effect.layer, effect.name, effect.match].compactMap(\.self).first { !$0.isEmpty }
            info.add(.init(
                id: "\(parent)/effect \(effect.id ?? "at \(index)")", kind: effect.match.flatMap { kinds[$0] } ?? (effect.type == "VideoClipComponent" ? "picture" : "effect"), name: Readers.line(name ?? "Effect"), parent: parent,
                facts: effect.isOff ? [.init("Turned off", "yes")] : [], settings: settings, marks: marks
            ))
        }
    }

    /// The value in "time,value,…", where points are "x,y" or "x:y" as shares
    /// of the frame.
    private static func readable(_ text: String, type: String?, name: String, _ frame: (Int, Int)) -> String? {
        let fields = text.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false).dropFirst()
        guard let first = fields.first else { return nil }
        switch type {
        case "4": return first == "true" ? "on" : "off"
        case "5": return UInt64(first).map { Readers.color(Double($0 >> 32 & 0xffff) / 65280, Double($0 >> 16 & 0xffff) / 65280, Double($0 & 0xffff) / 65280) }
        case "6":
            let pair = (first.contains(":") ? first.split(separator: ":") : Array(fields.prefix(2))).compactMap { Double($0) }
            guard pair.count == 2 else { return nil }
            // As Premiere shows it. Other points count from sizes that aren't known here.
            if name == "Position", frame.0 > 0 { return "\(Readers.number(pair[0] * Double(frame.0), 1)), \(Readers.number(pair[1] * Double(frame.1), 1))" }
            return "\(Readers.number(pair[0] * 100, 1))%, \(Readers.number(pair[1] * 100, 1))%"
        case "2", "8": return Double(first).map { Readers.number($0) }
        case "3": return Double(first).map { "\(Readers.number($0))°" }
        default: return nil
        }
    }
}
