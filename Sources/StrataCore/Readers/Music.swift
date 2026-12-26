import Foundation

extension Readers {
    static let music: [String: Reader] = [
        "ableton": Ableton.read,
        "logic": Logic.read,
        "flstudio": FLStudio.read,
        "reaper": Reaper.read,
        "studioone": StudioOne.read,
        "dawproject": DAWproject.read,
        "cubase": Cubase.read,
        "bitwig": Bitwig.read,
        "protools": ProTools.read,
        "reason": Reason.read,
        "audacity": Audacity.read,
        "ardour": MusicXML.ardour,
        "lmms": MusicXML.lmms,
        "renoise": MusicXML.renoise,
        "hydrogen": MusicXML.hydrogen,
        "waveform": MusicXML.waveform,
        "audition": MusicXML.audition,
        "musescore": Scores.museScore,
        "guitarpro": Scores.guitarPro,
        "dorico": Scores.dorico,
        "finale": Scores.finale,
        "sibelius": Scores.sibelius,
        "max": MusicJSON.max,
        "mpc": MusicJSON.mpc,
        "vcvrack": MusicJSON.rack,
    ]

    /// What a mixer channel shows, without what is at its default.
    /// `gain` is linear, `pan` goes from -1 (left) to 1.
    static func mixer(gain: Double? = nil, pan: Double? = nil, isMuted: Bool = false) -> [ProjectInfo.Fact] {
        var facts: [ProjectInfo.Fact] = []
        if let gain, gain.isFinite, abs(gain - 1) > 0.0001 { facts.append(.init("Volume", decibels(gain))) }
        if let pan, pan.isFinite, abs(pan) > 0.004 { facts.append(.init("Pan", Self.pan(pan))) }
        if isMuted { facts.append(.init("Muted", "yes")) }
        return facts
    }

    /// "25L", as most mixers write it.
    static func pan(_ value: Double) -> String { abs(value) < 0.004 ? "center" : "\(number(abs(value) * 50, 0))\(value < 0 ? "L" : "R")" }

    static func sampleRate(_ value: Double) -> String { "\(number(value / 1000, 3)) kHz" }

    /// The last part of a Mac or Windows path.
    static func fileName(_ path: String) -> String { (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent }
}

extension ProjectInfo.Span {
    /// Damaged files hold any number. These always go forward.
    init(at start: Double, length: Double) {
        let start = start.isFinite ? start : 0
        self.init(start, start + (length.isFinite ? max(0, length) : 0))
    }

    /// A recording on a timeline in beats.
    init(at start: Double, seconds: Double, tempo: Double) {
        self.init(at: start, length: seconds * tempo / 60)
        self.seconds = seconds.isFinite ? max(0, seconds) : nil
    }
}

/// Numbers IDs that a format leaves out: the first "clip/Verse" stays that,
/// the second becomes "clip/Verse 2".
struct Counter {
    private var seen: [String: Int] = [:]

    mutating func id(_ base: String) -> String {
        seen[base, default: 0] += 1
        return seen[base] == 1 ? base : "\(base) \(seen[base] ?? 0)"
    }
}
