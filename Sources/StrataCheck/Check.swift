import Foundation
@testable import StrataCore

/// Checks Strata without the app.
///
///     strata-check                     runs all checks
///     strata-check read FILE…          shows what Strata understands of projects
///     strata-check compare OLD NEW     shows what changed between two of them
///     strata-check scan FOLDER         keeps versions once, as the app would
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
        case nil:
            try await HistoryChecks().all()
            print("\(Tally.shared.passed) passed, \(Tally.shared.failed) failed")
            exit(Tally.shared.failed == 0 ? 0 : 1)
        default: print("usage: strata-check [read FILE… | compare OLD NEW | scan FOLDER]")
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
}
