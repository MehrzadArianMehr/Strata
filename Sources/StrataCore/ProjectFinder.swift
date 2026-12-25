import CoreServices
import Foundation

/// Looks for folders with projects by asking Spotlight, so nothing is read.
public enum ProjectFinder {
    public struct Place: Identifiable, Sendable, Equatable {
        public var id: String { folder.path }
        public let folder: URL
        public let projects: Int
        /// The apps the projects belong to, most projects first.
        public let apps: [CatalogApp]
    }

    public static func places(_ catalog: Catalog = .standard, below home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> [Place] {
        await Task.detached(priority: .userInitiated) { group(find(catalog, home), catalog, History.real(home).path) }.value
    }

    private static func find(_ catalog: Catalog, _ home: URL) -> [String] {
        // Documents are everywhere. They are kept too, but don't make a folder
        // worth suggesting.
        let types = Set(catalog.apps.filter { $0.field != "Documents and writing" && $0.signs.isEmpty }.flatMap { $0.files + $0.packages })
        guard !types.isEmpty else { return [] }
        let text = types.sorted().filter { $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" } }.map { "kMDItemFSName == \"*.\($0)\"c" }.joined(separator: " || ")
        guard let query = MDQueryCreate(kCFAllocatorDefault, text as CFString, nil, nil) else { return [] }
        MDQuerySetSearchScope(query, [home.path] as CFArray, 0)
        MDQuerySetMaxCount(query, 20_000)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        return (0..<MDQueryGetResultCount(query)).compactMap { index in
            guard let item = MDQueryGetResultAtIndex(query, index) else { return nil }
            return MDItemCopyAttribute(Unmanaged<MDItem>.fromOpaque(item).takeUnretainedValue(), kMDItemPath) as? String
        }
    }

    /// Puts projects into the folder two levels below the home folder they are
    /// in, such as Music/Ableton.
    static func group(_ paths: [String], _ catalog: Catalog, _ home: String) -> [Place] {
        var found: [String: [String: Int]] = [:]
        for path in paths where path.hasPrefix(home + "/") {
            let parts = path.dropFirst(home.count + 1).split(separator: "/").map(String.init)
            guard parts.count > 1, parts[0] != "Library", let name = parts.last else { continue }
            let folders = parts.dropLast()
            guard !folders.contains(where: { $0.hasPrefix(".") || catalog.skips(folder: $0, beside: []) || catalog.app(for: $0, isFolder: true, at: nil) != nil }),
                  let app = catalog.app(for: name, isFolder: false, at: nil) ?? catalog.app(for: name, isFolder: true, at: nil) else { continue }
            found[folders.prefix(2).joined(separator: "/"), default: [:]][app.name, default: 0] += 1
        }
        return found.map { folder, apps in
            Place(folder: URL(fileURLWithPath: home + "/" + folder, isDirectory: true), projects: apps.values.reduce(0, +),
                  apps: apps.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.compactMap { catalog.named($0.key) })
        }.sorted { ($0.projects, $1.folder.path) > ($1.projects, $0.folder.path) }
    }
}
