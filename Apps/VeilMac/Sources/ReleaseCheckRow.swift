import Combine
import Sparkle
import SwiftUI
import VeilClientRuntime

/// Share one update session across the menu, settings and welcome sheet.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = AppUpdates()
    let source: ReleaseCheck?
    @Published private(set) var canCheck = false
    private var controller: SPUStandardUpdaterController?

    private override init() {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let info = Bundle.main.infoDictionary ?? [:]
        let candidate = ReleaseCheck(repository: info["VeilReleaseRepository"] as? String ?? "",
                                     installed: info["CFBundleShortVersionString"] as? String ?? "",
                                     architecture: arch)
        source = candidate?.feed.absoluteString == info["SUFeedURL"] as? String ? candidate : nil
        super.init()
        guard source != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() {
        controller?.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        HostLauncher.notePendingUpdate(version: item.versionString)
    }
}

struct ReleaseCheckRow: View {
    @ObservedObject private var updates = AppUpdates.shared

    var body: some View {
        if let source = updates.source {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("release.check") { updates.check() }.disabled(!updates.canCheck)
                    Text(verbatim: source.version).foregroundStyle(.secondary)
                }
                HStack {
                    Text("release.public")
                    Text(verbatim: source.repository)
                }.font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("release.unconfigured").font(.caption).foregroundStyle(.secondary)
        }
    }
}
