import StrataCore
import SwiftUI

extension Updater {
    static let app = Updater(UpdateSource(repository: "MehrzadArianMehr/Strata", file: ("Strata-", "-macos-\(Bundle.main.isUniversal ? "universal" : UpdateSource.thisMac).zip")))
}

/// The part of Settings that keeps the app up to date.
struct UpdateRows: View {
    @Bindable var updater = Updater.app

    var body: some View {
        LabeledContent("Version", value: updater.current.description)
        Toggle(isOn: $updater.isAutomatic) {
            Text("Update automatically")
            Text("Looks on GitHub a few times a day. A new version is checked, then installed when you're not using the app.").foregroundStyle(.secondary)
        }
        HStack {
            if updater.isReady { Button("Install and Restart") { updater.installNow() } }
            else { Button("Check Now") { updater.check() }.disabled(updater.isWorking) }
            if updater.isWorking { ProgressView().controlSize(.small) }
            Text(updater.status).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Link("All versions", destination: updater.page)
        }
    }
}
