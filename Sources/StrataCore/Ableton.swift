import Foundation

public struct Arrangement: Codable, Equatable, Sendable {
    public struct Clip: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public var name: String
        public var start: Double?
        public var end: Double?
    }

    public struct Track: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public var name: String
        public var devices: [String] = []
        public var clips = 0
        /// Optional so existing snapshots remain readable.
        public var arrangementClips: [Clip]?
    }

    public var tempo: Double?
    public var tracks: [Track] = []

    public func changes(from previous: Self?) -> [String] {
        guard let previous else { return ["Initial Ableton snapshot"] }
        var changes: [String] = []
        if tempo != previous.tempo, let tempo {
            let now = tempo.formatted(.number.precision(.fractionLength(0...2)))
            let before = previous.tempo?.formatted(.number.precision(.fractionLength(0...2))) ?? "unknown"
            changes.append("Tempo: \(before) → \(now) BPM")
        }
        let old = Dictionary(previous.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let currentIDs = Set(tracks.map(\.id))
        for track in previous.tracks where !currentIDs.contains(track.id) {
            changes.append("Removed track \(track.name)")
        }
        for track in tracks {
            guard let earlier = old[track.id] else {
                changes.append("Added track \(track.name)")
                continue
            }
            if earlier.name != track.name { changes.append("Renamed \(earlier.name) → \(track.name)") }
            if earlier.clips != track.clips { changes.append("\(track.name): \(earlier.clips) → \(track.clips) clips") }
            if earlier.devices != track.devices { changes.append("\(track.name): device chain changed") }
            if let before = earlier.arrangementClips, let after = track.arrangementClips {
                let clips = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let edited = after.filter { clip in clips[clip.id].map { $0 != clip } ?? false }
                if !edited.isEmpty {
                    let names = edited.prefix(3).map(\.name).joined(separator: ", ")
                    let extra = edited.count > 3 ? " and \(edited.count - 3) more" : ""
                    changes.append("\(track.name): edited \(names)\(extra)")
                }
            }
        }
        let surviving = tracks.filter { old[$0.id] != nil }.map(\.id)
        if previous.tracks.filter({ currentIDs.contains($0.id) }).map(\.id) != surviving {
            changes.append("Reordered tracks")
        }
        return changes.isEmpty ? ["File changed; the tracked arrangement is unchanged"] : changes
    }
}

enum StrataError: LocalizedError {
    case invalidSet
    case unsupportedProject
    case unsafePath
    case invalidObject
    case changedDuringRestore
    case database(String)

    var errorDescription: String? {
        switch self {
        case .invalidSet: "The Ableton set could not be read as a complete document."
        case .unsupportedProject: "Choose a local project folder."
        case .unsafePath: "The selected path is outside the project or is a symbolic link."
        case .invalidObject: "The snapshot object is missing or does not match its checksum."
        case .changedDuringRestore: "The set changed during restore. Close it in Ableton and try again."
        case let .database(message): "Snapshot database: \(message)"
        }
    }
}

public enum Ableton {
    public static func parse(_ file: URL) throws -> Arrangement {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let header = try input.read(upToCount: 2)
        let xml: Data
        if header == Data([0x1f, 0x8b]) {
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            unzip.arguments = ["-dc", file.path]
            unzip.standardInput = FileHandle.nullDevice
            unzip.standardError = FileHandle.nullDevice
            let pipe = Pipe()
            unzip.standardOutput = pipe
            try unzip.run()
            do {
                xml = try boundedRead(pipe.fileHandleForReading)
            } catch {
                if unzip.isRunning { unzip.terminate() }
                unzip.waitUntilExit()
                throw error
            }
            unzip.waitUntilExit()
            guard unzip.terminationStatus == 0 else { throw StrataError.invalidSet }
        } else {
            try input.seek(toOffset: 0)
            xml = try boundedRead(input)
        }

        let delegate = LiveXML()
        let parser = XMLParser(data: xml)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), delegate.sawLiveSet else { throw StrataError.invalidSet }
        return delegate.arrangement
    }

    private static func boundedRead(_ file: FileHandle) throws -> Data {
        var result = Data()
        while let block = try file.read(upToCount: 1 << 20), !block.isEmpty {
            guard result.count + block.count <= 64 << 20 else { throw StrataError.invalidSet }
            result.append(block)
        }
        return result
    }
}

private final class LiveXML: NSObject, XMLParserDelegate {
    var arrangement = Arrangement()
    var sawLiveSet = false
    private var stack: [String] = []
    private var track: Arrangement.Track?
    private var trackDepth = 0
    private var clip: Arrangement.Clip?
    private var clipDepth = 0
    private let trackTypes: Set<String> = ["AudioTrack", "MidiTrack", "GroupTrack", "ReturnTrack"]

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        let parent = stack.last
        stack.append(name)
        if name == "LiveSet", parent == "Ableton" { sawLiveSet = true }
        if parent == "Tracks", trackTypes.contains(name) {
            let id = attributes["Id"] ?? "index-\(arrangement.tracks.count)"
            track = .init(id: "\(name):\(id)", name: "\(name) \(arrangement.tracks.count + 1)")
            track?.arrangementClips = []
            trackDepth = stack.count
        }
        if name == "Manual", parent == "Tempo", track == nil, let value = attributes["Value"] {
            arrangement.tempo = Double(value)
        }
        guard track != nil else { return }
        if ["EffectiveName", "UserName"].contains(name), parent == "Name",
           stack.count == trackDepth + 2, let value = attributes["Value"], !value.isEmpty {
            track?.name = value
        }
        if name == "AudioClip" || name == "MidiClip" {
            track?.clips += 1
            // Session slots can have clip-local timing. Only draw clips
            // found under the Arrangement event lists on the beat axis.
            if clip == nil, parent == "Events",
               stack.contains("ArrangerAutomation") || stack.contains("ClipTimeable"),
               !stack.contains("ClipSlot") {
                let index = track?.arrangementClips?.count ?? 0
                let id = attributes["Id"] ?? "index-\(index)"
                clip = .init(id: "\(name):\(id)", name: "Clip \(index + 1)", start: beat(attributes["Time"]))
                clipDepth = stack.count
            }
        }
        if clip != nil, stack.count == clipDepth + 1 {
            let value = attributes["Value"]
            switch name {
            case "Name": if let value, !value.isEmpty { clip?.name = value }
            case "CurrentStart": if let value = beat(value) { clip?.start = value }
            case "CurrentEnd": clip?.end = beat(value)
            default: break
            }
        }
        if parent == "Devices" { track?.devices.append(name) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        if stack.count == clipDepth, var clip {
            if let start = clip.start, let end = clip.end, end <= start { clip.end = nil }
            track?.arrangementClips?.append(clip)
            self.clip = nil
        }
        if stack.count == trackDepth, let track {
            arrangement.tracks.append(track)
            self.track = nil
        }
        _ = stack.popLast()
    }

    private func beat(_ value: String?) -> Double? {
        guard let value, let beat = Double(value), abs(beat) <= 1_000_000_000 else { return nil }
        return beat
    }
}
