import StrataCore
import SwiftUI

@main
struct StrataApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @State private var library = Library()

    var body: some Scene {
        Window("Strata", id: "main") {
            MainWindow()
                .environment(library)
                .frame(minWidth: 980, minHeight: 600)
                .onAppear { delegate.library = library; library.start() }
        }
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(after: .appInfo) { UpdateCommand() }
            CommandGroup(replacing: .newItem) {
                Button("Add Folder…") { library.chooseFolder() }.keyboardShortcut("o")
                Button("Look for Changes") { library.lookEverywhere() }.keyboardShortcut("r").disabled(library.folders.isEmpty)
            }
        }

        Settings { SettingsWindow().environment(library) }

        MenuBarExtra {
            MenuPanel().environment(library)
        } label: {
            MenuIcon().environment(library)
        }
    }
}

struct UpdateCommand: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View { Button("Check for Updates…") { Updater.app.check(); openSettings(); NotificationCenter.default.post(name: .showUpdates, object: nil) } }
}

/// Always there, unlike the window, so it starts the watching.
struct MenuIcon: View {
    @Environment(Library.self) private var library
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: "square.3.layers.3d")
            .accessibilityLabel("Strata")
            .onAppear {
                library.start()
                Updater.app.start { [library] in library.folders.contains(where: \.isScanning) }
            }
            .onChange(of: library.notice) {
                guard library.notice != nil else { return }
                openWindow(id: "main")
                NSApp.activate()
            }
    }
}

struct MenuPanel: View {
    @Environment(Library.self) private var library
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(library.status)
        ForEach(recent, id: \.1.id) { folder, document in
            Button("\(document.name), \(document.lastChange.formatted(.relative(presentation: .named)))") {
                library.selection = ProjectID(folder: folder.id, document: document.id)
                show()
            }
        }
        Divider()
        Button("Open Strata") { show() }
        Button("Look for Changes") { library.lookEverywhere() }.disabled(library.folders.isEmpty)
        SettingsLink { Text("Settings…") }
        Divider()
        Button("Quit Strata") { NSApp.terminate(nil) }
    }

    private var recent: [(WatchedFolder, Document)] {
        Array(library.folders.flatMap { folder in folder.documents.map { (folder, $0) } }.sorted { $0.1.lastChange > $1.1.lastChange }.prefix(5))
    }

    private func show() {
        openWindow(id: "main")
        NSApp.activate()
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    @MainActor var library: Library?

    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { Updater.app.quit() } }

    /// Keeps watching with the window closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    #if DEBUG
    /// `STRATA_SNAPSHOT=folder` saves pictures of the window and quits.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let target = ProcessInfo.processInfo.environment["STRATA_SNAPSHOT"] else { return }
        Task { @MainActor in
            for _ in 0..<150 {
                try? await Task.sleep(for: .milliseconds(200))
                if let library, library.folders.allSatisfy({ $0.revision > 0 && !$0.isScanning }) { break }
            }
            guard let library else { return NSApp.terminate(nil) }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                NSApp.appearance = NSAppearance(named: appearance)
                await settings(library, appearance, target)
                let projects = library.folders.flatMap { folder in folder.documents.map { ProjectID(folder: folder.id, document: $0.id) } }
                if projects.isEmpty { await picture("welcome", appearance, target) }
                for (index, project) in projects.prefix(Int(ProcessInfo.processInfo.environment["STRATA_PROJECTS"] ?? "") ?? 6).enumerated() {
                    library.selection = project
                    for page in DetailPage.allCases {
                        NotificationCenter.default.post(name: .showPage, object: page)
                        await picture("\(index)-\(page.rawValue)", appearance, target)
                    }
                }
            }
            NSApp.terminate(nil)
        }
    }

    @MainActor private func settings(_ library: Library, _ appearance: NSAppearance.Name, _ folder: String) async {
        let view = NSHostingView(rootView: SettingsWindow(pane: .updates).environment(library))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        try? await Task.sleep(for: .seconds(2))
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appending(path: "settings-\(appearance == .aqua ? "light" : "dark").png"))
        }
        window.close()
    }

    @MainActor private func picture(_ name: String, _ appearance: NSAppearance.Name, _ folder: String) async {
        try? await Task.sleep(for: .milliseconds(1200))
        guard let window = NSApp.windows.first(where: { $0.styleMask.contains(.resizable) && $0.frame.width > 600 }), let view = window.contentView?.superview,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appending(path: "\(name)-\(appearance == .aqua ? "light" : "dark").png"))
    }
    #endif
}

extension Notification.Name {
    static let showPage = Notification.Name("StrataShowPage")
    static let showUpdates = Notification.Name("StrataShowUpdates")
}
