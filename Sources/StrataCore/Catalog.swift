import Foundation

/// An app whose projects Strata recognises.
public struct CatalogApp: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String, maker: String
    /// The section of the catalog it is in, such as "Music".
    public let field: String
    /// Without the dot, lowercase.
    public let files: [String]
    /// Types that are folders the Finder shows as one file.
    public let packages: [String]
    /// Projects known by a fixed file name instead of a type.
    public let fileNames: [String]
    public let bundleIDs: [String]
    let reader: String?
    /// Folders the app fills by itself, such as its backups.
    let skipped: Set<String>
    /// The same, inside its packages.
    let skippedInside: Set<String>
    /// How its files start, for types that several apps use.
    let signs: [[UInt8]]

    /// Whether Strata can tell what is in the projects, not just keep them.
    public var hasDetails: Bool { reader != nil }

    func skipsInside(_ name: String) -> Bool { skippedInside.contains(name.lowercased()) }
}

/// All apps Strata knows, and which files in a folder are their projects.
public struct Catalog: Sendable {
    public let apps: [CatalogApp]
    private let byFile: [String: [CatalogApp]], byPackage: [String: [CatalogApp]], byName: [String: [CatalogApp]]
    private let skipped: Set<String>

    public static let standard = Catalog(catalogText)
    /// Lowercase names of files that stand for the folder they are in.
    static let fixedNames = Set(standard.apps.flatMap(\.fileNames).map { $0.lowercased() })

    /// Reads the table in `CatalogText.swift`.
    init(_ text: String) {
        var apps: [CatalogApp] = [], field = ""
        for line in text.split(separator: "\n") {
            if line.hasPrefix("# ") { field = String(line.dropFirst(2)); continue }
            let columns = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 4 else { continue }
            let types = columns[2].split(separator: " ").map { $0.lowercased() }
            var options: [String: [String]] = [:]
            for option in columns.dropFirst(4) {
                let parts = option.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                options[String(parts[0]), default: []] += parts[1].split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            apps.append(CatalogApp(
                name: columns[0], maker: columns[1], field: field,
                files: types.filter { $0.hasPrefix(".") }.map { String($0.dropFirst()) },
                packages: types.filter { $0.hasPrefix("/") }.map { String($0.dropFirst()) },
                fileNames: options["named"] ?? [], bundleIDs: columns[3].split(separator: " ").map(String.init),
                reader: options["reader"]?.first,
                skipped: Set((options["skip"] ?? []).map { $0.lowercased() }), skippedInside: Set((options["inside"] ?? []).map { $0.lowercased() }),
                signs: (options["starts"] ?? []).map(Self.sign)
            ))
        }
        self.apps = apps
        func index(_ keys: (CatalogApp) -> [String]) -> [String: [CatalogApp]] {
            var result: [String: [CatalogApp]] = [:]
            for app in apps { for key in keys(app) { result[key.lowercased(), default: []].append(app) } }
            return result
        }
        byFile = index(\.files)
        byPackage = index(\.packages)
        byName = index(\.fileNames)
        skipped = apps.reduce(into: Self.alwaysSkipped) { $0.formUnion($1.skipped) }
    }

    private init(_ other: Catalog, apps: [CatalogApp]) {
        self.apps = apps
        let names = Set(apps.map(\.name))
        byFile = other.byFile.mapValues { $0.filter { names.contains($0.name) } }
        byPackage = other.byPackage.mapValues { $0.filter { names.contains($0.name) } }
        byName = other.byName.mapValues { $0.filter { names.contains($0.name) } }
        // Backups of an app that is left out are still backups.
        skipped = other.skipped
    }

    /// The same catalog without some apps.
    public func without(_ names: Set<String>) -> Catalog { names.isEmpty ? self : Catalog(self, apps: apps.filter { !names.contains($0.name) }) }

    /// The sections in their order.
    public var fields: [String] { apps.reduce(into: []) { if $0.last != $1.field, !$0.contains($1.field) { $0.append($1.field) } } }

    /// "0x1f8b" as bytes, anything else as text.
    private static func sign(_ text: String) -> [UInt8] {
        guard text.hasPrefix("0x") else { return Array(text.utf8) }
        let digits = Array(text.dropFirst(2))
        return stride(from: 0, to: digits.count - 1, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) }
    }

    public func named(_ name: String) -> CatalogApp? { apps.first { $0.name == name } }

    /// The app a file or folder is a project of, or nil. `place` lets it look
    /// inside when several apps use the same type.
    func app(for name: String, isFolder: Bool, at place: URL?) -> CatalogApp? {
        // Office and others leave "~$Report.docx" while a file is open.
        guard !name.hasPrefix("."), !name.hasPrefix("~$") else { return nil }
        let name = name.lowercased(), parts = name.split(separator: ".")
        var candidates = isFolder ? [] : byName[name] ?? []
        if candidates.isEmpty, parts.count > 1 {
            let index = isFolder ? byPackage : byFile
            // Some types have two parts, such as "excalidraw.md".
            if parts.count > 2 { candidates = index[parts.suffix(2).joined(separator: ".")] ?? [] }
            if candidates.isEmpty { candidates = index[String(parts.last!)] ?? [] }
        }
        guard let first = candidates.first else { return nil }
        guard !isFolder, let place, candidates.contains(where: { !$0.signs.isEmpty }) else { return first }
        let handle = try? FileHandle(forReadingFrom: place)
        defer { try? handle?.close() }
        let start = (try? handle?.read(upToCount: 64)) ?? Data()
        // Those that name their first bytes go before those that don't.
        return candidates.first { app in app.signs.contains { start.starts(with: $0) } } ?? candidates.first { $0.signs.isEmpty }
    }

    // MARK: - Folders to pass by

    /// Never holds a project of its own.
    private static let alwaysSkipped: Set<String> = ["node_modules", "__pycache__", "$recycle.bin", "system volume information", "lost+found"]
    private static let skippedPackages: Set<String> = [
        "app", "bundle", "framework", "plugin", "component", "vst", "vst3", "aaxplugin", "clap", "photoslibrary", "musiclibrary", "tvlibrary", "xcodeproj", "xcworkspace", "lproj", "dsym", "kext", "prefpane", "appex", "sparsebundle",
    ]
    /// Names that mean something only beside a game project's own files.
    private static let besideOthers: [(folders: Set<String>, beside: Set<String>)] = [
        (["library", "temp", "obj", "logs", "build", "builds"], ["Assets", "ProjectSettings"]),
    ]

    func skips(folder name: String, beside siblings: Set<String>) -> Bool {
        let name = name.lowercased()
        if skipped.contains(name) || Self.skippedPackages.contains((name as NSString).pathExtension) { return true }
        if Self.besideOthers.contains(where: { $0.folders.contains(name) && $0.beside.isSubset(of: siblings) }) { return true }
        return ["intermediate", "saved", "deriveddatacache", "binaries"].contains(name) && siblings.contains { $0.hasSuffix(".uproject") }
    }
}
