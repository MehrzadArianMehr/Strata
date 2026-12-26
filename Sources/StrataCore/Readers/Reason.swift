import Foundation

/// Reason songs: pages of a small store that keeps this save and the one
/// before it. Most versions encrypt all but a summary.
enum Reason {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.starts(with: "X15_FILE") else { throw ReadError.damaged("not a Reason song") }
        let page = try bytes.be32(8)
        guard page > 0, page <= 16 << 20 else { throw ReadError.damaged("page size") }
        func place(_ number: Int) throws -> Int {
            let (offset, isTooLarge) = number.multipliedReportingOverflow(by: page)
            guard !isTooLarge, offset < bytes.count else { throw ReadError.truncated }
            return 52 + offset
        }
        let isSecond = try bytes.be64(34) > bytes.be64(16)
        let index = try bytes.from(place(bytes.be64(isSecond ? 42 : 24)))
        var entry = 12, song: Data?
        for _ in 0..<min(try index.be32(8), 10_000) where song == nil {
            let stream = try index.be32(entry), size = try index.be64(entry + 4), pages = try index.be64(entry + 12)
            guard pages <= bytes.count / page + 1 else { throw ReadError.damaged("pages") }
            if stream == 1 {
                var data = Data()
                for number in 0..<pages {
                    let start = try place(index.be64(entry + 20 + number * 8))
                    data.append(try bytes.slice(start, min(page, size - data.count, bytes.count - start)).data)
                }
                song = data
            }
            entry += 24 + pages * 8
        }
        guard let song else { throw ReadError.damaged("song") }
        return Reading(info: try read(Bytes(song)))
    }

    private struct Chunk { let tag: String, kind: String, body: Bytes }

    private static func chunks(_ body: Bytes) -> [Chunk] {
        var found: [Chunk] = [], place = 0
        while place + 8 <= body.count, found.count < 1_000_000 {
            guard let tag = try? body.text(place, 4), let size = try? body.be32(place + 4), let inside = try? body.slice(place + 8, size) else { break }
            // These hold more chunks, after a name for what they are.
            if ["FORM", "CAT ", "LIST"].contains(tag), let kind = try? inside.text(0, 4), let rest = try? inside.from(4) { found.append(Chunk(tag: tag, kind: kind, body: rest)) } else { found.append(Chunk(tag: tag, kind: "", body: inside)) }
            place += 8 + size + size % 2
        }
        return found
    }

    private static func read(_ song: Bytes) throws -> ProjectInfo {
        guard let form = chunks(song).first(where: { $0.kind == "X15S" }) else { throw ReadError.damaged("song") }
        var info = ProjectInfo(), key = "", facts: [String: Bytes] = [:]
        let parts = chunks(form.body)
        for chunk in parts.first(where: { $0.kind == "WWWI" }).map({ chunks($0.body) }) ?? [] {
            for part in chunk.kind.isEmpty ? [chunk] : chunks(chunk.body) {
                if part.tag == "WWID" { key = text(part.body) } else if part.tag == "BODY" { facts[key] = part.body }
            }
        }
        info.savedBy = facts["PROGRAMVERSION"].map { "Reason \(text($0))" }
        info.fact("Tempo", facts["SONGTEMPO"].flatMap(number).map { Readers.tempo($0 / 1000) })
        info.fact("Length", facts["SONGLENGTHMS"].flatMap(number).map { Readers.duration($0 / 1000) })

        guard let body = parts.first(where: { $0.tag == "BODY" })?.body, body.starts(with: "RS1250") || body.starts(with: "RS1300"), let inside = try? body.from(128) else {
            info.isPartial = true
            return info
        }
        var stack = Array(chunks(inside).reversed())
        while let chunk = stack.popLast() {
            stack.append(contentsOf: chunk.kind.isEmpty ? [] : chunks(chunk.body).reversed())
            guard chunk.tag == "DESC", let id = try? chunk.body.be32(6), let length = try? chunk.body.be32(10), length > 0, length < 1024, let name = try? chunk.body.text(14, length, .utf8), !name.isEmpty else { continue }
            info.add(.init(id: "device/\(id)", kind: "device", name: name.trimmingCharacters(in: .init(charactersIn: "\0"))))
        }
        return info
    }

    private static func text(_ body: Bytes) -> String {
        let hasLength = (try? body.be32(0)).map { $0 > 0 && $0 <= body.count - 4 } == true
        return String(decoding: body.buffer.dropFirst(hasLength ? 4 : 0).prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func number(_ body: Bytes) -> Double? { Double(text(body)) ?? (body.count == 4 ? (try? body.be32(0)).map(Double.init) : nil) }
}
