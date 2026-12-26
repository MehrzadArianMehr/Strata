import Foundation

/// Ableton Live sets: gzip around XML.
struct Ableton {
    /// Large parts that matter only as "changed or not".
    private static let folded: Set<String> = ["Notes", "Automation", "ProcessorState", "ControllerState", "Buffer", "StepSequencer", "WarpMarkers"]
    /// Views, links between parameters and the like.
    private static let skipped: Set<String> = [
        "AutomationTarget", "ModulationTarget", "MidiControllerRange", "MidiCCOnOffThresholds", "LockedScripts", "ParametersListWrapper", "LastPresetRef",
        "SourceContext", "FreezeSequencer", "ViewStates", "SequencerNavigator", "Onsets", "ExpressionLanes", "ContentLanes", "ClipEnvelopeChooserViewState",
        "ScrollerTimePreserver", "TimeSelection", "GroovePool", "PushData", "AraArchives", "DetailClipKeyMidis",
    ]

    static func read(_ source: Source) throws -> Reading {
        var set = Ableton(source: source)
        return try set.read()
    }

    private let source: Source
    private var info = ProjectInfo()

    private init(source: Source) { self.source = source }

    private mutating func read() throws -> Reading {
        let root = try source.xml(skipping: Self.skipped, folding: Self.folded)
        guard root.name == "Ableton", let set = root.first("LiveSet") else { throw ReadError.damaged("not a Live set") }
        info.savedBy = root["Creator"]
        info.unit = .beats

        // Live 12 renamed the master track.
        let main = set.first("MainTrack") ?? set.first("MasterTrack")
        let mixer = main?.at("DeviceChain/Mixer")
        // Before Live 10 the tempo sat elsewhere in the same track.
        if let tempo = mixer?.at("Tempo") ?? main?.descendants("Tempo").first { info.fact("Tempo", (tempo.value("Manual") ?? tempo.value("ArrangerAutomation/Events/FloatEvent")).flatMap(Double.init).map(Readers.tempo)) }
        info.fact("Time signature", (mixer?.at("TimeSignature/Manual")?["Value"]).flatMap(Int.init).flatMap(Self.signature))
        let tracks = set.first("Tracks")?.children ?? []
        let players = tracks.filter { $0.name != "ReturnTrack" && $0.name != "GroupTrack" }.count
        info.fact("Tracks", String(players))
        let scenes = (set.first("Scenes") ?? set.first("SceneNames"))?.children ?? []
        info.fact("Scenes", scenes.isEmpty ? nil : String(scenes.count))
        info.marks = ["Scene names": Readers.mark(scenes.map { $0.value("Name") ?? $0["Value"] ?? "" }.filter { !$0.isEmpty }.joined(separator: "\n"))]
        info.fact("Notes", set.value("Annotation"))

        for (index, track) in tracks.enumerated() { add(track, index) }
        if let main { add(main, 0, isMain: true) }
        for locator in set.at("Locators/Locators")?.children ?? [] {
            let time = locator.value("Time").flatMap(Double.init) ?? 0
            info.add(.init(id: "locator/\(locator["Id"] ?? "")", kind: "locator", name: locator.value("Name") ?? "Locator", facts: [.init("Position", "beat \(Readers.number(time))")]))
        }
        return Reading(info: info)
    }

    /// Live packs numerator and denominator into one number.
    private static func signature(_ value: Int) -> String? {
        guard value >= 0, value / 99 < 8 else { return nil }
        return "\(value % 99 + 1)/\(1 << (value / 99))"
    }

    private mutating func add(_ track: XMLNode, _ index: Int, isMain: Bool = false) {
        let kinds = ["MidiTrack": "MIDI track", "AudioTrack": "audio track", "ReturnTrack": "return track", "GroupTrack": "group track"]
        let id = isMain ? "main" : track["Id"] ?? "track \(index)"
        let name = [track.value("Name/EffectiveName"), track.value("Name/UserName"), track.at("Name")?["Value"]].compactMap(\.self).first { !$0.isEmpty }
        let group = track.value("TrackGroupId").flatMap { $0 == "-1" ? nil : $0 }
        let chain = track.first("DeviceChain"), mixer = chain?.first("Mixer")
        var facts = Readers.mixer(gain: mixer?.value("Volume/Manual").flatMap(Double.init), pan: mixer?.value("Pan/Manual").flatMap(Double.init), isMuted: !isMain && mixer?.value("Speaker/Manual") == "false")
        var marks: [String: String] = [:]
        if track.value("Freeze") == "true" { facts.append(.init("Frozen", "yes")) }
        for (index, send) in (mixer?.first("Sends")?.children ?? []).enumerated() {
            if let amount = send.value("Send/Manual").flatMap(Double.init), amount > 0.0004 { facts.append(.init("Send \(Self.letter(index))", Readers.decibels(amount))) }
        }
        // One event only holds a value. The main track always has two such.
        let envelopes = (track.at("AutomationEnvelopes/Envelopes")?.children ?? []).filter { ($0.first("Automation")?.folded?.occurrences(of: "Event Id=") ?? 0) > 1 }
        if !envelopes.isEmpty {
            facts.append(.init("Automated", Readers.count(envelopes.count, "control")))
            marks["Automation"] = Readers.mark(envelopes.map { "\($0.value("EnvelopeTarget/PointeeId") ?? "")=\($0.first("Automation")?.folded.map(Readers.mark) ?? "")" }.sorted().joined(separator: ","))
        }
        let takes = (track.at("TakeLanes/TakeLanes")?.children ?? []).flatMap { $0.at("ClipAutomation/Events")?.children ?? [] }
        takes.forEach { addMedia($0) }
        if !takes.isEmpty { marks["Takes"] = Readers.mark(takes.map { "\($0["Time"] ?? "") \($0.value("CurrentEnd") ?? "") \($0.first("Notes")?.folded.map(Readers.mark) ?? "")" }.joined(separator: ",")) }
        var settings: [String: String] = [:]
        for (name, path) in [("Audio from", "AudioInputRouting"), ("MIDI from", "MidiInputRouting"), ("Audio to", "AudioOutputRouting"), ("MIDI to", "MidiOutputRouting")] {
            guard let routing = chain?.first(path) else { continue }
            settings[name] = ["UpperDisplayString", "LowerDisplayString"].compactMap(routing.value).filter { !$0.isEmpty }.joined(separator: " ")
        }
        settings["Delay"] = track.value("TrackDelay/Value").map(Self.readable)
        info.add(.init(id: id, kind: isMain ? "main track" : kinds[track.name] ?? "track", name: isMain ? "Main" : name ?? "Track \(index + 1)", parent: group, facts: facts, settings: settings, marks: marks))
        guard let chain else { return }

        // Live 8 kept devices one level higher.
        for device in (chain.at("DeviceChain/Devices") ?? chain.first("Devices"))?.children ?? [] { add(device: device, parent: id) }

        let sequencer = chain.first("MainSequencer")
        let arranged = sequencer?.at("Sample/ArrangerAutomation/Events") ?? sequencer?.at("ClipTimeable/ArrangerAutomation/Events")
        for clip in arranged?.children ?? [] where clip.name.hasSuffix("Clip") {
            let start = clip.value("CurrentStart").flatMap(Double.init) ?? clip["Time"].flatMap(Double.init) ?? 0
            let end = clip.value("CurrentEnd").flatMap(Double.init) ?? start
            add(clip, id: "\(id)/clip \(clip["Id"] ?? "")", kind: "clip", parent: id, span: .init(start, max(start, end)))
        }
        for (row, slot) in (sequencer?.first("ClipSlotList")?.children ?? []).enumerated() {
            for clip in slot.at("ClipSlot/Value")?.children ?? [] { add(clip, id: "\(id)/slot \(slot["Id"] ?? String(row))", kind: "session clip", parent: id, span: nil) }
        }
    }

    private mutating func add(_ clip: XMLNode, id: String, kind: String, parent: String, span: ProjectInfo.Span?) {
        addMedia(clip)
        var facts: [ProjectInfo.Fact] = [], settings: [String: String] = [:], marks: [String: String] = [:]
        let sample = clip.at("SampleRef/FileRef").flatMap(Self.path).map { ($0 as NSString).lastPathComponent }
        if let sample { facts.append(.init("Sample", sample)) }
        if let notes = clip.first("Notes")?.folded {
            facts.append(.init("Notes", String(notes.occurrences(of: "<MidiNoteEvent "))))
            marks["Notes"] = Readers.mark(notes)
        }
        if clip.value("Disabled") == "true" { facts.append(.init("Muted", "yes")) }
        let envelopes = clip.at("Envelopes/Envelopes")?.children ?? []
        marks["Automation"] = Readers.mark(envelopes.compactMap { $0.first("Automation")?.folded.map(Readers.mark) }.joined(separator: ","))
        if let warp = clip.first("WarpMarkers")?.folded { marks["Warping"] = Readers.mark(warp) }
        for (name, path) in [("Loop start", "Loop/LoopStart"), ("Loop end", "Loop/LoopEnd"), ("Loop", "Loop/LoopOn"), ("Transpose", "PitchCoarse"), ("Detune", "PitchFine"),
                             ("Gain", "SampleVolume"), ("Warp", "IsWarped"), ("Warp mode", "WarpMode"), ("Fade in", "Fades/FadeInLength"), ("Fade out", "Fades/FadeOutLength")] {
            if let value = clip.value(path) { settings[name] = Self.readable(value) }
        }
        let name = clip.value("Name").flatMap { $0.isEmpty ? nil : $0 } ?? sample.map { ($0 as NSString).deletingPathExtension } ?? (clip.name == "MidiClip" ? "MIDI clip" : "Clip")
        info.add(.init(id: id, kind: kind, name: name, parent: parent, facts: facts, span: span, settings: settings, marks: marks))
    }

    /// `place` is where the device sits: a track, or a chain of a rack.
    /// Chains of one rack number their devices alike.
    private mutating func add(device: XMLNode, parent: String, place: String? = nil) {
        let id = "\(place ?? parent)/device \(device["Id"] ?? "")"
        var settings: [String: String] = [:], marks: [String: String] = [:], chains: [XMLNode] = [], state = ""
        collect(device, "", depth: 0, &settings, &chains, &state)
        if !state.isEmpty { marks["Plug-in settings"] = Readers.mark(state) }
        let plugin = device.first("PluginDesc")?.children.first
        let isPlugin = device.name.contains("Plugin")
        // A Max device is known by its patch.
        let patch = device.at("PatchSlot/Value")?.children.first?.first("FileRef").flatMap(Self.path).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        let type = isPlugin ? plugin?.value("PlugName") ?? plugin?.value("Name") ?? "Plug-in" : patch ?? Self.names[device.name] ?? Self.words(device.name)
        let own = device.value("UserName").flatMap { $0.isEmpty || $0 == type ? nil : $0 }
        var facts = own.map { _ in [ProjectInfo.Fact("Type", type)] } ?? []
        if let format = plugin.flatMap({ ["VstPluginInfo": "VST", "Vst3PluginInfo": "VST3", "AuPluginInfo": "Audio Unit"][$0.name] }) { facts.append(.init("Format", format)) }
        if device.value("On/Manual") == "false" { facts.append(.init("Turned off", "yes")) }
        settings["On"] = nil
        for (index, chain) in chains.enumerated() {
            guard let mixer = chain.first("MixerDevice"), settings.count < 400 else { continue }
            // Live names a chain after its devices until someone else does.
            let name = [chain.value("Name/UserName"), chain.value("Name/EffectiveName")].compactMap(\.self).first { !$0.isEmpty && !$0.contains(" | ") } ?? "Chain \(index + 1)"
            settings["\(name) volume"] = mixer.value("Volume/Manual").flatMap(Double.init).map(Readers.decibels)
            settings["\(name) pan"] = mixer.value("Panorama/Manual").flatMap(Double.init).map(Readers.pan)
            settings["\(name) on"] = mixer.value("Speaker/Manual").map(Self.readable)
        }
        info.add(.init(id: id, kind: isPlugin ? "plug-in" : "device", name: own ?? type, parent: parent, facts: facts, settings: settings, marks: marks))
        for chain in chains {
            for inner in chain.first("DeviceChain")?.children ?? [] { for device in inner.first("Devices")?.children ?? [] { add(device: device, parent: id, place: "\(id)/\(chain["Id"] ?? "")") } }
        }
    }

    /// Everything that can be turned or switched has a `Manual` value.
    private mutating func collect(_ node: XMLNode, _ path: String, depth: Int, _ settings: inout [String: String], _ chains: inout [XMLNode], _ state: inout String) {
        for child in node.children {
            switch child.name {
            case "Branches": chains += child.children
            case "ParameterList": add(parameters: child.first("ParameterList") ?? child, to: &settings)
            case "Buffer", "ProcessorState", "ControllerState": if let inside = child.folded { state += Readers.mark(inside) + "," }
            case "SampleRef": addMedia(node)
            case "ViewData", "Pointee", "MixerDevice", "ReturnBranches": break
            default:
                let name = path.isEmpty ? child.name : "\(path) \(child.name)"
                if let value = child.value("Manual") { if settings.count < 400 { settings[Self.words(name)] = Self.readable(value) } } else if !child.children.isEmpty, depth < 12 {
                    collect(child, name, depth: depth + 1, &settings, &chains, &state)
                }
            }
        }
    }

    /// Plug-ins and Max devices name their controls themselves.
    private func add(parameters: XMLNode, to settings: inout [String: String]) {
        for parameter in parameters.children where settings.count < 400 {
            guard let name = parameter.value("ParameterName") ?? parameter.value("Name"), !name.isEmpty,
                  let value = parameter.value("ParameterValue/Manual") ?? parameter.value("Timeable/Manual") else { continue }
            let choices = parameter.first("Names")?.children ?? []
            let choice = Int(value).flatMap { choices.indices.contains($0) ? choices[$0].value("Name") : nil }
            settings[name] = choice ?? Self.readable(value)
        }
    }

    private static func readable(_ value: String) -> String {
        switch value {
        case "true": "on"
        case "false": "off"
        default: Double(value).map { Readers.number($0, abs($0) < 1 ? 4 : 2) } ?? value
        }
    }

    /// "Bands.0 ParameterA Freq" becomes "Bands 1 A Freq".
    private static func words(_ name: String) -> String {
        var result = "", last: Character = " "
        for part in name.replacingOccurrences(of: "Parameter", with: "").split(separator: " ") {
            let pieces = part.split(separator: ".")
            for piece in pieces {
                if !result.isEmpty { result += " " }
                last = " "
                if pieces.count > 1, let number = Int(piece) { result += String(number + 1); continue }
                for letter in piece {
                    if letter == "_" { result += " " } else {
                        if letter.isUppercase, last.isLowercase || last.isNumber { result += " " }
                        result.append(letter)
                    }
                    last = letter
                }
            }
        }
        return result
    }

    private static func letter(_ index: Int) -> String { index < 26 ? String(UnicodeScalar(UInt8(65 + index))) : String(index + 1) }

    private mutating func addMedia(_ node: XMLNode) {
        for reference in node.all("SampleRef") {
            // What comes with Live or a pack is Live's to look after.
            guard let file = reference.first("FileRef"), file.value("LivePackId")?.isEmpty != false else { continue }
            if let path = source.locate([file.value("Path"), file.value("RelativePath"), Self.path(file)]), !path.contains(".app/Contents/") { info.media.append(path) }
        }
    }

    /// Live 11 and later write the path as one value. Before that it was a
    /// list of folders.
    private static func path(_ file: XMLNode) -> String? {
        if let path = file.value("Path"), !path.isEmpty { return path }
        if let path = file.value("RelativePath"), !path.isEmpty { return path }
        guard let name = file.value("Name"), !name.isEmpty else { return nil }
        let folders = file.at("RelativePath")?.children.map { $0["Dir"] ?? "" } ?? []
        return (folders.map { $0.isEmpty ? ".." : $0 } + [name]).joined(separator: "/")
    }

    private static let names = [
        "InstrumentGroupDevice": "Instrument Rack", "AudioEffectGroupDevice": "Audio Effect Rack", "MidiEffectGroupDevice": "MIDI Effect Rack", "DrumGroupDevice": "Drum Rack",
        "Eq8": "EQ Eight", "AutoFilter2": "Auto Filter", "FilterEQ3": "EQ Three", "ChannelEq": "Channel EQ", "Compressor2": "Compressor", "GlueCompressor": "Glue Compressor", "MultibandDynamics": "Multiband Dynamics",
        "StereoGain": "Utility", "OriginalSimpler": "Simpler", "MultiSampler": "Sampler", "InstrumentVector": "Wavetable", "InstrumentMeld": "Meld", "UltraAnalog": "Analog",
        "LoungeLizard": "Electric", "StringStudio": "Tension", "InstrumentImpulse": "Impulse", "Chorus2": "Chorus-Ensemble", "PhaserNew": "Phaser-Flanger", "FrequencyShifter": "Frequency Shifter",
        "Tube": "Dynamic Tube", "Vinyl": "Vinyl Distortion", "Redux2": "Redux", "Hybrid": "Hybrid Reverb", "Transmute": "Spectral Resonator", "Spectral": "Spectral Time", "Resonator": "Resonators",
        "CrossDelay": "Filter Delay", "DrumBuss": "Drum Buss", "SpectrumAnalyzer": "Spectrum", "ProxyAudioEffectDevice": "External Audio Effect", "ProxyInstrumentDevice": "External Instrument",
        "MidiArpeggiator": "Arpeggiator", "MidiChord": "Chord", "MidiNoteLength": "Note Length", "MidiPitcher": "Pitch", "MidiRandom": "Random", "MidiScale": "Scale", "MidiVelocity": "Velocity",
        "MxDeviceInstrument": "Max Instrument", "MxDeviceAudioEffect": "Max Audio Effect", "MxDeviceMidiEffect": "Max MIDI Effect",
    ]
}
