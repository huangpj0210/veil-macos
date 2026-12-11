import SwiftUI
import VeilClientRuntime
import VeilUI

/// Menu bar status item preferences (MAC-02) and read-only keyboard shortcut reference (MAC-04).
struct SettingsShortcutsSection: View {
    @Environment(HostStore.self) private var host
    @AppStorage(MenuBarPreferences.showUsageAttentionKey) private var showUsageAttention = true

    private struct ShortcutItem: Identifiable {
        let id: String
        let titleKey: LocalizedStringKey
        let groupKey: LocalizedStringKey
        let keys: [String]
    }

    private static let shortcuts: [ShortcutItem] = [
        ShortcutItem(id: "new_thread", titleKey: "menu.new_thread", groupKey: "settings.shortcuts.group.window", keys: ["⌘", "N"]),
        ShortcutItem(id: "new_window", titleKey: "menu.new_window", groupKey: "settings.shortcuts.group.window", keys: ["⇧", "⌘", "N"]),
        ShortcutItem(id: "find", titleKey: "menu.find", groupKey: "settings.shortcuts.group.conversation", keys: ["⌘", "F"]),
        ShortcutItem(id: "toggle_sidebar", titleKey: "menu.toggle_sidebar", groupKey: "settings.shortcuts.group.layout", keys: ["⌃", "⌘", "S"]),
        ShortcutItem(id: "toggle_panel", titleKey: "menu.toggle_panel", groupKey: "settings.shortcuts.group.layout", keys: ["⌥", "⌘", "I"]),
        ShortcutItem(id: "toggle_terminal", titleKey: "menu.toggle_terminal", groupKey: "settings.shortcuts.group.layout", keys: ["⌃", "`"]),
        ShortcutItem(id: "board", titleKey: "menu.board", groupKey: "settings.shortcuts.group.navigation", keys: ["⇧", "⌘", "B"]),
        ShortcutItem(id: "scheduled", titleKey: "menu.scheduled", groupKey: "settings.shortcuts.group.navigation", keys: ["⇧", "⌘", "T"]),
        ShortcutItem(id: "toggle_split", titleKey: "menu.toggle_split", groupKey: "settings.shortcuts.group.layout", keys: ["⌘", "\\"]),
        ShortcutItem(id: "settings", titleKey: "rail.settings", groupKey: "settings.shortcuts.group.app", keys: ["⌘", ","]),
    ]

    private var previewOverview: AccountUsageOverview {
        AccountUsageOverview.build(
            providers: Array(host.shell.providers.values),
            records: host.usage.records
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.menubar",
                subtitle: "settings.menubar.explain",
                scope: .device
            ) {
                SettingsRow(
                    "settings.menubar.show_usage",
                    description: "settings.menubar.show_usage.desc"
                ) {
                    Toggle("settings.menubar.show_usage", isOn: $showUsageAttention)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                HStack {
                    Text("settings.menubar.preview")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Image(systemName: "circle.hexagongrid")
                            .font(.system(size: 12))
                        let running = Int(host.shell.counts.running)
                        let needsYou = Int(host.shell.counts.needsYou)
                        let attention = showUsageAttention ? max(1, previewOverview.attentionCount) : 0
                        if showUsageAttention {
                            Text("menubar.label.with_attention \(running) \(needsYou) \(attention)")
                                .font(.system(size: 12).monospacedDigit())
                        } else {
                            Text("menubar.label \(running) \(needsYou)")
                                .font(.system(size: 12).monospacedDigit())
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }

            SettingsCard(
                title: "settings.shortcuts.list",
                subtitle: "settings.shortcuts.list.explain",
                scope: .device
            ) {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10),
                    ],
                    spacing: 8
                ) {
                    ForEach(Self.shortcuts) { item in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.titleKey)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                Text(item.groupKey)
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            HStack(spacing: 4) {
                                ForEach(item.keys, id: \.self) { key in
                                    Text(verbatim: key)
                                        .font(.system(size: 11.5, weight: .medium).monospaced())
                                        .foregroundStyle(VeilTheme.primaryText)
                                        .frame(minWidth: 22, minHeight: 22)
                                        .padding(.horizontal, 5)
                                        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(VeilTheme.border))
                                }
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                    }
                }
            }
        }
    }
}
