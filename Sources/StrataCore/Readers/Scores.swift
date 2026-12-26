import Foundation

/// Notation apps.
enum Scores {
    private static func xml(_ zip: ZipFile, _ name: String, folding: Set<String> = []) -> XMLNode? { (try? zip.read(name)).flatMap { $0 }.flatMap { try? XMLTree.parse($0, folding: folding) } }

    // MARK: - MuseScore

    static func museScore(_ source: Source) throws -> Reading {
        let bytes = try source.bytes(), folded: Set = ["Measure"]
        guard ZipFile.isZip(bytes) else { return Reading(info: try museScore(source.xml(folding: folded))) }
        let zip = try ZipFile(bytes)
        guard let entry = zip.entries.first(where: { !$0.name.contains("/") && $0.name.hasSuffix(".mscx") }) else { throw ReadError.damaged("not a score") }
        return Reading(info: try museScore(XMLTree.parse(zip.read(entry), folding: folded)), preview: (try? zip.read("Thumbnails/thumbnail.png")).flatMap { $0 })
    }

    private static func museScore(_ root: XMLNode) throws -> ProjectInfo {
        // Before version 2 everything was directly in the root.
        guard root.name == "museScore" else { throw ReadError.damaged("not a score") }
        let score = root.first("Score") ?? root
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = "MuseScore \(root.text("programVersion") ?? root["version"] ?? "")".trimmingCharacters(in: .whitespaces)
        for (name, title) in [("workTitle", "Title"), ("composer", "Composer"), ("arranger", "Arranger"), ("lyricist", "Lyricist")] { info.fact(title, score.all("metaTag").first { $0["name"] == name }?.text) }
        let staves = score.all("Staff"), measures = staves.first?.all("Measure").compactMap(\.folded) ?? []
        func value(_ tag: String) -> String? {
            for measure in measures { if let place = measure.find("<\(tag)>"), let text = try? measure.cString(place + tag.utf8.count + 2, limit: 24) { return String(text.prefix { $0 != "<" }) } }
            return nil
        }
        // In beats for one second.
        info.fact("Tempo", value("tempo").flatMap(Double.init).map { Readers.tempo($0 * 60) })
        if let top = value("sigN"), let bottom = value("sigD") { info.fact("Time signature", "\(top)/\(bottom)") }
        info.fact("Measures", staves.first.map { String($0.all("Measure").count) })
        // A part has one staff or more, in the order the staves follow.
        var next = 0
        for part in score.all("Part") {
            let name = part.text("trackName") ?? part.at("Instrument")?.text("longName") ?? "Part"
            let own = staves.dropFirst(next).prefix(part.all("Staff").count)
            next += own.count
            info.add(.init(id: part["id"].map { "part/\($0)" } ?? counter.id("part/\(name)"), kind: "part", name: name,
                           marks: ["Notes": Readers.mark(own.flatMap { $0.all("Measure") }.map { $0.folded.map(Readers.mark) ?? "" }.joined(separator: ","))]))
        }
        return info
    }

    // MARK: - Guitar Pro

    static func guitarPro(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        if ZipFile.isZip(bytes) {
            guard let data = try ZipFile(bytes).read("Content/score.gpif") else { throw ReadError.damaged("not a Guitar Pro file") }
            return Reading(info: try guitarPro(data))
        }
        if bytes.starts(with: "BCF") { return Reading(info: try guitarPro(container(bytes))) }
        guard try bytes.text(1, 18) == "FICHIER GUITAR PRO" else { throw ReadError.damaged("not a Guitar Pro file") }
        var info = ProjectInfo(), place = 31
        info.savedBy = "Guitar Pro \(try bytes.text(21, 4))"
        for name in ["Title", "Subtitle", "Artist", "Album"] {
            // The size of the field, then the size of the text in it.
            let size = try bytes.le32(place), length = try bytes.u8(place + 4)
            info.fact(name, try bytes.text(place + 5, length, .windowsCP1252))
            place += 4 + size
        }
        return Reading(info: info)
    }

    /// Notes, beats and bars are lists that point into each other with
    /// numbers given out on every save, so tracks are followed bar by bar.
    private static func guitarPro(_ data: Data) throws -> ProjectInfo {
        let root = try XMLTree.parse(data, folding: ["Note", "Rhythm"])
        guard root.name == "GPIF" else { throw ReadError.damaged("not a Guitar Pro score") }
        var info = ProjectInfo(), counter = Counter()
        info.savedBy = (root.text("GPVersion") ?? root.first("GPRevision")?.text).map { "Guitar Pro \($0)" }
        for (name, title) in [("Title", "Title"), ("Artist", "Artist"), ("Album", "Album"), ("Music", "Composer")] { info.fact(title, root.text("Score/\(name)")) }
        let tempo = root.at("MasterTrack/Automations")?.children.first { $0.text("Type") == "Tempo" }?.text("Value")
        info.fact("Tempo", tempo?.split(separator: " ").first.flatMap { Double($0) }.map(Readers.tempo))
        let bars = root.first("MasterBars")?.children ?? []
        info.fact("Time signature", bars.first?.text("Time"))
        info.fact("Bars", String(bars.count))

        func byID(_ list: String) -> [Substring: XMLNode] { Dictionary((root.first(list)?.children ?? []).compactMap { node in node["id"].map { (Substring($0), node) } }, uniquingKeysWith: { first, _ in first }) }
        func marks(_ list: String) -> [Substring: String] { byID(list).mapValues { $0.folded.map(Readers.mark) ?? "" } }
        let notes = marks("Notes"), rhythms = marks("Rhythms"), voices = byID("Voices")
        let beats = byID("Beats").mapValues { beat in
            beat.children.map { part in
                switch part.name {
                case "Notes": part.text.split(separator: " ").map { notes[$0] ?? "" }.joined(separator: " ")
                case "Rhythm": rhythms[Substring(part["ref"] ?? "")] ?? ""
                default: "\(part.name)=\(part.text)"
                }
            }.joined(separator: ";")
        }
        let content = byID("Bars").mapValues { bar in
            (bar.text("Voices") ?? "").split(separator: " ").compactMap { voices[$0]?.text("Beats") }.map { $0.split(separator: " ").map { beats[$0] ?? "" }.joined(separator: "|") }.joined(separator: "/")
        }
        let rows = bars.map { ($0.text("Bars") ?? "").split(separator: " ") }
        for (index, track) in (root.first("Tracks")?.children ?? []).enumerated() {
            let name = track.text("Name") ?? "Track \(index + 1)"
            let own = rows.map { $0.indices.contains(index) ? Readers.mark(content[$0[index]] ?? "") : "" }
            info.add(.init(id: counter.id("track/\(name)"), kind: "track", name: name, marks: ["Notes": Readers.mark(own.joined(separator: ","))]))
        }
        return info
    }

    /// Guitar Pro 6: a small file system, usually packed bit by bit.
    private static func container(_ bytes: Bytes) throws -> Data {
        var bytes = bytes
        if bytes.starts(with: "BCFZ") {
            let size = try bytes.le32(4)
            guard size <= Inflate.limit, size / 4096 <= bytes.count else { throw ReadError.tooLarge }
            var result: [UInt8] = [], place = 64
            let body = bytes
            result.reserveCapacity(size)
            func bit() throws -> Int {
                defer { place += 1 }
                return try body.u8(place >> 3) >> (7 - place & 7) & 1
            }
            func bits(_ count: Int, lowFirst: Bool) throws -> Int {
                var value = 0
                for i in 0..<count { value |= try bit() << (lowFirst ? i : count - 1 - i) }
                return value
            }
            while result.count < size {
                if try bit() == 1 {
                    let width = try bits(4, lowFirst: false), offset = try bits(width, lowFirst: true), length = try bits(width, lowFirst: true)
                    guard offset <= result.count, offset > 0 else { throw ReadError.damaged("packed score") }
                    let from = result.count - offset
                    for i in 0..<min(length, offset) { result.append(result[from + i]) }
                    if length == 0 { continue }
                } else {
                    for _ in 0..<(try bits(2, lowFirst: true)) { result.append(UInt8(try bits(8, lowFirst: false))) }
                }
            }
            bytes = Bytes(Data(result))
        }
        guard bytes.starts(with: "BCFS") else { throw ReadError.damaged("container") }
        // Addresses count from after the four letters.
        let files = try bytes.from(4), sector = 0x1000
        for place in stride(from: sector, to: files.count - sector + 1, by: sector) where (try? files.le32(place)) == 2 {
            guard try files.cString(place + 4, limit: 127) == "score.gpif" else { continue }
            let size = try files.le32(place + 0x8c)
            var data = Data(), entry = place + 0x94
            while data.count < size, entry < place + sector - 3 {
                let number = try files.le32(entry)
                if number == 0 { break }
                guard number < files.count / sector + 1 else { throw ReadError.damaged("container") }
                data.append(try files.slice(number * sector, min(sector, size - data.count, files.count - min(files.count, number * sector))).data)
                entry += 4
            }
            return data
        }
        throw ReadError.damaged("no score")
    }

    // MARK: - Dorico, Finale and Sibelius

    /// Only the summary: the score itself has no description.
    static func dorico(_ source: Source) throws -> Reading {
        let zip = try ZipFile(source.bytes())
        guard zip.entries.contains(where: { $0.name.hasPrefix("score.") }) else { throw ReadError.damaged("not a Dorico project") }
        var info = ProjectInfo()
        let about = xml(zip, "supplementary_data/scoreinfo/scoreinfo.xml")
        func value(_ names: String...) -> String? { names.lazy.compactMap { about?.descendants($0).first?.text }.first { !$0.isEmpty } }
        info.savedBy = value("lastSavedVersion").map { "Dorico \($0)" } ?? "Dorico"
        info.fact("Title", value("title", "kTitle"))
        info.fact("Composer", value("composer", "kComposer"))
        return Reading(info: info, preview: (try? zip.read("supplementary_data/preview/preview.png")).flatMap { $0 })
    }

    static func finale(_ source: Source) throws -> Reading {
        let zip = try ZipFile(source.bytes())
        guard let about = xml(zip, "NotationMetadata.xml") else { throw ReadError.damaged("not a Finale file") }
        var info = ProjectInfo()
        let file = about.name == "fileInfo" ? about : about.descendants("fileInfo").first
        info.savedBy = file?.text("creatorString") ?? "Finale"
        for (name, title) in [("title", "Title"), ("subtitle", "Subtitle"), ("composer", "Composer"), ("arranger", "Arranger"), ("lyricist", "Lyricist"), ("keySignature", "Key")] { info.fact(title, file?.text(name)) }
        info.fact("Length", file?.text("scoreDuration").flatMap(Double.init).map(Readers.duration))
        return Reading(info: info)
    }

    static func sibelius(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: [0x0f] + Array("SIBELIUS".utf8)) else { throw ReadError.damaged("not a Sibelius score") }
        let names = [0x08: "2", 0x0a: "3", 0x1b: "4", 0x2d: "5", 0x36: "6", 0x39: "7", 0x3d: "7.5", 0x3e: "8.1", 0x3f: "8.6", 0x40: "2020.3", 0x41: "2022.7", 0x42: "2022.12", 0x43: "2023.5", 0x44: "2024"]
        var info = ProjectInfo()
        info.savedBy = names[try bytes.be16(10)].map { "Sibelius \($0) or later" } ?? "Sibelius"
        return Reading(info: info)
    }
}
