import AppKit
import SwiftUI
import VeilUI

/// This is the Mac user's identity, independent of the host and agent accounts.
private struct PersonalAvatar: View {
    static let name: String = {
        let fullName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        return fullName.isEmpty ? NSUserName() : fullName
    }()

    let size: CGFloat

    var body: some View {
        Text(verbatim: Self.name.prefix(1).uppercased())
            .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(VeilTheme.accent, in: Circle())
            .accessibilityHidden(true)
    }
}

struct PersonalMenuButton: View {
    @Environment(HostStore.self) private var host
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            PersonalAvatar(size: 24)
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(host.connection.statusColor)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(VeilTheme.sidebar, lineWidth: 1.5))
                        .offset(x: 1, y: 1)
                }
                .frame(width: 36, height: 36)
                .background(showing ? VeilTheme.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 8))
        .help("rail.personal")
        .accessibilityLabel(Text("rail.personal"))
        .accessibilityValue(Text(host.connection.statusKey))
        .accessibilityIdentifier("rail.personal")
        // Keep the arrow clear of the lower corner when the Dock limits placement.
        .popover(isPresented: $showing, attachmentAnchor: .point(.topTrailing), arrowEdge: .trailing) {
            PersonalMenu()
        }
    }
}

private struct PersonalMenu: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(VeilFontScale.storageKey) private var fontScale = VeilFontScale.standard
    @AppStorage(TimelineToolDensity.storageKey) private var density = TimelineToolDensity.standard
    @AppStorage(MacShortcut.key) private var shortcutOverrides = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 10) {
                PersonalAvatar(size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: PersonalAvatar.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Text(verbatim: PersonalAvatar.name))
                    Text("rail.personal")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)

            appearancePicker
                .padding(.horizontal, 8)
                .padding(.vertical, 7)

            preference("personal.chat_text_size", icon: "text.bubble",
                       selection: $fontScale, title: \.titleKey)
                .help("settings.appearance.font_size.explain")
            preference("settings.timeline.density", icon: "list.bullet.rectangle",
                       selection: $density, title: \.title)
                .help("settings.timeline.density.explain")

            separator

            if host.isConnected {
                Button {
                    dismiss()
                    window.showingCommands = true
                } label: {
                    row("palette.title", icon: "command") {
                        let keys = MacShortcut.label("title", encoded: shortcutOverrides)
                        if !keys.isEmpty {
                            Text(verbatim: keys).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("personal.commands")
            }
            settingsLink(.shortcuts)
            settingsLink(.notifications)

            separator

            settingsLink(.host)
                .help(Text(verbatim: [host.hostName, host.hostVersion, host.socketPath]
                    .filter { !$0.isEmpty }.joined(separator: "\n")))
            if host.connection == .unreachable {
                Button { host.retryNow() } label: {
                    row("host.retry", icon: "arrow.clockwise") { EmptyView() }
                }
            }
        }
        .font(.system(size: 13))
        .buttonStyle(HoverHighlightStyle())
        .padding(10)
        .frame(width: 306)
    }

    private var appearancePicker: some View {
        HStack(spacing: 10) {
            ForEach(AppAppearance.allCases) { option in
                let selected = appearance == option
                Button { appearance = option } label: {
                    VStack(spacing: 6) {
                        AppearanceThumbnail(option: option, compact: true)
                            .overlay {
                                if selected {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(VeilTheme.link, lineWidth: 2)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if selected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, VeilTheme.accent)
                                        .font(.system(size: 14))
                                        .padding(5)
                                }
                            }
                        Text(option.title)
                            .font(.system(size: 12, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? VeilTheme.link : VeilTheme.primaryText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .help(Text(option.description))
                .accessibilityLabel(Text(option.title))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("personal.appearance.\(option.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("settings.appearance"))
    }

    private func preference<Option: CaseIterable & Identifiable & Hashable>(
        _ label: LocalizedStringKey, icon: String,
        selection: Binding<Option>, title: KeyPath<Option, LocalizedStringKey>
    ) -> some View where Option.AllCases: RandomAccessCollection {
        row(label, icon: icon) {
            Picker(label, selection: selection) {
                ForEach(Option.allCases) { option in
                    Text(option[keyPath: title]).tag(option)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 116, alignment: .trailing)
        }
    }

    private func settingsLink(_ category: SettingsCategory) -> some View {
        Button {
            navigation.requestedCategory = category
            dismiss()
            openSettings()
        } label: {
            row(LocalizedStringKey(category.titleKey), icon: category.icon) {
                if category == .host {
                    Circle().fill(host.connection.statusColor).frame(width: 7, height: 7)
                    Text(host.connection.statusKey).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("personal.settings.\(category.rawValue)")
    }

    private func row<Trailing: View>(
        _ label: LocalizedStringKey, icon: String, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(label)
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 32)
        .contentShape(Rectangle())
    }

    private var separator: some View {
        Divider().padding(.horizontal, 8).padding(.vertical, 5)
    }
}
