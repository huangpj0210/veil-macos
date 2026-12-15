import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// First-time setup lives in the detail pane. Editing a saved service uses the
/// same controls in a sheet, without exposing previously stored secret values.
struct MCPIntegrationSetup: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss

    let onSaved: (String) -> Void
    @State private var draft: MCPIntegrationDraft
    @State private var problem: String?
    @State private var revision: UInt64?

    init(entry: VPMcpCatalogEntry, existing: VPMcpServer?, onSaved: @escaping (String) -> Void) {
        self.onSaved = onSaved
        _draft = State(initialValue: MCPIntegrationDraft(entry: entry, existing: existing))
    }

    private var entry: VPMcpCatalogEntry { draft.entry }
    private var editing: Bool { draft.existing != nil }
    private var library: AgentLibraryModel { host.agentLibrary }

    private var nameInUse: Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return library.catalog.servers.contains { $0.id != draft.existing?.id && $0.name.lowercased() == name }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                settings
                if !editing, !entry.expectedTools.isEmpty, draft.options["mode"] != "desktop" {
                    expectedTools
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .frame(width: editing ? 570 : nil, height: editing ? 510 : nil)
        .onAppear { revision = library.catalog.revision }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            MCPIcon(artwork: VPMcpServer.integrationArtwork(entry.compatID), size: 44)
            VStack(alignment: .leading, spacing: 5) {
                FlowWrap(spacing: 7) {
                    Text(entry.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if !editing {
                        mcpBadge("mcp.status.pending", tint: VeilTheme.secondaryText)
                    }
                    mcpBadge("mcp.catalog.zero_node", tint: VeilTheme.added)
                }
                Text(entry.summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(editing ? "mcp.catalog.setup.edit_title" : "mcp.catalog.setup.add_title")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Toggle(isOn: $draft.enabled) {
                    Text(editing ? "library.enabled" : "mcp.catalog.enable_on_save")
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
            Divider()
            LabeledContent("library.name") {
                TextField(String(localized: "library.name"), text: $draft.name)
                    .font(.system(size: 12.5, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 320)
            }
            if nameInUse {
                Text("mcp.catalog.name_in_use")
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
            }
            ForEach(draft.visibleFields, id: \.key) { field in
                fieldRow(field)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(hintKey)
                if draft.visibleFields.contains(where: \.isSecret) {
                    Label("mcp.catalog.keychain", systemImage: "lock")
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)

            Divider()
            if let problem {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Text("library.scope")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if editing {
                    Button("setup.confirm.cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                Button("mcp.catalog.save_and_test") { save() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(editing ? .defaultAction : nil)
                    .fixedSize()
                    .disabled(host.connection != .connected || library.saving || nameInUse || draft.request() == nil)
            }
        }
        .font(.system(size: 12.5))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func option(_ field: VPMcpCatalogField) -> Binding<String> {
        Binding(get: { draft.options[field.key] ?? field.defaultValue }, set: { draft.options[field.key] = $0 })
    }

    @ViewBuilder
    private func fieldRow(_ field: VPMcpCatalogField) -> some View {
        if !field.choices.isEmpty {
            LabeledContent(fieldLabelKey(field.key)) {
                Picker(fieldLabelKey(field.key), selection: option(field)) {
                    ForEach(field.choices, id: \.self) { choice in
                        Text(choiceLabelKey(fieldKey: field.key, choice: choice)).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
            }
        } else if field.isSecret {
            let wasSaved = draft.keepsSavedKey(field.key)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(fieldLabelKey(field.key))
                        .fontWeight(.medium)
                    Text(verbatim: field.key)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    let placeholder = field.required ? String(localized: "mcp.catalog.secret_required") : String(localized: "mcp.catalog.secret_optional")
                    SecureField(
                        wasSaved ? String(localized: "library.saved") : placeholder,
                        text: Binding(get: { draft.secrets[field.key] ?? "" }, set: { draft.secrets[field.key] = $0 })
                    )
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(Text(fieldLabelKey(field.key)))
                    if wasSaved && !field.required {
                        Button("mcp.catalog.clear_secret") {
                            draft.clearedKeys.insert(field.key)
                            draft.secrets[field.key] = ""
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .controlSize(.small)
                    }
                }
            }
        } else {
            LabeledContent(fieldLabelKey(field.key)) {
                TextField(
                    fieldLabelKey(field.key),
                    text: option(field),
                    prompt: Text(verbatim: field.defaultValue)
                )
                .font(.system(size: 12.5, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
            }
        }
    }

    private var expectedTools: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("mcp.catalog.expected_tools")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
            FlowWrap(spacing: 6) {
                ForEach(entry.expectedTools, id: \.self) { tool in
                    Text(verbatim: tool)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
    }

    private func save() {
        guard let request = draft.request(), !nameInUse, host.connection == .connected else { return }
        guard revision == library.catalog.revision else {
            problem = VeilLabels.error(VPVeilError(code: VPErrorCode.libraryConflict))
            return
        }
        Task {
            guard await library.save(host, .mcpPut, request) else {
                problem = library.error
                return
            }
            draft.secrets.removeAll()
            if editing { dismiss() }
            if let saved = library.catalog.servers.first(where: {
                $0.compatID == request.server.compatID && $0.name == request.server.name
            }) {
                onSaved(saved.id)
            }
        }
    }

    private var hintKey: LocalizedStringKey {
        if entry.compatID == "figma" {
            return draft.options["mode"] == "desktop" ? "mcp.catalog.figma.desktop_hint" : "mcp.catalog.figma.api_hint"
        }
        if entry.compatID == "context7" { return "mcp.catalog.context7.hint" }
        return "library.secrets"
    }

    private func fieldLabelKey(_ key: String) -> LocalizedStringKey {
        switch key {
        case "mode": "mcp.catalog.field.mode"
        case "CONTEXT7_API_KEY": "mcp.catalog.field.context7_key"
        case "FIGMA_API_KEY": "mcp.catalog.field.figma_key"
        case "endpoint": "mcp.catalog.field.figma_endpoint"
        default: "library.field"
        }
    }

    private func choiceLabelKey(fieldKey: String, choice: String) -> LocalizedStringKey {
        if fieldKey == "mode" {
            return choice == "desktop" ? "mcp.catalog.figma.mode.desktop" : "mcp.catalog.figma.mode.api"
        }
        return "library.field"
    }
}
