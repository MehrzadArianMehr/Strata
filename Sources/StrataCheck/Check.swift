import Foundation
import StrataCore

@main
struct Check {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("strata-check-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let set = root.appendingPathComponent("Test.als")
        let history = try ProjectHistory(folder: root)

        func save(tempo: Int, track: String) throws {
            let xml = """
                <Ableton><LiveSet><Tracks><AudioTrack Id="1"><Name><EffectiveName Value="\(track)"/></Name>
                <ArrangerAutomation><Events><AudioClip Id="0" Time="\(tempo - 120)">
                <Name Value="Intro"/><CurrentStart Value="\(tempo - 120)"/><CurrentEnd Value="\(tempo - 112)"/>
                </AudioClip></Events></ArrangerAutomation><Devices><Reverb/></Devices></AudioTrack></Tracks>
                <MasterTrack><Tempo><Manual Value="\(tempo)"/></Tempo></MasterTrack></LiveSet></Ableton>
                """
            let plain = root.appendingPathComponent("source.xml")
            try Data(xml.utf8).write(to: plain, options: .atomic)
            let gzip = Process()
            gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            gzip.arguments = ["-c", plain.path]
            let pipe = Pipe()
            gzip.standardOutput = pipe
            try gzip.run()
            let data = try pipe.fileHandleForReading.readToEnd()
            gzip.waitUntilExit()
            precondition(gzip.terminationStatus == 0)
            try (data ?? Data()).write(to: set, options: .atomic)
        }

        try save(tempo: 124, track: "Pad")
        let initialIssues = try await history.scan()
        precondition(initialIssues.isEmpty, initialIssues.joined(separator: "\n"))
        try save(tempo: 126, track: "Lead")
        let changedIssues = try await history.scan()
        precondition(changedIssues.isEmpty)
        let timeline = try await history.snapshots()
        precondition(timeline.count == 2)
        _ = try await history.scan()
        let afterUnchangedScan = try await history.snapshots()
        precondition(afterUnchangedScan.count == 2)
        precondition(timeline[0].changes.contains("Tempo: 124 → 126 BPM"))
        precondition(timeline[0].changes.contains("Renamed Pad → Lead"))
        precondition(timeline[0].changes.contains("Lead: edited Intro"))
        precondition(timeline[0].arrangement.tracks.first?.arrangementClips?.first?.start == 6)
        precondition(timeline[0].parent == timeline[1].id)
        try await history.label(timeline[1].id, as: "Client approved")
        let copy = try await history.restore(timeline[1], asCopy: true)
        let copyArrangement = try Ableton.parse(copy)
        precondition(copyArrangement.tempo == 124)
        let untouched = try Ableton.parse(set)
        precondition(untouched.tempo == 126)
        _ = try await history.restore(timeline[1], asCopy: false)
        let restored = try Ableton.parse(set)
        precondition(restored.tempo == 124)
        let reopened = try ProjectHistory(folder: root)
        let persisted = try await reopened.snapshots()
        precondition(persisted.contains { $0.label == "Client approved" })

        let (events, signal) = AsyncStream<Void>.makeStream()
        let watch = try FolderWatch(folder: root.resolvingSymlinksInPath()) { signal.yield(()) }
        defer { withExtendedLifetime(watch) {} }
        try save(tempo: 128, track: "Watched Save")
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            signal.finish()
        }
        var iterator = events.makeAsyncIterator()
        let event: Void? = await iterator.next()
        timeout.cancel()
        precondition(event != nil, "FSEvents did not observe an atomic Ableton save")
        let watchedIssues = try await reopened.scan()
        precondition(watchedIssues.isEmpty)
        let watched = try await reopened.snapshots()
        precondition(watched.contains { $0.arrangement.tempo == 128 })
        print("Strata: gzip parsing, watched saves, snapshots, structural diff, persistence and both restore modes passed.")
    }
}
