import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// ONB-04, PRV-10: Configures or clears an API key for one isolated agent instance.
struct APIKeySheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    @State private var apiKey = ""
    @State private var saving = false
    @State private var errorText: String?

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var envLabel: String { live.capabilities.apiKeyEnvVar }
    private var trimmed: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("agents.apikey.sheet.title").font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            APIKeyFormFields(
                envLabel: envLabel,
                apiKey: $apiKey,
                errorText: errorText,
                onSubmit: save
            )

            HStack {
                if live.authMode == .apiKey {
                    Button("agents.apikey.remove", role: .destructive) { remove() }
                        .disabled(saving || host.connection != .connected)
                }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("agents.apikey.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || trimmed.isEmpty || host.connection != .connected)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func save() {
        guard !saving, !trimmed.isEmpty else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.setProviderAPIKey(instance: live.id, apiKey: trimmed)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }

    private func remove() {
        guard !saving else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.removeProviderAPIKey(instance: live.id)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

struct APIKeyFormFields: View {
    let envLabel: String
    @Binding var apiKey: String
    let errorText: String?
    let onSubmit: () -> Void

    var body: some View {
        if !envLabel.isEmpty {
            LabeledContent("agents.apikey.env_label") {
                Text(verbatim: envLabel)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
            }
        }

        SecureField(String(localized: "agents.apikey.placeholder"), text: $apiKey)
            .textFieldStyle(.roundedBorder)
            .onSubmit { onSubmit() }

        Label("agents.apikey.security_note", systemImage: "lock.shield")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if let errorText {
            Text(verbatim: errorText)
                .font(.callout)
                .foregroundStyle(VeilTheme.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
