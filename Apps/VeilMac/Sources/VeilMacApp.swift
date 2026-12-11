import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

@MainActor
final class VeilAppDelegate: NSObject, NSApplicationDelegate {
    weak var host: HostStore?
    private var isTerminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        guard HostLauncher.beginAppTermination() else {
            host?.stop()
            return .terminateNow
        }
        isTerminating = true
        host?.stop()
        Task { @MainActor in
            #if DEBUG
            await HostLauncher.stopDevelopmentHost(forQuit: true)
            #endif
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct VeilMacApp: App {
    @NSApplicationDelegateAdaptor(VeilAppDelegate.self) private var appDelegate
    @State private var host = HostStore()
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue

    init() {
        VeilScrollbars.install()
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
                .preferredColorScheme(effectiveColorScheme)
                .frame(minWidth: 960, minHeight: 600)
                .task {
                    appDelegate.host = host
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
            CommandGroup(replacing: .newItem) {
                Button("menu.new_thread") { NotificationCenter.default.post(name: .veilNewThread, object: nil) }
                    .keyboardShortcut("n")
                // MAC-01: another main window; the same thread may be open in two.
                Button("menu.new_window") { host.openMainWindow?() }
                    .keyboardShortcut("n", modifiers: [.shift, .command])
            }
            CommandGroup(after: .textEditing) {
                Button("menu.find") { WindowRegistry.key?.openFind() }
                    .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .help) {
                Button("menu.onboarding") { NotificationCenter.default.post(name: .veilShowOnboarding, object: nil) }
            }
            CommandGroup(replacing: .sidebar) {
                Button("menu.toggle_sidebar") { NotificationCenter.default.post(name: .veilToggleSidebar, object: nil) }
                    .keyboardShortcut("s", modifiers: [.control, .command])
                Button("menu.toggle_overview") { NotificationCenter.default.post(name: .veilTogglePanel, object: RightPane.overview) }
                Button("menu.toggle_panel") { NotificationCenter.default.post(name: .veilTogglePanel, object: RightPane.tools) }
                    .keyboardShortcut("i", modifiers: [.option, .command])
                Button("menu.toggle_terminal") { NotificationCenter.default.post(name: .veilToggleTerminal, object: nil) }
                    .keyboardShortcut("`", modifiers: .control)
                Button("menu.board") { NotificationCenter.default.post(name: .veilShowBoard, object: nil) }
                    .keyboardShortcut("b", modifiers: [.shift, .command])
                Button("menu.scheduled") { NotificationCenter.default.post(name: .veilShowScheduled, object: nil) }
                    .keyboardShortcut("t", modifiers: [.shift, .command])
                Button("menu.toggle_split") { NotificationCenter.default.post(name: .veilToggleSplit, object: nil) }
                    .keyboardShortcut("\\", modifiers: [.command])
            }
        }

        Settings {
            SettingsView()
                .environment(host)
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
    static let veilToggleSidebar = Notification.Name("com.veildawn.veil.toggleSidebar")
    static let veilTogglePanel = Notification.Name("com.veildawn.veil.togglePanel")
    static let veilToggleTerminal = Notification.Name("com.veildawn.veil.toggleTerminal")
    static let veilShowBoard = Notification.Name("com.veildawn.veil.showBoard")
    static let veilShowScheduled = Notification.Name("com.veildawn.veil.showScheduled")
    static let veilShowOnboarding = Notification.Name("com.veildawn.veil.showOnboarding")
    static let veilToggleSplit = Notification.Name("com.veildawn.veil.toggleSplit")
    /// Object: the thread id to show in the main window.
    static let veilOpenThread = Notification.Name("com.veildawn.veil.openThread")
    /// Object: a parsed `PromptLink` from a `veil://` URL.
    static let veilOpenPromptLink = Notification.Name("com.veildawn.veil.openPromptLink")
}

enum MenuBarPreferences {
    static let showUsageAttentionKey = "menubar.show_usage_attention"
}

struct MenuBarLabel: View {
    @Environment(HostStore.self) private var host
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MenuBarPreferences.showUsageAttentionKey) private var showUsageAttention = true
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

    @ViewBuilder private var label: some View {
        let attention = showUsageAttention ? overview.attentionCount : 0
        Label {
            if attention > 0 {
                Text("menubar.label.with_attention \(Int(counts.running)) \(Int(counts.needsYou)) \(attention)")
            } else {
                Text("menubar.label \(Int(counts.running)) \(Int(counts.needsYou))")
            }
        } icon: {
            Image(systemName: iconName)
        }
        .labelStyle(.iconOnly)
    }
}
