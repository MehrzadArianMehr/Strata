import Foundation

/// Bitwig Studio projects. Objects are written with numbers instead of names
/// and without lengths, and the numbers grow with every version, so this only
/// picks out the few fields that keep their meaning.
enum Bitwig {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: "BtWg") else { throw ReadError.damaged("not a Bitwig project") }
        var info = ProjectInfo(), counter = Counter()
        let packed = Int(try bytes.text(24, 16), radix: 16).flatMap { $0 > 40 && $0 < bytes.count ? $0 : nil }
        let song = try bytes.slice(0, packed ?? bytes.count)
        if let place = song.find("application_version_name"), try song.u8(place + 24) == 8, let version = text(song, place + 25) { info.savedBy = "Bitwig Studio \(version)" }
        if let place = song.find("TEMPO") {
            for offset in place + 5..<place + 205 where (try? song.u8(offset)) == 7 {
                if let value = try? song.double(offset + 1, big: true), (20...999).contains(value) { info.fact("Tempo", Readers.tempo(value)); break }
            }
        }
        // Tracks and plug-ins, by the number of the field that has their name.
        for (field, kind) in [([0, 0, 0x01, 0x5b, 8] as [UInt8], "track"), ([0, 0, 0, 0x9a, 8], "device")] {
            var place = 0
            while let hit = find(field, in: song, from: place) {
                place = hit + field.count
                guard let name = text(song, place), !name.isEmpty else { continue }
                info.add(.init(id: counter.id("\(kind)/\(name)"), kind: kind, name: name))
            }
        }
        if let packed, let zip = try? ZipFile(bytes.from(packed)) {
            let states = zip.entries.filter { $0.name.hasPrefix("plugin-states/") }
            info.marks = ["Plug-in settings": Readers.mark(states.compactMap { try? zip.read($0) }.map(Readers.mark).sorted().joined(separator: ","))]
        }
        return Reading(info: info)
    }

    private static func find(_ pattern: [UInt8], in bytes: Bytes, from place: Int) -> Int? {
        guard place < bytes.count, let base = bytes.buffer.baseAddress, let hit = memmem(base + place, bytes.count - place, pattern, pattern.count) else { return nil }
        return UnsafeRawPointer(hit) - base
    }

    /// The top bit of the length tells UTF-16.
    private static func text(_ bytes: Bytes, _ place: Int) -> String? {
        guard let size = try? bytes.be32(place) else { return nil }
        let length = size & 0x7fff_ffff, isWide = size > 0x7fff_ffff
        guard length < 1024, let data = try? bytes.slice(place + 4, isWide ? length * 2 : length).data, let text = String(data: data, encoding: isWide ? .utf16BigEndian : .utf8) else { return nil }
        return text.unicodeScalars.contains { $0.value < 32 } ? nil : text
    }
}
