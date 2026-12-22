import AppKit
import StrataCore
import SwiftUI

@MainActor
final class ProjectModel: ObservableObject {
    @Published var folder: URL?
    @Published var snapshots: [Snapshot] = []
    @Published var selected: UUID?
    @Published var message = "Choose a folder containing Ableton Live sets."
    private var history: ProjectHistory?
    private var watch: FolderWatch?
    private var pending: Task<Void, Never>?

    var snapshot: Snapshot? { snapshots.first { $0.id == selected } }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Strata keeps snapshot history in a hidden .strata folder inside this project."
        if panel.runModal() == .OK, let folder = panel.url { open(folder) }
    }

    func open(_ folder: URL) {
        do {
            let resolved = folder.standardizedFileURL.resolvingSymlinksInPath()
            let newHistory = try ProjectHistory(folder: resolved)
            let newWatch = try FolderWatch(folder: resolved) { [weak self] in
                Task { @MainActor in self?.schedule() }
            }
            pending?.cancel()
            history = newHistory
            watch = newWatch
            self.folder = resolved
            UserDefaults.standard.set(resolved.path, forKey: "projectFolder")
            snapshots = []
            selected = nil
            schedule(delay: .zero)
        } catch {
            message = error.localizedDescription
        }
    }

    func schedule(delay: Duration = .seconds(2), retry: Bool = true) {
        pending?.cancel()
        pending = Task { [weak self, history] in
            do {
                try await Task.sleep(for: delay)
                guard let self, let history else { return }
                let issues = try await history.scan()
                let results = try await history.snapshots()
                guard !Task.isCancelled else { return }
                snapshots = results
                if selected == nil { selected = results.first?.id }
                message = issues.first ?? (results.isEmpty ? "Watching for Ableton saves…" : "Watching · \(results.count) snapshots")
                if !issues.isEmpty, retry { schedule(delay: .seconds(3), retry: false) }
            } catch is CancellationError {
                return
            } catch {
                self?.message = error.localizedDescription
            }
        }
    }

    func saveLabel(_ title: String, for item: Snapshot) {
        Task {
            do {
                try await history?.label(item.id, as: title)
                snapshots = try await history?.snapshots() ?? []
            } catch { message = error.localizedDescription }
        }
    }

    func restore(_ item: Snapshot, asCopy: Bool) {
        Task {
            do {
                guard let history else { return }
                let url = try await history.restore(item, asCopy: asCopy)
                if asCopy { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                schedule(delay: .zero)
            } catch { message = error.localizedDescription }
        }
    }
}

@main
struct StrataApp: App {
    @StateObject private var model = ProjectModel()

    var body: some Scene {
        WindowGroup("Strata") {
            ProjectView(model: model)
                .frame(minWidth: 820, minHeight: 530)
                .task {
                    if model.folder == nil, let path = UserDefaults.standard.string(forKey: "projectFolder") {
                        model.open(URL(fileURLWithPath: path))
                    }
                }
        }
        MenuBarExtra("Strata", systemImage: "clock.arrow.circlepath") {
            Text(model.message)
            Button("Choose Project…") { model.chooseFolder() }
            Button("Scan Now") { model.schedule(delay: .zero) }.disabled(model.folder == nil)
            Divider()
            Button("Quit Strata") { NSApp.terminate(nil) }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Choose Project…") { model.chooseFolder() }.keyboardShortcut("o")
            }
        }
    }
}

private struct ProjectView: View {
    @ObservedObject var model: ProjectModel
    @State private var name = ""
    @State private var restoreItem: Snapshot?
    @State private var comparisonID: UUID?

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selected) {
                ForEach(model.snapshots) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(item.label ?? URL(fileURLWithPath: item.path).lastPathComponent,
                              systemImage: item.label == nil ? "waveform" : "pin.fill")
                        Text(item.date, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(item.id)
                }
            }
            .navigationSplitViewColumnWidth(260)
        } detail: {
            if let item = model.snapshot {
                let alternatives = model.snapshots.filter { $0.path == item.path && $0.id != item.id }
                let baseline = alternatives.first { $0.id == comparisonID }
                let changes = baseline.map { item.arrangement.changes(from: $0.arrangement) } ?? item.changes
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(item.label ?? item.path).font(.largeTitle.bold())
                        Text(item.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                        HStack {
                            TextField("Snapshot label", text: $name)
                            Button("Save Label") { model.saveLabel(name, for: item) }
                            Button("Reveal Copy") { model.restore(item, asCopy: true) }
                            Button("Restore In Place") { restoreItem = item }
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Changes").font(.headline)
                            if !alternatives.isEmpty {
                                Picker("Compare with", selection: $comparisonID) {
                                    Text("Previous save").tag(UUID?.none)
                                    ForEach(alternatives) { snapshot in
                                        let date = snapshot.date.formatted(date: .abbreviated, time: .standard)
                                        Text(snapshot.label.map { "\($0) · \(date)" } ?? date)
                                            .tag(Optional(snapshot.id))
                                    }
                                }
                            }
                            ForEach(Array(changes.enumerated()), id: \.offset) { _, change in Text(change) }
                        }
                        VStack(alignment: .leading, spacing: 9) {
                            let axis = beatAxis(for: item.arrangement)
                            Text("Arrangement").font(.headline)
                            if let tempo = item.arrangement.tempo {
                                Text("\(tempo.formatted()) BPM").foregroundStyle(.secondary)
                            }
                            ForEach(Array(item.arrangement.tracks.enumerated()), id: \.offset) { _, track in
                                HStack {
                                    Text(track.name).frame(width: 140, alignment: .leading)
                                    ClipLane(track: track, axis: axis)
                                    Text("\(track.clips)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(26)
                }
                .onChange(of: item.id, initial: true) {
                    name = item.label ?? ""
                    comparisonID = nil
                }
            } else {
                ContentUnavailableView("No Snapshots", systemImage: "waveform", description: Text(model.message))
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Choose Project", systemImage: "folder.badge.plus") { model.chooseFolder() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Text(model.message).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(8).background(.thinMaterial)
        }
        .confirmationDialog("Restore this Ableton set?", isPresented: Binding(
            get: { restoreItem != nil }, set: { if !$0 { restoreItem = nil } }
        ), titleVisibility: .visible, presenting: restoreItem) { item in
            Button("Restore In Place", role: .destructive) { model.restore(item, asCopy: false); restoreItem = nil }
        } message: { item in
            Text("Close \(item.path) in Ableton first. Strata will snapshot the current file before replacing it.")
        }
    }

    private func beatAxis(for arrangement: Arrangement) -> ClosedRange<Double> {
        let clips = arrangement.tracks.flatMap { $0.arrangementClips ?? [] }
        let start = min(0, clips.compactMap(\.start).min() ?? 0)
        let end = clips.compactMap { $0.end ?? $0.start.map { $0 + 1 } }.max() ?? 16
        return start...max(start + 16, end)
    }
}

private struct ClipLane: View {
    let track: Arrangement.Track
    let axis: ClosedRange<Double>

    var body: some View {
        let clips = track.arrangementClips ?? []
        if clips.contains(where: { $0.start != nil }) {
            let span = axis.upperBound - axis.lowerBound
            Canvas { context, size in
                for clip in clips {
                    guard let start = clip.start else { continue }
                    let x = (start - axis.lowerBound) / span * size.width
                    let width = max(3, ((clip.end ?? (start + 1)) - start) / span * size.width)
                    let bar = CGRect(x: x, y: 2, width: min(size.width - x, width), height: size.height - 4)
                    if bar.width > 0 { context.fill(Path(roundedRect: bar, cornerRadius: 3), with: .color(.teal.opacity(0.76))) }
                }
            }
            .frame(height: 19)
            .background(.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(clips.map(\.name).joined(separator: ", "))
        } else {
            HStack {
                ForEach(0..<min(track.clips, 24), id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 3).fill(.teal.opacity(0.38)).frame(width: 12, height: 13)
                }
                Spacer(minLength: 0)
            }
        }
    }
}
