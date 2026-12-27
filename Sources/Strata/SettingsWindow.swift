import StrataCore
import SwiftUI

struct SettingsWindow: View {
    enum Pane { case general, apps, updates }
    @State var pane = Pane.general

    var body: some View {
        TabView(selection: $pane) {
            Tab("General", systemImage: "gearshape", value: .general) { GeneralSettings() }
            Tab("Apps", systemImage: "square.grid.2x2", value: .apps) { AppSettings() }
            Tab("Updates", systemImage: "arrow.down.circle", value: .updates) { Form { UpdateRows() }.formStyle(.grouped) }
        }
        .frame(width: 520, height: 480)
        .onReceive(NotificationCenter.default.publisher(for: .showUpdates)) { _ in pane = .updates }
        .onAppear { if Updater.app.isWorking { pane = .updates } }
    }
}

private struct GeneralSettings: View {
    @Environment(Library.self) private var library
    @State private var opensAtLogin = false
    @State private var size: Int?
    @State private var spare: Int?
    @State private var isThinning = false
    @State private var check: String?
    @State private var isChecking = false

    var body: some View {
        Form {
            Section {
                Toggle("Open Strata at login", isOn: Binding(get: { opensAtLogin }, set: { library.opensAtLogin = $0; opensAtLogin = library.opensAtLogin }))
            } footer: { Text("Versions are only kept while Strata is running. Closing the window is fine.") }
            Section {
                Picker("Keep", selection: Binding(get: { library.preferences.keeping }, set: { choose($0) })) {
                    Text("Every version").tag(History.Keeping.everything)
                    Text("Fewer old versions").tag(History.Keeping.smart)
                }
                Toggle("Also keep the media files projects use", isOn: Binding(get: { library.preferences.keepsMedia }, set: { library.setKeepsMedia($0) }))
            } header: { Text("Versions") } footer: {
                Text("“Fewer old versions” keeps everything for a week, then one version a day, and after three months one a week. Named versions always stay. Media on the same disk takes no extra space until you change or delete it.")
            }
            Section("Storage") {
                LabeledContent("Space used by versions", value: size?.formatted(.byteCount(style: .file)) ?? "…")
                HStack {
                    Button("Check All Versions") { runCheck() }.disabled(isChecking || library.folders.isEmpty)
                    if isChecking { ProgressView().controlSize(.small) }
                    if let check { Text(check).foregroundStyle(.secondary) }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            opensAtLogin = library.opensAtLogin
            size = await library.size()
        }
        .confirmationDialog("Keep fewer old versions?", isPresented: $isThinning) {
            Button("Delete \(spare ?? 0) Versions", role: .destructive) { library.setKeeping(.smart) }
        } message: { Text("\(spare ?? 0) old versions will be deleted now, and more as they get older. They can't be brought back.") }
    }

    private func choose(_ keeping: History.Keeping) {
        guard keeping == .smart else { return library.setKeeping(keeping) }
        Task {
            let count = await library.spareVersions()
            spare = count
            if count > 0 { isThinning = true } else { library.setKeeping(.smart) }
        }
    }

    private func runCheck() {
        isChecking = true
        check = nil
        Task {
            let damaged = await library.checkEverything()
            check = switch damaged {
            case nil: "The check couldn't finish."
            case 0: "All versions are intact."
            case 1: "One version is damaged."
            case let count?: "\(count) versions are damaged."
            }
            isChecking = false
        }
    }
}

private struct AppSettings: View {
    @Environment(Library.self) private var library
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search \(Catalog.standard.apps.count) apps or file types", text: $search).textFieldStyle(.roundedBorder).padding(16)
            List {
                ForEach(Catalog.standard.fields, id: \.self) { field in
                    let apps = Catalog.standard.apps.filter { $0.field == field && matches($0) }
                    if !apps.isEmpty { Section(field) { ForEach(apps) { row($0) } } }
                }
            }
            Text("Strata tells what changed in projects of apps marked “Details”. For the others it keeps versions and shows a picture when macOS has one.")
                .font(.caption).foregroundStyle(.secondary).padding(16)
        }
    }

    private func matches(_ app: CatalogApp) -> Bool {
        search.isEmpty || [app.name, app.maker].contains { $0.localizedCaseInsensitiveContains(search) } || types(app).contains { $0.localizedCaseInsensitiveContains(search) }
    }

    private func types(_ app: CatalogApp) -> [String] {
        var types = app.files.map { "." + $0 }
        for type in app.packages where !app.files.contains(type) { types.append("." + type) }
        return types + app.fileNames
    }

    private func row(_ app: CatalogApp) -> some View {
        Toggle(isOn: Binding(get: { !library.preferences.leftOutApps.contains(app.name) }, set: { library.setLeftOut(app.name, !$0) })) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                    Text(types(app).joined(separator: "  ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if app.hasDetails { Text("Details").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}
