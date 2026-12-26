import Foundation
@testable import StrataCore

/// The app table, and small projects of formats that are plain text.
struct ReaderChecks {
    func all() {
        catalog()
        reaper()
        finalCut()
        capCut()
        museScore()
    }

    // MARK: - App table

    private func catalog() {
        let apps = Catalog.standard.apps, names = Set(apps.map(\.name))
        expect("every app is listed once", names.count == apps.count, apps.map(\.name).filter { name in apps.filter { $0.name == name }.count > 1 }.joined(separator: ", "))
        expect("every reader in the table exists", apps.allSatisfy { $0.reader.map { Readers.all[$0] != nil } ?? true }, apps.compactMap(\.reader).filter { Readers.all[$0] == nil }.joined(separator: ", "))
        expect("every reader is used", Set(Readers.all.keys).isSubset(of: apps.compactMap(\.reader)))
        expect("every app can be found by something", apps.allSatisfy { !($0.files + $0.packages + $0.fileNames).isEmpty })
        for (file, start, name) in [
            ("a.als", "\u{1f}", "Ableton Live"), ("a.PRPROJ", "x", "Adobe Premiere Pro"), ("a.sketch", "PK\u{3}\u{4}", "Sketch"), ("a.unity", "%YAML 1.1", "Unity"),
            ("a.prefab", "[{", "Cocos Creator"), ("project.godot", "; Engine configuration file.", "Godot"), ("a.mpd", "0 FILE", "LeoCAD"), ("a.key", "-----BEGIN PRIVATE KEY-----", nil),
            ("a.key", "PK\u{3}\u{4}", "Keynote"), ("a.ics", "BEGIN:VCALENDAR", nil), ("~$a.docx", "PK", nil), ("a.txt", "x", nil), ("draft_info.json", "{", "CapCut"),
        ] as [(String, String, String?)] {
            let place = FileManager.default.temporaryDirectory.appending(path: "strata-check-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: place) }
            try? Data(start.utf8).write(to: place)
            let found = Catalog.standard.app(for: file, isFolder: false, at: place)?.name
            expect("\(file) belongs to \(name ?? "no app")", found == name, found ?? "none")
        }
    }

    // MARK: - Projects

    private func read(_ text: String, _ name: String) -> ProjectInfo? {
        let place = URL(fileURLWithPath: "/nowhere/\(name)")
        guard let app = Catalog.standard.apps.first(where: { app in app.fileNames.contains(name) || app.files.contains(place.pathExtension) }) else { return nil }
        return Readers.read(place, content: Data(text.utf8), original: place, app: app).info
    }

    /// The same project twice shows nothing, and the edited one just these.
    private func check(_ name: String, _ old: String, _ new: String, _ lines: [String]) {
        guard let before = read(old, name), let again = read(old, name), let after = read(new, name) else { return expect("\(name) can be read", false) }
        expect("\(name) saved again shows no change", again.changes(since: before).isEmpty)
        let found = after.changes(since: before).map(\.text)
        expect("\(name) shows its edits", found.sorted() == lines.sorted(), found.joined(separator: " / "))
        expect("\(name) cut short is no crash", (0..<20).allSatisfy { part in _ = read(String(old.prefix(old.count * part / 20)), name); return true })
    }

    private func reaper() {
        func project(_ tempo: Int, _ name: String, _ place: Int) -> String {
            """
            <REAPER_PROJECT 0.1 "7.22/macOS-arm64" 1735000000
              TEMPO \(tempo) 4 4
              <TRACK {11111111-1111-1111-1111-111111111111}
                NAME \(name)
                VOLPAN 1 0 -1 -1 1
                <ITEM
                  POSITION \(place)
                  LENGTH 4
                  IGUID {22222222-2222-2222-2222-222222222222}
                  NAME Kick
                  <SOURCE WAVE
                    FILE "Audio/kick.wav"
                  >
                >
              >
            >
            """
        }
        check("song.rpp", project(120, "Drums", 0), project(126, "\"Live drums\"", 2), ["Tempo 120 BPM → 126 BPM", "Renamed Drums to Live drums", "Live drums: moved item Kick"])
    }

    private func finalCut() {
        func project(_ start: Int, _ name: String) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?><!DOCTYPE fcpxml><fcpxml version="1.11"><resources>
            <format id="r1" frameDuration="1/25s" width="1920" height="1080"/><asset id="r2" name="Beach" uid="AB12" start="0s" duration="60s" hasVideo="1" format="r1"><media-rep kind="original-media" src="file:///Volumes/Shoot/Beach.mov"/></asset></resources>
            <library location="file:///Volumes/Shoot/Trip.fcpbundle/"><event name="Day 1" uid="E1"><project name="\(name)" uid="P1"><sequence format="r1" duration="10s"><spine><asset-clip ref="r2" name="Beach" offset="0s" start="\(start)s" duration="10s"/></spine></sequence></project></event></library></fcpxml>
            """
        }
        guard let info = read(project(0, "Cut"), "Trip.fcpxml") else { return expect("Trip.fcpxml can be read", false) }
        expect("Final Cut Pro XML names its media", info.media == ["/Volumes/Shoot/Beach.mov"], info.media.joined(separator: ", "))
        expect("Final Cut Pro XML has a timeline", info.items.contains { $0.span.map { $0.end - $0.start == 10 } ?? false })
        check("Trip.fcpxml", project(0, "Cut"), project(0, "Final cut"), ["Day 1: renamed Cut to Final cut"])
    }

    private func capCut() {
        func draft(_ volume: Double, _ length: Int) -> String {
            """
            {"fps":30.0,"duration":\(length),"canvas_config":{"width":1080,"height":1920},"platform":{"app_version":"5.0.0","app_source":"cc"},
            "materials":{"videos":[{"id":"M1","path":"/Volumes/Shoot/a.mp4","material_name":"a.mp4"}]},
            "tracks":[{"id":"T1","type":"video","segments":[{"id":"S1","material_id":"M1","volume":\(volume),"target_timerange":{"start":0,"duration":\(length)}}]}]}
            """
        }
        check("draft_info.json", draft(1, 5_000_000), draft(0.5, 5_000_000), ["Video 1: a.mp4: Volume 0 dB → -6 dB"])
    }

    private func museScore() {
        func score(_ title: String, _ pitch: Int) -> String {
            """
            <?xml version="1.0" encoding="UTF-8"?><museScore version="4.20"><programVersion>4.2.0</programVersion><Score><metaTag name="workTitle">\(title)</metaTag><Part id="1"><Staff id="1"/><trackName>Piano</trackName></Part>
            <Staff id="1"><Measure><voice><Chord><Note><pitch>\(pitch)</pitch></Note></Chord></voice></Measure></Staff></Score></museScore>
            """
        }
        check("waltz.mscx", score("Waltz", 60), score("Slow waltz", 62), ["Title Waltz → Slow waltz", "Piano: Notes changed"])
    }
}
