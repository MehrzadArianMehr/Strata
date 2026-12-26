import Foundation

/// Cubase and Nuendo projects: numbered chunks around a stream of objects,
/// all big-endian. Fields have no names or lengths, so this looks for the
/// objects it knows and leaves out everything else.
struct Cubase {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        // The larger kind has 64-bit sizes.
        let isWide = bytes.starts(with: "RIF2"), start = isWide ? 16 : 12
        guard isWide || bytes.starts(with: "RIFF"), try bytes.text(start - 4, 4) == "NUND" else { throw ReadError.damaged("not a Cubase project") }
        guard try (isWide ? bytes.be64(4) : bytes.be32(4)) <= bytes.count - start else { throw ReadError.truncated }
        var project = Cubase(width: isWide ? 8 : 4), place = start, archive = ""
        while place + 4 + project.width <= bytes.count {
            let tag = try bytes.text(place, 4), size = try project.word(bytes, place + 4)
            let body = try bytes.slice(place + 4 + project.width, size)
            if tag == "ROOT", let length = try? body.be32(0), length < 256 { archive = (try? body.cString(4, limit: length)) ?? "" }
            if tag == "ARCH" { project.read(body, archive) }
            place += 4 + project.width + size
        }
        return Reading(info: project.finish())
    }

    private struct Object { let name: String, body: Bytes, isParent: Bool }
    private struct Clip { let track: String, name: String, kind: String, start: Double, length: Double, frames: Double?, isMuted: Bool }

    private let width: Int
    private var info = ProjectInfo(), counter = Counter(), clips: [Clip] = [], tempo: Double?, signature: String?, rate: Double?

    private init(width: Int) { self.width = width }

    private func word(_ bytes: Bytes, _ offset: Int) throws -> Int { try width == 8 ? bytes.be64(offset) : bytes.be32(offset) }

    private mutating func read(_ body: Bytes, _ archive: String) {
        if archive == "Version" { readVersion(body) }
        if archive.hasPrefix("Arrangement") { readTracks(body, body, depth: 0) }
        if archive == "Metadata", let place = body.find("AudioSampleRate"), let value = try? body.double(place + 16, big: true), (8000...768_000).contains(value) { rate = value }
    }

    private mutating func readVersion(_ body: Bytes) {
        guard let place = body.find("Version "), let version = try? body.cString(place, limit: 40) else { return }
        info.savedBy = "\(body.find("Nuendo") == nil ? "Cubase" : "Nuendo") \(version.dropFirst(8))"
    }

    // MARK: - Objects

    /// The object at `place`, and where it ends.
    private func object(_ body: Bytes, _ place: Int, in archive: Bytes) -> (Object, end: Int)? {
        guard let first = try? body.u8(place), first >= 0x80, let head = try? body.slice(place, width).buffer else { return nil }
        var name: String?, next = place + width
        let isNew = head.allSatisfy { $0 == 0xff }, isParent = head.dropLast().allSatisfy { $0 == 0xff } && head.last == 0xfe
        if isNew || isParent {
            guard let found = className(body, next) else { return nil }
            name = found.0
            next = found.end + 2
            if isParent { return next <= body.count ? (Object(name: found.0, body: body, isParent: true), next) : nil }
        } else {
            // The class was written before. The rest says where.
            var offset = first & 0x7f
            for byte in head.dropFirst() { offset = offset << 8 | Int(byte) }
            name = (className(archive, offset) ?? className(archive, offset &+ width))?.0
        }
        guard let name, let size = try? word(body, next), let inside = try? body.slice(next + width, size) else { return nil }
        return (Object(name: name, body: inside, isParent: false), next + width + size)
    }

    private func className(_ bytes: Bytes, _ place: Int) -> (String, end: Int)? {
        guard let length = try? bytes.be32(place), length > 2, length < 80, let text = try? bytes.slice(place + 4, length).buffer, text.last == 0,
              text.dropLast().allSatisfy({ $0 > 32 && $0 < 127 }) else { return nil }
        return (String(decoding: text.dropLast(), as: UTF8.self), place + 4 + length)
    }

    /// The objects directly inside, found by trying every byte.
    private func objects(in body: Bytes, of archive: Bytes, limit: Int = .max) -> [Object] {
        var found: [Object] = [], place = 0
        let stop = min(body.count, limit)
        while place + width * 2 < stop {
            if body.buffer[place] >= 0x80, let (object, end) = object(body, place, in: archive) {
                if !object.isParent { found.append(object) }
                place = max(end, place + 1)
            } else { place += 1 }
        }
        return found
    }

    private static func text(_ body: Bytes, _ place: Int) -> String? {
        guard let length = try? body.be32(place), length > 0, length < 4096, let data = try? body.slice(place + 4, length) else { return nil }
        let text = String(decoding: data.buffer.prefix { $0 != 0 }, as: UTF8.self)
        return text.isEmpty || text.unicodeScalars.contains { $0.value < 32 || $0.value == 0xfffd } ? nil : text
    }

    // MARK: - Tracks

    private static let kinds = ["MInstrumentTrackEvent": "instrument track", "MMidiTrackEvent": "MIDI track", "MDrumTrackEvent": "drum track", "MAudioTrackEvent": "audio track", "MMarkerTrackEvent": "marker track", "MFolderTrack": "folder track"]
    /// Mixer and plug-in state: most of the file, and nothing to find in it.
    private static let closed: Set<String> = ["MInstrumentTrack", "MMidiTrack", "MAudioTrack", "MMidiPart", "PAudioClip"]

    private mutating func readTracks(_ body: Bytes, _ archive: Bytes, depth: Int, parent: String? = nil) {
        guard depth < 24 else { return }
        for object in objects(in: body, of: archive) {
            if object.name == "MTempoTrackEvent" { readTempo(object.body) }
            if object.name == "MSignatureTrackEvent", let top = try? object.body.be16(8), let bottom = try? object.body.be16(10), top > 0, [1, 2, 4, 8, 16, 32].contains(bottom) { signature = signature ?? "\(top)/\(bottom)" }
            var parent = parent
            if let kind = Self.kinds[object.name] {
                let node = objects(in: object.body, of: archive).first { $0.name == "MListNode" }
                let name = node.flatMap { Self.text($0.body, 0) } ?? "Track"
                // No lasting IDs are known. Track names say the most.
                let id = counter.id("\(kind)/\(name)")
                info.add(.init(id: id, kind: kind, name: name, parent: parent))
                parent = id
            }
            if let track = parent { addClip(object, archive, track: track) }
            if !Self.closed.contains(object.name) { readTracks(object.body, archive, depth: depth + 1, parent: parent) }
        }
    }

    private mutating func addClip(_ object: Object, _ archive: Bytes, track: String) {
        guard object.name == "MMidiPartEvent" || object.name == "MAudioEvent", let flags = try? object.body.be16(0), let start = try? object.body.double(2, big: true), let length = try? object.body.double(10, big: true),
              start.isFinite, length.isFinite, start >= 0, length >= 0, start < 1e12, length < 1e15 else { return }
        let isNotes = object.name == "MMidiPartEvent"
        let inner = objects(in: object.body, of: archive).first { $0.name == (isNotes ? "MMidiPart" : "PAudioClip") }
        clips.append(Clip(track: track, name: inner.flatMap { Self.text($0.body, 0) } ?? (isNotes ? "MIDI part" : "Audio"), kind: isNotes ? "part" : "audio event", start: start / 480, length: length / 480, frames: isNotes ? nil : length, isMuted: flags & 2 != 0))
    }

    private mutating func readTempo(_ body: Bytes) {
        guard tempo == nil, let count = try? body.be32(0), count > 0, count < 100_000, let beat: Float = try? body.float(4, big: true), beat > 0.05, beat < 12 else { return }
        tempo = Double(60 / beat)
        if count > 1 { info.fact("Tempo changes", String(count - 1)) }
    }

    private mutating func finish() -> ProjectInfo {
        info.unit = .beats
        info.facts = [("Tempo", tempo.map(Readers.tempo)), ("Time signature", signature), ("Sample rate", rate.map(Readers.sampleRate))].compactMap { name, value in value.map { .init(name, $0) } } + info.facts
        for clip in clips {
            let span = clip.frames.map { ProjectInfo.Span(at: clip.start, seconds: $0 / (rate ?? 44_100), tempo: tempo ?? 120) } ?? .init(at: clip.start, length: clip.length)
            info.add(.init(id: counter.id("\(clip.track)/\(clip.name)"), kind: clip.kind, name: clip.name, parent: clip.track, facts: Readers.mixer(isMuted: clip.isMuted), span: span))
        }
        return info
    }
}
