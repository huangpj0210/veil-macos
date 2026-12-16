import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// OPS-01: Device-local appearance preference; never synced to the host.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    static let storageKey = "device.appearance"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .system: "settings.appearance.system"
        case .light: "settings.appearance.light"
        case .dark: "settings.appearance.dark"
        }
    }

    var description: LocalizedStringKey {
        switch self {
        case .system: "settings.appearance.system_desc"
        case .light: "settings.appearance.light_desc"
        case .dark: "settings.appearance.dark_desc"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum SettingsCategory: String, CaseIterable, Identifiable {
    case appearance
    case workflow
    case browser
    case surfaces
    case notifications
    case shortcuts
    case projects
    case host

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .appearance: "sun.max"
        case .workflow: "arrow.triangle.branch"
        case .browser: "globe"
        case .surfaces: "macwindow.on.rectangle"
        case .notifications: "bell.badge"
        case .shortcuts: "keyboard"
        case .projects: "folder.badge.gearshape"
        case .host: "server.rack"
        }
    }

    var titleKey: String {
        "settings.nav.\(rawValue)"
    }

    var subtitleKey: String {
        "settings.nav.\(rawValue).desc"
    }

    var searchKeywordsKey: String {
        "settings.nav.\(rawValue).keywords"
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let title = String(localized: String.LocalizationValue(titleKey))
        let subtitle = String(localized: String.LocalizationValue(subtitleKey))
        let keywords = String(localized: String.LocalizationValue(searchKeywordsKey))
        return title.localizedCaseInsensitiveContains(trimmed)
            || subtitle.localizedCaseInsensitiveContains(trimmed)
            || keywords.localizedCaseInsensitiveContains(trimmed)
    }
}

/// Keep a pending destination until the Settings scene can consume it, even on first open.
@MainActor @Observable
final class SettingsNavigation {
    var requestedCategory: SettingsCategory?
}

extension HostStore.Connection {
    var statusColor: Color {
        switch self {
        case .connected: VeilTheme.added
        case .connecting: VeilTheme.warning
        case .unreachable: VeilTheme.danger
        }
    }

    var statusKey: LocalizedStringKey {
        switch self {
        case .connected: "settings.host.connected"
        case .connecting: "settings.host.connecting"
        case .unreachable: "settings.host.unreachable"
        }
    }
}

enum SettingsScope {
    case device
    case host
    case project

    var titleKey: LocalizedStringKey {
        switch self {
        case .device: "settings.scope.device"
        case .host: "settings.scope.host"
        case .project: "settings.scope.project"
        }
    }

    var tint: Color {
        switch self {
        case .device: VeilTheme.link
        case .host: VeilTheme.added
        case .project: VeilTheme.warning
        }
    }
}

/// Settings window (OPS-01, HOST-01): two-column macOS preferences separating
/// device-local options from host-owned settings (never cached locally when the host is away).
struct SettingsView: View {
    @Environment(HostStore.self) private var host
    @Environment(SettingsNavigation.self) private var navigation
    @State private var selectedCategory: SettingsCategory = .appearance
    @State private var searchQuery = ""
    @State private var hostSettings: VPHostSettings?
    @State private var loadingHostSettings = false
    @State private var settingsMutationGeneration: UInt64 = 0
    @State private var settingsMutationTask: Task<Void, Never>?
    @State private var chrome = WindowChrome()

    private var hostConnected: Bool { host.connection == .connected }
    private var topBarHeight: CGFloat { max(chrome.barHeight, chrome.titlebarHeight) }
    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredCategories: [SettingsCategory] {
        guard !trimmedSearchQuery.isEmpty else { return SettingsCategory.allCases }
        return SettingsCategory.allCases.filter { $0.matches(trimmedSearchQuery) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(VeilTheme.separator).frame(width: 1)
            detailPane
        }
        .frame(minWidth: 880, idealWidth: 940, minHeight: 680, idealHeight: 740)
        .ignoresSafeArea(.container, edges: .top)
        .background(VeilTheme.background)
        .modifier(SettingsChromeCleanup())
        .background(
            WindowChromeReader(
                chrome: $chrome,
                tabbingMode: .disallowed,
                windowTitle: String(localized: "settings.window.title"),
                ensureResizable: true,
                clearsToolbar: true
            )
        )
        .task(id: host.connection) {
            await reloadHostSettings()
        }
        .onChange(of: searchQuery) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !selectedCategory.matches(trimmed),
                  let firstMatch = SettingsCategory.allCases.first(where: { $0.matches(trimmed) }) else { return }
            selectedCategory = firstMatch
        }
        .onChange(of: navigation.requestedCategory, initial: true) {
            guard let category = navigation.requestedCategory else { return }
            searchQuery = ""
            selectedCategory = category
            navigation.requestedCategory = nil
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragArea()
                .frame(height: topBarHeight)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    TextField(String(localized: "settings.search.placeholder"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .onExitCommand {
                            if !searchQuery.isEmpty {
                                searchQuery = ""
                            }
                        }
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("picker.search.clear"))
                        .help("picker.search.clear")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.85)))

                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(filteredCategories) { category in
                            SettingsSidebarRow(
                                category: category,
                                selected: selectedCategory == category
                            ) {
                                selectedCategory = category
                            }
                        }
                    }
                }
                .modifier(SettingsScrollEdgeCleanup())

                Rectangle().fill(VeilTheme.separator.opacity(0.85)).frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(host.connection.statusColor)
                            .frame(width: 7, height: 7)
                        Text(host.connection.statusKey)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 0)
                        if !host.hostVersion.isEmpty {
                            Text(verbatim: host.hostVersion)
                                .font(.system(size: 11.5).monospaced())
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .padding(.horizontal, 6)

                    Button {
                        host.show(thread: "")
                        NotificationCenter.default.post(name: .veilShowOnboarding, object: nil)
                    } label: {
                        Label("settings.onboarding", systemImage: "sparkles")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .frame(width: 232)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragArea()
                .frame(height: topBarHeight)

            if filteredCategories.isEmpty {
                emptySearchState
            } else {
                HStack(alignment: .center, spacing: 14) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(VeilTheme.link.opacity(0.12))
                        .frame(width: 36, height: 36)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(VeilTheme.link.opacity(0.24))
                        )
                        .overlay(
                            Image(systemName: selectedCategory.icon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(VeilTheme.link)
                        )

                    VStack(alignment: .leading, spacing: 3) {
                        Text(LocalizedStringKey(selectedCategory.titleKey))
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(LocalizedStringKey(selectedCategory.subtitleKey))
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 28)
                .padding(.top, 4)
                .padding(.bottom, 16)
                .background(WindowDragArea())

                Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !hostConnected {
                            hostOfflineBanner
                        }

                        switch selectedCategory {
                        case .appearance:
                            SettingsAppearanceSection()
                        case .workflow:
                            SettingsWorkflowSection(
                                settings: $hostSettings,
                                hostConnected: hostConnected,
                                loading: loadingHostSettings,
                                save: saveHostSettings,
                                retry: { host.retryNow() }
                            )
                        case .browser:
                            SettingsBrowserSection(
                                settings: $hostSettings,
                                hostConnected: hostConnected,
                                loading: loadingHostSettings,
                                save: saveHostSettings,
                                revokeGrant: revokeSurfaceGrant,
                                retry: { host.retryNow() }
                            )
                        case .surfaces:
                            SettingsSurfacesSection(
                                settings: $hostSettings,
                                hostConnected: hostConnected,
                                loading: loadingHostSettings,
                                save: saveHostSettings,
                                revokeGrant: revokeSurfaceGrant,
                                retry: { host.retryNow() }
                            )
                        case .notifications:
                            SettingsNotificationsSection()
                        case .shortcuts:
                            SettingsShortcutsSection()
                        case .projects:
                            SettingsProjectsSection(
                                settings: hostSettings, save: saveHostSettings,
                                hostConnected: hostConnected,
                                loading: loadingHostSettings,
                                retry: { host.retryNow() }
                            )
                        case .host:
                            SettingsHostSection(settings: hostSettings, save: saveHostSettings)
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 18)
                    .padding(.bottom, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(selectedCategory)
                .modifier(SettingsScrollEdgeCleanup())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VeilTheme.background)
    }

    private var emptySearchState: some View {
        VStack(spacing: 14) {
            ContentUnavailableView.search(text: trimmedSearchQuery)
                .fixedSize(horizontal: false, vertical: true)

            Button("picker.search.clear") {
                searchQuery = ""
            }
            .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onExitCommand {
            if !searchQuery.isEmpty {
                searchQuery = ""
            }
        }
    }

    private var hostOfflineBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(VeilTheme.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("settings.host_offline.title")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("settings.host_offline.desc")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("host.retry") { host.retryNow() }
                .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(12)
        .background(VeilTheme.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.warning.opacity(0.35)))
    }

    private func reloadHostSettings() async {
        guard host.connection == .connected else {
            hostSettings = nil
            loadingHostSettings = false
            return
        }
        let gen = settingsMutationGeneration
        loadingHostSettings = true
        let loaded = await host.loadSettings()
        if gen == settingsMutationGeneration {
            hostSettings = loaded
        }
        loadingHostSettings = false
    }

    private func saveHostSettings(_ next: VPHostSettings) {
        hostSettings = next
        settingsMutationGeneration &+= 1
        let gen = settingsMutationGeneration
        let previous = settingsMutationTask
        settingsMutationTask = Task {
            _ = await previous?.value
            if let saved = await host.saveSettings(next) {
                if gen == settingsMutationGeneration {
                    hostSettings = saved
                }
            } else if gen == settingsMutationGeneration {
                let reloaded = await host.loadSettings()
                if gen == settingsMutationGeneration {
                    hostSettings = reloaded
                }
            }
        }
    }

    private func revokeSurfaceGrant(kind: String, scope: String) {
        settingsMutationGeneration &+= 1
        let gen = settingsMutationGeneration
        let previous = settingsMutationTask
        settingsMutationTask = Task {
            _ = await previous?.value
            if let saved = await host.revokeSurfaceGrant(kind: kind, scope: scope) {
                if gen == settingsMutationGeneration {
                    hostSettings = saved
                }
            } else if gen == settingsMutationGeneration {
                let reloaded = await host.loadSettings()
                if gen == settingsMutationGeneration {
                    hostSettings = reloaded
                }
            }
        }
    }
}

// MARK: - Shared Settings Components

private struct SettingsSidebarRow: View {
    let category: SettingsCategory
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: category.icon)
                    .font(.system(size: 13))
                    .frame(width: 18)
                    .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                Text(LocalizedStringKey(category.titleKey))
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                selected ? VeilTheme.surfaceRaised : (hovering ? VeilTheme.rowHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VeilTheme.border.opacity(0.6))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
    }
}

struct SettingsScopeBadge: View {
    let scope: SettingsScope

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(scope.tint).frame(width: 5, height: 5)
            Text(scope.titleKey)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(scope.tint)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(scope.tint.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(scope.tint.opacity(0.24)))
    }
}

private struct SettingsChromeCleanup: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .scrollEdgeEffectHidden(true, for: .top)
        } else if #available(macOS 15.0, *) {
            content
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
                .toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}

private struct SettingsScrollEdgeCleanup: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectHidden(true, for: .top)
        } else {
            content
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey?
    let scope: SettingsScope
    let requiresHost: Bool
    let hostConnected: Bool
    let loading: Bool
    let retry: (() -> Void)?
    @ViewBuilder let content: () -> Content

    init(
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        scope: SettingsScope,
        requiresHost: Bool = false,
        hostConnected: Bool = true,
        loading: Bool = false,
        retry: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.scope = scope
        self.requiresHost = requiresHost
        self.hostConnected = hostConnected
        self.loading = loading
        self.retry = retry
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                SettingsScopeBadge(scope: scope)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Rectangle().fill(VeilTheme.separator.opacity(0.75)).frame(height: 1)

            VStack(alignment: .leading, spacing: 14) {
                if requiresHost && !hostConnected {
                    HStack(spacing: 10) {
                        Text("settings.parallel.unavailable")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let retry {
                            Button("host.retry", action: retry)
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                    .padding(10)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                } else if requiresHost && loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("settings.loading")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    .padding(.vertical, 6)
                } else {
                    content()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.75)))
    }
}

struct SettingsRow<Control: View>: View {
    let title: LocalizedStringKey
    let description: LocalizedStringKey?
    @ViewBuilder let control: () -> Control

    init(
        _ title: LocalizedStringKey,
        description: LocalizedStringKey? = nil,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.description = description
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                if let description {
                    Text(description)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 10)
            control()
        }
    }
}
