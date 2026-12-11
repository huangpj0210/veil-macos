import AppKit
import SwiftUI
import UserNotifications
import VeilUI

/// Explains notifications before the system asks (ONB-13), offers a direct way
/// back when turned off, and controls device-local notification behavior (MAC-03).
struct SettingsNotificationsSection: View {
    @Environment(HostStore.self) private var host
    @AppStorage(AttentionNotifier.resultsKey) private var notifyResults = true
    @AppStorage(AttentionNotifier.tasksKey) private var notifyTasks = true
    @AppStorage(AttentionNotifier.soundKey) private var notifySound = true
    @AppStorage(AttentionNotifier.dockBadgeKey) private var dockBadge = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.notifications",
                subtitle: "settings.notifications.explain",
                scope: .device
            ) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.notifications.status")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("settings.notifications.status.desc")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    Text(statusKey)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(statusTint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(statusTint.opacity(0.12), in: Capsule())

                    switch host.notificationStatus {
                    case .notDetermined:
                        Button("settings.notifications.enable") {
                            Task { await host.notifier.requestAuthorization() }
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                    case .denied:
                        Button("settings.notifications.open_system") {
                            NotificationSettings.openSystemSettings()
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    default:
                        EmptyView()
                    }
                }
                .padding(10)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))

                SettingsRow(
                    "settings.notifications.results",
                    description: "settings.notifications.results.desc"
                ) {
                    Toggle("settings.notifications.results", isOn: $notifyResults)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.notifications.tasks",
                    description: "settings.notifications.tasks.desc"
                ) {
                    HStack(spacing: 10) {
                        Button("settings.notifications.manage_tasks") {
                            host.showScheduledTasks()
                        }
                        .buttonStyle(SecondaryCapsuleStyle())

                        Toggle("settings.notifications.tasks", isOn: $notifyTasks)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.notifications.sound",
                    description: "settings.notifications.sound.desc"
                ) {
                    Toggle("settings.notifications.sound", isOn: $notifySound)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.notifications.dock_badge",
                    description: "settings.notifications.dock_badge.desc"
                ) {
                    Toggle("settings.notifications.dock_badge", isOn: $dockBadge)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }
        }
        .onAppear { host.notifier.refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            host.notifier.refreshAuthorization()
        }
        .onChange(of: dockBadge) { _, _ in
            host.notifier.refreshDockBadge(needsYou: host.shell.counts.needsYou)
        }
    }

    private var statusKey: LocalizedStringKey {
        switch host.notificationStatus {
        case .authorized, .provisional, .ephemeral: "settings.notifications.on"
        case .denied: "settings.notifications.off"
        default: "settings.notifications.not_set"
        }
    }

    private var statusTint: Color {
        switch host.notificationStatus {
        case .authorized, .provisional, .ephemeral: VeilTheme.added
        case .denied: VeilTheme.danger
        default: VeilTheme.warning
        }
    }
}

/// Preserved entry point used by OnboardingView to open System Settings.
enum NotificationSettings {
    @MainActor
    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? "com.veildawn.veil"
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }
}
