import StrataCore
import SwiftUI

struct MainWindow: View {
    @Environment(Library.self) private var library

    var body: some View {
        @Bindable var library = library
        Group {
            if library.folders.isEmpty { Welcome() } else {
                NavigationSplitView {
                    ProjectList().navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 360)
                } content: {
                    VersionList().navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 460)
                } detail: {
                    VersionDetail()
                }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            }
        }
        .tint(Look.accent)
        .overlay(alignment: .bottom) {
            if let activity = library.activity {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text(activity) }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 8, y: 2).padding(20)
            }
        }
        .alert(library.notice?.title ?? "", isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })) {
            Button("OK") {}
        } message: { Text(library.notice?.text ?? "") }
    }
}

// MARK: - First start

struct Welcome: View {
    @Environment(Library.self) private var library

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(nsImage: Look.block).resizable().scaledToFit().frame(width: 290, height: 290)
                        .shadow(color: .black.opacity(0.45), radius: 34, y: 30).accessibilityHidden(true)
                    Text("Every save, kept").font(.system(size: 42, weight: .bold).width(.expanded))
                    Text("Choose the folder that holds your projects. Each time you save, Strata keeps a version you can look at, compare and go back to.")
                        .font(.title3).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).frame(maxWidth: 460)
                    Text("Works with \(Catalog.standard.apps.count) apps for music, video, 3D, design and documents.")
                        .font(.callout).foregroundStyle(.white.opacity(0.7))
                }
                HStack {
                    Button("Choose Folder…") { library.chooseFolder() }.buttonStyle(PillButton(isMain: true, onWall: true))
                    Button("Find My Projects") { library.findPlaces() }.buttonStyle(PillButton(onWall: true)).disabled(library.isFinding)
                }
                FoundPlaces().frame(maxWidth: 520)
            }
            .padding(40).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .background {
            ZStack {
                Look.wall
                RadialGradient(colors: [.white.opacity(0.28), .clear], center: UnitPoint(x: 0.5, y: 0.36), startRadius: 10, endRadius: 420)
            }
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .toolbar(removing: .title)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

/// Folders with projects that Spotlight knows of.
struct FoundPlaces: View {
    @Environment(Library.self) private var library

    var body: some View {
        if library.isFinding { ProgressView("Looking for projects…") }
        else if let places = library.places {
            if places.isEmpty { Text("No other folders with projects were found. You can still choose one yourself.").foregroundStyle(.secondary) }
            VStack(spacing: 0) {
                ForEach(places.prefix(12)) { place in
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().frame(width: 28, height: 28)
                        VStack(alignment: .leading) {
                            Text((place.folder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                            Text("\(place.projects == 1 ? "1 project" : "\(place.projects) projects"), \(place.apps.prefix(3).map(\.name).formatted(.list(type: .and)))")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("Watch") { library.add(place.folder) }
                    }
                    .padding(.vertical, 8)
                    if place.id != places.prefix(12).last?.id { Divider() }
                }
            }
        }
    }
}

struct AddFolderSheet: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Folders With Projects").font(.title2.bold())
            ScrollView { FoundPlaces() }.frame(minHeight: 200)
            HStack {
                Button("Choose Another Folder…") { dismiss(); library.chooseFolder() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 520, height: 420)
        .onAppear { library.findPlaces() }
    }
}

// MARK: - Projects

struct ProjectList: View {
    @Environment(Library.self) private var library
    @State private var search = ""
    @State private var isAdding = false
    @State private var forgetting: Document?
    @State private var removing: WatchedFolder?

    var body: some View {
        @Bindable var library = library
        List(selection: $library.selection) {
            ForEach(library.folders) { folder in
                Section {
                    ForEach(shown(folder)) { document in
                        ProjectRow(document: document, isSelected: library.selection == ProjectID(folder: folder.id, document: document.id))
                            .tag(ProjectID(folder: folder.id, document: document.id))
                            .listRowInsets(EdgeInsets(top: 0, leading: -6, bottom: 0, trailing: -6))
                            .contextMenu { menu(document, folder) }
                    }
                    if let problem = folder.problem {
                        Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                    } else if folder.documents.isEmpty, !folder.isScanning {
                        Text("No projects here yet").font(.caption).foregroundStyle(.secondary)
                    }
                    if let progress = folder.progress {
                        ProgressView(value: Double(progress.done), total: Double(progress.of)) { Text("Keeping \(progress.done) of \(progress.of)").font(.caption) }
                    }
                } header: {
                    Text(folder.name).foregroundStyle(.white.opacity(0.75)).help(folder.url.path)
                        .contextMenu {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder.url]) }
                            Button("Look for Changes") { folder.look(after: .zero) }
                            Divider()
                            Button("Stop Watching…") { removing = folder }
                        }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: Look.block).resizable().scaledToFit().frame(width: 54, height: 54).accessibilityHidden(true)
                Text(library.status).font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.85)).lineLimit(3)
                Spacer(minLength: 0)
            }
            .padding(Measure.tight)
            .background(.white.opacity(0.12), in: .rect(cornerRadius: Measure.card, style: .continuous)).padding(Measure.tight)
        }
        .background(Look.wall.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .searchable(text: $search, placement: .sidebar, prompt: "Projects or apps")
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("Choose Folder…") { library.chooseFolder() }
                    Button("Find My Projects…") { isAdding = true }
                } label: { Label("Add Folder", systemImage: "folder.badge.plus") }.tint(.white).foregroundStyle(.white)
            }
        }
        .sheet(isPresented: $isAdding) { AddFolderSheet() }
        .confirmationDialog("Delete all versions of “\(forgetting?.name ?? "")”?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { document in
            Button("Delete Versions", role: .destructive) { library.forget(document) }
        } message: { document in
            Text(document.isMissing ? "The project file is gone, so this can't be undone." : "The project file itself stays. The versions can't be brought back.")
        }
        .confirmationDialog("Stop watching “\(removing?.name ?? "")”?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { folder in
            Button("Stop Watching") { library.remove(folder) }
        } message: { _ in Text("The versions stay in the folder and are back when you add it again.") }
    }

    private func shown(_ folder: WatchedFolder) -> [Document] {
        search.isEmpty ? folder.documents : folder.documents.filter { $0.path.localizedCaseInsensitiveContains(search) || $0.app.localizedCaseInsensitiveContains(search) }
    }

    @ViewBuilder private func menu(_ document: Document, _ folder: WatchedFolder) -> some View {
        let file = library.file(document, in: folder)
        Button("Open") { NSWorkspace.shared.open(file) }.disabled(document.isMissing)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }.disabled(document.isMissing)
        Divider()
        Button(document.isIgnored ? "Keep New Versions" : "Pause Keeping Versions") {
            library.selection = ProjectID(folder: folder.id, document: document.id)
            library.ignore(document, !document.isIgnored)
        }
        Button("Delete All Versions…") {
            library.selection = ProjectID(folder: folder.id, document: document.id)
            forgetting = document
        }
    }
}

struct ProjectRow: View {
    @Environment(Library.self) private var library
    let document: Document, isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: library.icon(document.app)).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(document.name).fontWeight(isSelected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white).padding(.horizontal, Measure.tight).padding(.vertical, 6)
        .background { if isSelected { RoundedRectangle(cornerRadius: Measure.row, style: .continuous).fill(.white.opacity(0.22)) } }
        .background(OwnSelection())
        .opacity(document.isMissing || document.isIgnored ? 0.55 : 1)
        .help("\(document.path)\n\(document.app)")
    }

    private var detail: String {
        if document.isMissing { return "Deleted, versions kept" }
        if document.isIgnored { return "Paused" }
        return "\(document.versions == 1 ? "1 version" : "\(document.versions) versions"), \(document.lastChange.formatted(.relative(presentation: .named)))"
    }
}
