import StrataCore
import SwiftUI

enum DetailPage: String, CaseIterable, Identifiable {
    case changes, timeline, contents, media
    var id: String { rawValue }
}

struct VersionDetail: View {
    @Environment(Library.self) private var library
    @State private var versions: [Version] = []
    @State private var info: ProjectInfo?
    @State private var media: [MediaFile] = []
    @State private var page: DetailPage = .changes
    /// Compare with this one instead of the version before.
    @State private var other: UUID?
    @State private var compared: [Change]?
    @State private var picture: NSImage?
    @State private var restoring = false
    @State private var naming = false
    @State private var branching = false
    @State private var text = ""

    private var version: Version? { versions.first { $0.id == library.version } }
    private struct Key: Equatable { let version: UUID?, revision: Int? }

    var body: some View {
        Group {
            if let version, let document = library.document, version.document == document.id {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(version, document)
                        if versions.count > 1 {
                            Dial(dates: versions.reversed().map(\.date), marked: Set(versions.reversed().enumerated().filter { $0.element.label != nil }.map(\.offset)), index: Binding(
                                get: { versions.firstIndex { $0.id == version.id }.map { versions.count - 1 - $0 } ?? 0 },
                                set: { library.version = versions[versions.count - 1 - $0].id }))
                        }
                        if let picture {
                            Image(nsImage: picture).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: Measure.inside(Measure.card, by: Measure.tight), style: .continuous)).frame(maxWidth: .infinity, maxHeight: 230)
                                .padding(Measure.tight).card()
                                .accessibilityLabel("Preview")
                        }
                        if let facts = info?.facts, !facts.isEmpty { Facts(facts: facts) }
                        if info != nil {
                            tabs
                        }
                        switch pages.contains(page) ? page : .changes {
                        case .changes: changes(version)
                        case .timeline: TimelineView(timelines: info?.timelines ?? [], unit: info?.unit)
                        case .contents: Contents(items: info?.items ?? [])
                        case .media: MediaList(files: media) { library.restoreMedia(version) }
                        }
                    }
                    .padding(Measure.margin).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
                }
                .toolbar { buttons(version, document) }
                .scrollContentBackground(.hidden)
                .confirmationDialog("Go back to \(version.title)?", isPresented: $restoring) {
                    Button("Go Back") { library.restore(version) }
                } message: { Text(warning(document)) }
                .alert("Name This Version", isPresented: $naming) {
                    TextField("Name", text: $text)
                    Button("Save") { library.label(version, text) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Named versions are never thinned out.") }
                .alert("New Variation", isPresented: $branching) {
                    TextField("Name, such as Radio Edit", text: $text)
                    Button("Start") { library.startVariation(text, from: version) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Puts this version in the project file and keeps your next saves apart from “\(document.variation)”. You can switch between them at any time. \(warning(document))") }
            } else {
                ContentUnavailableView("No Version Selected", systemImage: "clock.arrow.circlepath")
            }
        }
        .pane(Look.paper)
        .task(id: Key(version: library.version, revision: library.folder?.revision)) { await load() }
        .onChange(of: library.version) { other = nil; compared = nil }
        .onReceive(NotificationCenter.default.publisher(for: .showPage)) { if let page = $0.object as? DetailPage { self.page = page } }
    }

    private func load() async {
        guard let id = library.version, let document = library.document, let history = library.folder?.history else { versions = []; return }
        let list = (try? await history.versions(of: document.id)) ?? []
        guard !Task.isCancelled else { return }
        versions = list
        picture = await library.picture(id)
        let newInfo = (try? await history.info(id)) ?? nil, newMedia = (try? await history.media(of: id)) ?? []
        guard !Task.isCancelled else { return }
        info = newInfo
        media = newMedia
    }

    private func warning(_ document: Document) -> String {
        let close = library.runningApp(document).map { "\($0) is open. Close the project there first, or it may save over this." } ?? "Close the project in its app first."
        return document.isMissing ? "The file will be put back where it was." : "\(close) What's in the file now is kept as a version."
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(pages) { item in
                let isOn = item == (pages.contains(page) ? page : .changes)
                Button { page = item } label: {
                    Text(title(item)).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 16).padding(.vertical, 7)
                        .foregroundStyle(isOn ? .white : .primary).background { if isOn { Capsule().fill(Look.glow) } }.contentShape(.capsule)
                }
                .buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(4).floating(Capsule(), Look.card)
    }

    private var pages: [DetailPage] {
        var pages: [DetailPage] = [.changes]
        if info?.timelines.isEmpty == false { pages.append(.timeline) }
        if info?.items.isEmpty == false { pages.append(.contents) }
        if !media.isEmpty { pages.append(.media) }
        return pages
    }

    private func title(_ page: DetailPage) -> String {
        let missing = media.count { !$0.isThere }
        return switch page {
        case .changes: "Changes"
        case .timeline: "Timeline"
        case .contents: "Contents"
        case .media: missing > 0 ? "Media, \(missing) missing" : "Media"
        }
    }

    private func header(_ version: Version, _ document: Document) -> some View {
        HStack(alignment: .center, spacing: 16) {
        VStack(alignment: .leading, spacing: 4) {
            Text(version.label ?? version.date.formatted(date: .long, time: .shortened)).font(.display).textSelection(.enabled)
            Text([version.label == nil ? nil : version.date.formatted(date: .long, time: .shortened), info?.savedBy ?? document.app, version.size.formatted(.byteCount(style: .file))].compactMap(\.self).joined(separator: "  ·  "))
                .foregroundStyle(.secondary)
            if let note = version.note { Text(note).foregroundStyle(.secondary) }
        }
        Spacer(minLength: 0)
        Button("Go Back", systemImage: "arrow.uturn.backward") { restoring = true }.buttonStyle(PillButton(isMain: true)).fixedSize().help("Put this version in the project file")
        }
    }

    @ToolbarContentBuilder private func buttons(_ version: Version, _ document: Document) -> some ToolbarContent {
        ToolbarItemGroup {
            Button("Name", systemImage: "tag") { text = version.label ?? ""; naming = true }.help("Give this version a name")
            Button("New Variation", systemImage: "arrow.triangle.branch") { text = ""; branching = true }.help("Start a separate line of versions from here")
            Button("Save a Copy", systemImage: "plus.square.on.square") { library.saveCopy(version) }.help("Save this version as a new file beside the project")
        }
    }

    // MARK: - Changes

    @ViewBuilder private func changes(_ version: Version) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if versions.count > 1 {
                Picker("Compared with", selection: $other) {
                    Text("The version before").tag(UUID?.none)
                    Divider()
                    ForEach(versions.filter { $0.id != version.id }) { Text($0.label ?? $0.date.formatted(date: .abbreviated, time: .standard)).tag(Optional($0.id)) }
                }
                .fixedSize()
            }
            let list = other == nil ? version.changes : compared
            if let list {
                if list.isEmpty { Text("This is the first version, so there is nothing to compare it with.").foregroundStyle(.secondary) }
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(list.enumerated()), id: \.offset) { _, change in ChangeRow(change: change) }
                }
            } else { ProgressView().controlSize(.small) }
        }
        .task(id: other) {
            compared = nil
            guard let other, let history = library.folder?.history else { return }
            compared = (try? await history.compare(version.id, with: other)) ?? [Change(.note, "These two versions couldn't be compared.")]
        }
    }
}

struct ChangeRow: View {
    let change: Change

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 18).accessibilityHidden(true)
            Text(change.text).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Measure.gap).padding(.vertical, Measure.tight).card()
    }

    private var symbol: String {
        switch change.kind {
        case .added: "plus.circle.fill"
        case .removed: "minus.circle.fill"
        case .changed: "pencil.circle.fill"
        case .moved: "arrow.left.and.right.circle.fill"
        case .note: "info.circle"
        }
    }

    private var color: Color {
        switch change.kind {
        case .added: .green
        case .removed: .red
        case .changed: .orange
        case .moved: .blue
        case .note: .secondary
        }
    }
}

struct Facts: View {
    let facts: [ProjectInfo.Fact]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: Measure.gap, alignment: .topLeading)], alignment: .leading, spacing: Measure.gap) {
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.name).font(.caption).foregroundStyle(.secondary)
                    Text(fact.value).font(.heading).lineLimit(2).textSelection(.enabled)
                }
                .padding(Measure.gap).frame(maxWidth: .infinity, alignment: .leading).card()
                .accessibilityElement(children: .combine)
            }
        }
    }
}

// MARK: - Timeline

struct TimelineView: View {
    let timelines: [ProjectInfo.Timeline], unit: ProjectInfo.TimeUnit?
    @State private var chosen: String?

    var body: some View {
        if let timeline = timelines.first(where: { $0.id == chosen }) ?? timelines.max(by: { $0.lanes.count < $1.lanes.count }) {
            VStack(alignment: .leading, spacing: 10) {
                if timelines.count > 1 {
                    Picker("Sequence", selection: Binding(get: { timeline.id }, set: { chosen = $0 })) { ForEach(timelines) { Text($0.name.isEmpty ? "Main" : $0.name).tag($0.id) } }.fixedSize()
                }
                HStack { Spacer().frame(width: 150); Text(mark(timeline.start)); Spacer(); Text(mark(timeline.end)) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                LazyVStack(spacing: 3) {
                    ForEach(Array(timeline.lanes.enumerated()), id: \.element.id) { index, lane in
                        HStack(spacing: 8) {
                            Text(lane.name).font(.caption).lineLimit(1).truncationMode(.middle).frame(width: 142, alignment: .leading)
                            LaneView(lane: lane, start: timeline.start, end: max(timeline.end, timeline.start + 0.001), color: Color(nsColor: Preview.color(index)))
                        }
                    }
                }
            }
        }
    }

    private func mark(_ value: Double) -> String {
        unit == .beats ? "Beat \(Int(value.rounded()) + 1)" : Duration.seconds(value).formatted(.time(pattern: value >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

struct LaneView: View {
    let lane: ProjectInfo.Lane, start: Double, end: Double, color: Color

    var body: some View {
        Canvas { context, size in
            let scale = size.width / (end - start)
            for bar in lane.bars {
                let x = (bar.span.start - start) * scale, rect = CGRect(x: x, y: 1, width: max(2, (bar.span.end - bar.span.start) * scale - 1), height: size.height - 2)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(color))
                if rect.width > 34 {
                    var inner = context
                    inner.clip(to: Path(rect.insetBy(dx: 4, dy: 0)))
                    inner.draw(Text(bar.name).font(.system(size: 10)).foregroundStyle(.black.opacity(0.75)), at: CGPoint(x: rect.minX + 5, y: rect.midY), anchor: .leading)
                }
            }
        }
        .frame(height: 20).background(Look.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
        .accessibilityElement().accessibilityLabel("\(lane.name): \(lane.bars.prefix(20).map(\.name).joined(separator: ", "))")
    }
}

// MARK: - Contents and media

struct Contents: View {
    let items: [ProjectInfo.Item]
    @State private var search = ""

    /// The item with how deep it is in the project.
    private struct Row: Identifiable { let id: Int, item: ProjectInfo.Item, depth: Int }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search the contents", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.item.name.isEmpty ? row.item.kind.prefix(1).uppercased() + row.item.kind.dropFirst() : row.item.name).lineLimit(1)
                            if !row.item.facts.isEmpty { Text(row.item.facts.map { "\($0.name) \($0.value)" }.joined(separator: "  ·  ")).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        Spacer()
                        Text(row.item.kind).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.leading, CGFloat(row.depth) * 16).padding(.vertical, 5)
                    Divider()
                }
            }
        }
    }

    private var rows: [Row] {
        if !search.isEmpty {
            return items.enumerated().filter { $0.element.name.localizedCaseInsensitiveContains(search) || $0.element.kind.localizedCaseInsensitiveContains(search) }.map { Row(id: $0.offset, item: $0.element, depth: 0) }
        }
        var children: [String: [Int]] = [:], roots: [Int] = []
        let known = Set(items.map(\.id))
        for (index, item) in items.enumerated() {
            if let parent = item.parent, parent != item.id, known.contains(parent) { children[parent, default: []].append(index) } else { roots.append(index) }
        }
        var rows: [Row] = [], seen = Set<Int>(), stack = roots.reversed().map { ($0, 0) }
        while let (index, depth) = stack.popLast() {
            guard seen.insert(index).inserted else { continue }
            rows.append(Row(id: index, item: items[index], depth: min(depth, 8)))
            for child in (children[items[index].id] ?? []).reversed() { stack.append((child, depth + 1)) }
        }
        return rows
    }
}

struct MediaList: View {
    let files: [MediaFile]
    let restore: () -> Void

    var body: some View {
        let back = files.count { !$0.isThere && $0.isKept }
        VStack(alignment: .leading, spacing: 8) {
            if back > 0 {
                HStack {
                    Text(back == 1 ? "Strata has a copy of one missing file." : "Strata has copies of \(back) missing files.")
                    Button("Put Back") { restore() }
                }
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(files.sorted { !$0.isThere && $1.isThere }) { file in
                    HStack(spacing: 8) {
                        Image(systemName: file.isThere ? "checkmark.circle" : "questionmark.circle.fill").foregroundStyle(file.isThere ? Color.secondary : .orange)
                            .accessibilityLabel(file.isThere ? "There" : "Missing")
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name).lineLimit(1)
                            Text(file.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Text(file.isThere ? (file.isKept ? "Kept" : "") : (file.isKept ? "Missing, kept" : "Missing")).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5).help(file.path)
                    Divider()
                }
            }
        }
    }
}
