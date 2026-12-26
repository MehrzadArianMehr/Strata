import Foundation

/// Music apps that write plain XML.
enum MusicXML {
    private static func number(_ text: String?) -> Double? { text.flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }
    private static func filled(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }
    /// A checksum of the attributes of all these elements.
    private static func mark(_ nodes: some Sequence<XMLNode>, without skipped: Set<String> = []) -> String {
        Readers.mark(nodes.map { node in node.attributes.filter { !skipped.contains($0.key) }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") }.joined(separator: "\n"))
    }
    private static func signature(_ top: String?, _ bottom: String?) -> String? {
        guard let top = filled(top), let bottom = filled(bottom) else { return nil }
        return "\(top)/\(bottom)"
    }

    // MARK: - Ardour and Mixbus

    static func ardour(_ source: Source) throws -> Reading {
        let root = try source.xml(skipping: ["Extra", "UndoHistory", "GUIObjectState", "ControlProtocols", "Config", "RouteGroups"])
        guard root.name == "Session" else { throw ReadError.damaged("not an Ardour session") }
        var info = ProjectInfo()
        info.unit = .seconds
        let version = root.first("ProgramVersion")
        info.savedBy = filled(version?["modified-with"]) ?? filled(version?["created-with"])
        let map = root.first("TempoMap"), first = map?.descendants("Tempo").first, rate = number(root["sample-rate"]) ?? 48_000
        let tempo = number(first?["npm"]) ?? number(first?["beats-per-minute"]) ?? 120, clock = number(map?["superclocks-per-second"]) ?? 282_240_000
        if first != nil { info.fact("Tempo", Readers.tempo(tempo)) }
        let meter = map?.descendants("Meter").first
        info.fact("Time signature", signature(meter?["divisions-per-bar"], meter?["note-value"] ?? meter?["note-type"]))
        info.fact("Sample rate", Readers.sampleRate(rate))
        info.marks = ["Tempo map": mark((map?.descendants("Tempo") ?? []).dropFirst() + (map?.descendants("Meter") ?? []).dropFirst())]

        /// "a5080320000@a0" is a length and where it starts, in clock ticks.
        /// "b" stands for beats, nothing for samples.
        func seconds(_ text: String?) -> Double {
            guard let text = text?.prefix(while: { $0 != "@" }), let value = number(String(text.drop { $0 == "a" || $0 == "b" })) else { return 0 }
            if text.hasPrefix("a") { return clock > 0 ? value / clock : 0 }
            return text.hasPrefix("b") ? value / 1920 * 60 / max(1, tempo) : value / max(1, rate)
        }

        var tracks: [String: String] = [:]
        for route in root.first("Routes")?.children ?? [] where route.name == "Route" {
            guard let id = route["id"], route["name"] != nil else { continue }
            let list = route["audio-playlist"] ?? route["midi-playlist"]
            if let list { tracks[list] = id }
            let controls = route.descendants("Controllable")
            func control(_ name: String) -> Double? { number(controls.first { $0["name"] == name }?["value"]) }
            let flags = route["flags"] ?? "", isTrack = list != nil || route["mode"] != nil || route.first("Diskstream") != nil
            let kind = flags.contains("MasterOut") ? "main track" : isTrack ? (route["default-type"] == "midi" ? "MIDI track" : "audio track") : "bus"
            info.add(.init(id: id, kind: kind, name: route["name"] ?? "Track", facts: Readers.mixer(gain: control("gaincontrol"), pan: control("pan-azimuth").map { 1 - $0 * 2 }, isMuted: control("mute") == 1)))
            for plugin in route.all("Processor") {
                guard let format = ["lv2": "LV2", "vst3": "VST3", "lxvst": "VST", "windows-vst": "VST", "mac-vst": "VST", "audiounit": "Audio Unit", "ladspa": "LADSPA", "luaproc": "Lua"][plugin["type"] ?? ""] else { continue }
                var settings: [String: String] = [:]
                for port in plugin.descendants("Port") where settings.count < 400 { if let name = port["symbol"] ?? port["number"], let value = port["value"] { settings["Control \(name)"] = number(value).map { Readers.number($0, 4) } ?? value } }
                info.add(.init(id: plugin["id"] ?? "\(id)/\(plugin["name"] ?? "")", kind: "plug-in", name: plugin["name"] ?? "Plug-in", parent: id, facts: [.init("Format", format)] + (plugin["active"] == "0" ? [.init("Turned off", "yes")] : []), settings: settings))
            }
        }
        for list in root.first("Playlists")?.children ?? [] {
            guard let track = (list["id"].flatMap { tracks[$0] }) ?? list["orig-track-id"] ?? list["orig_track_id"] else { continue }
            // Other playlists of a track are takes that aren't heard.
            if let id = list["id"], !tracks.isEmpty, tracks[id] == nil { continue }
            for region in list.all("Region") {
                info.add(.init(id: region["id"] ?? "", kind: "region", name: region["name"] ?? "Region", parent: track, facts: Readers.mixer(gain: number(region["scale-amplitude"]), isMuted: region["muted"] == "1"),
                               span: .init(at: seconds(region["position"] ?? region["length"]?.split(separator: "@").last.map(String.init)), length: seconds(region["length"])), settings: ["Offset": Readers.duration(seconds(region["start"]))]))
            }
        }
        for place in root.first("Locations")?.children ?? [] where place["flags"]?.contains("IsMark") == true {
            info.add(.init(id: place["id"] ?? "", kind: "marker", name: place["name"] ?? "Marker", facts: [.init("Position", Readers.duration(seconds(place["start"])))]))
        }
        for file in root.first("Sources")?.children ?? [] {
            // Recordings have only a name. Their folder is always the same.
            guard let name = filled(file["origin"]) ?? filled(file["name"]), file["type"] == "audio" else { continue }
            if name.hasPrefix("/") { info.media.append(name) } else if let name = filled(file["name"]) { info.media.append("interchange/\(root["name"] ?? source.name)/audiofiles/\(name)") }
        }
        return Reading(info: info)
    }

    // MARK: - LMMS

    static func lmms(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        // The packed kind has the size before the packed text.
        let packed = bytes.count > 6 && !bytes.starts(with: "<")
        let root = try XMLTree.parse(packed ? Inflate.zlib(bytes.from(4)) : bytes.data)
        guard root.name == "lmms-project" || root.name == "multimedia-project", let song = root.first("song") else { throw ReadError.damaged("not an LMMS project") }
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = root["creatorversion"].map { "LMMS \($0)" }
        info.unit = .beats
        let head = root.first("head")
        func setting(_ name: String) -> String? { head?[name] ?? head?.first(name)?["value"] }
        info.fact("Tempo", number(setting("bpm")).map(Readers.tempo))
        info.fact("Time signature", signature(setting("timesig_numerator"), setting("timesig_denominator")))
        if let volume = number(setting("mastervol")), volume != 100 { info.fact("Volume", "\(Readers.number(volume, 0))%") }

        func add(_ list: XMLNode, parent: String?, depth: Int) {
            for track in list.all("track") {
                let type = track["type"] ?? "", name = track["name"] ?? "Track"
                let kind = ["0": "instrument track", "1": "pattern track", "2": "sample track", "3": "event track", "5": "automation track", "6": "automation track"][type] ?? "track"
                // Tracks have no number, so they go by kind and name.
                let id = counter.id("\(parent.map { "\($0)/" } ?? "")\(kind)/\(name)"), player = track.first("instrumenttrack") ?? track.first("sampletrack")
                let instrument = player?.first("instrument"), volume = number(player?["vol"]) ?? 100
                var facts = filled(instrument?["name"]).map { [ProjectInfo.Fact("Instrument", $0)] } ?? []
                if abs(volume - 100) > 0.01 { facts.append(.init("Volume", "\(Readers.number(volume))%")) }
                facts += Readers.mixer(pan: number(player?["pan"]).map { $0 / 100 }, isMuted: track["muted"] == "1")
                let inside = instrument.map { $0.children + $0.children.flatMap(\.children) } ?? []
                info.add(.init(id: id, kind: kind, name: name, parent: parent, facts: facts, marks: inside.isEmpty ? nil : ["Instrument settings": mark(inside)]))
                for effect in player?.first("fxchain")?.all("effect") ?? [] {
                    let own = filled(effect.descendants("attribute").first { $0["name"] == "plugin" }?["value"]) ?? effect["name"] ?? "Effect"
                    info.add(.init(id: counter.id("\(id)/\(own)"), kind: "effect", name: own, parent: id, facts: effect["on"] == "0" ? [.init("Turned off", "yes")] : [], marks: ["Settings": mark(effect.children + effect.children.flatMap(\.children))]))
                }
                for sample in instrument?.descendants("audiofileprocessor") ?? [] { addMedia(sample["src"]) }
                for clip in track.children where ["pattern", "midiclip", "sampletco", "sampleclip", "bbtco", "patternclip", "automationpattern", "automationclip"].contains(clip.name) {
                    let notes = clip.all("note"), isSample = clip.name.hasPrefix("sample")
                    if isSample { addMedia(clip["src"]) }
                    let title = filled(clip["name"]) ?? filled(clip["src"]).map(Readers.fileName) ?? name
                    let start = number(clip["pos"]) ?? 0, length = number(clip["len"]) ?? 0
                    let last = notes.map { (number($0["pos"]) ?? 0) + max(0, number($0["len"]) ?? 0) }.max() ?? 0
                    // Clips in a pattern track's own tracks aren't on the
                    // timeline of the song.
                    info.add(.init(id: counter.id("\(id)/\(title)"), kind: "clip", name: title, parent: id, facts: (notes.isEmpty ? [] : [.init("Notes", String(notes.count))]) + Readers.mixer(isMuted: clip["muted"] == "1"),
                                   span: depth > 0 ? nil : .init(at: start / 48, length: (length > 0 ? length : last) / 48), marks: isSample ? nil : ["Notes": mark(notes + clip.all("time"))]))
                }
                if depth < 4 { for inner in (track.first("bbtrack") ?? track.first("patterntrack"))?.all("trackcontainer") ?? [] { add(inner, parent: id, depth: depth + 1) } }
            }
        }
        func addMedia(_ path: String?) { if let path = filled(path), !path.hasPrefix("factorysample:") { info.media.append(path.replacingOccurrences(of: "local:", with: "")) } }
        for list in song.all("trackcontainer") { add(list, parent: nil, depth: 0) }
        for channel in (song.first("fxmixer") ?? song.first("mixer"))?.children ?? [] {
            let number = channel["num"] ?? ""
            info.add(.init(id: "mixer/\(number)", kind: "mixer channel", name: filled(channel["name"]) ?? "Channel \(number)", facts: Readers.mixer(gain: Self.number(channel["volume"]), isMuted: channel["muted"] == "1")))
            for effect in channel.first("fxchain")?.all("effect") ?? [] {
                let own = filled(effect.descendants("attribute").first { $0["name"] == "plugin" }?["value"]) ?? effect["name"] ?? "Effect"
                info.add(.init(id: counter.id("mixer/\(number)/\(own)"), kind: "effect", name: own, parent: "mixer/\(number)", facts: effect["on"] == "0" ? [.init("Turned off", "yes")] : [], marks: ["Settings": mark(effect.children + effect.children.flatMap(\.children))]))
            }
        }
        return Reading(info: info)
    }

    // MARK: - Renoise

    static func renoise(_ source: Source) throws -> Reading {
        let zip = try ZipFile(source.bytes())
        guard let data = try zip.read("Song.xml") else { throw ReadError.damaged("not a Renoise song") }
        let root = try XMLTree.parse(data, folding: ["PatternTrack", "PatternGroupTrack", "PatternSendTrack", "PatternMasterTrack"]), song = root.first("GlobalSongData")
        guard root.name == "RenoiseSong" else { throw ReadError.damaged("not a Renoise song") }
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = "Renoise"
        info.fact("Tempo", (number(song?.text("BeatsPerMin")) ?? number(song?.text("BeatsPerMinute"))).map(Readers.tempo))
        info.fact("Lines per beat", song?.text("LinesPerBeat"))
        info.fact("Title", song?.text("SongName"))
        info.fact("Artist", song?.text("Artist"))
        let sequence = root.at("PatternSequence/SequenceEntries")?.all("SequenceEntry") ?? root.at("PatternSequence/PatternSequence")?.all("SequenceEntry") ?? []
        info.fact("Length", sequence.isEmpty ? nil : Readers.count(sequence.count, "pattern"))
        info.marks = ["Pattern order": Readers.mark(sequence.map { $0.text("Pattern") ?? "" }.joined(separator: ","))]
        for track in root.first("Tracks")?.children ?? [] {
            let name = track.text("Name") ?? "Track", kinds = ["SequencerMasterTrack": "main track", "SequencerSendTrack": "send track", "SequencerGroupTrack": "group track"]
            let id = counter.id("track/\(name)")
            info.add(.init(id: id, kind: kinds[track.name] ?? "track", name: name))
            for device in track.at("FilterDevices/Devices")?.children ?? [] where !["TrackMixerDevice", "MasterTrackMixerDevice", "SendTrackMixerDevice", "GroupTrackMixerDevice", "SequencerTrackDevice", "SequencerMasterTrackDevice", "SequencerSendTrackDevice", "SequencerGroupTrackDevice"].contains(device.name) {
                let own = device.text("CustomDeviceName") ?? device.text("PluginDisplayName") ?? device.text("PluginIdentifier") ?? device.name.replacingOccurrences(of: "Device", with: "")
                info.add(.init(id: counter.id("\(id)/\(own)"), kind: "device", name: own, parent: id, facts: device.at("IsActive/Value")?.text == "0" ? [.init("Turned off", "yes")] : []))
            }
        }
        // Samples are members of the file, each with its instrument's number.
        let samples = zip.entries.filter { $0.name.hasPrefix("SampleData/") }
        for (index, instrument) in (root.first("Instruments")?.children ?? []).enumerated() {
            let own = samples.filter { $0.name.hasPrefix("SampleData/Instrument\(String(format: "%02d", index)) ") }
            guard let name = instrument.text("Name") ?? (own.isEmpty ? nil : "Instrument \(index)") else { continue }
            info.add(.init(id: "instrument/\(index)", kind: "instrument", name: name, facts: own.isEmpty ? [] : [.init("Samples", String(own.count))], marks: ["Samples": Readers.mark(own.map { "\($0.name) \($0.size) \($0.packed)" }.sorted().joined(separator: "\n"))]))
        }
        for (index, pattern) in (root.at("PatternPool/Patterns")?.children ?? []).enumerated() {
            info.add(.init(id: "pattern/\(index)", kind: "pattern", name: pattern.text("Name") ?? "Pattern \(index)", facts: [.init("Lines", pattern.text("NumberOfLines") ?? "")],
                           marks: ["Notes": Readers.mark((pattern.first("Tracks")?.children ?? []).map { $0.folded.map(Readers.mark) ?? "" }.joined(separator: ","))]))
        }
        return Reading(info: info)
    }

    // MARK: - Hydrogen

    static func hydrogen(_ source: Source) throws -> Reading {
        let root = try source.xml()
        guard root.name == "song" else { throw ReadError.damaged("not a Hydrogen song") }
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = root.text("version").map { "Hydrogen \($0)" }
        info.fact("Tempo", number(root.text("bpm")).map(Readers.tempo))
        info.fact("Title", root.text("name"))
        info.fact("Author", root.text("author"))
        info.marks = ["Pattern order": Readers.mark((root.first("patternSequence")?.descendants("patternID") ?? []).map(\.text).joined(separator: ","))]
        for (index, instrument) in root.descendants("instrument").filter({ $0.first("name") != nil && $0.first("volume") != nil }).enumerated() {
            info.add(.init(id: "instrument/\(instrument.text("id") ?? String(index))", kind: "instrument", name: instrument.text("name") ?? "Instrument", facts: Readers.mixer(gain: number(instrument.text("volume")), pan: number(instrument.text("pan")), isMuted: instrument.text("isMuted") == "true")))
            for layer in instrument.descendants("filename") where layer.text.hasPrefix("/") { info.media.append(layer.text) }
        }
        for pattern in root.first("patternList")?.all("pattern") ?? [] {
            let name = pattern.text("name") ?? "Pattern", notes = pattern.descendants("note")
            info.add(.init(id: counter.id("pattern/\(name)"), kind: "pattern", name: name, facts: [.init("Notes", String(notes.count))], marks: ["Notes": Readers.mark(notes.map { $0.children.map { "\($0.name)=\($0.text)" }.joined(separator: " ") }.joined(separator: "\n"))]))
        }
        return Reading(info: info)
    }

    // MARK: - Tracktion Waveform

    static func waveform(_ source: Source) throws -> Reading {
        let root = try source.xml(skipping: ["TRANSPORT", "MACROPARAMETERS", "MODIFIERS"])
        guard root.name == "EDIT" else { throw ReadError.damaged("not a Waveform edit") }
        var info = ProjectInfo()
        info.savedBy = root["appVersion"]
        info.unit = .seconds
        let tempos = root.first("TEMPOSEQUENCE"), meter = tempos?.first("TIMESIG")
        info.fact("Tempo", number(tempos?.first("TEMPO")?["bpm"]).map(Readers.tempo))
        info.fact("Time signature", signature(meter?["numerator"], meter?["denominator"]))
        info.marks = ["Tempo map": mark((tempos?.all("TEMPO") ?? []).dropFirst() + (tempos?.all("TIMESIG") ?? []).dropFirst())]
        var count = 0
        func addPlugins(_ node: XMLNode, to id: String?) {
            for plugin in node.all("PLUGIN") where !["volume", "level"].contains(plugin["type"] ?? "") {
                info.add(.init(id: plugin["id"] ?? "\(id ?? "")/\(plugin["type"] ?? "")", kind: "plug-in", name: filled(plugin["name"]) ?? plugin["type"]?.capitalized ?? "Plug-in", parent: id, facts: plugin["enabled"] == "0" ? [.init("Turned off", "yes")] : [],
                               marks: ["Plug-in settings": mark([plugin], without: ["windowX", "windowY", "windowLocked", "enabled", "remapOnTempoChange", "quickParamName"]), "Automation": mark(plugin.descendants("POINT"))]))
            }
        }
        func add(_ node: XMLNode, parent: String?, depth: Int) {
            for track in node.children where ["TRACK", "FOLDERTRACK"].contains(track.name) {
                count += 1
                let id = track["id"] ?? "track \(count)", level = track.all("PLUGIN").first { $0["type"] == "volume" }
                info.add(.init(id: id, kind: track.name == "TRACK" ? "track" : "folder track", name: filled(track["name"]) ?? "Track \(count)", parent: parent,
                               facts: Readers.mixer(pan: number(level?["pan"]), isMuted: track["mute"] == "1"), settings: level?["volume"].map { ["Fader": Readers.number(number($0) ?? 0, 3)] }))
                addPlugins(track, to: id)
                var counter = Counter()
                for clip in track.children where clip.name.hasSuffix("CLIP") {
                    let sequence = clip.first("SEQUENCE"), notes = sequence?.all("NOTE") ?? []
                    // A file, or the number of one in the project list.
                    if let file = filled(clip["source"]), file.contains(".") { info.media.append(file) }
                    info.add(.init(id: clip["id"] ?? counter.id("\(id)/\(clip["name"] ?? "")"), kind: "clip", name: filled(clip["name"]) ?? "Clip", parent: id, facts: (notes.isEmpty ? [] : [.init("Notes", String(notes.count))]) + Readers.mixer(isMuted: clip["mute"] == "1"),
                                   span: .init(at: number(clip["start"]) ?? 0, length: number(clip["length"]) ?? 0), settings: clip["offset"].map { ["Offset": Readers.number(number($0) ?? 0, 3)] }, marks: sequence == nil ? nil : ["Notes": mark(notes + (sequence?.all("CONTROL") ?? []))]))
                }
                if depth < 32 { add(track, parent: id, depth: depth + 1) }
            }
        }
        add(root, parent: nil, depth: 0)
        if let main = root.first("MASTERPLUGINS") { addPlugins(main, to: nil) }
        info.facts.append(.init("Tracks", String(count)))
        return Reading(info: info)
    }

    // MARK: - Adobe Audition

    static func audition(_ source: Source) throws -> Reading {
        let root = try source.xml()
        guard root.name == "sesx", let session = root.first("session") else { throw ReadError.damaged("not an Audition session") }
        var info = ProjectInfo()
        let rate = max(1, number(session["sampleRate"]) ?? 48_000)
        info.savedBy = session["appVersion"].map { "Adobe Audition \($0)" }
        info.unit = .seconds
        info.fact("Sample rate", Readers.sampleRate(rate))
        info.fact("Bit depth", session["bitDepth"].map { "\($0)-bit" })
        info.fact("Tempo", number(session.descendants("timeFormatState").first?["beatsPerMinute"]).map(Readers.tempo))
        var files: [String: String] = [:]
        for file in root.at("files")?.children ?? session.first("files")?.children ?? [] {
            guard let path = source.locate([file["absolutePath"], file["relativePath"]]) else { continue }
            info.media.append(path)
            if let id = file["id"] { files[id] = Readers.fileName(path) }
        }
        for track in session.first("tracks")?.children ?? [] {
            guard let id = track["id"].map({ "\(track.name) \($0)" }), let kind = ["audioTrack": "audio track", "busTrack": "bus track", "masterTrack": "main track", "videoTrack": "video track"][track.name] else { continue }
            let mixer = track.first("trackAudioParameters")
            func value(_ component: String) -> Double? { number(mixer?.all("component").first { $0["componentID"] == component }?.descendants("parameter").first?["parameterValue"]) }
            info.add(.init(id: id, kind: kind, name: track.at("trackParameters/name")?.text ?? "Track", facts: Readers.mixer(gain: value("Audition.Fader") ?? value("Audition.Volume"), pan: value("Audition.StereoPanner").map { $0 / 100 }, isMuted: value("Audition.Mute") == 1)))
            for slot in track.descendants("effectSlot") {
                guard let effect = slot.first("component"), let name = filled(effect["name"]) else { continue }
                info.add(.init(id: "\(id)/slot \(slot["slotIndex"] ?? name)", kind: "effect", name: name, parent: id, facts: (filled(effect["presetName"]).map { [.init("Preset", $0)] } ?? []) + (slot["powered"] == "false" ? [.init("Turned off", "yes")] : []), marks: ["Settings": mark(effect.descendants("parameter"))]))
            }
            for clip in track.children where clip.name == "audioClip" || clip.name == "videoClip" {
                let start = (number(clip["startPoint"]) ?? 0) / rate, end = (number(clip["endPoint"]) ?? 0) / rate
                info.add(.init(id: "\(id)/clip \(clip["id"] ?? "")", kind: "clip", name: filled(clip["name"]) ?? clip["fileID"].flatMap { files[$0] } ?? "Clip", parent: id, span: .init(at: start, length: end - start), settings: ["Offset": Readers.duration((number(clip["sourceInPoint"]) ?? 0) / rate)]))
            }
        }
        return Reading(info: info)
    }
}
