import CoreGraphics
import Foundation

/// Illustrator documents: a PDF that also holds the drawing the way
/// Illustrator wants it. Up to version 8 they were PostScript text.
struct Illustrator {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        guard bytes.count > 8 else { throw ReadError.truncated }
        var document = Illustrator(source: source)
        if bytes.starts(with: "%!PS") {
            guard bytes.find("%%EOF", from: max(0, bytes.count - 4096)) != nil else { throw ReadError.truncated }
            document.addHeader(bytes)
            document.addLayers(bytes)
            return Reading(info: document.info)
        }
        guard bytes.starts(with: "%PDF-") else { throw ReadError.damaged("not an Illustrator file") }
        return try document.read(bytes)
    }

    private let source: Source
    private var info = ProjectInfo()

    private init(source: Source) { self.source = source }

    private mutating func read(_ bytes: Bytes) throws -> Reading {
        guard bytes.find("%%EOF", from: max(0, bytes.count - 2048)) != nil else { throw ReadError.truncated }
        guard let data = try? Data(contentsOf: source.file, options: .alwaysMapped), let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider), let first = document.page(at: 1) else { throw ReadError.damaged("PDF") }
        let packet = document.catalog.flatMap { Self.stream($0, "Metadata") }.flatMap { XMP($0) } ?? XMP.find(in: bytes)
        info.savedBy = packet?.savedBy
        info.media = (packet?.links ?? []).compactMap { source.locate([$0]) }

        let native = first.dictionary.flatMap { Self.dictionary($0, "PieceInfo") }.flatMap { Self.dictionary($0, "Illustrator") }.flatMap { Self.dictionary($0, "Private") }
        if info.savedBy == nil, let header = native.flatMap({ Self.stream($0, "AIMetaData") }) { addHeader(Bytes(header)) }
        let drawing = native.flatMap(Self.drawing)
        let boards = drawing.map(Self.artboards) ?? []
        let count = min(document.numberOfPages, 2000)
        info.fact("Artboards", String(count))
        if let packet, !packet.fonts.isEmpty { info.fact("Fonts", ProjectInfo.list(packet.fonts)) }
        for index in 0..<count {
            guard let size = document.page(at: index + 1)?.getBoxRect(.cropBox).size, size.width.isFinite, size.height.isFinite else { continue }
            let board = boards.count == count ? boards[index] : nil, name = board?.name ?? "Artboard \(index + 1)"
            // Without an ID of its own, the name is what stays.
            info.add(.init(id: "artboard \(board?.id ?? name)", kind: "artboard", name: name, facts: [.init("Size", "\(Readers.number(size.width)) × \(Readers.number(size.height)) pt")]))
        }
        if let drawing { addLayers(drawing) }
        if !info.items.contains(where: { $0.kind == "layer" }), let catalog = document.catalog { addPDFLayers(catalog) }

        // Saved without a PDF part, the only page is a note that says so.
        let page = first.dictionary.flatMap { Self.stream($0, "Contents") }
        let isNote = page.map { $0.count < 20_000 && Bytes($0).find("Illustrator") != nil } ?? false
        let isSimple = (page?.count ?? 0) < 4 << 20 && bytes.count < 100 << 20
        return Reading(info: info, preview: isNote || !isSimple ? packet?.pictures.first : data)
    }

    // MARK: - PDF

    private static func dictionary(_ parent: CGPDFDictionaryRef, _ key: String) -> CGPDFDictionaryRef? {
        var found: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(parent, key, &found) ? found : nil
    }

    private static func stream(_ parent: CGPDFDictionaryRef, _ key: String) -> Data? {
        var found: CGPDFStreamRef?, format = CGPDFDataFormat.raw
        guard CGPDFDictionaryGetStream(parent, key, &found), let found else { return nil }
        return CGPDFStreamCopyData(found, &format) as Data?
    }

    /// Layers as the PDF has them, when Illustrator's own can't be read.
    private mutating func addPDFLayers(_ catalog: CGPDFDictionaryRef) {
        var groups: CGPDFArrayRef?
        guard let layers = Self.dictionary(catalog, "OCProperties"), CGPDFDictionaryGetArray(layers, "OCGs", &groups), let groups else { return }
        for index in 0..<min(CGPDFArrayGetCount(groups), 5000) {
            var group: CGPDFDictionaryRef?, name: CGPDFStringRef?
            guard CGPDFArrayGetDictionary(groups, index, &group), let group, CGPDFDictionaryGetString(group, "Name", &name), let name, let text = CGPDFStringCopyTextString(name) as String? else { continue }
            info.add(.init(id: "layer \(text)", kind: "layer", name: text))
        }
    }

    // MARK: - Illustrator's own part

    /// The drawing as text. It is cut into blocks, which together make one
    /// packed stream.
    private static func drawing(_ native: CGPDFDictionaryRef) -> Bytes? {
        for prefix in ["AIPrivateData", "AIPDFPrivateData"] {
            var packed = Data(), index = 1
            while index < 100_000, let block = stream(native, "\(prefix)\(index)") {
                packed.append(block)
                guard packed.count < Inflate.limit / 2 else { return nil }
                index += 1
            }
            guard !packed.isEmpty else { continue }
            let bytes = Bytes(packed), limit = Inflate.limit / 2
            if let place = bytes.find("%AI24_ZStandard_Data", limit: 4096) { return (try? bytes.from(place + 20)).flatMap { try? Zstandard.unpack($0, limit: limit) }.map { Bytes($0) } }
            if let place = bytes.find("%AI12_CompressedData", limit: 4096) { return (try? bytes.from(place + 20)).flatMap { try? Inflate.zlib($0, limit: limit) }.map { Bytes($0) } }
            return bytes
        }
        return nil
    }

    private mutating func addHeader(_ bytes: Bytes) {
        guard let place = bytes.find("%%Creator: ", limit: 1 << 16), let line = Self.line(bytes, place + 11) else { return }
        info.savedBy = XMP.withoutSystem(line.replacingOccurrences(of: "(R)", with: "").replacingOccurrences(of: "(TM)", with: ""))
    }

    private static func line(_ bytes: Bytes, _ place: Int) -> String? {
        guard let rest = try? bytes.slice(place, min(1000, bytes.count - place)) else { return nil }
        return String(decoding: rest.buffer.prefix { $0 != 13 && $0 != 10 }, as: UTF8.self)
    }

    /// Text in brackets, as PostScript writes it.
    private static func string(_ line: String) -> String? {
        guard let start = line.firstIndex(of: "("), let end = line.lastIndex(of: ")"), start < end else { return nil }
        return line[line.index(after: start)..<end].replacingOccurrences(of: "\\(", with: "(").replacingOccurrences(of: "\\)", with: ")").replacingOccurrences(of: "\\\\", with: "\\")
    }

    /// Names of the artboards, in the order of the pages.
    private static func artboards(_ drawing: Bytes) -> [(id: String?, name: String)] {
        var boards: [(String?, String)] = [], place = 0
        while boards.count < 2000, let hit = drawing.find("(PositionPoint1)", from: place) {
            place = hit + 16
            // Everything about one artboard is in one short dictionary.
            let start = max(0, hit - 2000), end = drawing.find("; ,", from: hit, limit: 2000) ?? hit
            guard let text = try? drawing.text(start, end - start, .utf8), let entry = text.range(of: "/Dictionary :", options: .backwards).map({ text[$0.upperBound...] }) else { continue }
            let lines = entry.split { $0.isNewline }.map(String.init)
            guard let name = lines.first(where: { $0.hasSuffix("/UnicodeString (Name) ,") }).flatMap({ string($0.replacingOccurrences(of: " /UnicodeString (Name) ,", with: "")) }) else { continue }
            let id = lines.first { $0.hasSuffix("/UnicodeString (ArtboardUUID) ,") }.flatMap { string($0.replacingOccurrences(of: " /UnicodeString (ArtboardUUID) ,", with: "")) }
            boards.append((id, name))
        }
        return boards
    }

    /// Layers lie inside each other like brackets, the lowest first.
    private mutating func addLayers(_ drawing: Bytes) {
        struct Open { let index: Int; var start: Int, parts: [String] = [] }
        let begin = "%AI5_BeginLayer", end = "%AI5_EndLayer"
        var open: [Open] = [], layers: [ProjectInfo.Item] = [], known = Set<String>()
        var nextBegin = drawing.find(begin), nextEnd = drawing.find(end)
        /// The top layer's own artwork ends here, for good or until the layer
        /// inside it is over.
        func close(at place: Int) {
            guard let top = open.last, let inside = try? drawing.slice(top.start, place - top.start) else { return }
            open[open.count - 1].parts.append(Readers.mark(inside))
        }
        while let stop = [nextBegin, nextEnd].compactMap(\.self).min(), layers.count < 5000 {
            if stop == nextBegin {
                close(at: stop)
                var place = stop + begin.utf8.count
                nextBegin = drawing.find(begin, from: place)
                // "1 1 1 1 0 0 1 0 79 128 255 0 50 0 Lb", then "(Layer 1) Ln".
                let lines = Self.head(drawing, place).split { $0.isNewline }.prefix(4)
                let flags = lines.first { $0.hasSuffix("Lb") }?.split(separator: " ") ?? []
                let name = lines.first { $0.hasSuffix(" Ln") }.flatMap { Self.string(String($0)) } ?? "Layer"
                var facts: [ProjectInfo.Fact] = []
                if flags.count >= 4 {
                    if flags[0] == "0" { facts.append(.init("Hidden", "yes")) }
                    if flags[2] == "0" { facts.append(.init("Locked", "yes")) }
                    if flags[3] == "0" { facts.append(.init("Printed", "no")) }
                }
                let parent = open.last.map { layers[$0.index].id }
                // Layers have no number of their own.
                var id = "\(parent ?? "~layer")/\(name)"
                while !known.insert(id).inserted { id += "+" }
                layers.append(.init(id: id, kind: "layer", name: name, parent: parent, facts: facts))
                place = drawing.find(" Ln", from: place, limit: 4096).map { $0 + 3 } ?? place
                open.append(Open(index: layers.count - 1, start: place))
            } else {
                close(at: stop)
                let place = stop + end.utf8.count
                nextEnd = drawing.find(end, from: place)
                if let layer = open.popLast() { layers[layer.index].marks = ["Artwork": Readers.mark(layer.parts.joined(separator: " "))] }
                if !open.isEmpty { open[open.count - 1].start = place }
            }
        }
        // From top to bottom, as in the Layers panel.
        let inside = Dictionary(grouping: layers) { $0.parent ?? "" }
        var next = inside[""] ?? []
        while let layer = next.popLast() {
            info.add(layer)
            next += inside[layer.id] ?? []
        }
    }

    private static func head(_ bytes: Bytes, _ place: Int) -> String { (try? bytes.text(place, min(1500, bytes.count - place), .isoLatin1)) ?? "" }

    /// From top to bottom, as in the Layers panel.
    private mutating func add(_ layer: ProjectInfo.Item, _ all: [ProjectInfo.Item], depth: Int = 0) {
        info.add(layer)
        guard depth < 30 else { return }
        for inner in all.reversed() where inner.parent == layer.id { add(inner, all, depth: depth + 1) }
    }
}
