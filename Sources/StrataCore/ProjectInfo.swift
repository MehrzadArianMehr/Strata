import Foundation

/// What Strata understood of one saved project, in the same shape for every
/// app: a few facts, a tree of things, and the media files it uses.
public struct ProjectInfo: Codable, Equatable, Sendable {
    public struct Fact: Codable, Equatable, Sendable {
        public let name: String, value: String
        public init(_ name: String, _ value: String) { self.name = name; self.value = value }
    }

    /// Where something sits in time, in beats or seconds.
    public struct Span: Codable, Equatable, Sendable {
        public var start: Double, end: Double
        public init(_ start: Double, _ end: Double) { self.start = start; self.end = end }
    }

    /// A track, clip, layer, object, effect and so on.
    public struct Item: Codable, Equatable, Sendable, Identifiable {
        /// Stays the same when the item is renamed or moved, wherever the
        /// format allows it.
        public var id: String
        /// One lowercase word or two, such as "track" or "adjustment layer".
        public var kind: String
        public var name: String
        public var parent: String?
        public var facts: [Fact]
        public var span: Span?
        /// Settings with readable values. Too many to list, but worth a line
        /// when one changes.
        public var settings: [String: String]?
        /// Checksums of things that can only be told to have changed, such as
        /// a layer's pixels.
        public var marks: [String: String]?

        public init(id: String, kind: String, name: String, parent: String? = nil, facts: [Fact] = [], span: Span? = nil, settings: [String: String]? = nil, marks: [String: String]? = nil) {
            self.id = id
            self.kind = kind
            self.name = name
            self.parent = parent
            self.facts = facts
            self.span = span
            self.settings = settings?.isEmpty == true ? nil : settings
            self.marks = marks?.isEmpty == true ? nil : marks
        }
    }

    public enum TimeUnit: String, Codable, Sendable { case beats, seconds }

    /// The program that saved the file, with its version when the file tells.
    public var savedBy: String?
    public var facts: [Fact] = []
    public var items: [Item] = []
    /// Files the project uses, as written in it. Relative paths start at the
    /// project's folder.
    public var media: [String] = []
    /// Checksums of project-wide things, as in `Item.marks`.
    public var marks: [String: String]?
    public var unit: TimeUnit?
    /// Something was left out because there was too much of it.
    public var isPartial = false

    public init() {}

    static let itemLimit = 20_000

    /// Adds an item unless the project is already too big to compare well.
    mutating func add(_ item: Item) {
        guard items.count < Self.itemLimit else { isPartial = true; return }
        items.append(item)
    }

    mutating func fact(_ name: String, _ value: String?) {
        guard let value, !value.isEmpty else { return }
        facts.append(Fact(name, value))
    }

    /// Two items must never share an ID, or comparing would mix them up.
    mutating func finish() {
        var seen: [String: Int] = [:]
        for index in items.indices {
            let id = items[index].id
            let count = seen[id, default: 0]
            seen[id] = count + 1
            if count > 0 { items[index].id = "\(id)#\(count + 1)" }
        }
        var known = Set<String>()
        media = media.filter { !$0.isEmpty && known.insert($0).inserted }
    }

    public var isEmpty: Bool { facts.isEmpty && items.isEmpty && media.isEmpty && savedBy == nil }
}

/// One line of "what changed".
public struct Change: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case added, removed, changed, moved, note }
    public let kind: Kind
    public let text: String
    public init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }
}

extension ProjectInfo {
    /// What changed since `old`, most important first.
    public func changes(since old: ProjectInfo, limit: Int = 300) -> [Change] {
        var changes: [Change] = []
        let before = Dictionary(old.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        changes += (Self.changes(old.facts, facts) + Self.marked(old.marks, marks)).map { Change(.changed, $0) }

        /// "Vocals: " for something inside Vocals, and nothing at the top.
        func place(_ item: Item, _ all: [String: Item]) -> String {
            item.parent.flatMap { all[$0] }.map { "\($0.name): " } ?? ""
        }
        /// Groups things that share a parent and a kind into one line.
        func grouped(_ list: [Item], _ all: [String: Item], _ kind: Change.Kind, _ verb: String) -> [Change] {
            var order: [String] = [], groups: [String: [Item]] = [:]
            for item in list {
                let key = (item.parent ?? "") + "\u{1}" + item.kind
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(item)
            }
            return order.compactMap { key in
                guard let group = groups[key], let first = group.first else { return nil }
                let prefix = place(first, all)
                return Change(kind, prefix + Self.sentence(verb, group, startsLine: prefix.isEmpty))
            }
        }

        // What sits inside something new or deleted isn't worth its own line.
        let added = items.filter { before[$0.id] == nil && ($0.parent.map { after[$0] == nil || before[$0] != nil } ?? true) }
        let removed = old.items.filter { after[$0.id] == nil && ($0.parent.map { before[$0] == nil || after[$0] != nil } ?? true) }
        changes += grouped(added, after, .added, "added")
        changes += grouped(removed, before, .removed, "removed")

        var retimed: [Item] = []
        for item in items {
            guard let earlier = before[item.id], earlier != item else { continue }
            let prefix = place(item, after)
            if earlier.name != item.name { changes.append(Change(.changed, prefix + Self.capital("renamed \(earlier.name) to \(item.name)", prefix.isEmpty))) }
            if earlier.parent != item.parent {
                let target = item.parent.flatMap { after[$0]?.name }
                changes.append(Change(.moved, target.map { "Moved \(item.name) into \($0)" } ?? "Moved \(item.name) out of \(earlier.parent.flatMap { before[$0]?.name } ?? "its group")"))
            }
            for line in Self.changes(earlier.facts, item.facts) + Self.settings(earlier.settings, item.settings) + Self.marked(earlier.marks, item.marks) {
                changes.append(Change(.changed, "\(prefix)\(item.name): \(line)"))
            }
            if earlier.span != item.span, earlier.parent == item.parent { retimed.append(item) }
        }
        let trimmed = retimed.filter { item in
            guard let a = before[item.id]?.span, let b = item.span else { return true }
            return abs((a.end - a.start) - (b.end - b.start)) > 0.0001
        }
        changes += grouped(retimed.filter { item in !trimmed.contains { $0.id == item.id } }, after, .moved, "moved")
        changes += grouped(trimmed, after, .changed, "changed the length of")

        // Order matters for tracks and layers, not for things placed in time.
        var orders: [String: ([String], [String])] = [:]
        for item in old.items where after[item.id]?.parent == item.parent && item.span == nil { orders[item.parent ?? "", default: ([], [])].0.append(item.id) }
        for item in items where before[item.id]?.parent == item.parent && before[item.id] != nil && before[item.id]?.span == nil { orders[item.parent ?? "", default: ([], [])].1.append(item.id) }
        for (parent, order) in orders.sorted(by: { $0.key < $1.key }) where order.0 != order.1 && order.0.count == order.1.count {
            guard let first = order.1.first.flatMap({ after[$0] }) else { continue }
            let kinds = Set(order.1.compactMap { after[$0]?.kind })
            let what = kinds.count == 1 ? Self.plural(first.kind) : "items"
            changes.append(Change(.moved, (after[parent].map { "\($0.name): r" } ?? "R") + "eordered the \(what)"))
        }

        let oldMedia = Set(old.media), newMedia = Set(media)
        changes += Self.files(media.filter { !oldMedia.contains($0) }, .added, "Added")
        changes += Self.files(old.media.filter { !newMedia.contains($0) }, .removed, "Stopped using")
        if let savedBy, let earlier = old.savedBy, savedBy != earlier { changes.append(Change(.note, "Saved with \(savedBy) instead of \(earlier)")) }

        if changes.count > limit {
            let rest = changes.count - limit
            changes = Array(changes.prefix(limit)) + [Change(.note, "And \(rest) more")]
        }
        return changes
    }

    /// "Tempo 124 → 126 BPM" for every fact that differs.
    private static func changes(_ old: [Fact], _ new: [Fact]) -> [String] {
        let before = Dictionary(old.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let after = Dictionary(new.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        var lines = new.compactMap { fact -> String? in
            guard let earlier = before[fact.name] else { return "\(fact.name) \(fact.value)" }
            return earlier == fact.value ? nil : "\(fact.name) \(earlier) → \(fact.value)"
        }
        lines += old.filter { after[$0.name] == nil }.map { "\($0.name) \($0.value) removed" }
        return lines
    }

    /// The first few settings that differ, and how many more there are.
    private static func settings(_ old: [String: String]?, _ new: [String: String]?, limit: Int = 4) -> [String] {
        guard let old, let new, old != new else { return [] }
        let names = Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let lines = names.prefix(limit).map { "\($0) \(old[$0] ?? "default") → \(new[$0] ?? "default")" }
        return names.count > limit ? lines + ["\(names.count - limit) more settings changed"] : lines
    }

    /// "Notes changed" for every checksum that differs.
    private static func marked(_ old: [String: String]?, _ new: [String: String]?) -> [String] {
        guard let old, let new, old != new else { return [] }
        return Set(old.keys).intersection(new.keys).filter { old[$0] != new[$0] }.sorted().map { "\($0) changed" }
    }

    private static func files(_ paths: [String], _ kind: Change.Kind, _ verb: String) -> [Change] {
        guard !paths.isEmpty else { return [] }
        let names = paths.map { ($0.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent }
        return [Change(kind, "\(verb) \(names.count == 1 ? "the file" : "\(names.count) files:") \(list(names))")]
    }

    private static func sentence(_ verb: String, _ items: [Item], startsLine: Bool) -> String {
        let kind = items[0].kind
        let what = items.count == 1 ? "\(kind) \(items[0].name)" : "\(items.count) \(plural(kind)): \(list(items.map(\.name)))"
        return capital("\(verb) \(what)", startsLine)
    }

    static func list(_ names: [String], limit: Int = 3) -> String {
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        let shown = unique.prefix(limit).joined(separator: ", ")
        return unique.count > limit ? "\(shown) and \(unique.count - limit) more" : shown
    }

    static func plural(_ kind: String) -> String {
        if kind.hasSuffix("s") || kind.hasSuffix("sh") || kind.hasSuffix("ch") { return kind + "es" }
        if kind.hasSuffix("y"), !kind.hasSuffix("ay"), !kind.hasSuffix("ey") { return kind.dropLast() + "ies" }
        return kind + "s"
    }

    private static func capital(_ text: String, _ isStart: Bool) -> String { isStart ? text.prefix(1).uppercased() + text.dropFirst() : text }

    // MARK: - Timeline

    /// One row of the timeline picture.
    public struct Lane: Identifiable, Sendable, Equatable {
        public struct Bar: Sendable, Equatable { public let name: String, span: Span }
        public let id: String, name: String, bars: [Bar]
    }

    /// Something with its own time axis: the whole song, or one sequence.
    public struct Timeline: Identifiable, Sendable, Equatable {
        public let id: String, name: String, lanes: [Lane]
        public var end: Double { lanes.flatMap(\.bars).map(\.span.end).max() ?? 0 }
        public var start: Double { min(0, lanes.flatMap(\.bars).map(\.span.start).min() ?? 0) }
    }

    /// Items with a span are bars. Those whose parent is a track share a lane
    /// with the parent's other bars. Layers of a composition get one each.
    public var timelines: [Timeline] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var bars: [String: [Item]] = [:]
        for item in items where item.span != nil { bars[item.parent ?? "", default: []].append(item) }
        var order: [String] = [], groups: [String: [Lane]] = [:]
        func add(_ lane: Lane, to group: String) {
            if groups[group] == nil { order.append(group) }
            groups[group, default: []].append(lane)
        }
        for item in items {
            if item.span != nil, item.kind.hasSuffix("layer"), let span = item.span {
                add(Lane(id: item.id, name: item.name, bars: [.init(name: item.name, span: span)]), to: item.parent ?? "")
            } else if item.kind.hasSuffix("track") {
                let clips = (bars[item.id] ?? []).compactMap { clip in clip.span.map { Lane.Bar(name: clip.name, span: $0) } }
                add(Lane(id: item.id, name: item.name, bars: clips), to: item.parent.flatMap { byID[$0]?.kind == "sequence" ? $0 : nil } ?? "")
            }
        }
        return order.compactMap { id in
            guard let lanes = groups[id], lanes.contains(where: { !$0.bars.isEmpty }) else { return nil }
            return Timeline(id: id.isEmpty ? "main" : id, name: byID[id]?.name ?? "", lanes: lanes)
        }
    }
}
