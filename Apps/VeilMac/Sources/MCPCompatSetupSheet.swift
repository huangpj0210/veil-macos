import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Structured setup sheet for Veil's built-in zero-Node/npm compatibility MCP services.
struct MCPCompatSetupSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss

    let entry: VPMcpCatalogEntry
    let existing: VPMcpServer?
    var onSaved: ((String?) -> Void)? = nil

    @State private var name: String
    @State private var enabled: Bool
    @State private var options: [String: String]
    @State private var secretInputs: [String: String]
    @State private var clearSavedSecrets: Set<String> = []
    @State private var problem: String?
    @State private var revision: UInt64?

    init(entry: VPMcpCatalogEntry, existing: VPMcpServer?, onSaved: ((String?) -> Void)? = nil) {
        self.entry = entry
        self.existing = existing
        self.onSaved = onSaved
        _name = State(initialValue: existing?.name ?? entry.defaultName)
        _enabled = State(initialValue: existing?.enabled ?? true)

        var initialOptions: [String: String] = [:]
        var initialSecrets: [String: String] = [:]
        for field in entry.fields where !field.isSecret {
            initialOptions[field.key] = existing?.compatOptions[field.key] ?? field.defaultValue
        }
        for field in entry.fields where field.isSecret {
            initialSecrets[field.key] = ""
        }
        _options = State(initialValue: initialOptions)
        _secretInputs = State(initialValue: initialSecrets)
    }

    private var visibleFields: [VPMcpCatalogField] {
        entry.fields.filter { field in
            guard !field.visibleWhenKey.isEmpty else { return true }
            return (options[field.visibleWhenKey] ?? "") == field.visibleWhenValue
        }
    }

    private var canSave: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !host.agentLibrary.saving else { return false }
        for field in visibleFields where field.required {
            if field.isSecret {
                let typed = (secretInputs[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let hasSaved = (existing?.secretKeys.contains(field.key) == true) && !clearSavedSecrets.contains(field.key)
                if typed.isEmpty && !hasSaved { return false }
            } else if field.choices.isEmpty {
                let typed = (options[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if typed.isEmpty { return false }
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(LocalizedStringKey(existing == nil ? "mcp.catalog.setup.add_title" : "mcp.catalog.setup.edit_title"))
                    .font(.title2.weight(.semibold))
                mcpBadge("mcp.catalog.zero_node", tint: VeilTheme.added)
                Spacer()
            }

            Text(summaryKey)
                .font(.callout)
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Section {
                    TextField(String(localized: "library.name"), text: $name)
                        .font(.system(.body, design: .monospaced))
                    ForEach(visibleFields, id: \.key) { field in
                        fieldRow(field)
                    }
                } header: {
                    Text(titleKey)
                } footer: {
                    Text(hintKey)
                }

                Section {
                    Toggle("library.enabled", isOn: $enabled)
                } footer: {
                    Text("library.scope")
                }
            }
            .formStyle(.grouped)

            if let problem {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("setup.confirm.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("mcp.catalog.save_and_test") { save() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 560, height: 470)
        .onAppear { revision = host.agentLibrary.catalog.revision }
    }

    @ViewBuilder
    private func fieldRow(_ field: VPMcpCatalogField) -> some View {
        if !field.choices.isEmpty {
            Picker(fieldLabelKey(field.key), selection: Binding(
                get: { options[field.key] ?? field.defaultValue },
                set: { options[field.key] = $0 }
            )) {
                ForEach(field.choices, id: \.self) { choice in
                    Text(choiceLabelKey(fieldKey: field.key, choice: choice)).tag(choice)
                }
            }
            .pickerStyle(.segmented)
        } else if field.isSecret {
            let wasSaved = existing?.secretKeys.contains(field.key) == true && !clearSavedSecrets.contains(field.key)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    SecureField(
                        wasSaved ? String(localized: "library.saved") : fieldPlaceholderKey(field),
                        text: Binding(
                            get: { secretInputs[field.key] ?? "" },
                            set: {
                                secretInputs[field.key] = $0
                                if !$0.isEmpty { clearSavedSecrets.remove(field.key) }
                            }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    if wasSaved && !field.required {
                        Button("mcp.catalog.clear_secret") {
                            clearSavedSecrets.insert(field.key)
                            secretInputs[field.key] = ""
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .controlSize(.small)
                    }
                }
                Text(fieldLabelKey(field.key))
                    .font(.caption)
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        } else {
            TextField(
                fieldLabelKey(field.key),
                text: Binding(
                    get: { options[field.key] ?? field.defaultValue },
                    set: { options[field.key] = $0 }
                ),
                prompt: Text(verbatim: field.defaultValue)
            )
            .font(.system(.body, design: .monospaced))
        }
    }

    private func save() {
        guard revision == host.agentLibrary.catalog.revision else {
            problem = VeilLabels.error(VPVeilError(code: VPErrorCode.libraryConflict))
            return
        }
        var item = existing ?? VPMcpServer()
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.enabled = enabled
        item.command = ""
        item.arguments = []
        item.url = ""
        item.compatID = entry.compatID

        var finalOptions: [String: String] = [:]
        var finalSecretKeys: [String] = []
        var submittedSecrets: [String: String] = [:]

        for field in visibleFields {
            if field.isSecret {
                let typed = (secretInputs[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let keepSaved = (existing?.secretKeys.contains(field.key) == true)
                    && !clearSavedSecrets.contains(field.key)
                    && existing?.compatOptions == buildPlainOptions()
                if !typed.isEmpty {
                    finalSecretKeys.append(field.key)
                    submittedSecrets[field.key] = typed
                } else if keepSaved {
                    finalSecretKeys.append(field.key)
                }
            } else {
                let raw = (options[field.key] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    finalOptions[field.key] = raw
                }
            }
        }

        item.compatOptions = finalOptions
        item.secretKeys = finalSecretKeys.sorted()

        let existingIDs = Set(host.agentLibrary.catalog.servers.map(\.id))
        let request = VPLibraryRequest.with {
            $0.id = item.id
            $0.server = item
            $0.secrets = submittedSecrets
        }
        Task {
            if await host.agentLibrary.save(host, .mcpPut, request) {
                let savedID = item.id.isEmpty
                    ? host.agentLibrary.catalog.servers.first(where: { !existingIDs.contains($0.id) })?.id
                    : item.id
                dismiss()
                onSaved?(savedID)
            } else {
                problem = host.agentLibrary.error
            }
        }
    }

    private func buildPlainOptions() -> [String: String] {
        var result: [String: String] = [:]
        for field in visibleFields where !field.isSecret {
            let raw = (options[field.key] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { result[field.key] = raw }
        }
        return result
    }

    private var titleKey: LocalizedStringKey {
        switch entry.compatID {
        case "context7": "mcp.catalog.context7.title"
        case "figma": "mcp.catalog.figma.title"
        default: "mcp.catalog.unknown.title"
        }
    }

    private var summaryKey: LocalizedStringKey {
        switch entry.compatID {
        case "context7": "mcp.catalog.context7.summary"
        case "figma": "mcp.catalog.figma.summary"
        default: "mcp.catalog.unknown.summary"
        }
    }

    private var hintKey: LocalizedStringKey {
        if entry.compatID == "figma" {
            return (options["mode"] ?? "api") == "desktop"
                ? "mcp.catalog.figma.desktop_hint"
                : "mcp.catalog.figma.api_hint"
        }
        if entry.compatID == "context7" {
            return "mcp.catalog.context7.hint"
        }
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

    private func fieldPlaceholderKey(_ field: VPMcpCatalogField) -> String {
        field.required ? String(localized: "mcp.catalog.secret_required") : String(localized: "mcp.catalog.secret_optional")
    }

    private func choiceLabelKey(fieldKey: String, choice: String) -> LocalizedStringKey {
        if fieldKey == "mode" {
            return choice == "desktop" ? "mcp.catalog.figma.mode.desktop" : "mcp.catalog.figma.mode.api"
        }
        return "library.field"
    }
}
