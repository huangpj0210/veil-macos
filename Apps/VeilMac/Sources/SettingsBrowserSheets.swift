import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

// MARK: - Clear Browsing Data Sheet

struct BrowserClearDataSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let onChanged: () async -> Void

    @State private var clearHistory = true
    @State private var clearSiteData = true
    @State private var clearDownloads = false
    @State private var clearing = false
    @State private var siteDataFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("settings.browser.clear_sheet.title")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            Text("settings.browser.clear_sheet.subtitle")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Toggle("settings.browser.clear_sheet.history", isOn: $clearHistory)
                Toggle("settings.browser.clear_sheet.site_data", isOn: $clearSiteData)
                Toggle("settings.browser.clear_sheet.downloads", isOn: $clearDownloads)
            }
            .toggleStyle(.checkbox)

            if siteDataFailed {
                Text("settings.browser.clear_sheet.site_data_failed")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer(minLength: 0)
                Button("settings.browser.sheet.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("settings.browser.data.clear_btn") {
                    clearing = true
                    siteDataFailed = false
                    Task {
                        let result = await host.clearBrowserData(
                            clearHistory: clearHistory,
                            clearDownloads: clearDownloads,
                            clearSiteData: clearSiteData
                        )
                        clearing = false
                        if clearSiteData, result?.clearedSiteData != true {
                            siteDataFailed = true
                            return
                        }
                        guard result != nil else { return }
                        await onChanged()
                        dismiss()
                    }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(clearing || (!clearHistory && !clearSiteData && !clearDownloads))
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(VeilTheme.background)
    }
}

// MARK: - Browsing History Management Sheet

struct BrowserHistorySheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let onChanged: () async -> Void

    @State private var query = ""
    @State private var items: [VPBrowserHistoryEntry] = []
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("settings.browser.history_sheet.title")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 0)
                if !items.isEmpty {
                    Button("settings.browser.sheet.clear_all") {
                        Task {
                            _ = await host.clearBrowserData(clearHistory: true)
                            await reload()
                            await onChanged()
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                Button("settings.browser.sheet.done") { dismiss() }
                    .buttonStyle(PrimaryCapsuleStyle())
            }

            searchField(placeholder: "settings.browser.history_sheet.search", text: $query)

            if loading && items.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView {
                    Label("settings.browser.history_sheet.empty", systemImage: "clock")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 {
                                Divider().overlay(VeilTheme.separator)
                            }
                            historyRow(entry)
                        }
                    }
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
        .padding(20)
        .frame(width: 600, height: 460)
        .background(VeilTheme.background)
        .task(id: query) {
            await reload()
        }
    }

    private func historyRow(_ entry: VPBrowserHistoryEntry) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.title.isEmpty ? entry.url : entry.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Text(verbatim: entry.url)
                    .font(.system(size: 11.5).monospaced())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(verbatim: formattedDate(entry.visitedAtMs))
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)
            Button {
                if let url = URL(string: entry.url) { SafeExternalOpen.open(url) }
            } label: {
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .help("browser.open_external")

            Button {
                Task {
                    _ = await host.clearBrowserData(deleteHistoryIDs: [entry.id])
                    await reload()
                    await onChanged()
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .help("settings.browser.sheet.delete")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func reload() async {
        loading = true
        let response = await host.loadBrowserData(query: query, limit: 200)
        items = response?.history ?? []
        loading = false
    }
}

// MARK: - Download History Management Sheet

struct BrowserDownloadsSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let onChanged: () async -> Void

    @State private var query = ""
    @State private var items: [VPBrowserDownloadEntry] = []
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("settings.browser.downloads_sheet.title")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 0)
                if !items.isEmpty {
                    Button("settings.browser.sheet.clear_all") {
                        Task {
                            _ = await host.clearBrowserData(clearDownloads: true)
                            await reload()
                            await onChanged()
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                Button("settings.browser.sheet.done") { dismiss() }
                    .buttonStyle(PrimaryCapsuleStyle())
            }

            searchField(placeholder: "settings.browser.downloads_sheet.search", text: $query)

            if loading && items.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView {
                    Label("settings.browser.downloads_sheet.empty", systemImage: "arrow.down.circle")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 {
                                Divider().overlay(VeilTheme.separator)
                            }
                            downloadRow(entry)
                        }
                    }
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
        .padding(20)
        .frame(width: 600, height: 460)
        .background(VeilTheme.background)
        .task(id: query) {
            await reload()
        }
    }

    private func downloadRow(_ entry: VPBrowserDownloadEntry) -> some View {
        let sizeBytes = entry.totalBytes > 0 ? entry.totalBytes : entry.receivedBytes
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: entry.name.isEmpty ? entry.path : entry.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Text(downloadStateKey(entry.state))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(entry.state == "complete" ? VeilTheme.added : VeilTheme.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.background, in: Capsule())
                }
                Text(verbatim: entry.url)
                    .font(.system(size: 11.5).monospaced())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if sizeBytes > 0 {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            if !entry.path.isEmpty, FileManager.default.fileExists(atPath: entry.path) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .help("settings.browser.downloads.reveal")
            }
            Button {
                Task {
                    _ = await host.clearBrowserData(deleteDownloadIDs: [entry.id])
                    await reload()
                    await onChanged()
                }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .help("settings.browser.sheet.delete")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func downloadStateKey(_ raw: String) -> LocalizedStringKey {
        switch raw {
        case "complete": "settings.browser.download_state.complete"
        case "cancelled": "settings.browser.download_state.cancelled"
        case "interrupted": "settings.browser.download_state.interrupted"
        default: "settings.browser.download_state.started"
        }
    }

    private func reload() async {
        loading = true
        let response = await host.loadBrowserData(query: query, limit: 200)
        items = response?.downloads ?? []
        loading = false
    }
}

// MARK: - Site Hardware & Capability Permissions Sheet

struct BrowserSitePermissionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: VPBrowserHostSettings
    @State private var newOrigin = ""
    @State private var newPermission = "camera"
    @State private var newPolicy: VPBrowserPolicy = .allow
    let onSave: (VPBrowserHostSettings) -> Void

    private static let supportedPermissions = ["camera", "microphone", "geolocation", "notifications", "clipboard"]

    init(browserSettings: VPBrowserHostSettings, onSave: @escaping (VPBrowserHostSettings) -> Void) {
        _draft = State(initialValue: browserSettings)
        self.onSave = onSave
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("settings.browser.perm_sheet.title")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 0)
                Button("settings.browser.sheet.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("settings.browser.sheet.save") {
                    onSave(draft)
                    dismiss()
                }
                .buttonStyle(PrimaryCapsuleStyle())
            }

            Text("settings.browser.perm_sheet.defaults")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)

            VStack(spacing: 0) {
                ForEach(Array(Self.supportedPermissions.enumerated()), id: \.element) { index, perm in
                    if index > 0 { Divider().overlay(VeilTheme.separator) }
                    HStack {
                        Text(permissionLabel(perm))
                            .font(.system(size: 13))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer()
                        Picker("", selection: Binding(
                            get: {
                                let p = draft.permissionDefaults[perm] ?? .ask
                                return p == .unspecified ? .ask : p
                            },
                            set: { draft.permissionDefaults[perm] = $0 }
                        )) {
                            Text("settings.browser.policy.ask").tag(VPBrowserPolicy.ask)
                            Text("settings.browser.policy.allow").tag(VPBrowserPolicy.allow)
                            Text("settings.browser.policy.deny").tag(VPBrowserPolicy.deny)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 130)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))

            Text("settings.browser.perm_sheet.overrides")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)

            HStack(spacing: 8) {
                TextField(String(localized: "settings.browser.perm_sheet.origin_placeholder"), text: $newOrigin)
                    .textFieldStyle(.roundedBorder)
                Picker("", selection: $newPermission) {
                    ForEach(Self.supportedPermissions, id: \.self) { perm in
                        Text(permissionLabel(perm)).tag(perm)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
                Picker("", selection: $newPolicy) {
                    Text("settings.browser.policy.allow").tag(VPBrowserPolicy.allow)
                    Text("settings.browser.policy.deny").tag(VPBrowserPolicy.deny)
                    Text("settings.browser.policy.ask").tag(VPBrowserPolicy.ask)
                }
                .labelsHidden()
                .frame(width: 100)
                Button("settings.browser.site_permissions.add") {
                    addOverride()
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(newOrigin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !draft.permissionOverrides.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(draft.permissionOverrides.enumerated()), id: \.offset) { index, item in
                            if index > 0 { Divider().overlay(VeilTheme.separator) }
                            HStack(spacing: 8) {
                                Text(verbatim: item.origin)
                                    .font(.system(size: 12).monospaced())
                                    .foregroundStyle(VeilTheme.primaryText)
                                Text(permissionLabel(item.permission))
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                Spacer()
                                Text(policyLabel(item.policy))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(item.policy == .allow ? VeilTheme.added : (item.policy == .deny ? VeilTheme.danger : VeilTheme.warning))
                                Button {
                                    draft.permissionOverrides.remove(at: index)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                    }
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }
                .frame(maxHeight: 140)
            }
        }
        .padding(20)
        .frame(width: 540)
        .background(VeilTheme.background)
    }

    private func addOverride() {
        var cleaned = newOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = URL(string: cleaned), let host = url.host?.lowercased() {
            cleaned = host
        }
        guard !cleaned.isEmpty else { return }
        draft.permissionOverrides.removeAll { $0.origin == cleaned && $0.permission == newPermission }
        draft.permissionOverrides.append(.with {
            $0.origin = cleaned
            $0.permission = newPermission
            $0.policy = newPolicy
        })
        newOrigin = ""
    }

    private func permissionLabel(_ perm: String) -> LocalizedStringKey {
        switch perm {
        case "camera": "settings.browser.perm.camera"
        case "microphone": "settings.browser.perm.microphone"
        case "geolocation": "settings.browser.perm.geolocation"
        case "notifications": "settings.browser.perm.notifications"
        default: "settings.browser.perm.clipboard"
        }
    }

    private func policyLabel(_ policy: VPBrowserPolicy) -> LocalizedStringKey {
        switch policy {
        case .allow: "settings.browser.policy.allow"
        case .deny: "settings.browser.policy.deny"
        default: "settings.browser.policy.ask"
        }
    }
}

// MARK: - Add Site Rule Sheet

struct BrowserAddSiteRuleSheet: View {
    @Environment(\.dismiss) private var dismiss
    let existingPatterns: Set<String>
    let onAdd: (VPBrowserSiteRule) -> Void

    @State private var pattern = ""
    @State private var browse: VPBrowserPolicy = .unspecified
    @State private var download: VPBrowserPolicy = .unspecified
    @State private var webmcp: VPBrowserPolicy = .unspecified

    private var normalizedPattern: String? {
        var trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if trimmed.contains("://"), let url = URL(string: trimmed), let host = url.host?.lowercased() {
            trimmed = host
        } else if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        guard !trimmed.isEmpty, trimmed != "*" else { return nil }
        if trimmed.hasPrefix("*.") {
            let domain = String(trimmed.dropFirst(2))
            guard !domain.isEmpty, !domain.contains("*"), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
            return "*." + domain
        }
        guard !trimmed.contains("*"), !trimmed.hasPrefix("."), !trimmed.hasSuffix(".") else { return nil }
        return trimmed
    }

    private var isDuplicate: Bool {
        normalizedPattern.map { existingPatterns.contains($0) } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("settings.browser.add_rule.title")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            TextField(String(localized: "settings.browser.add_rule.placeholder"), text: $pattern)
                .textFieldStyle(.roundedBorder)

            if isDuplicate {
                Text("settings.browser.add_rule.duplicate")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.warning)
            }

            VStack(spacing: 10) {
                ruleRow("settings.browser.site_permissions.col.browse", selection: $browse)
                ruleRow("settings.browser.site_permissions.col.download", selection: $download)
                ruleRow("settings.browser.site_permissions.col.webmcp", selection: $webmcp)
            }

            HStack {
                Spacer(minLength: 0)
                Button("settings.browser.sheet.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("settings.browser.site_permissions.add") {
                    guard let valid = normalizedPattern else { return }
                    onAdd(.with {
                        $0.pattern = valid
                        $0.browse = browse
                        $0.download = download
                        $0.webmcp = webmcp
                    })
                    dismiss()
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(normalizedPattern == nil || isDuplicate)
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(VeilTheme.background)
    }

    private func ruleRow(_ title: LocalizedStringKey, selection: Binding<VPBrowserPolicy>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.primaryText)
            Spacer()
            Picker("", selection: selection) {
                Text("settings.browser.policy.inherit").tag(VPBrowserPolicy.unspecified)
                Text("settings.browser.policy.ask").tag(VPBrowserPolicy.ask)
                Text("settings.browser.policy.allow").tag(VPBrowserPolicy.allow)
                Text("settings.browser.policy.deny").tag(VPBrowserPolicy.deny)
            }
            .labelsHidden()
            .frame(width: 140)
        }
    }
}

// MARK: - Shared Sheet Helpers

private func searchField(placeholder: String, text: Binding<String>) -> some View {
    HStack(spacing: 6) {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.secondaryText)
        TextField(String(localized: String.LocalizationValue(placeholder)), text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
}

private func formattedDate(_ ms: Int64) -> String {
    guard ms > 0 else { return "" }
    let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    return date.formatted(date: .abbreviated, time: .shortened)
}
