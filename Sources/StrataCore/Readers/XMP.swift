import Foundation

/// The XML packet that Adobe's apps, and some others, put into their files.
struct XMP {
    /// The app that saved the file last, without the system it ran on.
    private(set) var savedBy: String?
    private(set) var title: String?
    /// JPEG pictures of the pages, in order.
    private(set) var pictures: [Data] = []
    /// Files placed in the document, as far as they are listed.
    private(set) var links: [String] = []
    private(set) var fonts: [String] = []

    init?(_ data: Data) {
        guard let root = try? XMLTree.parse(data) else { return nil }
        // The saves are listed oldest first. Without them there is only the
        // app that made the document.
        let saves = root.descendants("xmpMM:History").flatMap { $0.descendants("rdf:li") }.compactMap { Self.value($0, "stEvt:softwareAgent") }
        savedBy = (saves.last ?? Self.first(root, "xmp:CreatorTool") ?? Self.first(root, "xap:CreatorTool")).map(Self.withoutSystem)
        title = root.descendants("dc:title").first?.descendants("rdf:li").first?.text
        pictures = root.descendants("xmpGImg:image").compactMap { Data(base64Encoded: $0.text, options: .ignoreUnknownCharacters) }.filter { $0.count > 100 }
        fonts = root.descendants("xmpTPg:Fonts").first?.descendants("rdf:li").compactMap { Self.value($0, "stFnt:fontName") } ?? []
        links = ["xmpMM:Manifest", "xmpMM:Ingredients"].flatMap { root.descendants($0) }.flatMap { list in
            list.descendants("stRef:filePath").map(\.text) + (list.descendants("stMfs:reference") + list.descendants("rdf:li")).compactMap { $0["stRef:filePath"] }
        }
    }

    /// The last packet in a file. Those before it belong to placed pictures.
    static func find(in bytes: Bytes) -> XMP? {
        var place = 0, last: XMP?
        while let start = bytes.find("<x:xmpmeta", from: place), let end = bytes.find("</x:xmpmeta>", from: start, limit: 64 << 20) {
            if let data = try? bytes.slice(start, end + 12 - start).data, let packet = XMP(data) { last = packet }
            place = end
        }
        return last
    }

    private static func value(_ node: XMLNode, _ name: String) -> String? {
        node[name] ?? node.first(name)?.text ?? node.descendants("rdf:Description").lazy.compactMap { $0[name] }.first
    }

    private static func first(_ root: XMLNode, _ name: String) -> String? {
        root.descendants("rdf:Description").lazy.compactMap { value($0, name) }.first { !$0.isEmpty }
    }

    /// "Adobe Photoshop 25.0 (20230906.r.9) (Macintosh)" says too much.
    static func withoutSystem(_ name: String) -> String { name.split(separator: " ").prefix { !$0.hasPrefix("(") }.joined(separator: " ") }
}
