import AppKit
import Foundation
import Sparkle
import SwiftUI

/// Sparkle, set up for a menu bar app that never quits: updates are checked hourly, downloaded in the
/// background, and installed as soon as they're ready instead of waiting for a quit. After installing,
/// Sparkle relaunches the app by hand, and that copy hands itself back to the LaunchAgent (see main).
final class UpdatesModel: NSObject, ObservableObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    @Published var automatic = true { didSet { controller?.updater.automaticallyDownloadsUpdates = automatic } }
    @Published var lastCheck = ""

    var version: String {
        let i = Bundle.main.infoDictionary ?? [:]
        return "\(i["CFBundleShortVersionString"] as? String ?? "?") (build \(i["CFBundleVersion"] as? String ?? "?"))"
    }

    var available: Bool { Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil }

    func start() {
        guard available, controller == nil else { return }
        let c = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        controller = c
        c.updater.automaticallyChecksForUpdates = true
        automatic = c.updater.automaticallyDownloadsUpdates
        refreshLastCheck()
        log("updates: checking \(Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") ?? "")")
    }

    func check() { controller?.checkForUpdates(nil) }

    private func refreshLastCheck() {
        if let d = controller?.updater.lastUpdateCheckDate {
            lastCheck = DateFormatter.localizedString(from: d, dateStyle: .medium, timeStyle: .short)
        }
    }

    // Install now rather than on quit: this app doesn't quit by itself.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        log("updates: installing \(item.displayVersionString) (build \(item.versionString))")
        immediateInstallHandler()
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        DispatchQueue.main.async { self.refreshLastCheck() }
        if let error = error as NSError?, error.domain == SUSparkleErrorDomain, error.code != Int(SUError.noUpdateError.rawValue) {
            log("updates: \(error.localizedDescription)")
        }
    }
}

struct UpdatesTab: View {
    @ObservedObject var updates: UpdatesModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 48, height: 48)
                    VStack(alignment: .leading) {
                        Text("TV Lights").font(.headline)
                        Text("Version \(updates.version)").foregroundColor(.secondary)
                    }
                }
            }
            Section {
                if updates.available {
                    Toggle("Download and install updates automatically", isOn: $updates.automatic)
                    HStack {
                        Text(updates.lastCheck.isEmpty ? "Not checked yet" : "Last checked: \(updates.lastCheck)").foregroundColor(.secondary)
                        Spacer()
                        Button("Check for Updates…") { updates.check() }
                    }
                } else {
                    Text("Updates aren't set up in this build.").foregroundColor(.secondary)
                }
            } header: { Text("Updates") }
        }
        .formStyle(.grouped)
    }
}
