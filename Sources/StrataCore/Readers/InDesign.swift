import Foundation

/// InDesign documents. Their inside is secret apart from the XMP packet, but
/// the exchange format .idml, a ZIP file of XML, tells everything.
struct InDesign {
    static func read(_ source: Source) throws -> Reading {
        let bytes = try source.bytes()
        if ZipFile.isZip(bytes) {
            var document = InDesign(source: source, zip: try ZipFile(bytes))
            return try document.read()
        }
        return try readNative(bytes, source)
    }

    // MARK: - .indd

    private static let sign: [UInt8] = [0x06, 0x06, 0xed, 0xf5, 0xd8, 0x1d, 0x46, 0xe5, 0xbd, 0x31, 0xef, 0xe7, 0xfe, 0x74, 0xb7, 0x1d]
    private static let block = 4096

    /// A database in blocks of 4 KB. The first two describe it, and the one
    /// with the higher number counts. Objects that other apps may read, like
    /// the packet, follow after the last block.
    private static func readNative(_ bytes: Bytes, _ source: Source) throws -> Reading {
        guard bytes.starts(with: sign) else { throw bytes.count < 16 ? ReadError.truncated : .damaged("not an InDesign file") }
        let first = try bytes.integer(264, as: UInt64.self, big: false), second = try bytes.integer(block + 264, as: UInt64.self, big: false)
        let blocks = try bytes.le32((second > first ? block : 0) + 280)
        let rest = try bytes.from(blocks * block)
        // Two IDs of 16 and 4 bytes, a class, then the length.
        if rest.starts(with: [0xde, 0x39, 0x39, 0x79]), try rest.le32(24) > rest.count - 32 { throw ReadError.truncated }
        var info = ProjectInfo()
        guard let packet = XMP.find(in: rest) ?? XMP.find(in: bytes) else { return Reading() }
        info.savedBy = packet.savedBy
        info.fact("Title", packet.title)
        if !packet.fonts.isEmpty { info.fact("Fonts", ProjectInfo.list(packet.fonts)) }
        info.media = packet.links.compactMap { source.locate([$0]) }
        // The small pictures are all there is to tell pages apart by.
        if packet.pictures.count > 1 {
            for (index, picture) in packet.pictures.enumerated() { info.add(.init(id: "page \(index + 1)", kind: "page", name: "Page \(index + 1)", marks: ["Look": Readers.mark(picture)])) }
        } else if let picture = packet.pictures.first { info.marks = ["First page": Readers.mark(picture)] }
        return Reading(info: info, preview: packet.pictures.first)
    }

    // MARK: - .idml

    private let source: Source, zip: ZipFile
    private var info = ProjectInfo(), layers: [String: String] = [:], shown = Set<String>()
    private var stories: [String: (text: String, look: String)] = [:]

    private init(source: Source, zip: ZipFile) { self.source = source; self.zip = zip }

    private mutating func read() throws -> Reading {
        let map = try zip.xml("designmap.xml")
        guard map.name == "Document" else { throw ReadError.damaged("not an InDesign document") }
        let packet = (try? zip.read("META-INF/metadata.xml")).flatMap { $0 }.flatMap { XMP($0) }
        info.savedBy = packet?.savedBy
        if let page = (try? zip.xml("Resources/Preferences.xml"))?.descendants("DocumentPreference").first, let width = page["PageWidth"].flatMap(Double.init), let height = page["PageHeight"].flatMap(Double.init) {
            // InDesign counts in points.
            info.fact("Page size", "\(Readers.number(width / 72 * 25.4, 1)) × \(Readers.number(height / 72 * 25.4, 1)) mm")
        }
        for story in map.all("idPkg:Story") { try? readStory(story["src"]) }
        let spreads = map.all("idPkg:Spread").compactMap { $0["src"].flatMap { try? zip.xml($0) }?.first("Spread") }
        let masters = map.all("idPkg:MasterSpread").compactMap { $0["src"].flatMap { try? zip.xml($0) }?.first("MasterSpread") }
        info.fact("Pages", String(spreads.reduce(0) { $0 + $1.all("Page").count }))
        info.fact("Words", String(stories.values.reduce(0) { $0 + $1.text.split { $0.isWhitespace }.count }))
        for layer in map.all("Layer").reversed() {
            guard let id = layer["Self"] else { continue }
            layers[id] = layer["Name"]
            var facts: [ProjectInfo.Fact] = []
            if layer["Visible"] == "false" { facts.append(.init("Hidden", "yes")) }
            if layer["Locked"] == "true" { facts.append(.init("Locked", "yes")) }
            if layer["Printable"] == "false" { facts.append(.init("Printed", "no")) }
            info.add(.init(id: id, kind: "layer", name: layer["Name"] ?? "Layer", facts: facts))
        }
        for spread in spreads { add(spread, prefix: "Page ") }
        for spread in masters { add(spread, prefix: "Parent page ") }
        for (key, file) in [("Paragraph and character styles", "Resources/Styles.xml"), ("Swatches", "Resources/Graphic.xml")] {
            if let data = try? zip.read(file) { info.marks = (info.marks ?? [:]).merging([key: Readers.mark(data)]) { $1 } }
        }
        return Reading(info: info, preview: packet?.pictures.first)
    }

    private mutating func readStory(_ file: String?) throws {
        guard let file, let story = try zip.xml(file).first("Story"), let id = story["Self"] else { return }
        var text = "", look = ""
        func walk(_ node: XMLNode, _ depth: Int) {
            for child in node.children where depth < 60 {
                switch child.name {
                case "Content": text += child.text + " "
                case "Br": text += " "
                case "ParagraphStyleRange", "CharacterStyleRange": look += child.attributes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ") + ";"
                default: break
                }
                walk(child, depth + 1)
            }
        }
        walk(story, 0)
        stories[id] = (text, look)
    }

    /// Pages side by side share a spread, and so do the frames on them.
    private mutating func add(_ spread: XMLNode, prefix: String) {
        let pages = spread.all("Page")
        guard let id = spread["Self"] else { return }
        let names = pages.map { $0["Name"] ?? "" }
        let name = prefix.hasPrefix("Parent") ? spread["Name"] ?? "Parent page" : names.count < 2 ? "\(prefix)\(names.first ?? "")" : "Pages \(names.joined(separator: "–"))"
        info.add(.init(id: id, kind: prefix.hasPrefix("Parent") ? "parent page" : names.count < 2 ? "page" : "spread", name: name))
        for child in spread.children { add(child, parent: id, depth: 0) }
    }

    private static let shapes = ["TextFrame": "text frame", "Rectangle": "frame", "Oval": "ellipse", "Polygon": "shape", "GraphicLine": "line", "Group": "group"]
    private static let pictures: Set<String> = ["Image", "EPS", "PDF", "ImportedPage", "WMF", "PICT"]

    private mutating func add(_ node: XMLNode, parent: String, depth: Int) {
        guard let kind = Self.shapes[node.name], let id = node["Self"], depth < 40 else { return }
        var kindName = kind, name = node["Name"].flatMap { $0 == "$ID/" || $0.isEmpty ? nil : $0 }, facts: [ProjectInfo.Fact] = [], marks: [String: String] = [:]
        if node["Visible"] == "false" { facts.append(.init("Hidden", "yes")) }
        if let story = node["ParentStory"], let content = stories[story], shown.insert(story).inserted {
            // Linked frames share one story. It counts for the first one.
            Readers.add(text: content.text, to: &facts, &marks)
            marks["Formatting"] = Readers.mark(content.look)
            name = name ?? facts.first { $0.name == "Text" }.map { String($0.value.prefix(40)) }
        }
        if let picture = node.children.first(where: { Self.pictures.contains($0.name) }) {
            kindName = "picture"
            if let link = picture.first("Link"), let address = link["LinkResourceURI"] {
                let path = address.hasPrefix("file:") ? URL(string: address)?.path ?? address : address
                if let found = source.locate([path]) { info.media.append(found) }
                name = name ?? (path as NSString).lastPathComponent
                facts.append(.init("File", (path as NSString).lastPathComponent))
            }
            if let place = picture["ItemTransform"] { marks["Crop"] = Readers.mark(place) }
        }
        if let layer = node["ItemLayer"].flatMap({ layers[$0] }) { facts.append(.init("Layer", layer)) }
        // The place on the page and the outline.
        let outline = node.at("Properties/PathGeometry")?.descendants("PathPointType").map { $0["Anchor"] ?? "" }.joined(separator: " ") ?? ""
        marks["Position"] = node["ItemTransform"].map { Readers.mark($0) }
        marks["Shape"] = outline.isEmpty ? nil : Readers.mark(outline)
        let look = node.attributes.filter { $0.key.hasPrefix("Fill") || $0.key.hasPrefix("Stroke") || $0.key == "AppliedObjectStyle" }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        marks["Color or line"] = look.isEmpty ? nil : Readers.mark(look)
        info.add(.init(id: id, kind: kindName, name: name ?? kindName.prefix(1).uppercased() + kindName.dropFirst(), parent: parent, facts: facts, marks: marks))
        for child in node.children { add(child, parent: id, depth: depth + 1) }
    }
}
