import Foundation
@testable import StrataCore

/// Checks Strata without the app.
///
///     strata-check                     runs all checks
///     strata-check read FILE…          shows what Strata understands of projects
///     strata-check compare OLD NEW     shows what changed between two of them
///     strata-check scan FOLDER         keeps versions once, as the app would
///     strata-check damage FILE…        reads damaged copies, which must never crash or hang
@main
struct Check {
    static func main() async throws {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "read": for path in arguments.dropFirst() { try await Inspect.show(URL(fileURLWithPath: path)) }
        case "compare" where arguments.count == 3: try Inspect.compare(URL(fileURLWithPath: arguments[1]), URL(fileURLWithPath: arguments[2]))
        case "scan" where arguments.count == 2:
            let report = try await History(folder: URL(fileURLWithPath: arguments[1]), catalog: .standard).scan()
            print("kept \(report.saved.count), waiting \(report.waiting.count)\(report.problems.map { "\n  " + $0 }.joined())")
        case "damage": for path in arguments.dropFirst() { try Inspect.damage(URL(fileURLWithPath: path)) }
        case nil:
            ReaderChecks().all()
            try await HistoryChecks().all()
            try await UpdateCheck().run()
            print("\(Tally.shared.passed) passed, \(Tally.shared.failed) failed")
            exit(Tally.shared.failed == 0 ? 0 : 1)
        default: print("usage: strata-check [read FILE… | compare OLD NEW | scan FOLDER | damage FILE…]")
        }
    }
}

enum Inspect {
    static func reading(_ file: URL) throws -> (CatalogApp, Reading) {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw CocoaError(.fileNoSuchFile) }
        guard let app = Catalog.standard.app(for: file.lastPathComponent, isFolder: info.st_mode & S_IFMT == S_IFDIR, at: file) else { throw StrataError.unsafePath }
        return (app, Readers.read(file, original: file, app: app))
    }

    static func show(_ file: URL) async throws {
        let start = Date()
        guard let (app, reading) = try? reading(file) else { return print("\(file.lastPathComponent): not a project Strata knows\n") }
        let time = Date().timeIntervalSince(start)
        print("\(file.lastPathComponent): \(app.name)\(reading.isCutOff ? ", CUT OFF" : ""), read in \(String(format: "%.2f", time)) s, own picture: \(reading.preview.map { "\($0.count) bytes, \(Preview.scaled($0) == nil ? "CAN'T BE OPENED" : "fine")" } ?? "none")")
        guard let info = reading.info else { return print("  no details\n") }
        print("  saved by: \(info.savedBy ?? "?")  \(info.facts.map { "\($0.name)=\($0.value)" }.joined(separator: " | "))\(info.isPartial ? "  PARTIAL" : "")")
        if let marks = info.marks { print("  marks: \(marks.keys.sorted().joined(separator: ", "))") }
        let kinds = Dictionary(grouping: info.items, by: \.kind).mapValues(\.count).sorted { $0.value > $1.value }
        print("  \(info.items.count) items: \(kinds.map { "\($0.value) \($0.key)" }.joined(separator: ", "))")
        var depth: [String: Int] = [:]
        for item in info.items.prefix(40) {
            let level = item.parent.flatMap { depth[$0] }.map { $0 + 1 } ?? 0
            depth[item.id] = level
            let span = item.span.map { " [\(Readers.number($0.start))–\(Readers.number($0.end))]" } ?? ""
            print("  \(String(repeating: "  ", count: level))· \(item.kind) “\(item.name)”\(span) \(item.facts.map { "\($0.name)=\($0.value)" }.joined(separator: ", ")) #\(item.id)\(item.settings.map { " settings:\($0.count)" } ?? "")\(item.marks.map { " marks:\($0.keys.sorted().joined(separator: ","))" } ?? "")\(item.parent.map { p in info.items.contains { $0.id == p } ? "" : " MISSING PARENT \(p)" } ?? "")")
        }
        print("  \(info.media.count) media files\(info.media.isEmpty ? "" : ": " + info.media.prefix(4).joined(separator: ", "))")
        print("  timelines: \(info.timelines.map { "\($0.name.isEmpty ? "main" : $0.name) \($0.lanes.count) lanes to \(Readers.number($0.end))" }.joined(separator: "; "))\n")
    }

    static func compare(_ old: URL, _ new: URL) throws {
        guard let before = try reading(old).1.info, let after = try reading(new).1.info else { return print("no details") }
        let changes = after.changes(since: before)
        print("\(changes.count) changes")
        for change in changes { print("  [\(change.kind)] \(change.text)") }
    }

    /// Cuts a file short at 20 places and changes a few bytes in up to 200
    /// more copies. Large files get fewer copies, for about ten seconds.
    static func damage(_ file: URL) throws {
        let whole = try Data(contentsOf: file), copy = FileManager.default.temporaryDirectory.appending(path: "strata-damage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: copy) }
        guard whole.count > 100, let app = Catalog.standard.app(for: file.lastPathComponent, isFolder: false, at: file) else { return print("skipped \(file.lastPathComponent)") }
        var random = Steady(state: UInt64(whole.count) &+ (ProcessInfo.processInfo.environment["STRATA_SEED"].flatMap(UInt64.init) ?? 0)), slowest = 0.0, count = 0, cutOff = 0
        let start = Date()
        func read(_ data: Data) throws {
            try data.write(to: copy)
            let began = Date()
            let reading = Readers.read(copy, original: file, app: app)
            if reading.isCutOff { cutOff += 1 }
            _ = reading.info?.changes(since: reading.info!)
            slowest = max(slowest, Date().timeIntervalSince(began))
            count += 1
        }
        for part in 0..<20 where Date().timeIntervalSince(start) < 5 { try read(whole.prefix(whole.count * part / 20)) }
        for _ in 0..<200 where Date().timeIntervalSince(start) < 10 {
            var data = whole
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                // Half of them near the front, where the lengths and counts are.
                let place = Bool.random(using: &random) ? Int.random(in: 0..<min(4096, data.count), using: &random) : Int.random(in: 0..<data.count, using: &random)
                data[place] = [0, 0xff, 0x7f, 0x80, UInt8.random(in: 0...255, using: &random)].randomElement(using: &random)!
            }
            try read(data)
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("ok \(count) copies, \(cutOff) cut off, slowest \(String(format: "%.2f", slowest)) s, peak \(usage.ru_maxrss >> 20) MB  \(app.name)  \(file.lastPathComponent)")
    }

    /// The same numbers every time.
    struct Steady: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }
}
