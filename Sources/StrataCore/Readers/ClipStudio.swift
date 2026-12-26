import Foundation

/// Clip Studio Paint files: a few chunks, one of them an SQLite database that
/// knows everything but the pixels.
struct ClipStudio {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.count >= 64 else { throw ReadError.truncated }
        guard bytes.starts(with: "CSFCHUNK") else { throw ReadError.damaged("not a Clip Studio file") }
        guard try bytes.be64(8) <= bytes.count else { throw ReadError.truncated }
        var place = 24, database: Bytes?
        while place + 16 <= bytes.count {
            let length = try bytes.be64(place + 8)
            if try bytes.text(place, 8) == "CHNKSQLi" { database = try bytes.slice(place + 16, length) }
            // Lengths come from the file, so they may be anything.
            guard length <= bytes.count - place - 16 else { throw ReadError.truncated }
            place += 16 + length
        }
        guard let database else { throw ReadError.damaged("the database is missing") }
        var file = ClipStudio(bytes: bytes, database: try Database(inside: database.data))
        let preview = try? file.database.rows("SELECT ImageData FROM CanvasPreview ORDER BY length(ImageData) DESC LIMIT 1") { $0.blob(0) }.first
        // Without the layers there is still the picture.
        do { try file.read() } catch { return Reading(preview: preview ?? nil) }
        return Reading(info: file.info, preview: preview ?? nil)
    }

    private struct Layer { let id: Int, name: String, type: Int, folder: Int, child: Int, next: Int, isVisible: Bool, opacity: Double, mode: Int, isClipped: Bool, lock: Int, text: String? }

    private let bytes: Bytes, database: Database
    private var info = ProjectInfo()

    private init(bytes: Bytes, database: Database) { self.bytes = bytes; self.database = database }

    private static let modes = [
        1: "darken", 2: "multiply", 3: "color burn", 4: "linear burn", 5: "subtract", 6: "darker color", 7: "lighten", 8: "screen", 9: "color dodge", 10: "glow dodge", 11: "add", 12: "add glow", 13: "lighter color", 14: "overlay", 15: "soft light", 16: "hard light", 17: "vivid light", 18: "linear light",
        19: "pin light", 20: "hard mix", 21: "difference", 22: "exclusion", 23: "hue", 24: "saturation", 25: "color", 26: "brightness", 30: "through", 36: "divide",
    ]

    /// Every version has other columns. Those that are missing read as null.
    private func rows<T>(_ table: String, _ columns: [String], _ read: (Database.Row) throws -> T) throws -> [T] {
        let known = Set(try database.rows("PRAGMA table_info(\(table))") { $0.text(1) ?? "" })
        return try database.rows("SELECT \(columns.map { known.contains($0) ? $0 : "NULL" }.joined(separator: ", ")) FROM \(table) LIMIT 100000", [], read)
    }

    private mutating func read() throws {
        let canvases = try rows("Canvas", ["CanvasWidth", "CanvasHeight", "CanvasResolution", "CanvasRootFolder"]) { ($0.real(0), $0.real(1), $0.real(2), $0.int(3)) }
        if let canvas = canvases.first {
            info.fact("Size", "\(Readers.number(canvas.0)) × \(Readers.number(canvas.1))")
            if canvas.2 > 0 { info.fact("Resolution", "\(Readers.number(canvas.2)) ppi") }
        }
        let columns = ["MainId", "LayerName", "LayerType", "LayerFolder", "LayerFirstChildIndex", "LayerNextIndex", "LayerVisibility", "LayerOpacity", "LayerComposite", "LayerClip", "LayerLock", "TextLayerString"]
        let all = try rows("Layer", columns) { row in
            Layer(id: row.int(0), name: row.text(1) ?? "", type: row.int(2), folder: row.int(3), child: row.int(4), next: row.int(5), isVisible: row.int(6) & 1 == 1, opacity: Double(row.int(7)) / 256, mode: row.int(8), isClipped: row.int(9) != 0, lock: row.int(10), text: row.text(11))
        }
        let layers = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pixels = checksums("LayerRenderMipmap"), masks = checksums("LayerLayerMaskMipmap")
        guard let root = canvases.first.flatMap({ layers[$0.3] }) ?? all.first(where: { $0.type == 256 }) else { return }
        var known: Set<Int> = [root.id]
        /// From the lowest up, each naming the next.
        func inside(_ folder: Layer) -> [Layer] {
            var found: [Layer] = [], next = folder.child
            while let layer = layers[next], known.insert(next).inserted {
                found.append(layer)
                next = layer.next
            }
            return found
        }
        var open = inside(root).map { ($0, String?.none) }
        while let (layer, parent) = open.popLast() {
            add(layer, parent, pixels[layer.id], masks[layer.id])
            if layer.folder & 1 == 1 { open += inside(layer).map { ($0, String(layer.id)) } }
        }
    }

    private mutating func add(_ layer: Layer, _ parent: String?, _ pixels: String?, _ mask: String?) {
        let kind = layer.folder & 1 == 1 ? "folder" : layer.type == 1584 ? "paper" : layer.type & 4096 != 0 ? "correction layer" : layer.text != nil ? "text layer" : "layer"
        var facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
        if let text = layer.text { Readers.add(text: text, to: &facts, &marks) } else { marks["Pixels"] = pixels }
        if !layer.isVisible { facts.append(.init("Hidden", "yes")) }
        if layer.lock & 1 == 1 { facts.append(.init("Locked", "yes")) }
        if layer.lock & 16 != 0 { facts.append(.init("Alpha lock", "yes")) }
        if layer.opacity < 0.995 { facts.append(.init("Opacity", Readers.percent(layer.opacity))) }
        if let mode = Self.modes[layer.mode] { facts.append(.init("Blend mode", mode)) }
        if layer.isClipped { facts.append(.init("Clipping mask", "yes")) }
        marks["Mask"] = mask
        info.add(.init(id: String(layer.id), kind: kind, name: layer.name.isEmpty ? kind : layer.name, parent: parent, facts: facts, marks: marks))
    }

    /// The way from a layer to its pixels: it has a set of sizes, whose
    /// largest names a chunk, whose place is in one more table.
    private func checksums(_ column: String) -> [Int: String] {
        let path = """
        SELECT Layer.MainId, ExternalChunk.Offset FROM Layer JOIN Mipmap ON Mipmap.MainId = Layer.\(column) JOIN MipmapInfo ON MipmapInfo.MainId = Mipmap.BaseMipmapInfo
        JOIN Offscreen ON Offscreen.MainId = MipmapInfo.Offscreen JOIN ExternalChunk ON ExternalChunk.ExternalID = Offscreen.BlockData LIMIT 100000
        """
        let places = (try? database.rows(path) { ($0.int(0), $0.int(1)) }) ?? []
        return Dictionary(places.compactMap { layer, place in
            guard (try? bytes.text(place, 8)) == "CHNKExta", let length = try? bytes.be64(place + 8), let chunk = try? bytes.slice(place + 16, length), let name = try? chunk.be64(0), let content = try? chunk.from(min(name, chunk.count) + 8) else { return nil }
            return (layer, Readers.mark(content))
        }, uniquingKeysWith: { first, _ in first })
    }
}
