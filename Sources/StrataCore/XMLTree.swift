import Foundation

/// A small, fast XML reader for files that programs write. Project files run
/// to hundreds of megabytes, which Foundation's parser takes a minute over.
/// It never opens other files or addresses, whatever the document asks for.
final class XMLNode {
    let name: String
    var attributes: [String: String] = [:]
    var children: [XMLNode] = []
    var text = ""
    /// The raw inside of an element that was folded rather than read.
    var folded: Bytes?

    init(_ name: String) { self.name = name }

    subscript(_ attribute: String) -> String? { attributes[attribute] }
    func first(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    func all(_ name: String) -> [XMLNode] { children.filter { $0.name == name } }

    /// Follows child names separated by slashes.
    func at(_ path: String) -> XMLNode? {
        var node: XMLNode? = self
        for name in path.split(separator: "/") { node = node?.first(String(name)) }
        return node
    }

    /// The `Value` attribute found at `path`, the way Ableton stores settings.
    func value(_ path: String) -> String? { at(path)?["Value"] }
    func text(_ path: String) -> String? { at(path).map(\.text).flatMap { $0.isEmpty ? nil : $0 } }

    /// Every descendant with this name, in document order.
    func descendants(_ name: String) -> [XMLNode] {
        var found: [XMLNode] = [], stack = Array(children.reversed())
        while let node = stack.popLast() {
            if node.name == name { found.append(node) }
            stack.append(contentsOf: node.children.reversed())
        }
        return found
    }
}

enum XMLTree {
    /// Builds the tree, leaving out every element named in `skipping` with all
    /// it contains. Elements named in `folding` are there, but their inside
    /// stays raw. Both save most of the time and memory large projects need.
    static func parse(_ data: Data, skipping: Set<String> = [], folding: Set<String> = [], depthLimit: Int = 512, nodeLimit: Int = 3_000_000) throws -> XMLNode {
        var data = data
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            guard let text = String(data: data, encoding: .utf16) else { throw ReadError.damaged("text encoding") }
            data = Data(text.utf8)
        }
        let bytes = Bytes(data)
        return try withExtendedLifetime(bytes) { try build(bytes, skipping, folding, depthLimit, nodeLimit) }
    }

    private static func build(_ bytes: Bytes, _ skipping: Set<String>, _ folding: Set<String>, _ depthLimit: Int, _ nodeLimit: Int) throws -> XMLNode {
        let b = bytes.buffer, count = b.count
        guard let base = b.baseAddress else { throw ReadError.truncated }
        struct Name { let bytes: [UInt8], text: String, isSkipped: Bool, isFolded: Bool }
        var i = 0, nodes = 0, root: XMLNode?, stack: [XMLNode] = [], names: [Int: [Name]] = [:]
        // While skipping, only depth is counted.
        var skipDepth = 0, foldStart: Int?

        func find(_ byte: UInt8, _ from: Int) throws -> Int {
            guard from < count, let hit = memchr(base + from, Int32(byte), count - from) else { throw ReadError.truncated }
            return UnsafeRawPointer(hit) - base
        }
        func find(_ pattern: StaticString, _ from: Int) throws -> Int {
            guard from < count, let hit = memmem(base + from, count - from, pattern.utf8Start, pattern.utf8CodeUnitCount) else { throw ReadError.truncated }
            return UnsafeRawPointer(hit) - base
        }
        func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (byte >= 9 && byte <= 13) }
        /// Files repeat a few hundred names millions of times.
        func name(_ range: Range<Int>) -> Name {
            var hash = range.count
            for k in range { hash = hash &* 31 &+ Int(b[k]) }
            if let known = names[hash]?.first(where: { $0.bytes.count == range.count && $0.bytes.elementsEqual(b[range]) }) { return known }
            let text = String(decoding: b[range], as: UTF8.self)
            let fresh = Name(bytes: Array(b[range]), text: text, isSkipped: skipping.contains(text), isFolded: folding.contains(text))
            names[hash, default: []].append(fresh)
            return fresh
        }
        func decode(_ range: Range<Int>) -> String {
            let slice = b[range]
            guard range.count > 0, memchr(base + range.lowerBound, 38, range.count) != nil else { return String(decoding: slice, as: UTF8.self) }
            return unescape(String(decoding: slice, as: UTF8.self))
        }

        while i < count {
            if b[i] != 60 {
                let end = i + (memchr(base + i, 60, count - i).map { UnsafeRawPointer($0) - (base + i) } ?? count - i)
                if skipDepth == 0, let node = stack.last {
                    var from = i, to = end
                    while from < to, isSpace(b[from]) { from += 1 }
                    while to > from, isSpace(b[to - 1]) { to -= 1 }
                    if from < to { node.text += decode(from..<to) }
                }
                i = end
                continue
            }
            guard i + 1 < count else { throw ReadError.truncated }
            switch b[i + 1] {
            case 33: // <!
                if i + 3 < count, b[i + 2] == 45, b[i + 3] == 45 { i = try find("-->", i + 4) + 3 }
                else if i + 8 < count, b[i + 2] == 91 {
                    let end = try find("]]>", i + 9)
                    if skipDepth == 0 { stack.last?.text += String(decoding: b[(i + 9)..<end], as: UTF8.self) }
                    i = end + 3
                } else {
                    // A document type, which may hold declarations in brackets.
                    let close = try find(62, i)
                    if let bracket = b[i..<close].firstIndex(of: 91) { i = try find(62, try find(93, bracket)) + 1 } else { i = close + 1 }
                }
            case 63: i = try find("?>", i + 2) + 2
            case 47: // </name>
                let close = try find(62, i)
                if skipDepth > 0 {
                    skipDepth -= 1
                    if skipDepth == 0, let start = foldStart {
                        stack.last?.folded = try bytes.slice(start, i - start)
                        stack.removeLast()
                        foldStart = nil
                    }
                } else {
                    guard let node = stack.popLast() else { throw ReadError.damaged("XML structure") }
                    let range = (i + 2)..<close
                    guard node.name.utf8.elementsEqual(b[range].prefix { !isSpace($0) }) else { throw ReadError.damaged("XML structure") }
                    if stack.isEmpty { return node }
                }
                i = close + 1
            default:
                var k = i + 1
                while k < count, !isSpace(b[k]), b[k] != 62, b[k] != 47 { k += 1 }
                guard k < count, k > i + 1 else { throw ReadError.truncated }
                let tag = name((i + 1)..<k)
                let node = skipDepth > 0 || tag.isSkipped ? nil : XMLNode(tag.text)
                var isClosed = false
                while true {
                    while k < count, isSpace(b[k]) { k += 1 }
                    guard k < count else { throw ReadError.truncated }
                    if b[k] == 62 { k += 1; break }
                    if b[k] == 47 { isClosed = true; k += 1; continue }
                    let start = k
                    while k < count, b[k] != 61, b[k] != 62, !isSpace(b[k]) { k += 1 }
                    let key = start..<k
                    while k < count, isSpace(b[k]) { k += 1 }
                    guard k + 1 < count, b[k] == 61 else { throw ReadError.damaged("XML attribute") }
                    k += 1
                    while k < count, isSpace(b[k]) { k += 1 }
                    guard k < count, b[k] == 34 || b[k] == 39 else { throw ReadError.damaged("XML attribute") }
                    let end = try find(b[k], k + 1)
                    if let node { node.attributes[name(key).text] = decode((k + 1)..<end) }
                    k = end + 1
                }
                i = k
                if let node {
                    nodes += 1
                    guard nodes <= nodeLimit else { throw ReadError.tooLarge }
                    stack.last?.children.append(node)
                    if root == nil { root = node }
                    if isClosed { if stack.isEmpty { return node } } else {
                        guard stack.count < depthLimit else { throw ReadError.damaged("XML depth") }
                        stack.append(node)
                        if tag.isFolded { skipDepth = 1; foldStart = i }
                    }
                } else if !isClosed { skipDepth += 1 }
            }
        }
        throw ReadError.truncated
    }

    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = "", rest = Substring(text)
        while let start = rest.firstIndex(of: "&") {
            result += rest[..<start]
            rest = rest[start...]
            guard let end = rest.prefix(12).firstIndex(of: ";") else { result += "&"; rest = rest.dropFirst(); continue }
            let code = rest[rest.index(after: start)..<end]
            let known: [Substring: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"]
            if let plain = known[code] { result += plain }
            else if code.hasPrefix("#"), let number = code.hasPrefix("#x") || code.hasPrefix("#X") ? UInt32(code.dropFirst(2), radix: 16) : UInt32(code.dropFirst()), let scalar = Unicode.Scalar(number) { result.unicodeScalars.append(scalar) }
            else { result += rest[start...end] }
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }
}
