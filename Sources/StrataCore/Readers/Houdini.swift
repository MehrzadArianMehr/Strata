import Foundation

/// Houdini scenes: an archive with a few small text files for every node.
///
/// Nodes have no permanent ID. Their path is unique, so a renamed node is a
/// removed and an added one.
struct Houdini {
    static func read(_ source: Source) throws -> Reading {
        var houdini = Houdini(source: source, bytes: try source.bytes())
        try houdini.unpack()
        houdini.finish()
        return Reading(info: houdini.info)
    }

    private struct Node {
        var type: String?, inputs: [String] = [], isOff = false
        var settings: [String: String] = [:], marks: [String: String] = [:]
    }

    private let source: Source, bytes: Bytes
    private var info = ProjectInfo(), nodes: [String: Node] = [:]

    private init(source: Source, bytes: Bytes) { (self.source, self.bytes) = (source, bytes) }

    /// The old portable cpio format, with all numbers as octal text.
    private mutating func unpack() throws {
        func number(_ place: Int, _ length: Int) throws -> Int {
            guard let number = Int(try bytes.text(place, length), radix: 8), number >= 0 else { throw ReadError.damaged("cpio header") }
            return number
        }
        var place = 0
        while true {
            guard try bytes.text(place, 6) == "070707" else { throw ReadError.damaged("cpio header") }
            let nameLength = try number(place + 59, 6), length = try number(place + 65, 11), start = place + 76 + nameLength
            guard nameLength <= bytes.count - place - 76, length <= bytes.count - start else { throw ReadError.truncated }
            let name = try bytes.text(place + 76, max(0, nameLength - 1), .utf8)
            if name == "TRAILER!!!" { return }
            take(name, try bytes.slice(start, length))
            place = start + length
        }
    }

    private mutating func take(_ name: String, _ content: Bytes) {
        guard content.count < 64 << 20 else { return }
        withExtendedLifetime(content) {
            switch name {
            case ".start":
                for line in lines(content) where line.count >= 2 {
                    if line[0] == "fps" { info.fact("Frame rate", Double(line[1]).map(Readers.rate)) }
                    if line[0] == "frange", line.count >= 3 { info.fact("Frames", "\(line[1])–\(line[2])") }
                }
            case ".variables":
                for line in lines(content) where line.contains("_HIP_SAVEVERSION") { info.savedBy = line.last.map { "Houdini \($0.trimmingCharacters(in: ["'", "\""]))" } }
            case ".hou.session" where content.count > 0:
                info.add(.init(id: name, kind: "script", name: "Python session", marks: ["Text": Readers.mark(content)]))
            default:
                guard !name.hasPrefix("."), let dot = name.lastIndex(of: "."), nodes.count < 200_000 else { return }
                let path = String(name[..<dot]), part = name[dot...].dropFirst()
                guard ["init", "def", "parm", "chn"].contains(part) else { return }
                var node = nodes[path] ?? Node()
                switch part {
                case "init": node.type = lines(content).first { $0.first == "type" }?.last
                case "def": define(&node, content)
                case "chn": if content.count > 8 { node.marks["Channels"] = Readers.mark(content) }
                default: set(&node, content)
                }
                nodes[path] = node
            }
        }
    }

    private func lines(_ content: Bytes) -> [[String]] {
        String(decoding: content.buffer, as: UTF8.self).split(separator: "\n").map { $0.split { $0 == " " || $0 == "\t" }.map(String.init) }
    }

    /// What a node is connected to and whether it is bypassed. The rest is
    /// its place on the screen and who changed it when.
    private func define(_ node: inout Node, _ content: Bytes) {
        var words = Words(content.buffer), last = ""
        while let word = words.next() {
            if word.is("bypass"), let state = words.next() { node.isOff = state.text == "on" }
            // "0 grid1 0 1 "input1"" for every input.
            if word.is("{"), ["inputsNamed3", "inputsNamed", "inputs"].contains(last) {
                while let index = words.next(), !index.is("}") {
                    if Int(index.text) != nil, let input = words.peek(), !input.isQuoted, Int(input.text) == nil, !input.is("}") { node.inputs.append(input.text) }
                }
            }
            last = word.text
        }
    }

    /// Every setting is a name, some flags in brackets and values in round
    /// ones.
    private func set(_ node: inout Node, _ content: Bytes) {
        var words = Words(content.buffer), name = ""
        while let word = words.next() {
            if word.is("[") { while let flag = words.next(), !flag.is("]") {} } else if word.is("(") {
                var values: [String] = [], isLinked = false
                while let value = words.next(), !value.is(")") {
                    // A keyframed or computed value names its channel instead.
                    if value.is("[") { while let part = words.next(), !part.is("]") {}; isLinked = true; values.append("animated"); continue }
                    if values.count < 16 { values.append(value.isQuoted ? value.text : Double(value.text).map { Readers.number($0, 4) } ?? value.text) }
                }
                guard !name.isEmpty, node.settings.count < 400, name != "folder0" else { continue }
                let text = values.joined(separator: ", ")
                if text.count > 200 { node.marks[readable(name)] = Readers.mark(text) } else { node.settings[name] = values.count > 1 || isLinked && values.count > 1 ? "(\(text))" : text }
            } else { name = word.text }
        }
    }

    // MARK: - Result

    private mutating func finish() {
        info.fact("Nodes", String(nodes.count { $0.value.type != nil }))
        for (path, node) in nodes.sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
            guard let type = node.type, let slash = path.lastIndex(of: "/") else { continue }
            let parent = String(path[..<slash]), isTop = !parent.contains("/")
            var item = ProjectInfo.Item(id: path, kind: isTop ? Self.kind(parent, type) : "node", name: String(path[slash...].dropFirst()), parent: nodes[parent]?.type == nil ? nil : parent)
            item.facts = [.init("Type", type)]
            if !node.inputs.isEmpty { item.facts.append(.init("Inputs", node.inputs.prefix(8).joined(separator: ", "))) }
            if node.isOff { item.facts.append(.init("Bypassed", "yes")) }
            item.settings = Dictionary(node.settings.map { (["t": "Position", "r": "Rotation", "s": "Scale", "scale": "Uniform scale"][$0] ?? readable($0), $1) }, uniquingKeysWith: { first, _ in first })
            item.marks = node.marks.isEmpty ? nil : node.marks
            if item.settings?.isEmpty == true { item.settings = nil }
            info.add(item)
            for (name, value) in node.settings { addFile(name, value) }
        }
        info.media.sort()
    }

    private static func kind(_ network: String, _ type: String) -> String {
        switch network {
        case "obj": type.contains("light") ? "light" : type == "cam" ? "camera" : type == "null" ? "null object" : "object"
        case "mat", "shop": "material"
        case "out": "render output"
        default: "node"
        }
    }

    private mutating func addFile(_ name: String, _ value: String) {
        let name = name.lowercased()
        // Files it writes say so in their name or are built from variables.
        guard value.contains("."), ["file", "map", "texture", "tex"].contains(where: name.contains), !["output", "picture"].contains(where: name.contains) else { return }
        var path = value
        for folder in ["$HIP/", "${HIP}/"] where path.hasPrefix(folder) { path = String(path.dropFirst(folder.count)) }
        guard !path.contains("$"), !path.hasPrefix("op:"), !path.contains("`"), (path as NSString).pathExtension.count <= 6, path != "default.bgeo", path != "defgeo.bgeo", path != "Mandril.pic" else { return }
        if let found = source.locate([path]) { info.media.append(found) }
    }
}
