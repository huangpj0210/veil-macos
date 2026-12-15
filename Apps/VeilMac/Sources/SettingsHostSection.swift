import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications
import VeilProtocol
import VeilUI

/// Host daemon status, login-item registration (HOST-01), and sanitized diagnostics (OPS-02).
struct SettingsHostSection: View {
    @Environment(HostStore.self) private var host
    @Environment(\.openURL) private var openURL
    let settings: VPHostSettings?
    let save: (VPHostSettings) -> Void
    @State private var loginError = false
    @State private var registeringLoginItem = false
    @State private var copiedSocket = false
    @State private var copiedDoctor = false
    @State private var copiedSummary = false
    @State private var copiedCheckID: String?
    @State private var runningDoctor = false
    @State private var doctorChecks: [VPDiagnosticCheck]?
    @State private var doctorError: VPVeilError?
    @State private var refreshingManifest = false
    @State private var manifestStatus: VPProviderManifestRefreshResponse?
    @State private var showHistoryImport = false

    private static let doctorCommand = "veil doctor"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.host",
                subtitle: "settings.host.explain",
                scope: .host
            ) {
                HStack(spacing: 10) {
                    hostMetadataTile(title: "settings.host.status") {
                        HStack(spacing: 6) {
                            Circle().fill(statusColor).frame(width: 7, height: 7)
                            Text(statusKey)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                        }
                    }

                    hostMetadataTile(title: "settings.host.name") {
                        Text(verbatim: host.hostName.isEmpty ? "—" : host.hostName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    hostMetadataTile(title: "settings.host.version") {
                        Text(verbatim: host.hostVersion.isEmpty ? "—" : host.hostVersion)
                            .font(.system(size: 12.5, weight: .medium).monospaced())
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                    }
                }

                Divider().overlay(VeilTheme.separator)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("settings.host.socket")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 8)
                        Button(copiedSocket ? LocalizedStringKey("settings.copied") : LocalizedStringKey("settings.copy_path")) {
                            copyToPasteboard(host.socketPath)
                            copiedSocket = true
                            resetFlagAfterDelay { copiedSocket = false }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                    Text(verbatim: host.socketPath)
                        .font(.system(size: 11.5).monospaced())
                        .foregroundStyle(VeilTheme.secondaryText)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                if host.connection != .connected {
                    Divider().overlay(VeilTheme.separator)
                    HStack {
                        Spacer(minLength: 0)
                        Button("host.retry") { host.retryNow() }
                            .buttonStyle(PrimaryCapsuleStyle())
                    }
                }
            }

            if host.isConnected, let settings { PowerSettings(settings: settings, save: save) }
            if HostLauncher.isBundled {
                SettingsCard(
                    title: "settings.login_item",
                    subtitle: "settings.login_item.explain",
                    scope: .device
                ) {
                    HStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Text("settings.login_item.status")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            Text(loginStatusKey)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(loginStatusColor)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(loginStatusColor.opacity(0.12), in: Capsule())
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 8) {
                            Button("host.start_at_login") {
                                guard !registeringLoginItem else { return }
                                registeringLoginItem = true
                                loginError = false
                                Task { @MainActor in
                                    defer { registeringLoginItem = false }
                                    do {
                                        try await HostLauncher.register()
                                        if HostLauncher.status == .requiresApproval {
                                            HostLauncher.openLoginItemsSettings()
                                        }
                                        host.retryNow()
                                    } catch {
                                        loginError = true
                                    }
                                }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(registeringLoginItem)

                            Button("settings.open_login_items") {
                                HostLauncher.openLoginItemsSettings()
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }

                    if loginError {
                        Text("host.start_failed")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.danger)
                    }
                }
            }

            if host.isConnected { AuditSettings() }

            SettingsCard(
                title: "settings.updates",
                subtitle: "settings.updates.explain",
                scope: .device
            ) {
                ReleaseCheckRow()

                Divider().overlay(VeilTheme.separator)

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.manifest.title")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        if let manifestStatus {
                            Text("settings.manifest.status \(Int(manifestStatus.entryCount))")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                        } else {
                            Text("settings.manifest.desc")
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    Spacer(minLength: 8)
                    Button {
                        Task { await refreshManifest() }
                    } label: {
                        HStack(spacing: 6) {
                            if refreshingManifest {
                                ProgressView().controlSize(.mini)
                            }
                            Text("settings.manifest.refresh")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(refreshingManifest || host.connection != .connected)
                }

                Divider().overlay(VeilTheme.separator)

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("settings.history_import.title")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("settings.history_import.desc")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    Button("settings.history_import.open") {
                        showHistoryImport = true
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                }
            }
            .sheet(isPresented: $showHistoryImport) {
                HistoryImportSheet()
                    .environment(host)
            }

            SettingsCard(
                title: "settings.diagnostics",
                subtitle: "settings.diagnostics.explain",
                scope: .host
            ) {
                HStack(spacing: 8) {
                    Button {
                        Task { await runDoctor() }
                    } label: {
                        HStack(spacing: 6) {
                            if runningDoctor {
                                ProgressView().controlSize(.mini)
                            }
                            Text("settings.diagnostics.run")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(runningDoctor || host.connection != .connected)

                    Button(copiedDoctor ? LocalizedStringKey("settings.copied") : LocalizedStringKey("settings.diagnostics.copy_cli")) {
                        copyToPasteboard(Self.doctorCommand)
                        copiedDoctor = true
                        resetFlagAfterDelay { copiedDoctor = false }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())

                    Button(copiedSummary ? LocalizedStringKey("settings.copied") : LocalizedStringKey("settings.diagnostics.copy_summary")) {
                        copyToPasteboard(buildSanitizedSummary())
                        copiedSummary = true
                        resetFlagAfterDelay { copiedSummary = false }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }

                DiagnosticExport(collect: { await runDoctor(); return buildSanitizedSummary() })
                    .disabled(runningDoctor)

                if let doctorError {
                    Text(verbatim: ErrorText.describe(doctorError))
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.danger)
                } else if let doctorChecks {
                    VStack(spacing: 0) {
                        ForEach(Array(doctorChecks.enumerated()), id: \.offset) { index, check in
                            if index > 0 {
                                Divider().overlay(VeilTheme.separator)
                            }
                            HStack(spacing: 8) {
                                Image(systemName: checkIcon(check.status))
                                    .font(.system(size: 12))
                                    .foregroundStyle(checkColor(check.status))
                                Text(verbatim: checkTitle(check))
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.primaryText)
                                Spacer(minLength: 8)
                                if check.hasProblem {
                                    Text(verbatim: ErrorText.describe(check.problem))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                        .lineLimit(2)
                                        .truncationMode(.tail)
                                }
                                if check.status != .ok, check.status != .skipped {
                                    doctorFixButton(for: check)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        }
                    }
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
    }

    private func hostMetadataTile<Value: View>(
        title: LocalizedStringKey,
        @ViewBuilder value: () -> Value
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
            value()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var statusColor: Color {
        switch host.connection {
        case .connected: VeilTheme.added
        case .connecting: VeilTheme.warning
        case .unreachable: VeilTheme.danger
        }
    }

    private var statusKey: LocalizedStringKey {
        switch host.connection {
        case .connected: "settings.host.connected"
        case .connecting: "settings.host.connecting"
        case .unreachable: "settings.host.unreachable"
        }
    }

    private var loginStatusKey: LocalizedStringKey {
        switch HostLauncher.status {
        case .enabled: "settings.login_item.enabled"
        case .requiresApproval: "settings.login_item.requires_approval"
        default: "settings.login_item.off"
        }
    }

    private var loginStatusColor: Color {
        switch HostLauncher.status {
        case .enabled: VeilTheme.added
        case .requiresApproval: VeilTheme.warning
        default: VeilTheme.secondaryText
        }
    }

    private func runDoctor() async {
        runningDoctor = true
        doctorChecks = nil
        doctorError = nil
        do {
            let response: VPDoctorRunResponse = try await host.request(.doctorRun, VPEmpty())
            doctorChecks = response.checks + [permissionsCheck()]
        } catch let error as VPRemoteError {
            doctorError = error.error
        } catch {
            doctorError = VPVeilError(code: VPErrorCode.connectionClosed)
        }
        runningDoctor = false
    }

    private func permissionsCheck() -> VPDiagnosticCheck {
        let notifOK = host.notificationStatus == .authorized || host.notificationStatus == .provisional
        let loginOK = HostLauncher.status == .enabled
        let status: VPCheckStatus = (notifOK && loginOK) ? .ok : .warning
        var check = VPDiagnosticCheck.with {
            $0.id = "base.permissions"
            $0.status = status
            $0.details = [
                "notifications": notifOK ? "ok" : "missing",
                "login_item": loginOK ? "ok" : "off",
            ]
        }
        if status != .ok {
            check.problem = VPVeilError(code: "doctor.permissions_incomplete", recovery: [.doctorFix("base.permissions")])
        }
        return check
    }

    private func buildSanitizedSummary() -> String {
        var lines = [
            "host_connection=\(host.connection)",
            "app_version=\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")",
            "os=\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "host_version=\(host.hostVersion.isEmpty ? "unknown" : host.hostVersion)",
            "vp=\(VPProtocol.current.major).\(VPProtocol.current.minor)",
        ]
        if let settings {
            lines += [
                "concurrency=\(settings.globalConcurrency)",
                "project_concurrency=\(settings.perProjectConcurrency)",
                "browser_access=\(settings.browserAccess.rawValue)",
                "device_access=\(settings.deviceAccess.rawValue)",
                "sleep_policy=\(settings.sleepPolicy.rawValue)",
            ]
        }
        if let doctorChecks {
            for check in doctorChecks {
                let name = check.id.hasPrefix("provider.") ? "provider." + (check.details["driver"] ?? "unknown") : check.id
                let label = name.utf8.count <= 80 && name.allSatisfy { $0.isLetter || $0.isNumber || "._-".contains($0) }
                lines.append("check.\(label ? name : "other")=\(check.status)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func checkTitle(_ check: VPDiagnosticCheck) -> String {
        if check.id.hasPrefix("provider.") {
            if let custom = check.details["name"], !custom.isEmpty { return custom }
            let driverID = check.details["driver"] ?? String(check.id.dropFirst("provider.".count))
            return VeilLabels.driver(driverID)
        }
        switch check.id {
        case "base.git": return String(localized: "diagnostics.check.git")
        case "base.shell_environment": return String(localized: "diagnostics.check.shell")
        case "base.disk": return String(localized: "diagnostics.check.disk")
        case "base.guardrails": return String(localized: "diagnostics.check.guardrails")
        case "base.xcode": return String(localized: "diagnostics.check.xcode")
        case "base.android_sdk": return String(localized: "diagnostics.check.android_sdk")
        case "base.browser_kernel": return String(localized: "diagnostics.check.browser_kernel")
        case "base.network": return String(localized: "diagnostics.check.network")
        case "base.permissions": return String(localized: "diagnostics.check.permissions")
        default: return check.id
        }
    }

    @ViewBuilder
    private func doctorFixButton(for check: VPDiagnosticCheck) -> some View {
        let copied = copiedCheckID == check.id
        switch check.id {
        case "base.git":
            Button(copied ? LocalizedStringKey("settings.copied") : LocalizedStringKey("diagnostics.fix.copy_install")) {
                copyCheckCommand("xcode-select --install", id: check.id)
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.shell_environment":
            Button("diagnostics.fix.retry") { Task { await runDoctor() } }
                .buttonStyle(SecondaryCapsuleStyle())
        case "base.disk":
            Button("diagnostics.fix.open_settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.Storage") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.guardrails":
            if let path = check.details["path"], !path.isEmpty {
                Button("diagnostics.fix.reveal") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        case "base.xcode":
            Button(copied ? LocalizedStringKey("settings.copied") : LocalizedStringKey("diagnostics.fix.copy_install")) {
                let cmd = check.details["path"] == nil ? "xcode-select --install" : "xcodebuild -downloadPlatform iOS"
                copyCheckCommand(cmd, id: check.id)
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.android_sdk":
            Button("diagnostics.fix.open_download") {
                if let url = URL(string: "https://developer.android.com/studio") { openURL(url) }
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.browser_kernel":
            Button(copied ? LocalizedStringKey("settings.copied") : LocalizedStringKey("diagnostics.fix.copy_build")) {
                copyCheckCommand("make browser", id: check.id)
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.network":
            Button("diagnostics.fix.open_network") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
        case "base.permissions":
            Button("diagnostics.fix.grant_permissions") {
                Task {
                    if host.notificationStatus == .notDetermined {
                        await host.notifier.requestAuthorization()
                    } else if host.notificationStatus == .denied,
                              let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                    if HostLauncher.status != .enabled {
                        _ = try? await HostLauncher.register()
                    }
                    await runDoctor()
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
        default:
            EmptyView()
        }
    }

    private func copyCheckCommand(_ command: String, id: String) {
        copyToPasteboard(command)
        copiedCheckID = id
        resetFlagAfterDelay {
            if copiedCheckID == id { copiedCheckID = nil }
        }
    }

    private func checkIcon(_ status: VPCheckStatus) -> String {
        switch status {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        default: "minus.circle"
        }
    }

    private func checkColor(_ status: VPCheckStatus) -> Color {
        switch status {
        case .ok: VeilTheme.added
        case .warning: VeilTheme.warning
        case .failed: VeilTheme.danger
        default: VeilTheme.tertiaryText
        }
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func refreshManifest() async {
        guard !refreshingManifest else { return }
        refreshingManifest = true
        defer { refreshingManifest = false }
        if let response: VPProviderManifestRefreshResponse = await host.call(.providerManifestRefresh, VPProviderManifestRefreshRequest()) {
            manifestStatus = response
        }
    }

    private func resetFlagAfterDelay(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            action()
        }
    }
}
