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
        /// The length of a recording on a timeline in beats. It stays the same
        /// when the tempo changes, and only the end moves.
        public var seconds: Double?
        public init(_ start: Double, _ end: Double, seconds: Double? = nil) { self.start = start; self.end = end; self.seconds = seconds }

        func hasLength(of other: Span) -> Bool {
            let lengths = seconds.flatMap { own in other.seconds.map { (own, $0) } } ?? (end - start, other.end - other.start)
            return abs(lengths.0 - lengths.1) <= 0.0001
        }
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
        var changes: [Change] = [], old = old
        old.takeIDs(from: self)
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
            if Self.isRenamed(earlier, item) { changes.append(Change(.changed, prefix + Self.capital("renamed \(earlier.name) to \(item.name)", prefix.isEmpty))) }
            if earlier.parent != item.parent {
                let target = item.parent.flatMap { after[$0]?.name }
                changes.append(Change(.moved, target.map { "Moved \(item.name) into \($0)" } ?? "Moved \(item.name) out of \(earlier.parent.flatMap { before[$0]?.name } ?? "its group")"))
            }
            for line in Self.changes(earlier.facts, item.facts) + Self.settings(earlier.settings, item.settings) + Self.marked(earlier.marks, item.marks) {
                changes.append(Change(.changed, "\(prefix)\(item.name): \(line)"))
            }
            if earlier.span != item.span, earlier.parent == item.parent {
                // A new tempo alone is no change to a recording.
                if let a = earlier.span, let b = item.span, a.start == b.start, a.seconds != nil, a.hasLength(of: b) { continue }
                retimed.append(item)
            }
        }
        let trimmed = retimed.filter { item in
            guard let a = before[item.id]?.span, let b = item.span else { return true }
            return !a.hasLength(of: b)
        }
        changes += grouped(retimed.filter { item in !trimmed.contains { $0.id == item.id } }, after, .moved, "moved")
        changes += grouped(trimmed, after, .changed, "changed the length of")

        // Order matters for tracks and layers, not for clips placed in time.
        func isOrdered(_ item: Item) -> Bool { item.span == nil || item.kind.hasSuffix("layer") }
        var orders: [String: ([String], [String])] = [:]
        for item in old.items where after[item.id] != nil && after[item.id]?.parent == item.parent && isOrdered(item) { orders[item.parent ?? "", default: ([], [])].0.append(item.id) }
        for item in items where before[item.id]?.parent == item.parent && before[item.id].map(isOrdered) == true { orders[item.parent ?? "", default: ([], [])].1.append(item.id) }
        for (parent, order) in orders.sorted(by: { $0.key < $1.key }) where order.0 != order.1 && order.0.count == order.1.count {
            guard let first = order.1.first.flatMap({ after[$0] }) else { continue }
            let kinds = Set(order.1.compactMap { after[$0]?.kind })
            let what = kinds.count == 1 ? Self.plural(first.kind) : kinds.allSatisfy { $0.hasSuffix("layer") } ? "layers" : "items"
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

    /// Some formats have no lasting IDs. Their readers put one together from
    /// what changes least and start it with "~". When just that has changed,
    /// the same thing would look removed and added at once. Such pairs are
    /// found by place, kind and name, or by having the same contents.
    private mutating func takeIDs(from new: ProjectInfo) {
        guard items.contains(where: { $0.id.hasPrefix("~") }) else { return }
        func name(_ item: Item) -> String { "\(item.parent ?? "")\u{1}\(item.kind)\u{1}\(item.name)" }
        func contents(_ item: Item) -> String? {
            // Another clip in the same place isn't the old one renamed.
            guard item.span == nil, item.settings != nil || item.marks != nil else { return nil }
            func list(_ values: [String: String]?) -> String { (values ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{2}") }
            return [item.parent ?? "", item.kind, item.facts.map { "\($0.name)=\($0.value)" }.joined(separator: "\u{2}"), list(item.settings), list(item.marks)].joined(separator: "\u{1}")
        }
        // A level of the tree at a time, as parents take part in the keys.
        for _ in 0..<12 {
            let before = Set(items.map(\.id)), after = Set(new.items.map(\.id))
            let gone = items.filter { $0.id.hasPrefix("~") && !after.contains($0.id) }, fresh = new.items.filter { $0.id.hasPrefix("~") && !before.contains($0.id) }
            guard !gone.isEmpty, !fresh.isEmpty else { return }
            var ids: [String: String] = [:]
            for key in [name, contents] as [(Item) -> String?] {
                let taken = Set(ids.values)
                let lost = Dictionary(grouping: gone.filter { ids[$0.id] == nil }, by: key), found = Dictionary(grouping: fresh.filter { !taken.contains($0.id) }, by: key)
                for (key, items) in lost where key != nil && found[key]?.count == items.count { for (one, other) in zip(items, found[key] ?? []) { ids[one.id] = other.id } }
            }
            guard !ids.isEmpty else { return }
            for index in items.indices {
                if let id = ids[items[index].id] { items[index].id = id }
                if let id = items[index].parent.flatMap({ ids[$0] }) { items[index].parent = id }
            }
        }
    }

    /// Whether someone gave it another name. Pages and slides are counted, so
    /// one more at the front renames all others, and a text is often named
    /// after its first words, which any typing changes.
    private static func isRenamed(_ old: Item, _ new: Item) -> Bool {
        guard old.name != new.name else { return false }
        if ["page", "spread", "slide"].contains(new.kind), ["Page ", "Pages ", "Slide "].contains(where: old.name.hasPrefix), old.name.filter({ !$0.isNumber }) == new.name.filter({ !$0.isNumber }) { return false }
        let isNamedAfterText = { (item: Item) in item.facts.contains { $0.name == "Text" && $0.value.hasPrefix(item.name) } }
        return !(isNamedAfterText(old) && isNamedAfterText(new))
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
