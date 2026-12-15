import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// PRV-11: Configures cloud provider authentication (AWS Bedrock, Google Vertex AI, Azure)
/// for a single isolated agent instance without leaking secrets into Veil logs or database.
struct CloudAuthSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance

    @State private var cloudProvider = ""
    @State private var region = ""
    @State private var projectID = ""
    @State private var awsProfile = ""
    @State private var endpoint = ""
    @State private var secret = ""
    @State private var saving = false
    @State private var errorText: String?

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var supportedProviders: [String] { live.capabilities.cloudProviders }
    private var selectedProvider: String {
        if !cloudProvider.isEmpty && supportedProviders.contains(cloudProvider) {
            return cloudProvider
        }
        if !live.cloudProvider.isEmpty && supportedProviders.contains(live.cloudProvider) {
            return live.cloudProvider
        }
        return supportedProviders.first ?? ""
    }

    private var canSave: Bool {
        guard !selectedProvider.isEmpty else { return false }
        if selectedProvider == "azure" {
            return !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AgentTile(live.driver, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("agents.cloud.sheet.title").font(.title3.weight(.semibold))
                    Text(verbatim: VeilLabels.instance(live))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if supportedProviders.count > 1 {
                Picker("agents.cloud.provider", selection: $cloudProvider) {
                    ForEach(supportedProviders, id: \.self) { id in
                        Text(label(for: id)).tag(id)
                    }
                }
                .pickerStyle(.segmented)
            } else if let sole = supportedProviders.first {
                LabeledContent("agents.cloud.provider") {
                    Text(label(for: sole)).font(.system(size: 13, weight: .medium))
                }
            }

            Form {
                switch selectedProvider {
                case "bedrock":
                    TextField("agents.cloud.region", text: $region, prompt: Text("agents.cloud.region.bedrock_placeholder"))
                    TextField("agents.cloud.aws_profile", text: $awsProfile, prompt: Text("agents.cloud.aws_profile.placeholder"))
                    Text("agents.cloud.bedrock.note")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                case "vertex":
                    TextField("agents.cloud.region", text: $region, prompt: Text("agents.cloud.region.vertex_placeholder"))
                    TextField("agents.cloud.project_id", text: $projectID)
                    Text("agents.cloud.vertex.note")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                case "azure":
                    TextField("agents.cloud.endpoint", text: $endpoint, prompt: Text("agents.cloud.endpoint.placeholder"))
                    SecureField(String(localized: "agents.cloud.secret"), text: $secret)
                    Text("agents.cloud.azure.note")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                default:
                    EmptyView()
                }
            }

            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if live.authMode == .cloudProvider {
                    Button("agents.cloud.remove", role: .destructive) { remove() }
                        .disabled(saving || host.connection != .connected)
                }
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("agents.cloud.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || !canSave || host.connection != .connected)
            }
        }
        .padding(22)
        .frame(width: 470)
        .onAppear {
            if cloudProvider.isEmpty {
                cloudProvider = selectedProvider
            }
        }
    }

    private func label(for id: String) -> LocalizedStringKey {
        switch id {
        case "bedrock": "agents.cloud.provider.bedrock"
        case "vertex": "agents.cloud.provider.vertex"
        case "azure": "agents.cloud.provider.azure"
        default: "agents.cloud.provider.custom"
        }
    }

    private func save() {
        guard !saving, canSave else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.setProviderCloudConfig(
                    instance: live.id,
                    cloudProvider: selectedProvider,
                    region: region,
                    projectID: projectID,
                    awsProfile: awsProfile,
                    endpoint: endpoint,
                    secret: secret
                )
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
                _ = try await host.removeProviderCloudConfig(instance: live.id)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
