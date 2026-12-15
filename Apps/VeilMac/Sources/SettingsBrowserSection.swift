import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

private enum BrowserSettingsSheet: String, Identifiable {
    case clearData
    case history
    case downloads
    case sitePermissions
    case addSiteRule
    case newProfile

    var id: String { rawValue }
}

/// Comprehensive built-in browser settings: access & grants, device-local link/display
/// preferences, browsing/download data management, and site/WebMCP permissions.
struct SettingsBrowserSection: View {
    @Environment(HostStore.self) private var host
    @Binding var settings: VPHostSettings?
    let hostConnected: Bool
    let loading: Bool
    let save: (VPHostSettings) -> Void
    let revokeGrant: (String, String) -> Void
    let retry: () -> Void

    @AppStorage(BrowserPreferences.webLinkTargetKey) private var webLinkTargetRaw = BrowserLinkTarget.system.rawValue
    @AppStorage(BrowserPreferences.localLinkTargetKey) private var localLinkTargetRaw = BrowserLinkTarget.inApp.rawValue
    @AppStorage(BrowserPreferences.floatAgentPagesKey) private var floatAgentPages = false
    @AppStorage(BrowserPreferences.showFullURLKey) private var showFullURL = false
    @AppStorage(BrowserPreferences.annotationScreenshotKey) private var annotationModeRaw = BrowserAnnotationScreenshotMode.always.rawValue
    @AppStorage(BrowserPreferences.showEdgeGlowKey) private var showEdgeGlow = true
    @AppStorage(BrowserPreferences.showAgentCursorKey) private var showAgentCursor = true
    @AppStorage(BrowserPreferences.selectedProfileKey) private var selectedProfile = "default"

    @State private var lastEnabledAccess: VPSurfaceAccess = .ask
    @State private var dataSnapshot: VPSurfaceDataListResponse?
    @State private var availableProfiles: [String] = ["default"]
    @State private var activeSheet: BrowserSettingsSheet?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            browserControlCard
            generalPreferencesCard
            profilesCard
            browsingDataCard
            downloadsCard
            permissionsCard
        }
        .task(id: hostConnected) {
            await refreshData()
        }
        .sheet(item: $activeSheet) { sheet in
            sheetContent(for: sheet)
        }
    }

    // MARK: - Cards

    private var browserControlCard: some View {
        SettingsCard(
            title: "settings.browser.control.title",
            subtitle: "settings.browser.control.subtitle",
            scope: .host,
            requiresHost: true,
            hostConnected: hostConnected,
            loading: loading,
            retry: retry
        ) {
            if let settings {
                let enabled = settings.browserAccess != .deny
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VeilTheme.background)
                        .frame(width: 34, height: 34)
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                        .overlay(
                            Image(systemName: "globe")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(enabled ? VeilTheme.accent : VeilTheme.secondaryText)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.browser.hero.title")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("settings.browser.hero.desc")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 8)

                    if let dataSnapshot {
                        Text(dataSnapshot.kernelAvailable ? LocalizedStringKey("settings.browser.kernel.ready") : LocalizedStringKey("settings.browser.kernel.missing"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(dataSnapshot.kernelAvailable ? VeilTheme.added : VeilTheme.warning)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (dataSnapshot.kernelAvailable ? VeilTheme.added : VeilTheme.warning).opacity(0.12),
                                in: Capsule()
                            )
                    }

                    Toggle("", isOn: Binding(
                        get: { settings.browserAccess != .deny },
                        set: { newValue in
                            var next = settings
                            if newValue {
                                next.browserAccess = lastEnabledAccess == .deny ? .ask : lastEnabledAccess
                            } else {
                                if settings.browserAccess != .deny && settings.browserAccess != .unspecified {
                                    lastEnabledAccess = settings.browserAccess
                                }
                                next.browserAccess = .deny
                            }
                            save(next)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                if enabled {
                    Divider().overlay(VeilTheme.separator)

                    SettingsRow(
                        "settings.browser.access_mode",
                        description: "settings.browser.access_mode.desc"
                    ) {
                        Picker("settings.browser.access_mode", selection: Binding(
                            get: { settings.browserAccess == .allow ? VPSurfaceAccess.allow : .ask },
                            set: { mode in
                                lastEnabledAccess = mode
                                var next = settings
                                next.browserAccess = mode
                                save(next)
                            }
                        )) {
                            Text("settings.surface_access.mode.ask").tag(VPSurfaceAccess.ask)
                            Text("settings.surface_access.mode.allow").tag(VPSurfaceAccess.allow)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }

                let browserGrants = settings.surfaceGrants.filter { $0.kind == "browser" }
                if !browserGrants.isEmpty {
                    Divider().overlay(VeilTheme.separator)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("settings.surface_grants.title")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            Spacer(minLength: 0)
                            Text("settings.surface_grants.count \(browserGrants.count)")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(browserGrants.enumerated()), id: \.offset) { index, grant in
                                if index > 0 {
                                    Divider().overlay(VeilTheme.separator)
                                }
                                HStack(spacing: 10) {
                                    Text(verbatim: grant.label.isEmpty ? grant.scope : grant.label)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(VeilTheme.primaryText)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 8)
                                    Button("settings.surface_grants.revoke") {
                                        revokeGrant(grant.kind, grant.scope)
                                    }
                                    .buttonStyle(SecondaryCapsuleStyle())
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            }
                        }
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                    }
                }
            }
        }
    }

    private var generalPreferencesCard: some View {
        SettingsCard(
            title: "settings.browser.general.title",
            subtitle: "settings.browser.general.subtitle",
            scope: .device
        ) {
            SettingsRow(
                "settings.browser.web_links",
                description: "settings.browser.web_links.desc"
            ) {
                Picker("settings.browser.web_links", selection: $webLinkTargetRaw) {
                    ForEach(BrowserLinkTarget.allCases) { option in
                        Text(option.titleKey).tag(option.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170, alignment: .trailing)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.local_links",
                description: "settings.browser.local_links.desc"
            ) {
                Picker("settings.browser.local_links", selection: $localLinkTargetRaw) {
                    ForEach(BrowserLinkTarget.allCases) { option in
                        Text(option.titleKey).tag(option.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170, alignment: .trailing)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow("surface.window.preference", description: "surface.window.explain") {
                Toggle("", isOn: $floatAgentPages).labelsHidden().toggleStyle(.switch)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.show_full_url",
                description: "settings.browser.show_full_url.desc"
            ) {
                Toggle("", isOn: $showFullURL)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.annotation_screenshot",
                description: "settings.browser.annotation_screenshot.desc"
            ) {
                Picker("settings.browser.annotation_screenshot", selection: $annotationModeRaw) {
                    ForEach(BrowserAnnotationScreenshotMode.allCases) { mode in
                        Text(mode.titleKey).tag(mode.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170, alignment: .trailing)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.edge_glow",
                description: "settings.browser.edge_glow.desc"
            ) {
                Toggle("", isOn: $showEdgeGlow)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.agent_cursor",
                description: "settings.browser.agent_cursor.desc"
            ) {
                Toggle("", isOn: $showAgentCursor)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    private var profilesCard: some View {
        SettingsCard(
            title: "settings.browser.profiles.title",
            subtitle: "settings.browser.profiles.subtitle",
            scope: .host,
            requiresHost: true,
            hostConnected: hostConnected,
            loading: loading,
            retry: retry
        ) {
            let allProfiles: [String] = {
                var list = availableProfiles
                if !selectedProfile.isEmpty, !list.contains(selectedProfile) {
                    list.append(selectedProfile)
                }
                return list.isEmpty ? ["default"] : list
            }()

            SettingsRow(
                "settings.browser.profiles.default_row",
                description: "settings.browser.profiles.default_row.desc"
            ) {
                HStack(spacing: 8) {
                    Picker("settings.browser.profiles.default_row", selection: $selectedProfile) {
                        ForEach(allProfiles, id: \.self) { profile in
                            Text(profile == "default"
                                ? String(localized: "browser.profile.default")
                                : profile
                            )
                            .tag(profile)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 150, alignment: .trailing)

                    Button("browser.profile.new.button") {
                        activeSheet = .newProfile
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }

            let customProfiles = allProfiles.filter { $0 != "default" }
            if !customProfiles.isEmpty {
                Divider().overlay(VeilTheme.separator)

                VStack(spacing: 0) {
                    ForEach(Array(customProfiles.enumerated()), id: \.offset) { index, profile in
                        if index > 0 {
                            Divider().overlay(VeilTheme.separator)
                        }
                        HStack(spacing: 10) {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 13))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Text(verbatim: profile)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            Spacer(minLength: 0)
                            Button("settings.browser.profiles.delete", role: .destructive) {
                                Task { await deleteProfile(profile) }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    private var browsingDataCard: some View {
        SettingsCard(
            title: "settings.browser.data.title",
            subtitle: "settings.browser.data.subtitle",
            scope: .host,
            requiresHost: true,
            hostConnected: hostConnected,
            loading: loading,
            retry: retry
        ) {
            SettingsRow(
                "settings.browser.data.clear_row",
                description: "settings.browser.data.clear_row.desc"
            ) {
                Button("settings.browser.data.clear_btn") {
                    activeSheet = .clearData
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }

            Divider().overlay(VeilTheme.separator)

            SettingsRow(
                "settings.browser.history_row",
                description: "settings.browser.history_row.desc"
            ) {
                HStack(spacing: 8) {
                    if let count = dataSnapshot?.history.count, count > 0 {
                        Text(verbatim: "\(count)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Button("settings.browser.manage") {
                        activeSheet = .history
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }
        }
    }

    private var downloadsCard: some View {
        SettingsCard(
            title: "settings.browser.downloads.title",
            subtitle: "settings.browser.downloads.subtitle",
            scope: .host,
            requiresHost: true,
            hostConnected: hostConnected,
            loading: loading,
            retry: retry
        ) {
            if let settings {
                let browser = settings.browserSettings
                let effectivePath = browser.downloadDirectory.isEmpty
                    ? browser.defaultDownloadDirectory
                    : browser.downloadDirectory
                let displayPath = effectivePath.isEmpty
                    ? String(localized: "settings.browser.downloads.default_label")
                    : (effectivePath as NSString).abbreviatingWithTildeInPath

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.browser.downloads.location")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(verbatim: displayPath)
                            .font(.system(size: 11.5).monospaced())
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if !effectivePath.isEmpty {
                        Button {
                            revealFolder(effectivePath)
                        } label: {
                            Image(systemName: "folder")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .help("settings.browser.downloads.reveal")
                    }
                    if !browser.downloadDirectory.isEmpty {
                        Button("settings.browser.downloads.reset") {
                            updateBrowserSettings { $0.downloadDirectory = "" }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                    Button("settings.browser.downloads.change") {
                        pickDownloadDirectory(initialPath: effectivePath)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.browser.downloads.history_row",
                    description: "settings.browser.downloads.history_row.desc"
                ) {
                    HStack(spacing: 8) {
                        if let count = dataSnapshot?.downloads.count, count > 0 {
                            Text(verbatim: "\(count)")
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        Button("settings.browser.manage") {
                            activeSheet = .downloads
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                }
            }
        }
    }

    private var permissionsCard: some View {
        SettingsCard(
            title: "settings.browser.permissions.title",
            subtitle: "settings.browser.permissions.subtitle",
            scope: .host,
            requiresHost: true,
            hostConnected: hostConnected,
            loading: loading,
            retry: retry
        ) {
            if let settings {
                let browser = settings.browserSettings
                let webmcpEnabled = browser.hasWebmcpEnabled ? browser.webmcpEnabled : true

                SettingsRow(
                    "settings.browser.site_settings",
                    description: "settings.browser.site_settings.desc"
                ) {
                    Button("settings.browser.manage") {
                        activeSheet = .sitePermissions
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.browser.webmcp",
                    description: "settings.browser.webmcp.desc"
                ) {
                    Toggle("", isOn: Binding(
                        get: { webmcpEnabled },
                        set: { enabled in
                            updateBrowserSettings { $0.webmcpEnabled = enabled }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                Divider().overlay(VeilTheme.separator)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("settings.browser.site_permissions")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            Text("settings.browser.site_permissions.desc")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        Spacer(minLength: 8)
                        Button {
                            activeSheet = .addSiteRule
                        } label: {
                            Label("settings.browser.site_permissions.add", systemImage: "plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }

                    sitePermissionsTable(browser: browser, webmcpEnabled: webmcpEnabled)

                    if browser.siteRules.isEmpty {
                        Text("settings.browser.site_permissions.empty_note")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
            }
        }
    }

    private func sitePermissionsTable(browser: VPBrowserHostSettings, webmcpEnabled: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("settings.browser.site_permissions.col.site")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("settings.browser.site_permissions.col.browse")
                    .frame(width: 104, alignment: .leading)
                Text("settings.browser.site_permissions.col.download")
                    .frame(width: 104, alignment: .leading)
                Text("settings.browser.site_permissions.col.webmcp")
                    .frame(width: 104, alignment: .leading)
                Spacer().frame(width: 24)
            }
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(VeilTheme.surfaceRaised.opacity(0.6))

            Divider().overlay(VeilTheme.separator)

            // Default global row
            HStack(spacing: 8) {
                Text("settings.browser.site_permissions.default_row")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)

                policyMenuPicker(
                    selection: Binding(
                        get: { normalizedPolicy(browser.defaultBrowsePolicy) },
                        set: { value in updateBrowserSettings { $0.defaultBrowsePolicy = value } }
                    ),
                    allowInherit: false
                )
                .frame(width: 104, alignment: .leading)

                policyMenuPicker(
                    selection: Binding(
                        get: { normalizedPolicy(browser.defaultDownloadPolicy) },
                        set: { value in updateBrowserSettings { $0.defaultDownloadPolicy = value } }
                    ),
                    allowInherit: false
                )
                .frame(width: 104, alignment: .leading)

                Text(webmcpEnabled ? LocalizedStringKey("settings.browser.policy.allow") : LocalizedStringKey("settings.browser.policy.deny"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(webmcpEnabled ? VeilTheme.added : VeilTheme.danger)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (webmcpEnabled ? VeilTheme.added : VeilTheme.danger).opacity(0.12),
                        in: Capsule()
                    )
                    .frame(width: 104, alignment: .leading)

                Spacer().frame(width: 24)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            ForEach(Array(browser.siteRules.enumerated()), id: \.element.pattern) { index, rule in
                Divider().overlay(VeilTheme.separator)
                HStack(spacing: 8) {
                    Text(verbatim: rule.pattern)
                        .font(.system(size: 12.5).monospaced())
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    policyMenuPicker(
                        selection: Binding(
                            get: { rule.browse },
                            set: { val in
                                updateBrowserSettings {
                                    guard $0.siteRules.indices.contains(index) else { return }
                                    $0.siteRules[index].browse = val
                                }
                            }
                        ),
                        allowInherit: true
                    )
                    .frame(width: 104, alignment: .leading)

                    policyMenuPicker(
                        selection: Binding(
                            get: { rule.download },
                            set: { val in
                                updateBrowserSettings {
                                    guard $0.siteRules.indices.contains(index) else { return }
                                    $0.siteRules[index].download = val
                                }
                            }
                        ),
                        allowInherit: true
                    )
                    .frame(width: 104, alignment: .leading)

                    policyMenuPicker(
                        selection: Binding(
                            get: { rule.webmcp },
                            set: { val in
                                updateBrowserSettings {
                                    guard $0.siteRules.indices.contains(index) else { return }
                                    $0.siteRules[index].webmcp = val
                                }
                            }
                        ),
                        allowInherit: true
                    )
                    .frame(width: 104, alignment: .leading)

                    Button {
                        updateBrowserSettings {
                            $0.siteRules.removeAll { $0.pattern == rule.pattern }
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .help("settings.browser.site_permissions.delete")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func policyMenuPicker(selection: Binding<VPBrowserPolicy>, allowInherit: Bool) -> some View {
        Picker("", selection: selection) {
            if allowInherit {
                Text("settings.browser.policy.inherit").tag(VPBrowserPolicy.unspecified)
            }
            Text("settings.browser.policy.ask").tag(VPBrowserPolicy.ask)
            Text("settings.browser.policy.allow").tag(VPBrowserPolicy.allow)
            Text("settings.browser.policy.deny").tag(VPBrowserPolicy.deny)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
    }

    // MARK: - Sheets & Actions

    @ViewBuilder
    private func sheetContent(for sheet: BrowserSettingsSheet) -> some View {
        switch sheet {
        case .clearData:
            BrowserClearDataSheet {
                await refreshData()
            }
        case .history:
            BrowserHistorySheet {
                await refreshData()
            }
        case .downloads:
            BrowserDownloadsSheet {
                await refreshData()
            }
        case .sitePermissions:
            BrowserSitePermissionsSheet(
                browserSettings: settings?.browserSettings ?? VPBrowserHostSettings(),
                onSave: { updated in
                    updateBrowserSettings { $0 = updated }
                }
            )
        case .addSiteRule:
            BrowserAddSiteRuleSheet(
                existingPatterns: Set((settings?.browserSettings.siteRules ?? []).map(\.pattern)),
                onAdd: { rule in
                    updateBrowserSettings { $0.siteRules.append(rule) }
                }
            )
        case .newProfile:
            BrowserNewProfileSheet { name in
                selectedProfile = name
                if !availableProfiles.contains(name) {
                    availableProfiles.append(name)
                }
            }
        }
    }

    private func normalizedPolicy(_ policy: VPBrowserPolicy) -> VPBrowserPolicy {
        policy == .unspecified ? .ask : policy
    }

    private func updateBrowserSettings(_ mutate: (inout VPBrowserHostSettings) -> Void) {
        guard var next = settings else { return }
        var browser = next.browserSettings
        if !browser.hasWebmcpEnabled {
            browser.webmcpEnabled = true
        }
        mutate(&browser)
        next.browserSettings = browser
        save(next)
    }

    private func refreshData() async {
        guard hostConnected else {
            dataSnapshot = nil
            availableProfiles = ["default"]
            return
        }
        dataSnapshot = await host.loadBrowserData(limit: 200)
        if let client = host.surfaceClient,
           let list = try? await client.call(.surfaceList, VPSurfaceListRequest(), as: VPSurfaceListResponse.self),
           !list.profiles.isEmpty {
            availableProfiles = list.profiles
        }
    }

    private func deleteProfile(_ profile: String) async {
        let _: VPEmpty? = await host.call(.surfaceProfileDelete, VPSurfaceProfileDeleteRequest.with {
            $0.profile = profile
        })
        if selectedProfile == profile {
            selectedProfile = "default"
        }
        availableProfiles.removeAll { $0 == profile }
        await refreshData()
    }

    private func pickDownloadDirectory(initialPath: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (initialPath as NSString).expandingTildeInPath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            updateBrowserSettings { $0.downloadDirectory = url.path }
        }
    }

    private func revealFolder(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: expanded)
        } else {
            SafeExternalOpen.open(expanded)
        }
    }
}
