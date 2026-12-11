import AppKit
import ServiceManagement
import SwiftUI
import VeilProtocol
import VeilUI

/// Host daemon status, login-item registration (HOST-01), and sanitized diagnostics (OPS-02).
struct SettingsHostSection: View {
    @Environment(HostStore.self) private var host
    @State private var loginError = false
    @State private var registeringLoginItem = false
    @State private var copiedSocket = false
    @State private var copiedDoctor = false
    @State private var copiedSummary = false
    @State private var runningDoctor = false
    @State private var doctorChecks: [VPDiagnosticCheck]?
    @State private var doctorError: VPVeilError?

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
                                        .lineLimit(1)
                                        .truncationMode(.tail)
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
        doctorError = nil
        do {
            let response: VPDoctorRunResponse = try await host.request(.doctorRun, VPEmpty())
            doctorChecks = response.checks
        } catch let error as VPRemoteError {
            doctorError = error.error
        } catch {
            doctorError = VPVeilError(code: VPErrorCode.connectionClosed)
        }
        runningDoctor = false
    }

    private func buildSanitizedSummary() -> String {
        var lines = [
            "host_connection=\(host.connection)",
            "host_name=\(host.hostName.isEmpty ? "unknown" : host.hostName)",
            "host_version=\(host.hostVersion.isEmpty ? "unknown" : host.hostVersion)",
            "socket_path=\(host.socketPath)",
        ]
        if let doctorChecks {
            for check in doctorChecks {
                lines.append("check.\(check.id)=\(check.status)")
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
        default: return check.id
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

    private func resetFlagAfterDelay(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            action()
        }
    }
}
