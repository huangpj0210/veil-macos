import AppKit
import TipKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor
final class VeilAppDelegate: NSObject, NSApplicationDelegate {
    weak var host: HostStore?
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = VeilServicesProvider.shared
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        let ownsHost = HostLauncher.beginAppTermination()
        isTerminating = true
        Task { @MainActor in
            // Drain debounced writes before closing VP. A wedged socket must
            // not keep the app from quitting indefinitely.
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                host?.stop()
            }
            await host?.flushDrafts()
            deadline.cancel()
            host?.stop()
            if ownsHost { await HostLauncher.stopSessionHost(forQuit: true) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct VeilMacApp: App {
    @NSApplicationDelegateAdaptor(VeilAppDelegate.self) private var appDelegate
    @ObservedObject private var updates = AppUpdates.shared
    @State private var host = HostStore()
    @State private var settingsNavigation = SettingsNavigation()
    @AppStorage(MacShortcut.key) private var shortcutOverrides = ""
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(VeilFontScale.storageKey) private var fontScaleRaw = VeilFontScale.standard.rawValue

    init() {
        VeilScrollbars.install()
        try? Tips.configure([.displayFrequency(.immediate)])
    }

    private var effectiveColorScheme: ColorScheme? {
        #if DEBUG
        if UserDefaults.standard.string(forKey: "VeilAppearance") != nil { return nil }
        #endif
        return (AppAppearance(rawValue: appearanceRaw) ?? .system).colorScheme
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            MainView()
                .environment(host)
                .environment(settingsNavigation)
                .environment(\.veilFontScale, (VeilFontScale(rawValue: fontScaleRaw) ?? .standard).scale)
                .preferredColorScheme(effectiveColorScheme)
                // MAC-10/MA-85: Reserve 32pt for the current macOS title bar so
                // the outer window frame can shrink to the 960x600 minimum.
                .frame(minWidth: 960, minHeight: 568)
                .task {
                    appDelegate.host = host
                    QuickEntry.shared.install(host: host)
                    host.start()
                }
                .onOpenURL { url in
                    if let link = PromptLink.parse(url) {
                        NotificationCenter.default.post(name: .veilOpenPromptLink, object: link)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 860)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("menu.check_updates") {
                    updates.check()
                }.disabled(!updates.canCheck)
            }
            CommandGroup(replacing: .newItem) {
                Button("menu.new_thread") { NotificationCenter.default.post(name: .veilNewThread, object: nil) }
                    .keyboardShortcut(MacShortcut.value("new_thread", encoded: shortcutOverrides))
                // MAC-01: another main window; the same thread may be open in two.
                Button("menu.new_window") { host.openMainWindow?() }
                    .keyboardShortcut(MacShortcut.value("new_window", encoded: shortcutOverrides))
                Divider()
                Button("history.import.menu") { WindowRegistry.preferredOwner?.showingHistoryImport = true }
                    .disabled(!host.isConnected)
            }
            CommandGroup(after: .textEditing) {
                Button("quick.title") { QuickEntry.shared.toggle() }
                Button("palette.title") { WindowRegistry.key?.showingCommands = true }
                    .keyboardShortcut(MacShortcut.value("title", encoded: shortcutOverrides))
                Button("menu.find") { WindowRegistry.key?.openFind() }
                    .keyboardShortcut(MacShortcut.value("find", encoded: shortcutOverrides))
            }
            CommandGroup(after: .help) {
                Button("guide.whatsNew") { WindowRegistry.key?.showingWhatsNew = true }
                Button("menu.onboarding") { NotificationCenter.default.post(name: .veilShowOnboarding, object: nil) }
            }
            CommandGroup(replacing: .sidebar) {
                Button("menu.home") { NotificationCenter.default.post(name: .veilShowHome, object: nil) }
                    .keyboardShortcut(MacShortcut.value("home", encoded: shortcutOverrides))
                Button("menu.toggle_sidebar") { NotificationCenter.default.post(name: .veilToggleSidebar, object: nil) }
                    .keyboardShortcut(MacShortcut.value("toggle_sidebar", encoded: shortcutOverrides))
                Button("menu.toggle_overview") { NotificationCenter.default.post(name: .veilTogglePanel, object: RightPane.overview) }
                Button("menu.toggle_panel") { NotificationCenter.default.post(name: .veilTogglePanel, object: RightPane.tools) }
                    .keyboardShortcut(MacShortcut.value("toggle_panel", encoded: shortcutOverrides))
                Button("menu.toggle_terminal") { NotificationCenter.default.post(name: .veilToggleTerminal, object: nil) }
                    .keyboardShortcut(MacShortcut.value("toggle_terminal", encoded: shortcutOverrides))
                Button("menu.board") { NotificationCenter.default.post(name: .veilShowBoard, object: nil) }
                    .keyboardShortcut(MacShortcut.value("board", encoded: shortcutOverrides))
                Button("menu.scheduled") { NotificationCenter.default.post(name: .veilShowScheduled, object: nil) }
                    .keyboardShortcut(MacShortcut.value("scheduled", encoded: shortcutOverrides))
                Button("menu.toggle_split") { NotificationCenter.default.post(name: .veilToggleSplit, object: nil) }
                    .keyboardShortcut(MacShortcut.value("toggle_split", encoded: shortcutOverrides))
            }
        }

        Settings {
            SettingsView()
                .environment(host)
                .environment(settingsNavigation)
                .environment(\.veilFontScale, (VeilFontScale(rawValue: fontScaleRaw) ?? .standard).scale)
                .preferredColorScheme(effectiveColorScheme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 940, height: 740)

        // MAC-02: The label keeps the host counts. The popover only displays quotas.
        MenuBarExtra {
            MenuBarContent()
                .environment(host)
                .preferredColorScheme(effectiveColorScheme)
        } label: {
            MenuBarLabel(counts: host.shell.counts) {
                appDelegate.host = host
                host.start()
            }
            .environment(host)
        }
        .menuBarExtraStyle(.window)
    }
}

extension Notification.Name {
    static let veilNewThread = Notification.Name("com.veildawn.veil.newThread")
    static let veilShowHome = Notification.Name("com.veildawn.veil.showHome")
    static let veilToggleSidebar = Notification.Name("com.veildawn.veil.toggleSidebar")
    static let veilTogglePanel = Notification.Name("com.veildawn.veil.togglePanel")
    static let veilToggleTerminal = Notification.Name("com.veildawn.veil.toggleTerminal")
    static let veilShowBoard = Notification.Name("com.veildawn.veil.showBoard")
    static let veilShowScheduled = Notification.Name("com.veildawn.veil.showScheduled")
    static let veilShowOnboarding = Notification.Name("com.veildawn.veil.showOnboarding")
    static let veilToggleSplit = Notification.Name("com.veildawn.veil.toggleSplit")
    /// Object: the thread id to show in the main window.
    static let veilOpenThread = Notification.Name("com.veildawn.veil.openThread")
    /// Object: the task id to present in TaskDetailView in the main window (MAC-32).
    static let veilOpenTask = Notification.Name("com.veildawn.veil.openTask")
    /// Object: a parsed `PromptLink` from a `veil://` URL.
    static let veilOpenPromptLink = Notification.Name("com.veildawn.veil.openPromptLink")
}

enum MenuBarPreferences {
    static let showUsageAttentionKey = "menubar.show_usage_attention"
    static let showCountsKey = "menubar.showCounts"
}

struct MenuBarLabel: View {
    @Environment(HostStore.self) private var host
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MenuBarPreferences.showUsageAttentionKey) private var showUsageAttention = true
    @AppStorage(MenuBarPreferences.showCountsKey) private var showCounts = true
    let counts: VPCounts
    let onStart: @MainActor () -> Void

    var body: some View {
        label
            // The menu bar label lives as long as the app, so it can open a
            // main window for notification clicks when every window is closed.
            .task { onStart() }
            .onAppear { host.openMainWindow = { openWindow(id: "main") } }
    }

    private var overview: AccountUsageOverview {
        AccountUsageOverview.build(
            providers: Array(host.shell.providers.values),
            records: host.usage.records
        )
    }

    private var iconName: String {
        if counts.needsYou > 0 {
            "exclamationmark.circle.fill"
        } else if showUsageAttention && overview.allExhausted {
            "exclamationmark.triangle.fill"
        } else {
            "circle.hexagongrid"
        }
    }

    private var accessibilityText: Text {
        let attention = showUsageAttention ? overview.attentionCount : 0
        if attention > 0 {
            return Text("menubar.label.with_attention \(Int(counts.running)) \(Int(counts.needsYou)) \(attention)")
        }
        return Text("menubar.label \(Int(counts.running)) \(Int(counts.needsYou))")
    }

    @ViewBuilder private var label: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.system(size: 15))
                .frame(width: 18, height: 18)
            if showCounts, counts.running > 0 || counts.needsYou > 0 {
                Text("\(Int(counts.running))/\(Int(counts.needsYou))")
                    .font(.system(size: 12).monospacedDigit())
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }
}
