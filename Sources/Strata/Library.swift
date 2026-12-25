import AppKit
import ServiceManagement
import StrataCore
import SwiftUI

/// A folder Strata watches, with the history of the projects in it.
@MainActor @Observable
final class WatchedFolder: Identifiable {
    nonisolated let id: String
    let url: URL
    private(set) var history: History?
    private(set) var documents: [Document] = []
    /// How far a long look through the folder has come.
    private(set) var progress: (done: Int, of: Int)?
    private(set) var isScanning = false
    private(set) var problem: String?
    /// Goes up whenever something in the history changed.
    private(set) var revision = 0

    @ObservationIgnored private var watch: FolderWatch?
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// What to look at next. `everything` wins over single paths.
    @ObservationIgnored private var paths = Set<String>()
    @ObservationIgnored private var everything = false
    @ObservationIgnored private var due = ContinuousClock.now

    var name: String { FileManager.default.displayName(atPath: url.path) }
    var isConnected: Bool { history != nil }

    init(_ url: URL) {
        self.url = url
        id = url.path
    }

    /// Fails quietly: the reason is in `problem`, and it is tried again when a
    /// disk is connected.
    func open(_ preferences: Preferences) async {
        guard history == nil else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            problem = url.path.hasPrefix("/Volumes/") ? "This disk isn't connected." : "This folder no longer exists."
            return
        }
        let folder = url
        do {
            let history = try await Task.detached { try History(folder: folder, catalog: .standard) }.value
            await history.leaveOut(preferences.leftOutApps)
            try await history.setKeepsMedia(preferences.keepsMedia)
            watch = try FolderWatch(folder: history.root) { [weak self] paths in
                MainActor.assumeIsolated { self?.noticed(paths) }
            }
            self.history = history
            problem = nil
            await reload()
            look(after: .zero)
        } catch { problem = error.localizedDescription }
    }

    func close() {
        worker?.cancel()
        worker = nil
        watch = nil
        history = nil
        isScanning = false
        progress = nil
    }

    func reload() async {
        guard let history else { return }
        do {
            documents = try await history.documents()
            revision += 1
        } catch { problem = error.localizedDescription }
    }

    private func noticed(_ changed: Set<String>?) {
        // Apps write a project in several steps, some over a second or more.
        look(changed, after: .seconds(2))
    }

    /// Looks at some paths, or at the whole folder. Looks never overlap.
    func look(_ changed: Set<String>? = nil, after delay: Duration) {
        guard history != nil else { return }
        if let changed { paths.formUnion(changed) } else { everything = true }
        due = .now + delay
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, !Task.isCancelled, await self.lookOnce() {}
            self?.finished()
        }
    }

    private func finished() {
        guard !Task.isCancelled else { return }
        worker = nil
        // Something may have come in just as the last look ended.
        if everything || !paths.isEmpty { look(paths, after: .zero) }
    }

    private func lookOnce() async -> Bool {
        while ContinuousClock.now < due {
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return false }
        }
        guard let history, everything || !paths.isEmpty else { return false }
        let changed = everything ? nil : paths
        paths = []
        everything = false
        isScanning = true
        defer { isScanning = false; progress = nil }
        do {
            let report = try await history.scan(changed: changed) { done, count in
                guard count > 3 else { return }
                Task { @MainActor [weak self] in if self?.isScanning == true { self?.progress = (done, count) } }
            }
            guard !Task.isCancelled else { return false }
            problem = report.problems.first
            if !report.saved.isEmpty || changed == nil || documents.contains(where: \.isMissing) || changed?.isEmpty == false { await reload() }
            if !report.waiting.isEmpty {
                paths.formUnion(report.waiting.map { history.root.path + "/" + $0 })
                due = .now + .seconds(3)
            }
        } catch {
            problem = error.localizedDescription
            return false
        }
        return everything || !paths.isEmpty
    }
}

/// What the user chose, kept between launches.
@MainActor @Observable
final class Preferences {
    @ObservationIgnored private let store = UserDefaults.standard

    var leftOutApps: Set<String> { didSet { store.set(leftOutApps.sorted(), forKey: "leftOutApps") } }
    var keepsMedia: Bool { didSet { store.set(keepsMedia, forKey: "keepsMedia") } }
    var keeping: History.Keeping { didSet { store.set(keeping.rawValue, forKey: "keeping") } }

    init() {
        leftOutApps = Set(store.stringArray(forKey: "leftOutApps") ?? [])
        keepsMedia = store.bool(forKey: "keepsMedia")
        keeping = store.string(forKey: "keeping").flatMap(History.Keeping.init) ?? .everything
    }

    var folders: [String] {
        get {
            if let folders = store.stringArray(forKey: "folders") { return folders }
            // Version 0.1 had one folder.
            return store.string(forKey: "projectFolder").map { [$0] } ?? []
        }
        set { store.set(newValue, forKey: "folders") }
    }
}

struct ProjectID: Hashable { let folder: String, document: Int }

struct Notice: Equatable { let title: String, text: String }

/// Everything the windows show and do.
@MainActor @Observable
final class Library {
    let preferences = Preferences()
    private(set) var folders: [WatchedFolder] = []
    var selection: ProjectID?
    var version: UUID?
    var notice: Notice?
    /// What is being done right now, such as "Going back…".
    private(set) var activity: String?
    private(set) var places: [ProjectFinder.Place]?
    var isFinding = false
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private let pictures = NSCache<NSUUID, NSImage>()
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var lastThinning = Date.distantPast
    /// Pictures of the pages are made from sample folders, never the user's.
    @ObservationIgnored private let isDemo = ProcessInfo.processInfo.environment["STRATA_FOLDERS"] != nil

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        let paths = ProcessInfo.processInfo.environment["STRATA_FOLDERS"].map { $0.split(separator: ":").map(String.init) } ?? preferences.folders
        folders = paths.map { WatchedFolder(URL(fileURLWithPath: $0, isDirectory: true)) }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.openAll() } }
        center.addObserver(forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main) { [weak self] note in
            let volume = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            // An open history would keep the disk from being ejected.
            MainActor.assumeIsolated { self?.closeFolders(on: volume) }
        }
        center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.openAll() } }
        openAll()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                await thinIfWanted()
            }
        }
    }

    private func openAll() {
        for folder in folders where !folder.isConnected { Task { await folder.open(preferences) } }
    }

    private func closeFolders(on volume: String?) {
        guard let volume, volume != "/" else { return }
        for folder in folders where folder.id == volume || folder.id.hasPrefix(volume + "/") { folder.close() }
    }

    // MARK: - Folders

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Watch"
        panel.message = "Choose the folder that holds your projects. Strata keeps their versions in a hidden .strata folder inside it."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { add(url) }
    }

    func add(_ url: URL) {
        let url = url.standardizedFileURL
        if let outer = folders.first(where: { url.path == $0.id || url.path.hasPrefix($0.id + "/") }) {
            notice = Notice(title: "Already Watched", text: "\(outer.url.path == url.path ? "Strata already watches" : "“\(url.lastPathComponent)” is inside") “\(outer.name)”\(outer.url.path == url.path ? "." : ", which Strata already watches.")")
            return
        }
        let folder = WatchedFolder(url)
        Task {
            await folder.open(preferences)
            guard folder.isConnected else {
                notice = Notice(title: "This Folder Can't Be Watched", text: folder.problem ?? "Choose another folder.")
                return
            }
            folders.append(folder)
            places?.removeAll { $0.folder.path == url.path }
            saveFolders()
        }
    }

    /// The versions stay in the folder and are there again when it's added.
    func remove(_ folder: WatchedFolder) {
        folder.close()
        folders.removeAll { $0.id == folder.id }
        if selection?.folder == folder.id { selection = nil }
        saveFolders()
    }

    private func saveFolders() { if !isDemo { preferences.folders = folders.map(\.id) } }

    func lookEverywhere() { for folder in folders { folder.look(after: .zero) } }

    func findPlaces() {
        guard !isFinding else { return }
        isFinding = true
        Task {
            let found = await ProjectFinder.places()
            places = found.filter { place in !folders.contains { place.folder.path == $0.id || place.folder.path.hasPrefix($0.id + "/") } }
            isFinding = false
        }
    }

    // MARK: - Projects

    var folder: WatchedFolder? { folders.first { $0.id == selection?.folder } }
    var document: Document? { folder?.documents.first { $0.id == selection?.document } }

    func app(_ document: Document) -> CatalogApp? { Catalog.standard.named(document.app) }

    func file(_ document: Document, in folder: WatchedFolder) -> URL { folder.url.appending(path: document.path) }

    /// The icon of the app if it's installed, or else of the file type.
    func icon(_ name: String) -> NSImage {
        if let icon = icons[name] { return icon }
        let app = Catalog.standard.named(name)
        let installed = app?.bundleIDs.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        let icon = installed.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .init(filenameExtension: app?.files.first ?? app?.packages.first ?? "") ?? .data)
        icons[name] = icon
        return icon
    }

    /// The name of the running app a project belongs to, to warn before its
    /// file is replaced.
    func runningApp(_ document: Document) -> String? {
        guard let app = app(document) else { return nil }
        return NSWorkspace.shared.runningApplications.contains { app.bundleIDs.contains($0.bundleIdentifier ?? "") } ? app.name : nil
    }

    func picture(_ version: UUID) async -> NSImage? {
        if let picture = pictures.object(forKey: version as NSUUID) { return picture }
        guard let history = folder?.history, let data = try? await history.preview(version), let picture = NSImage(data: data) else { return nil }
        pictures.setObject(picture, forKey: version as NSUUID)
        return picture
    }

    // MARK: - Doing things

    /// Runs something that changes a history, one at a time, and shows what
    /// went wrong.
    func perform(_ activity: String, _ action: @escaping @MainActor (WatchedFolder, History) async throws -> Void) {
        guard self.activity == nil, let folder, let history = folder.history else { return }
        self.activity = activity
        Task {
            do { try await action(folder, history) } catch { notice = Notice(title: "That Didn't Work", text: error.localizedDescription) }
            await folder.reload()
            self.activity = nil
        }
    }

    func restore(_ version: Version) {
        perform("Going back…") { _, history in
            try await history.restore(version.id)
            self.version = try await history.versions(of: version.document).first?.id
        }
    }

    func saveCopy(_ version: Version) {
        perform("Saving a copy…") { _, history in
            let copy = try await history.copy(version.id)
            NSWorkspace.shared.activateFileViewerSelecting([copy])
        }
    }

    func startVariation(_ name: String, from version: Version) {
        perform("Starting \(name)…") { _, history in
            try await history.startVariation(name, from: version.id)
            self.version = try await history.versions(of: version.document).first?.id
        }
    }

    func switchVariation(_ document: Document, to name: String) {
        perform("Switching to \(name)…") { _, history in
            try await history.switchVariation(document.id, to: name)
            self.version = try await history.versions(of: document.id).first?.id
        }
    }

    func label(_ version: Version, _ text: String) { perform("Naming…") { _, history in try await history.label(version.id, as: text) } }

    func delete(_ version: Version) {
        perform("Deleting…") { _, history in
            try await history.delete([version.id])
            if self.version == version.id { self.version = nil }
        }
    }

    func ignore(_ document: Document, _ isIgnored: Bool) {
        perform(isIgnored ? "Pausing…" : "Resuming…") { folder, history in
            try await history.ignore(document.id, isIgnored)
            if !isIgnored { folder.look(after: .zero) }
        }
    }

    func forget(_ document: Document) {
        perform("Deleting the history…") { _, history in
            try await history.forget(document.id)
            if self.selection?.document == document.id { self.selection = nil }
        }
    }

    func restoreMedia(_ version: Version) {
        perform("Putting media back…") { _, history in
            let count = try await history.restoreMedia(of: version.id)
            self.notice = Notice(title: "Media Files", text: count == 1 ? "One file is back in its place." : "\(count) files are back in their places.")
        }
    }

    // MARK: - Settings

    func setKeepsMedia(_ isOn: Bool) {
        preferences.keepsMedia = isOn
        for folder in folders { Task { try? await folder.history?.setKeepsMedia(isOn) } }
    }

    func setLeftOut(_ app: String, _ isLeftOut: Bool) {
        if isLeftOut { preferences.leftOutApps.insert(app) } else { preferences.leftOutApps.remove(app) }
        let apps = preferences.leftOutApps
        for folder in folders {
            Task {
                await folder.history?.leaveOut(apps)
                if !isLeftOut { folder.look(after: .seconds(1)) }
            }
        }
    }

    private func thinIfWanted() async {
        guard preferences.keeping == .smart, Date.now.timeIntervalSince(lastThinning) > 86_400 else { return }
        lastThinning = .now
        for folder in folders {
            guard let history = folder.history, let count = try? await history.thinOut().versions, count > 0 else { continue }
            await folder.reload()
        }
    }

    func setKeeping(_ keeping: History.Keeping) {
        preferences.keeping = keeping
        lastThinning = .distantPast
        Task { await thinIfWanted() }
    }

    /// How many versions thinning would delete now.
    func spareVersions() async -> Int {
        var count = 0
        for folder in folders { count += (try? await folder.history?.spareVersions()) ?? 0 }
        return count
    }

    func size() async -> Int {
        var size = 0
        for folder in folders { size += await folder.history?.size().pieces ?? 0 }
        return size
    }

    func checkEverything() async -> Int? {
        var damaged = 0
        for folder in folders {
            guard let history = folder.history else { continue }
            guard let found = try? await history.check() else { return nil }
            damaged += found.count
        }
        return damaged
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { newValue ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch {
                notice = Notice(title: "Opening at Login", text: "macOS didn't accept the change: \(error.localizedDescription)")
            }
        }
    }

    /// One line for the menu bar.
    var status: String {
        if let activity { return activity }
        if folders.isEmpty { return "No folders yet" }
        if folders.contains(where: \.isScanning) { return "Looking for changes…" }
        if let problem = folders.compactMap(\.problem).first { return problem }
        let count = folders.reduce(0) { $0 + $1.documents.count }
        return count == 1 ? "Watching 1 project" : "Watching \(count) projects"
    }
}
