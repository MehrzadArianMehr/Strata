import StrataCore
import SwiftUI

struct VersionList: View {
    @Environment(Library.self) private var library
    @State private var versions: [Version] = []
    @State private var variations: [String] = []
    /// The variation shown, or nil for all.
    @State private var filter: String?
    @State private var deleting: Version?
    @State private var renaming: String?
    @State private var newName = ""

    var body: some View {
        @Bindable var library = library
        Group {
            if let document = library.document, let folder = library.folder {
                VStack(spacing: 0) {
                    if variations.count > 1 { bar(document) }
                    List(selection: $library.version) {
                        ForEach(days, id: \.day) { day in
                            Section {
                                Text(title(day.day)).font(.heading).padding(.top, Measure.tight).padding(.leading, Measure.tight).listRowSeparator(.hidden).selectionDisabled().accessibilityAddTraits(.isHeader)
                                ForEach(day.versions) { version in
                                    VersionRow(version: version, isCurrent: version.id == current(document)?.id, isFirst: version.id == versions.last?.id, showsVariation: variations.count > 1 && filter == nil, isSelected: version.id == library.version)
                                        .tag(version.id)
                                        .listRowSeparator(.hidden)
                                        .contextMenu {
                                            Button("Save a Copy") { library.saveCopy(version) }
                                            Button("Delete Version…") { deleting = version }
                                        }
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
                .navigationTitle(document.name)
                .navigationSubtitle(document.app)
                .task(id: Key(project: library.selection, revision: folder.revision)) { await load(document, folder) }
                .onChange(of: library.selection) { filter = nil }
            } else {
                ContentUnavailableView("No Project Selected", systemImage: "square.3.layers.3d", description: Text("Choose a project to see its versions."))
            }
        }
        .pane(Look.shelf)
        .confirmationDialog("Delete this version?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { version in
            Button("Delete Version", role: .destructive) { library.delete(version) }
        } message: { _ in Text("It can't be brought back. Other versions and the project file stay as they are.") }
        .alert("Rename Variation", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { old in
            TextField("Name", text: $newName)
            Button("Rename") {
                guard let document = library.document else { return }
                let name = newName
                library.perform("Renaming…") { _, history in try await history.renameVariation(document.id, old, to: name) }
                filter = nil
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private struct Key: Equatable { let project: ProjectID?, revision: Int }

    private func load(_ document: Document, _ folder: WatchedFolder) async {
        guard let history = folder.history, let list = try? await history.versions(of: document.id), let names = try? await history.variations(of: document.id), !Task.isCancelled else { return }
        // Follow new saves, unless the user is looking at an older version.
        let wasNewest = library.version == nil || library.version == versions.first?.id
        versions = list
        variations = names
        if wasNewest || !list.contains(where: { $0.id == library.version }) { library.version = list.first?.id }
    }

    private func bar(_ document: Document) -> some View {
        HStack {
            Picker("Variation", selection: $filter) {
                Text("All Variations").tag(String?.none)
                Divider()
                ForEach(variations, id: \.self) { Text($0 == document.variation ? "\($0) (in the file)" : $0).tag(Optional($0)) }
            }
            .labelsHidden()
            if let filter, filter != document.variation { Button("Switch") { library.switchVariation(document, to: filter) }.help("Put the newest version of \(filter) in the project file") }
            if let filter, filter != History.mainVariation { Button("Rename", systemImage: "pencil") { newName = filter; renaming = filter }.labelStyle(.iconOnly) }
        }
        .padding(10)
    }

    /// The version that is in the project file.
    private func current(_ document: Document) -> Version? { document.isMissing ? nil : versions.first { $0.variation == document.variation } }

    private var days: [(day: Date, versions: [Version])] {
        let shown = filter.map { name in versions.filter { $0.variation == name } } ?? versions
        return Dictionary(grouping: shown) { Calendar.current.startOfDay(for: $0.date) }.map { ($0.key, $0.value) }.sorted { $0.day > $1.day }
    }

    private func title(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(date: .long, time: .omitted)
    }
}

struct VersionRow: View {
    let version: Version, isCurrent: Bool, isFirst: Bool, showsVariation: Bool, isSelected: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VersionPicture(id: version.id).frame(width: 84, height: 56).clipShape(RoundedRectangle(cornerRadius: Measure.inside(Measure.card, by: Measure.tight), style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(version.label ?? version.date.formatted(date: .omitted, time: .shortened)).font(.system(size: 14, weight: .semibold).width(.expanded)).lineLimit(1)
                    Spacer(minLength: 4)
                    if version.label != nil { Text(version.date, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)) }
                }
                Text(summary).font(.caption).foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)).lineLimit(2)
                if isCurrent || showsVariation {
                    HStack(spacing: 6) {
                        if isCurrent { Label("In the file now", systemImage: "circle.fill").labelStyle(Dot()).foregroundStyle(isSelected ? .white : Look.accent) }
                        if showsVariation { Label(version.variation, systemImage: "arrow.triangle.branch").foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)).lineLimit(1) }
                    }
                    .font(.caption)
                }
            }
        }
        .padding(Measure.tight)
        .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background {
            if isSelected { Color.clear.floating(RoundedRectangle(cornerRadius: Measure.card, style: .continuous), Look.glow) } else { Color.clear.card() }
        }
        .padding(.vertical, 2).background(OwnSelection())
        .accessibilityElement(children: .combine)
    }

    private var summary: String {
        if let note = version.note { return note }
        if isFirst || version.changes.isEmpty { return "First version" }
        let more = version.changes.count - 1
        return version.changes[0].text + (more > 0 ? ", and \(more) more" : "")
    }
}

/// A label with a small dot.
struct Dot: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.font(.system(size: 6)); configuration.title.fontWeight(.medium) }
    }
}

struct VersionPicture: View {
    @Environment(Library.self) private var library
    let id: UUID
    @State private var picture: NSImage?

    var body: some View {
        ZStack {
            Rectangle().fill(Look.card)
            if let picture { Image(nsImage: picture).resizable().scaledToFit() } else { Image(systemName: "doc").font(.title3).foregroundStyle(Look.accent.opacity(0.55)) }
        }
        .task(id: id) { picture = await library.picture(id) }
        .accessibilityHidden(true)
    }
}
