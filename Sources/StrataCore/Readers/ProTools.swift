import Foundation

/// Pro Tools sessions: blocks inside blocks, with a simple scramble on top.
/// Tempo and mixer aren't understood by anyone outside Avid.
struct ProTools {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: [3] + Array("0010111100101011".utf8)) else { throw ReadError.damaged("not a Pro Tools session") }
        let session = try ProTools(bytes)
        return Reading(info: session.info(source))
    }

    private let data: Bytes, isBig: Bool
    private var blocks: [(type: Int, body: Bytes)] = []

    private init(_ bytes: Bytes) throws {
        guard bytes.count <= Inflate.limit else { throw ReadError.tooLarge }
        isBig = try bytes.u8(0x11) == 1
        let kind = try bytes.u8(0x12), value = try bytes.u8(0x13)
        guard let factor = [1: 53, 5: 11][kind], let step = (0..<256).first(where: { $0 * factor & 0xff == value }) else { throw ReadError.unsupported("scramble") }
        // One key byte for every byte, or for every 4096.
        let step2 = kind == 5 ? -step & 0xff : step
        let keys = (0..<256).map { UInt8($0 * step2 & 0xff) }
        var plain = bytes.data
        plain.withUnsafeMutableBytes { buffer in
            for i in 0x14..<max(0x14, buffer.count) { buffer[i] ^= keys[(kind == 5 ? i >> 12 : i) & 0xff] }
        }
        data = Bytes(plain)
        var place = 0x14
        while place < data.count {
            guard let (type, body) = block(data, place) else { throw blocks.isEmpty ? ReadError.damaged("blocks") : ReadError.truncated }
            blocks.append((type, body))
            place += 7 + body.count
        }
    }

    private func u16(_ bytes: Bytes, _ place: Int) throws -> Int { try isBig ? bytes.be16(place) : bytes.le16(place) }
    private func u32(_ bytes: Bytes, _ place: Int) throws -> Int { try isBig ? bytes.be32(place) : bytes.le32(place) }

    private func block(_ bytes: Bytes, _ place: Int) -> (type: Int, body: Bytes)? {
        guard (try? bytes.u8(place)) == 0x5a, let kind = try? u16(bytes, place + 1), kind < 256, let size = try? u32(bytes, place + 3), size >= 2,
              let body = try? bytes.slice(place + 7, size), let type = try? u16(body, 0) else { return nil }
        return (type, body)
    }

    /// Blocks of one type directly inside. Others may stand between them.
    private func inside(_ body: Bytes, _ type: Int) -> [Bytes] {
        var found: [Bytes] = [], place = 2
        while place + 9 <= body.count {
            guard let inner = block(body, place) else { place += 1; continue }
            if inner.type == type { found.append(inner.body) }
            place += 7 + inner.body.count
        }
        return found
    }

    private func text(_ body: Bytes, _ place: Int) -> (String, end: Int)? {
        guard let length = try? u32(body, place), length > 0, length < 1024, let data = try? body.slice(place + 4, length).data else { return nil }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .macOSRoman) ?? ""
        return text.isEmpty || text.unicodeScalars.contains { $0.value < 32 } ? nil : (text, place + 4 + length)
    }

    private func info(_ source: Source) -> ProjectInfo {
        var info = ProjectInfo(), counter = Counter(), seen = Set<String>()
        info.savedBy = "Pro Tools"
        func all(_ type: Int) -> [Bytes] { blocks.filter { $0.type == type }.map(\.body) }
        if let rate = all(0x1028).first.flatMap({ try? u32($0, 4) }), (8000...384_000).contains(rate) { info.fact("Sample rate", Readers.sampleRate(Double(rate))) }
        for track in all(0x2519).flatMap({ inside($0, 0x251a) }) {
            guard let (name, end) = text(track, 4), let id = try? track.slice(end + 2, 16).buffer.map({ String(format: "%02x", $0) }).joined(), seen.insert(id).inserted else { continue }
            info.add(.init(id: id, kind: "track", name: name))
        }
        if info.items.isEmpty {
            // Before Pro Tools 11 or so, tracks had only names.
            for track in all(0x1015).flatMap({ inside($0, 0x1014) }) { if let (name, _) = text(track, 2) { info.add(.init(id: counter.id("track/\(name)"), kind: "track", name: name)) } }
        }
        info.fact("Tracks", info.items.isEmpty ? nil : String(info.items.count))
        for list in all(0x1004) {
            guard let count = try? u32(list, 2) else { continue }
            for names in inside(list, 0x103a) {
                var place = 11
                for _ in 0..<min(count * 4, 100_000) {
                    guard let (name, end) = text(names, place) else { break }
                    // Folders and clip groups are in the same list.
                    if [".wav", ".aif", ".aiff", ".mxf", ".sd2"].contains(where: name.lowercased().hasSuffix), let path = source.locate(["Audio Files/\(name)", name]) { info.media.append(path) }
                    place = end + 9
                }
            }
        }
        for clips in all(0x100b) + all(0x262a) {
            let names = (inside(clips, 0x1008) + inside(clips, 0x2629)).compactMap { text($0, 11)?.0 }
            info.fact("Clips", names.isEmpty ? nil : String(names.count))
            for name in names { info.add(.init(id: counter.id("clip/\(name)"), kind: "clip", name: name)) }
        }
        return info
    }
}
