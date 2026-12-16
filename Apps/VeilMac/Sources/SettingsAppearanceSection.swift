import SwiftUI
import VeilClientRuntime
import VeilUI

/// Device-local appearance, timeline density, and diff review layout (OPS-01).
struct SettingsAppearanceSection: View {
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(VeilFontScale.storageKey) private var fontScaleRaw = VeilFontScale.standard.rawValue
    @AppStorage(AgentLogo.neutralIconsKey) private var neutralIcons = AgentLogo.defaultNeutralIcons
    @AppStorage(TimelineToolDensity.storageKey) private var densityRaw = TimelineToolDensity.standard.rawValue
    @AppStorage("review.layout") private var diffLayoutRaw = DiffLayout.unified.rawValue

    private var selectedAppearance: AppAppearance {
        AppAppearance(rawValue: appearanceRaw) ?? .system
    }

    private var selectedDensity: TimelineToolDensity {
        TimelineToolDensity(rawValue: densityRaw) ?? .standard
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GuideSettings()
            SettingsCard(
                title: "settings.appearance",
                subtitle: "settings.appearance.explain",
                scope: .device
            ) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(AppAppearance.allCases) { option in
                        AppearanceOptionTile(
                            option: option,
                            active: selectedAppearance == option
                        ) {
                            appearanceRaw = option.rawValue
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)

                Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

                SettingsRow(
                    "settings.appearance.font_size",
                    description: "settings.appearance.font_size.explain"
                ) {
                    Picker("settings.appearance.font_size", selection: $fontScaleRaw) {
                        ForEach(VeilFontScale.allCases) { option in
                            Text(option.titleKey).tag(option.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

                SettingsRow(
                    "settings.appearance.neutral_icons",
                    description: "settings.appearance.neutral_icons.desc"
                ) {
                    Toggle("", isOn: $neutralIcons)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            SettingsCard(
                title: "settings.timeline",
                subtitle: "settings.timeline.density.explain",
                scope: .device
            ) {
                SettingsRow("settings.timeline.density") {
                    Picker("settings.timeline.density", selection: $densityRaw) {
                        ForEach(TimelineToolDensity.allCases) { option in
                            Text(option.title).tag(option.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }

                densityPreview(selectedDensity)

                Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

                SettingsRow(
                    "settings.diff.layout",
                    description: "settings.diff.layout.explain"
                ) {
                    Picker("settings.diff.layout", selection: $diffLayoutRaw) {
                        Text("settings.diff.layout.unified").tag(DiffLayout.unified.rawValue)
                        Text("settings.diff.layout.split").tag(DiffLayout.split.rawValue)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
    }

    @ViewBuilder
    private func densityPreview(_ density: TimelineToolDensity) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            switch density {
            case .minimal:
                HStack {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Text("settings.timeline.preview.minimal")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 0)
                }
            case .standard:
                HStack(spacing: 7) {
                    Circle().fill(VeilTheme.added).frame(width: 6, height: 6)
                    Text("settings.timeline.preview.standard_edit")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                HStack(spacing: 7) {
                    Circle().fill(VeilTheme.added).frame(width: 6, height: 6)
                    Text("settings.timeline.preview.standard_test")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            case .detailed:
                Text("settings.timeline.preview.detailed_thought")
                    .font(.system(size: 11.5))
                    .italic()
                    .foregroundStyle(VeilTheme.secondaryText)
                HStack(spacing: 7) {
                    Circle().fill(VeilTheme.link).frame(width: 6, height: 6)
                    Text("settings.timeline.preview.detailed_read")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                HStack(spacing: 7) {
                    Circle().fill(VeilTheme.added).frame(width: 6, height: 6)
                    Text("settings.timeline.preview.standard_edit")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.primaryText)
                }
                Text("settings.timeline.preview.detailed_output")
                    .font(.system(size: 11.5).monospaced())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.background.opacity(0.85), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.75)))
    }
}

private struct AppearanceOptionTile: View {
    let option: AppAppearance
    let active: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                AppearanceThumbnail(option: option)

                HStack(spacing: 6) {
                    Text(option.title)
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 0)
                    if active {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(VeilTheme.link)
                    } else {
                        Circle()
                            .strokeBorder(VeilTheme.border.opacity(0.9), lineWidth: 1.25)
                            .frame(width: 13, height: 13)
                    }
                }
                .frame(height: 18)

                Text(option.description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(active ? VeilTheme.surfaceRaised : (hovering ? VeilTheme.rowHover : VeilTheme.background))
                    .overlay {
                        if active {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(VeilTheme.accent.opacity(0.08))
                        }
                    }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        active ? VeilTheme.link : (hovering ? VeilTheme.border : VeilTheme.border.opacity(0.75)),
                        lineWidth: active ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// The same miniature workspace appears in Settings and the personal menu.
struct AppearanceThumbnail: View {
    let option: AppAppearance
    var compact = false

    var body: some View {
        Group {
            switch option {
            case .system:
                ZStack {
                    appearancePreviewWindow(dark: false)
                    appearancePreviewWindow(dark: true)
                        .mask(
                            HStack(spacing: 0) {
                                Color.clear
                                Color.black
                            }
                        )
                    Rectangle()
                        .fill(VeilTheme.border)
                        .frame(width: 1)
                }
            case .light:
                appearancePreviewWindow(dark: false)
            case .dark:
                appearancePreviewWindow(dark: true)
            }
        }
        .frame(height: compact ? 46 : 58)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.85)))
    }

    private func appearancePreviewWindow(dark: Bool) -> some View {
        let bg = dark ? Color(red: 0.10, green: 0.10, blue: 0.11) : Color(red: 0.98, green: 0.98, blue: 0.99)
        let sidebar = dark ? Color(red: 0.14, green: 0.14, blue: 0.15) : Color(red: 0.93, green: 0.93, blue: 0.95)
        let bar = dark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)
        let accentBar = dark ? VeilTheme.link.opacity(0.85) : VeilTheme.accent.opacity(0.75)

        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: compact ? 3.5 : 4.5) {
                HStack(spacing: 2.5) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 4.5, height: 4.5)
                    Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 4.5, height: 4.5)
                }
                RoundedRectangle(cornerRadius: 1.5).fill(bar).frame(width: compact ? 16 : 26, height: 3)
                RoundedRectangle(cornerRadius: 1.5).fill(accentBar).frame(width: compact ? 20 : 30, height: 3)
                RoundedRectangle(cornerRadius: 1.5).fill(bar).frame(width: compact ? 14 : 22, height: 3)
                Spacer(minLength: 0)
            }
            .padding(compact ? 5 : 7)
            .frame(width: compact ? 30 : 46, alignment: .leading)
            .background(sidebar, in: Rectangle())

            Rectangle()
                .fill(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                .frame(width: 1)

            VStack(alignment: .leading, spacing: compact ? 4 : 5.5) {
                RoundedRectangle(cornerRadius: 2).fill(bar).frame(width: compact ? 30 : 60, height: 4)
                RoundedRectangle(cornerRadius: 2).fill(bar.opacity(0.72)).frame(width: compact ? 38 : 82, height: 3.5)
                RoundedRectangle(cornerRadius: 2).fill(bar.opacity(0.55)).frame(width: compact ? 22 : 50, height: 3.5)
                Spacer(minLength: 0)
            }
            .padding(compact ? 6 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(bg, in: Rectangle())
        }
    }
}

extension TimelineToolDensity {
    var title: LocalizedStringKey {
        switch self {
        case .minimal: "settings.timeline.density.minimal"
        case .standard: "settings.timeline.density.standard"
        case .detailed: "settings.timeline.density.detailed"
        }
    }
}
