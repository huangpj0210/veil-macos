import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Fire an external event trigger (`webhook`, `pr`, `issue`, `ci`, `custom`) into a new thread,
/// copy the `veil trigger fire` CLI snippet, and manage the local 127.0.0.1 webhook receiver (MA-46).
struct TriggerSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss

    let initialProjectID: String?

    private enum TriggerKindOption: String, CaseIterable, Identifiable {
        case webhook
        case pr
        case issue
        case ci
        case custom

        var id: String { rawValue }

        var titleKey: LocalizedStringKey {
            switch self {
            case .webhook: "trigger.kind.webhook"
            case .pr: "trigger.kind.pr"
            case .issue: "trigger.kind.issue"
            case .ci: "trigger.kind.ci"
            case .custom: "trigger.kind.custom"
            }
        }
    }

    private enum CopiedTarget {
        case cli
        case url
        case token
        case curl
    }

    @State private var kind: TriggerKindOption = .webhook
    @State private var selectedProjectID: String
    @State private var title = ""
    @State private var sourceRef = ""
    @State private var bodyText = ""
    @State private var firing = false
    @State private var errorMessage: String?
    @State private var copiedTarget: CopiedTarget?

    @State private var webhookStatus: VPTriggerWebhookStatusResponse?
    @State private var updatingWebhook = false

    init(initialProjectID: String?) {
        self.initialProjectID = initialProjectID
        _selectedProjectID = State(initialValue: initialProjectID ?? "")
    }

    private var sortedProjects: [VPProject] {
        let projects = host.shell.projects
        return projects.values.sorted {
            $0.displayName(in: projects).localizedStandardCompare($1.displayName(in: projects)) == .orderedAscending
        }
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedBody: String {
        bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedSourceRef: String {
        sourceRef.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canFire: Bool {
        !firing && (!trimmedTitle.isEmpty || !trimmedBody.isEmpty)
    }

    private var cliSnippet: String {
        var parts = ["veil trigger fire", "--kind \(kind.rawValue)"]
        if !selectedProjectID.isEmpty {
            parts.append("--project \(selectedProjectID)")
        }
        parts.append("--payload -")
        return parts.joined(separator: " ")
    }

    private func curlSnippet(url: String, token: String) -> String {
        let projectQuery = selectedProjectID.isEmpty ? "" : "?project=\(selectedProjectID)"
        return "curl -sS -X POST '\(url)\(projectQuery)' -H 'Authorization: Bearer \(token)' -H 'Content-Type: application/json' -d '{\"title\":\"Build failed\",\"kind\":\"\(kind.rawValue)\"}'"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("trigger.sheet.title")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                Button("action.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("trigger.sheet.subtitle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)

                    if let errorMessage {
                        Text(verbatim: errorMessage)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.danger)
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("trigger.field.kind")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Picker("trigger.field.kind", selection: $kind) {
                                ForEach(TriggerKindOption.allCases) { option in
                                    Text(option.titleKey).tag(option)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("trigger.field.project")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Picker("trigger.field.project", selection: $selectedProjectID) {
                                Text("trigger.project.none").tag("")
                                ForEach(sortedProjects, id: \.id) { project in
                                    Text(verbatim: project.displayName(in: host.shell.projects)).tag(project.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("trigger.field.title")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                        TextField("trigger.field.title", text: $title)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("trigger.field.source_ref")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                        TextField("trigger.field.source_ref", text: $sourceRef)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("trigger.field.body")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                        TextEditor(text: $bodyText)
                            .font(.system(size: 12, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 96, maxHeight: 130)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(VeilTheme.border)
                            )
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("trigger.cli_section")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            Button(copiedTarget == .cli ? "settings.copied" : "trigger.copy_cli") {
                                copyString(cliSnippet, target: .cli)
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                        Text(verbatim: cliSnippet)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.primaryText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }

                    Divider().overlay(VeilTheme.separator)

                    webhookReceiverSection
                }
            }

            HStack {
                Spacer()
                Button("trigger.action.fire") {
                    Task { await fireTrigger() }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(!canFire)
                .accessibilityIdentifier("trigger.action.fire")
            }
        }
        .padding(20)
        .frame(width: 560, height: 640)
        .task {
            await loadWebhookStatus()
        }
    }

    @ViewBuilder
    private var webhookReceiverSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("trigger.webhook.section")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                if let status = webhookStatus {
                    Text(status.running ? "trigger.webhook.running" : "trigger.webhook.stopped")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(status.running ? VeilTheme.added : VeilTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            (status.running ? VeilTheme.added : VeilTheme.secondaryText).opacity(0.12),
                            in: Capsule()
                        )
                }
            }

            Toggle("trigger.webhook.enable", isOn: Binding(
                get: { webhookStatus?.enabled ?? false },
                set: { nextEnabled in
                    Task { await configureWebhook(enabled: nextEnabled, rotateToken: false) }
                }
            ))
            .disabled(updatingWebhook || host.connection != .connected)

            if let status = webhookStatus {
                if !status.lastError.isEmpty {
                    Text(verbatim: status.lastError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.danger)
                }

                if status.running, !status.url.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("trigger.webhook.url")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            Button(copiedTarget == .url ? "settings.copied" : "trigger.webhook.copy_url") {
                                copyString(status.url, target: .url)
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                            Button(copiedTarget == .curl ? "settings.copied" : "trigger.webhook.copy_curl") {
                                copyString(curlSnippet(url: status.url, token: status.token), target: .curl)
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                        }
                        Text(verbatim: status.url)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                if !status.token.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("trigger.webhook.token")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            Button(copiedTarget == .token ? "settings.copied" : "trigger.webhook.copy_token") {
                                copyString(status.token, target: .token)
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                            Button("trigger.webhook.rotate") {
                                Task { await configureWebhook(enabled: nil, rotateToken: true) }
                            }
                            .buttonStyle(SecondaryCapsuleStyle())
                            .disabled(updatingWebhook)
                        }
                        Text(verbatim: status.token)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
    }

    private func copyString(_ value: String, target: CopiedTarget) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedTarget = target
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedTarget == target {
                copiedTarget = nil
            }
        }
    }

    private func loadWebhookStatus() async {
        if let response: VPTriggerWebhookStatusResponse = await host.call(.triggerWebhookStatus, VPEmpty()) {
            webhookStatus = response
        }
    }

    private func configureWebhook(enabled: Bool?, rotateToken: Bool) async {
        updatingWebhook = true
        errorMessage = nil
        defer { updatingWebhook = false }
        do {
            let response: VPTriggerWebhookStatusResponse = try await host.request(
                .triggerWebhookConfigure,
                VPTriggerWebhookConfigureRequest.with {
                    if let enabled {
                        $0.enabled = enabled
                    }
                    if !selectedProjectID.isEmpty {
                        $0.defaultProjectID = selectedProjectID
                    }
                    $0.rotateToken = rotateToken
                }
            )
            webhookStatus = response
        } catch let error as VPRemoteError {
            errorMessage = ErrorText.describe(error.error)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func fireTrigger() async {
        firing = true
        errorMessage = nil
        defer { firing = false }
        do {
            let response: VPTriggerEventResponse = try await host.request(
                .triggerFire,
                VPTriggerEventRequest.with {
                    $0.kind = kind.rawValue
                    $0.projectID = selectedProjectID
                    $0.title = trimmedTitle
                    $0.body = trimmedBody
                    $0.sourceRef = trimmedSourceRef
                }
            )
            if !response.threadID.isEmpty {
                window.go(.thread(response.threadID))
            }
            dismiss()
        } catch let error as VPRemoteError {
            errorMessage = ErrorText.describe(error.error)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
