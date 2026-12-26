import CryptoKit
import Foundation
import SQLite3
@testable import StrataCore

/// Everything about keeping versions and going back, in throwaway folders.
struct HistoryChecks: Sendable {
    let place: URL
    private var fs: FileManager { .default }

    /// A small catalog, so these checks don't depend on the real one.
    static let catalog = Catalog("""
        # Music
        Live | Test | .als | x | reader: ableton | skip: Backup
        # Other
        Plain | Test | .bin | x
        Bundle | Test | /pack | x | inside: Undo
        Cut | Test | .cut | x | named: draft.json
        One | Test | .same | x | starts: ONE
        Two | Test | .same | x
        """)

    init() throws {
        place = FileManager.default.temporaryDirectory.appending(path: "strata-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
    }

    func folder(_ name: String) throws -> URL {
        let folder = place.appending(path: name)
        try fs.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func set(tempo: Int, track: String = "Drums", clip: Int = 0, media: String? = nil) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <Ableton Creator="Ableton Live 12.1"><LiveSet><Tracks><AudioTrack Id="1"><Name><EffectiveName Value="\(track)"/></Name><TrackGroupId Value="-1"/>
        <DeviceChain><MainSequencer><Sample><ArrangerAutomation><Events><AudioClip Id="7" Time="\(clip)"><Name Value="Intro"/><CurrentStart Value="\(clip)"/><CurrentEnd Value="\(clip + 8)"/>
        \(media.map { "<SampleRef><FileRef><Path Value=\"\($0)\"/></FileRef></SampleRef>" } ?? "")</AudioClip></Events></ArrangerAutomation></Sample></MainSequencer>
        <DeviceChain><Devices><Reverb Id="0"/></Devices></DeviceChain></DeviceChain></AudioTrack></Tracks>
        <MainTrack><DeviceChain><Mixer><Tempo><Manual Value="\(tempo)"/></Tempo></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>
        """
    }

    static func gzip(_ text: String) throws -> Data {
        let content = Data(text.utf8), packer = try Deflate()
        var data = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0x13])
        try packer.add(content, isLast: true) { data.append($0) }
        for value in [Inflate.checksum(content), UInt32(content.count)] { data.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        return data
    }

    /// The same numbers every time, so a failure can be repeated.
    static func noise(_ count: Int, seed: UInt64) -> Data {
        var state = seed, data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            for i in stride(from: 0, to: count - 7, by: 8) {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                buffer.storeBytes(of: state, toByteOffset: i, as: UInt64.self)
            }
        }
        return data
    }

    // MARK: - The checks

    func all() async throws {
        defer { try? fs.removeItem(at: place) }
        async let a: Void = saving()
        async let b: Void = goingBack()
        async let c: Void = packages()
        async let d: Void = finding()
        async let e: Void = space()
        async let f: Void = oddFiles()
        async let g: Void = media()
        async let h: Void = firstFormat()
        async let i: Void = watching()
        _ = try await (a, b, c, d, e, f, g, h, i)
        parts()
    }

    func saving() async throws {
        let folder = try folder("saving"), file = folder.appending(path: "Song.als")
        try Self.gzip(Self.set(tempo: 120)).write(to: file)
        let history = try History(folder: folder, catalog: Self.catalog)
        expect("the first scan keeps the project", try await history.scan().saved == ["Song.als"])
        expect("a second scan keeps nothing", try await history.scan() == ScanReport())
        try Self.gzip(Self.set(tempo: 126, clip: 4)).write(to: file)
        expect("a save is kept", try await history.scan(changed: [History.real(folder).path + "/Song.als"]).saved == ["Song.als"])
        let document = try await history.documents()[0], versions = try await history.versions(of: document.id)
        expect("both versions are there, newest first", versions.count == 2 && versions[0].parent == versions[1].id && document.versions == 2)
        expect("the changes are told", versions[0].changes.map(\.text) == ["Tempo 120 BPM → 126 BPM", "Drums: moved clip Intro"], versions[0].changes.map(\.text).joined(separator: " / "))
        expect("the first version has none", versions[1].changes.isEmpty)
        expect("the program is known", try await history.info(versions[0].id)?.savedBy == "Ableton Live 12.1")
        expect("a picture is made", try await history.preview(versions[0].id).flatMap(Preview.scaled) != nil)

        // The same project packed again, by another program or setting.
        var other = try Self.gzip(Self.set(tempo: 126, clip: 4))
        other[9] = 3
        try other.write(to: file)
        expect("packing it again is no new version", try await history.scan().saved.isEmpty)
        try await history.label(versions[1].id, as: "  First idea ")
        expect("a version can be named", try await history.versions(of: document.id)[1].label == "First idea")
        try await history.label(versions[1].id, as: " ")
        expect("and lose its name", try await history.versions(of: document.id)[1].label == nil)
        try await history.ignore(document.id, true)
        try Self.gzip(Self.set(tempo: 130)).write(to: file)
        expect("an ignored project is left alone", try await history.scan().saved.isEmpty)
        try await history.ignore(document.id, false)
        expect("until it isn't ignored any more", try await history.scan().saved == ["Song.als"])
        expect("any two versions can be compared", try await history.compare(versions[1].id, with: versions[0].id).map(\.text) == ["Tempo 126 BPM → 120 BPM", "Drums: moved clip Intro"])
        expect("everything reads back intact", try await history.check().isEmpty)
        do { _ = try History(folder: folder, catalog: Self.catalog); expect("a second copy is refused", false) } catch { expect("a second copy is refused", error as? StrataError == .inUse) }
    }

    func goingBack() async throws {
        let folder = try folder("back/deep"), file = folder.appending(path: "Song.als"), history = try History(folder: folder, catalog: Self.catalog)
        var texts: [String] = []
        for tempo in [100, 110, 120] {
            texts.append(Self.set(tempo: tempo))
            try Self.gzip(texts.last!).write(to: file)
            _ = try await history.scan()
        }
        func inside() throws -> String { String(decoding: try Inflate.gzip(Bytes(try Data(contentsOf: file))), as: UTF8.self) }
        let document = try await history.documents()[0].id
        var versions = try await history.versions(of: document)
        setxattr(file.path, "com.example.note", "kept", 4, 0, 0)
        chmod(file.path, 0o640)
        try Self.gzip(Self.set(tempo: 125)).write(to: file, options: [])
        setxattr(file.path, "com.example.note", "kept", 4, 0, 0)
        try await history.restore(versions[2].id)
        expect("an old version comes back", try inside() == texts[0])
        versions = try await history.versions(of: document)
        expect("the unsaved-by-Strata state was kept first", versions.count == 5 && versions[1].changes.map(\.text) == ["Tempo 120 BPM → 125 BPM"])
        expect("going back is a version of its own", versions[0].origin == .restore && versions[0].note?.hasPrefix("Went back to the version from") == true && versions[0].changes.map(\.text) == ["Tempo 125 BPM → 100 BPM"])
        expect("tags and comments stay on the file", getxattr(file.path, "com.example.note", nil, 0, 0, 0) == 4)
        expect("nothing more is kept afterwards", try await history.scan().saved.isEmpty)
        try await history.restore(versions[0].id)
        expect("going back to the present does nothing", try await history.versions(of: document).count == 5)

        try await history.label(versions[2].id, as: "Mix: 1/2")
        let copy = try await history.copy(versions[2].id), second = try await history.copy(versions[2].id)
        expect("a copy gets a safe name", copy.lastPathComponent == "Song (Mix- 1-2).als" && second.lastPathComponent == "Song (Mix- 1-2) 2.als", copy.lastPathComponent)
        expect("the copy is the version", String(decoding: try Inflate.gzip(Bytes(try Data(contentsOf: copy))), as: UTF8.self) == texts[2])
        try fs.removeItem(at: copy); try fs.removeItem(at: second)

        // Variations.
        try await history.startVariation("Club", from: versions[2].id)
        expect("a variation starts from its version", try inside() == texts[2])
        expect("and says so", try await history.versions(of: document)[0].note == "Started Club from Mix: 1/2")
        try Self.gzip(Self.set(tempo: 140)).write(to: file)
        _ = try await history.scan()
        try await history.switchVariation(document, to: "Main")
        expect("switching back brings the other line", try inside() == texts[0])
        try await history.switchVariation(document, to: "Club")
        expect("and forth again", try inside() == Self.set(tempo: 140))
        expect("switching adds no versions", try await history.versions(of: document).count == 7)
        expect("both lines are listed", try await history.variations(of: document) == ["Main", "Club"])
        do { try await history.startVariation("club", from: versions[2].id); expect("a name is used once", false) } catch { expect("a name is used once", error as? StrataError == .nameTaken) }
        try await history.renameVariation(document, "Club", to: "Radio")
        expect("a variation can be renamed", try await [history.variations(of: document), [history.documents()[0].variation]] == [["Main", "Radio"], ["Radio"]])

        // A project that is a database and open in its app.
        let log = URL(fileURLWithPath: file.path + "-wal"), closed = try Data(contentsOf: file)
        try Data("edits".utf8).write(to: log)
        try Self.gzip(Self.set(tempo: 141)).write(to: file)
        expect("an open database waits", try await history.scan().waiting == ["Song.als"])
        do { try await history.restore(versions[0].id); expect("an open database isn't replaced", false) } catch { expect("an open database isn't replaced", error as? StrataError == .openInApp) }
        try fs.removeItem(at: log)
        try closed.write(to: file)
        _ = try await history.scan()

        // A deleted or broken project.
        try fs.removeItem(at: file)
        expect("a deleted project is still listed", try await [history.scan().saved.isEmpty, history.documents()[0].isMissing] == [true, true])
        try await history.restore(versions[0].id)
        expect("a deleted project comes back", try inside() == texts[0])
        let whole = try Data(contentsOf: file)
        try whole.prefix(whole.count / 2).write(to: file)
        expect("a half-written file waits", try await history.scan().waiting == ["Song.als"])
        try await history.restore(versions[0].id)
        expect("a broken project can be repaired at once", try inside() == texts[0])
        try whole.prefix(whole.count / 2).write(to: file)
        var results: [ScanReport] = []
        for _ in 0..<3 { results.append(try await history.scan()) }
        expect("a file that stays broken is kept in the end", results.map(\.waiting.count) == [1, 1, 0] && results[2].saved == ["Song.als"])
        expect("everything reads back intact after that", try await history.check().isEmpty)
    }

    func packages() async throws {
        let folder = try folder("packages"), pack = folder.appending(path: "Tune.pack"), history = try History(folder: folder, catalog: Self.catalog)
        try fs.createDirectory(at: pack.appending(path: "Media/Empty"), withIntermediateDirectories: true)
        try fs.createDirectory(at: pack.appending(path: "Undo"), withIntermediateDirectories: true)
        let sound = Self.noise(3 << 20, seed: 5)
        try sound.write(to: pack.appending(path: "Media/take 1.wav"))
        try Data("one".utf8).write(to: pack.appending(path: "data"))
        try Data("window".utf8).write(to: pack.appending(path: "Undo/state"))
        try fs.createSymbolicLink(atPath: pack.appending(path: "Current").path, withDestinationPath: "data")
        _ = try await history.scan()
        try Data("two".utf8).write(to: pack.appending(path: "data"))
        try Data("moved".utf8).write(to: pack.appending(path: "Undo/state"))
        try fs.removeItem(at: pack.appending(path: "Media/take 1.wav"))
        expect("a changed file inside counts once", try await history.scan(changed: [History.real(pack).path + "/data"]).saved == ["Tune.pack"])
        try Data("elsewhere".utf8).write(to: pack.appending(path: "Undo/state"))
        expect("caches inside don't count", try await history.scan().saved.isEmpty)
        let document = try await history.documents()[0], versions = try await history.versions(of: document.id)
        expect("one document, two versions", versions.count == 2 && document.path == "Tune.pack")
        try await history.restore(versions[1].id)
        expect("deleted media comes back", try Data(contentsOf: pack.appending(path: "Media/take 1.wav")) == sound)
        expect("contents come back", try String(contentsOf: pack.appending(path: "data"), encoding: .utf8) == "one")
        expect("empty folders and links too", fs.fileExists(atPath: pack.appending(path: "Media/Empty").path) && (try? fs.destinationOfSymbolicLink(atPath: pack.appending(path: "Current").path)) == "data")
        let copy = try await history.copy(versions[0].id)
        expect("a package can be copied", copy.pathExtension == "pack" && fs.fileExists(atPath: copy.appending(path: "data").path))
        expect("packages read back intact", try await history.check().isEmpty)
    }

    func finding() async throws {
        let folder = try folder("finding"), history = try History(folder: folder, catalog: Self.catalog)
        for path in ["A/One.bin", "A/Backup/Old.bin", "B/.hidden/No.bin", "B/~$lock.bin", "C/Tool.app/Inside.bin", "D/draft.json", "E/x.same", "E/y.same", "Other/.strata/x", "Other/Theirs.bin", "F/notes.txt"] {
            let file = folder.appending(path: path)
            try fs.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((path == "E/x.same" ? "ONE " : "text ") .utf8 + Data(path.utf8)).write(to: file)
        }
        try fs.createSymbolicLink(at: folder.appending(path: "Link.bin"), withDestinationURL: folder.appending(path: "A/One.bin"))
        try Data().write(to: folder.appending(path: "Empty.bin"))
        expect("only projects are found", try await history.scan().saved.sorted() == ["A/One.bin", "D/draft.json", "E/x.same", "E/y.same"])
        let documents = try await history.documents()
        expect("a fixed name stands for its folder", Catalog.fixedNames.isEmpty || documents.contains { $0.path == "D/draft.json" })
        expect("types are told apart by their contents", documents.first { $0.path == "E/x.same" }?.app == "One" && documents.first { $0.path == "E/y.same" }?.app == "Two")

        try fs.createDirectory(at: folder.appending(path: "G"), withIntermediateDirectories: true)
        try fs.moveItem(at: folder.appending(path: "A/One.bin"), to: folder.appending(path: "G/Renamed.bin"))
        expect("a moved project waits once", try await history.scan().waiting == ["G/Renamed.bin"])
        _ = try await history.scan()
        let after = try await history.documents()
        expect("a moved project keeps its history", after.count == 4 && after.contains { $0.path == "G/Renamed.bin" && $0.versions == 1 })
        try fs.copyItem(at: folder.appending(path: "G"), to: folder.appending(path: "H"))
        expect("a folder that arrives is searched", try await history.scan(changed: [History.real(folder).path + "/H"]).saved == ["H/Renamed.bin"])
        expect("changes elsewhere are left alone", try await history.scan(changed: ["/etc/hosts", History.real(folder).path + "/Other/Theirs.bin", History.real(folder).path + "/A/Backup/Old.bin"]).saved.isEmpty)
        try Data("text two".utf8).write(to: folder.appending(path: "E/x.same"))
        try Data("ONE two".utf8).write(to: folder.appending(path: "E/x.same"))
        await history.leaveOut(["One"])
        expect("an app can be left out", try await history.scan().saved.isEmpty)
        await history.leaveOut([])
        expect("and taken in again", try await history.scan().saved == ["E/x.same"])
        let id = after.first { $0.path == "G/Renamed.bin" }!.id
        try await history.forget(id)
        expect("a project can be forgotten", try await history.documents().count == 4, "") ; expect("and its file stays", fs.fileExists(atPath: folder.appending(path: "G/Renamed.bin").path))
        for path in ["/", "/Users", fs.homeDirectoryForCurrentUser.path, "/Applications", "/Volumes", fs.homeDirectoryForCurrentUser.path + "/Library"] {
            expect("\(path) is too broad", History.isTooBroad(URL(fileURLWithPath: path)))
        }
        expect("an ordinary folder isn't", !History.isTooBroad(folder) && !History.isTooBroad(fs.homeDirectoryForCurrentUser.appending(path: "Music")))
    }

    func space() async throws {
        let folder = try folder("space"), file = folder.appending(path: "Big.bin"), history = try History(folder: folder, catalog: Self.catalog)
        var data = Self.noise(24 << 20, seed: 99)
        try data.write(to: file)
        _ = try await history.scan()
        let first = await history.size()
        expect("an untouched project costs nothing extra", first.pieces == 0 && first.copies == data.count, "\(first)")
        let original = data
        for step in 0..<5 {
            // Something inserted near the start moves everything after it.
            data.insert(contentsOf: Self.noise(1000, seed: UInt64(step + 7)), at: 3_000_000 + step * 100)
            try data.write(to: file)
            _ = try await history.scan()
        }
        let size = await history.size()
        expect("five edits cost about five pieces", size.pieces < original.count + (12 << 20), "\(size.pieces >> 20) MB for \(original.count >> 20) MB")
        expect("only the newest stays whole", size.copies == data.count)
        let document = try await history.documents()[0].id, versions = try await history.versions(of: document)
        try await history.restore(versions[5].id)
        expect("the first version is byte for byte the same", try Data(contentsOf: file) == original)
        let freed = try await history.delete(versions[1...4].map(\.id))
        expect("deleting versions frees space", freed > 0)
        let left = try await history.versions(of: document)
        expect("what's left is linked up", left.count == 3 && left[1].parent == left[2].id)
        expect("and intact", try await history.check().isEmpty)

        // Damage on the disk is noticed, not restored.
        let pieces = folder.appending(path: ".strata/pieces"), one = try fs.contentsOfDirectory(atPath: pieces.path)
        for name in one { let piece = pieces.appending(path: name); var body = try Data(contentsOf: piece); body[body.count / 2] ^= 1; try body.write(to: piece) }
        expect("damage is found", try await history.check().isEmpty == false)
        do { try await history.restore(left[2].id); expect("a damaged version is refused", false) } catch { expect("a damaged version is refused", error.localizedDescription.contains("damaged")) }
        expect("and the project is untouched", try Data(contentsOf: file) == original)
    }

    func oddFiles() async throws {
        let folder = try folder("odd"), history = try History(folder: folder, catalog: Self.catalog)
        let locked = folder.appending(path: "Locked.bin"), long = folder.appending(path: String(repeating: "ü", count: 100) + ".bin"), same = folder.appending(path: "Same.bin")
        for file in [locked, long, same] { try Data("same contents".utf8).write(to: file) }
        chflags(locked.path, UInt32(UF_IMMUTABLE))
        chmod(same.path, 0o444)
        expect("locked and oddly named files are kept", try await history.scan().saved.count == 3)
        chflags(locked.path, 0)
        expect("nothing is left behind", try fs.contentsOfDirectory(atPath: folder.appending(path: ".strata/incoming").path).isEmpty)
        // A document that turns from a file into a package of the same name.
        let both = Catalog("# X\nBoth | T | .key /key | x"), mixed = try self.folder("mixed"), other = try History(folder: mixed, catalog: both), key = mixed.appending(path: "Talk.key")
        try Data("flat".utf8).write(to: key)
        _ = try await other.scan()
        try fs.removeItem(at: key)
        try fs.createDirectory(at: key, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: key.appending(path: "index"))
        _ = try await other.scan()
        let versions = try await other.versions(of: other.documents()[0].id)
        expect("a file may become a package", versions.count == 2)
        try await other.restore(versions[1].id)
        expect("and go back", try String(contentsOf: key, encoding: .utf8) == "flat")
        try await other.restore(versions[0].id)
        expect("and forth", try String(contentsOf: key.appending(path: "index"), encoding: .utf8) == "inside")
        // A store that is a link must not lead Strata elsewhere.
        let trap = try self.folder("trap"), target = try self.folder("target")
        try fs.createSymbolicLink(at: trap.appending(path: ".strata"), withDestinationURL: target)
        do { _ = try History(folder: trap, catalog: Self.catalog); expect("a linked store is refused", false) } catch { expect("a linked store is refused", error as? StrataError == .unsafePath) }
    }

    func media() async throws {
        let folder = try folder("media"), file = folder.appending(path: "Song.als"), sound = folder.appending(path: "Kick.wav"), history = try History(folder: folder, catalog: Self.catalog)
        try Self.noise(5000, seed: 3).write(to: sound)
        try await history.setKeepsMedia(true)
        try Self.gzip(Self.set(tempo: 90, media: History.real(folder).path + "/Kick.wav")).write(to: file)
        _ = try await history.scan()
        let version = try await history.versions(of: history.documents()[0].id)[0].id
        expect("media is listed and kept", try await history.media(of: version).map { [$0.isThere, $0.isKept] } == [[true, true]])
        let before = try Data(contentsOf: sound)
        try fs.removeItem(at: sound)
        expect("missing media is noticed", try await history.media(of: version).map { [$0.isThere, $0.isKept] } == [[false, true]])
        expect("missing media comes back", try await history.restoreMedia(of: version) == 1); expect("as it was", try Data(contentsOf: sound) == before)
        try Data("mine".utf8).write(to: sound)
        expect("existing media is never replaced", try await history.restoreMedia(of: version) == 0); expect("nor changed", try Data(contentsOf: sound) == Data("mine".utf8))
    }

    /// A history made by Strata 0.1.
    func firstFormat() async throws {
        let folder = try folder("first"), store = folder.appending(path: ".strata"), objects = store.appending(path: "objects"), file = folder.appending(path: "Old.als")
        try fs.createDirectory(at: objects, withIntermediateDirectories: true)
        var db: OpaquePointer?
        sqlite3_open(store.appending(path: "history.sqlite").path, &db)
        sqlite3_exec(db, "CREATE TABLE snapshots(id TEXT PRIMARY KEY, path TEXT NOT NULL, date REAL NOT NULL, body BLOB NOT NULL);", nil, nil, nil)
        var parent: String?
        for (index, tempo) in [90, 95].enumerated() {
            let data = try Self.gzip(Self.set(tempo: tempo)), hash = Store.hex(SHA256.hash(data: data)), id = UUID().uuidString
            try data.write(to: objects.appending(path: hash))
            try data.write(to: file)
            let body = "{\"id\":\"\(id)\",\"path\":\"Old.als\",\"object\":\"\(hash)\",\"date\":\(700_000_000 + index),\(parent.map { "\"parent\":\"\($0)\"," } ?? "")\"arrangement\":{\"tempo\":\(tempo),\"tracks\":[]},\"changes\":[\"Tempo changed\"],\"label\":\"Old \(index)\"}"
            sqlite3_exec(db, "INSERT INTO snapshots VALUES('\(id)','Old.als',\(index),CAST('\(body)' AS BLOB))", nil, nil, nil)
            parent = id
        }
        sqlite3_close(db)
        let history = try History(folder: folder, catalog: Catalog("# Music\nAbleton Live | Test | .als | x | reader: ableton"))
        let document = try await history.documents()
        expect("an old history is taken over", document.count == 1 && document[0].versions == 2)
        expect("the unchanged project isn't kept again", try await history.scan().saved.isEmpty)
        try Self.gzip(Self.set(tempo: 99)).write(to: file)
        _ = try await history.scan()
        let versions = try await history.versions(of: document[0].id)
        expect("new saves follow on", versions.count == 3 && versions[0].changes.map(\.text) == ["Tempo 95 BPM → 99 BPM"] && versions[1].label == "Old 1", versions.first?.changes.map(\.text).joined(separator: " / ") ?? "")
        try await history.restore(versions[2].id)
        expect("an old version comes back", String(decoding: try Inflate.gzip(Bytes(try Data(contentsOf: file))), as: UTF8.self) == Self.set(tempo: 90))
        expect("the old history is intact", try await history.check().isEmpty)
    }

    func watching() async throws {
        let folder = try folder("watching")
        final class Seen: @unchecked Sendable { let lock = NSLock(); var paths = Set<String>() }
        let seen = Seen()
        let watch = try FolderWatch(folder: folder) { paths in seen.lock.withLock { seen.paths.formUnion(paths ?? ["everything"]) } }
        try await Task.sleep(for: .milliseconds(300))
        try fs.createDirectory(at: folder.appending(path: ".strata/pieces"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: ".strata/pieces/x"))
        try Data("x".utf8).write(to: folder.appending(path: "Song.als"))
        for _ in 0..<50 where seen.lock.withLock({ seen.paths.isEmpty }) { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .milliseconds(300))
        let paths = seen.lock.withLock { seen.paths }
        expect("a save is noticed, Strata's own files aren't", paths == [History.real(folder).path + "/Song.als"], paths.joined(separator: ", "))
        withExtendedLifetime(watch) {}
    }

    /// Rules that need no files.
    func parts() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func version(_ days: Double, _ label: String? = nil, _ variation: String = "Main") -> Version {
            Version(id: UUID(), document: 1, date: now.addingTimeInterval(-days * 86_400), variation: variation, parent: nil, label: label, origin: .save, note: nil, size: 1, changes: [], hash: "")
        }
        let versions = [version(0.1), version(1), version(1.01), version(20), version(20.01), version(20.02, "Mix"), version(20.03, nil, "Club"), version(20.04, nil, "Club"), version(200), version(200.5), version(400)]
        let spare = History.spare(versions, now: now, calendar: calendar).map(\.id)
        expect("thinning keeps recent, named, last and first versions", spare == [versions[4], versions[7], versions[9]].map(\.id), "\(spare.compactMap { id in versions.firstIndex { $0.id == id } })")

        let data = Self.noise(9 << 20, seed: 1)
        let cuts = data.withUnsafeBytes(Store.cuts)
        expect("pieces cover everything", cuts.first?.lowerBound == 0 && cuts.last?.upperBound == data.count && zip(cuts, cuts.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        expect("pieces have sensible sizes", cuts.dropLast().allSatisfy { $0.count >= Store.smallest && $0.count <= Store.largest } && (6...40).contains(cuts.count), "\(cuts.count)")
    }
}
