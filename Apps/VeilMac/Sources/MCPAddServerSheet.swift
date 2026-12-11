import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private enum MCPAddTab: String, CaseIterable, Identifiable {
    case recommended, json, manual

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .recommended: "mcp.add.tab.recommended"
        case .json: "mcp.add.tab.json"
        case .manual: "mcp.add.tab.manual"
        }
    }
}

/// Unified 3-tab modal for adding external MCP servers: Zero-Node recommended catalog,
/// batch JSON import, or manual STDIO/HTTP configuration.
struct MCPAddServerSheet: View {
    private struct ArgRow: Identifiable {
        let id = UUID()
        var value = ""
    }

    private struct SecretFieldRow: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""
    }

    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let onAdded: (String?) -> Void

    @State private var activeTab: MCPAddTab = .recommended

    // Tab 1 — Recommended Compat Catalog
    @State private var selectedCompatID = ""
    @State private var compatName = ""
    @State private var compatOptions: [String: String] = [:]
    @State private var compatSecrets: [String: String] = [:]

    // Tab 2 — JSON Batch Import
    @State private var jsonText = ""
    @State private var excludedJSONIndices: Set<Int> = []

    // Tab 3 — Manual STDIO / HTTP Config
    @State private var manualName = ""
    @State private var manualRemote = false
    @State private var manualURL = ""
    @State private var manualCommand = ""
    @State private var manualArgs: [ArgRow] = [ArgRow()]
    @State private var manualSecrets: [SecretFieldRow] = []
    @State private var manualEnabled = true

    @State private var problem: String?
    @State private var revision: UInt64?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var compatEntries: [VPMcpCatalogEntry] { library.catalog.mcpCatalog }

    private var selectedCompatEntry: VPMcpCatalogEntry? {
        compatEntries.first { $0.compatID == selectedCompatID } ?? compatEntries.first
    }

    private var parsedJSONResult: Result<[MCPImport], Error>? {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Result { try MCPImport.parse(trimmed) }
    }

    private var parsedJSONItems: [MCPImport] {
        guard case let .success(items) = parsedJSONResult else { return [] }
        return items
    }

    private var selectedJSONItems: [MCPImport] {
        parsedJSONItems.enumerated().compactMap { idx, item in
            excludedJSONIndices.contains(idx) ? nil : item
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 22)
                .padding(.top, 20)
                .padding(.bottom, 12)
            tabBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch activeTab {
                    case .recommended:
                        recommendedBody
                    case .json:
                        jsonBody
                    case .manual:
                        manualBody
                    }
                    if let problem {
                        Text(verbatim: problem)
                            .font(.callout)
                            .foregroundStyle(VeilTheme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }

            Divider()
            footer
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
        }
        .frame(width: 640, height: 580)
        .onAppear {
            revision = library.catalog.revision
            if compatEntries.isEmpty {
                activeTab = .json
            } else if let first = compatEntries.first {
                loadCompatDefaults(first)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("mcp.add.sheet_title")
                .font(.title2.weight(.semibold))
            Text("mcp.add.sheet_subtitle")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(MCPAddTab.allCases) { tab in
                if tab == .recommended && compatEntries.isEmpty { EmptyView() }
                else {
                    let selected = activeTab == tab
                    Button {
                        activeTab = tab
                        problem = nil
                    } label: {
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .overlay(alignment: .bottom) {
                                if selected {
                                    Rectangle().fill(VeilTheme.accent).frame(height: 2)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
    }

    // MARK: Tab 1 — Recommended Zero-Node Catalog

    @ViewBuilder private var recommendedBody: some View {
        if let entry = selectedCompatEntry {
            let existing = library.catalog.servers.first { $0.compatID == entry.compatID }
            VStack(alignment: .leading, spacing: 14) {
                Picker("", selection: Binding(
                    get: { entry.compatID },
                    set: { id in
                        if let next = compatEntries.first(where: { $0.compatID == id }) {
                            loadCompatDefaults(next)
                        }
                    }
                )) {
                    ForEach(compatEntries, id: \.compatID) { item in
                        Text(compatTitleKey(item.compatID)).tag(item.compatID)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(compatTitleKey(entry.compatID))
                            .font(.system(size: 14, weight: .semibold))
                        mcpBadge("mcp.catalog.zero_node", tint: VeilTheme.added)
                        if existing != nil {
                            mcpBadge("mcp.catalog.added_badge", tint: VeilTheme.accent)
                        }
                    }
                    Text(compatSummaryKey(entry.compatID))
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if !entry.expectedTools.isEmpty {
                        FlowWrap(spacing: 6) {
                            ForEach(entry.expectedTools, id: \.self) { tool in
                                Text(verbatim: tool)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                            }
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))

                VStack(alignment: .leading, spacing: 10) {
                    TextField(String(localized: "library.name"), text: $compatName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    ForEach(visibleCompatFields(entry), id: \.key) { field in
                        compatFieldRow(field, existing: existing)
                    }

                    Text(compatHintKey(entry))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    @ViewBuilder
    private func compatFieldRow(_ field: VPMcpCatalogField, existing: VPMcpServer?) -> some View {
        if !field.choices.isEmpty {
            Picker(compatFieldLabel(field.key), selection: Binding(
                get: { compatOptions[field.key] ?? field.defaultValue },
                set: { compatOptions[field.key] = $0 }
            )) {
                ForEach(field.choices, id: \.self) { choice in
                    Text(compatChoiceLabel(fieldKey: field.key, choice: choice)).tag(choice)
                }
            }
            .pickerStyle(.segmented)
        } else if field.isSecret {
            let wasSaved = existing?.secretKeys.contains(field.key) == true
            VStack(alignment: .leading, spacing: 4) {
                Text(compatFieldLabel(field.key))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                SecureField(
                    wasSaved ? String(localized: "library.saved") : (field.required ? String(localized: "mcp.catalog.secret_required") : String(localized: "mcp.catalog.secret_optional")),
                    text: Binding(
                        get: { compatSecrets[field.key] ?? "" },
                        set: { compatSecrets[field.key] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(compatFieldLabel(field.key))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField(
                    compatFieldLabel(field.key),
                    text: Binding(
                        get: { compatOptions[field.key] ?? field.defaultValue },
                        set: { compatOptions[field.key] = $0 }
                    ),
                    prompt: Text(verbatim: field.defaultValue)
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            }
        }
    }

    // MARK: Tab 2 — Batch JSON Import

    private var jsonBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("mcp.import.hint")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("mcp.import.paste_clipboard") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        jsonText = text
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }

            TextEditor(text: $jsonText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 150, maxHeight: 190)
                .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
                .onChange(of: jsonText) {
                    excludedJSONIndices.removeAll()
                    problem = nil
                }

            if case .failure = parsedJSONResult {
                Text("library.invalid.json")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.danger)
            } else if !parsedJSONItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("mcp.import.preview \(parsedJSONItems.count)")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Text("mcp.import.selected \(selectedJSONItems.count)")
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(parsedJSONItems.enumerated()), id: \.offset) { idx, item in
                            if idx > 0 { Divider() }
                            jsonPreviewRow(idx: idx, item: item)
                        }
                    }
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
    }

    private func jsonPreviewRow(idx: Int, item: MCPImport) -> some View {
        let server = item.server
        let checked = !excludedJSONIndices.contains(idx)
        return Toggle(isOn: Binding(
            get: { checked },
            set: { value in
                if value { excludedJSONIndices.remove(idx) }
                else { excludedJSONIndices.insert(idx) }
            }
        )) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: server.name)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(server.isRemote ? "mcp.transport.http_tag" : "mcp.transport.stdio_tag")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    if !server.secretKeys.isEmpty {
                        mcpBadge("mcp.import.secrets \(server.secretKeys.count)", tint: VeilTheme.added)
                    }
                }
                Text(verbatim: server.fullEndpoint)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Tab 3 — Manual STDIO / HTTP Config

    private var manualBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                TextField(String(localized: "library.name"), text: $manualName)
                    .textFieldStyle(.roundedBorder)

                Picker("library.transport", selection: $manualRemote) {
                    Text("library.stdio").tag(false)
                    Text("library.http").tag(true)
                }
                .pickerStyle(.segmented)

                if manualRemote {
                    TextField(String(localized: "library.url"), text: $manualURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                } else {
                    TextField(String(localized: "library.command"), text: $manualCommand)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("mcp.editor.args")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            Spacer()
                            Button {
                                manualArgs.append(ArgRow())
                            } label: {
                                Label("mcp.editor.add_arg", systemImage: "plus")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                        ForEach($manualArgs) { $row in
                            HStack(spacing: 6) {
                                TextField(String(localized: "mcp.editor.arg_placeholder"), text: $row.value)
                                    .font(.system(.body, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                Button {
                                    if manualArgs.count > 1 {
                                        manualArgs.removeAll { $0.id == row.id }
                                    } else {
                                        row.value = ""
                                    }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(Text("library.remove"))
                            }
                        }
                    }
                }
            }
            .padding(14)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(LocalizedStringKey(manualRemote ? "library.headers" : "library.env"))
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button {
                        manualSecrets.append(SecretFieldRow())
                    } label: {
                        Label(LocalizedStringKey(manualRemote ? "library.add.header" : "library.add.env"), systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }

                ForEach($manualSecrets) { $field in
                    HStack(spacing: 8) {
                        TextField(String(localized: "library.field"), text: $field.key)
                            .frame(maxWidth: 180)
                        SecureField(String(localized: "library.value"), text: $field.value)
                        Button {
                            manualSecrets.removeAll { $0.id == field.id }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("library.remove"))
                    }
                    .textFieldStyle(.roundedBorder)
                }

                Text("library.secrets")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))

            Toggle("library.enabled", isOn: $manualEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .padding(.horizontal, 4)
        }
    }

    // MARK: Footer & Actions

    private var footer: some View {
        HStack {
            Spacer()
            Button("setup.confirm.cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            switch activeTab {
            case .recommended:
                Button("mcp.catalog.save_and_test") { saveCompat() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSaveCompat)
            case .json:
                Button("mcp.import.confirm \(selectedJSONItems.count)") { commitJSONImport() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedJSONItems.isEmpty || library.saving || host.connection != .connected)
            case .manual:
                Button("library.save") { saveManual() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(manualName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (manualRemote ? manualURL.isEmpty : manualCommand.isEmpty) || library.saving)
            }
        }
    }

    private var canSaveCompat: Bool {
        guard let entry = selectedCompatEntry, !library.saving else { return false }
        let trimmed = compatName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let existing = library.catalog.servers.first { $0.compatID == entry.compatID }
        for field in visibleCompatFields(entry) where field.required {
            if field.isSecret {
                let typed = (compatSecrets[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let hasSaved = existing?.secretKeys.contains(field.key) == true
                if typed.isEmpty && !hasSaved { return false }
            } else if field.choices.isEmpty {
                let typed = (compatOptions[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if typed.isEmpty { return false }
            }
        }
        return true
    }

    private func loadCompatDefaults(_ entry: VPMcpCatalogEntry) {
        selectedCompatID = entry.compatID
        let existing = library.catalog.servers.first { $0.compatID == entry.compatID }
        compatName = existing?.name ?? entry.defaultName
        var opts: [String: String] = [:]
        var secs: [String: String] = [:]
        for field in entry.fields where !field.isSecret {
            opts[field.key] = existing?.compatOptions[field.key] ?? field.defaultValue
        }
        for field in entry.fields where field.isSecret {
            secs[field.key] = ""
        }
        compatOptions = opts
        compatSecrets = secs
        problem = nil
    }

    private func visibleCompatFields(_ entry: VPMcpCatalogEntry) -> [VPMcpCatalogField] {
        entry.fields.filter { field in
            guard !field.visibleWhenKey.isEmpty else { return true }
            return (compatOptions[field.visibleWhenKey] ?? "") == field.visibleWhenValue
        }
    }

    private func saveCompat() {
        guard let entry = selectedCompatEntry else { return }
        guard revision == library.catalog.revision else {
            problem = VeilLabels.error(VPVeilError(code: VPErrorCode.libraryConflict))
            return
        }
        let existing = library.catalog.servers.first { $0.compatID == entry.compatID }
        var item = existing ?? VPMcpServer()
        item.name = compatName.trimmingCharacters(in: .whitespacesAndNewlines)
        item.enabled = true
        item.command = ""
        item.arguments = []
        item.url = ""
        item.compatID = entry.compatID

        var finalOptions: [String: String] = [:]
        var finalSecretKeys: [String] = []
        var submittedSecrets: [String: String] = [:]
        let plainOpts = visibleCompatFields(entry).reduce(into: [String: String]()) { out, field in
            guard !field.isSecret else { return }
            let raw = (compatOptions[field.key] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { out[field.key] = raw }
        }
        for field in visibleCompatFields(entry) {
            if field.isSecret {
                let typed = (compatSecrets[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let keepSaved = (existing?.secretKeys.contains(field.key) == true) && existing?.compatOptions == plainOpts
                if !typed.isEmpty {
                    finalSecretKeys.append(field.key)
                    submittedSecrets[field.key] = typed
                } else if keepSaved {
                    finalSecretKeys.append(field.key)
                }
            } else {
                let raw = (compatOptions[field.key] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { finalOptions[field.key] = raw }
            }
        }
        item.compatOptions = finalOptions
        item.secretKeys = finalSecretKeys.sorted()

        let existingIDs = Set(library.catalog.servers.map(\.id))
        let request = VPLibraryRequest.with {
            $0.id = item.id
            $0.server = item
            $0.secrets = submittedSecrets
        }
        Task {
            if await library.save(host, .mcpPut, request) {
                let savedID = item.id.isEmpty
                    ? library.catalog.servers.first(where: { !existingIDs.contains($0.id) })?.id
                    : item.id
                dismiss()
                onAdded(savedID)
                if let savedID { await library.test(host, id: savedID) }
            } else {
                problem = library.error
            }
        }
    }

    private func commitJSONImport() {
        let chosen = selectedJSONItems
        guard !chosen.isEmpty else { return }
        Task {
            let created = await library.saveBatch(host, imports: chosen)
            if library.error == nil, !created.isEmpty {
                dismiss()
                onAdded(created.first)
            } else {
                problem = library.error
            }
        }
    }

    private func saveManual() {
        let keys = manualSecrets.map(\.key)
        guard Set(keys).count == keys.count, !keys.contains("") else {
            problem = String(localized: "library.invalid.keys")
            return
        }
        guard revision == library.catalog.revision else {
            problem = VeilLabels.error(VPVeilError(code: VPErrorCode.libraryConflict))
            return
        }
        var item = VPMcpServer()
        item.name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
        item.enabled = manualEnabled
        if manualRemote {
            item.url = manualURL.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            item.command = manualCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            item.arguments = manualArgs
                .flatMap { $0.value.components(separatedBy: .newlines) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        item.secretKeys = keys
        let existingIDs = Set(library.catalog.servers.map(\.id))
        let request = VPLibraryRequest.with {
            $0.server = item
            for field in manualSecrets where !field.value.isEmpty { $0.secrets[field.key] = field.value }
        }
        Task {
            if await library.save(host, .mcpPut, request) {
                let savedID = library.catalog.servers.first(where: { !existingIDs.contains($0.id) })?.id
                dismiss()
                onAdded(savedID)
            } else {
                problem = library.error
            }
        }
    }

    private func compatTitleKey(_ compatID: String) -> LocalizedStringKey {
        switch compatID {
        case "context7": "mcp.catalog.context7.title"
        case "figma": "mcp.catalog.figma.title"
        default: "mcp.catalog.unknown.title"
        }
    }

    private func compatSummaryKey(_ compatID: String) -> LocalizedStringKey {
        switch compatID {
        case "context7": "mcp.catalog.context7.summary"
        case "figma": "mcp.catalog.figma.summary"
        default: "mcp.catalog.unknown.summary"
        }
    }

    private func compatHintKey(_ entry: VPMcpCatalogEntry) -> LocalizedStringKey {
        if entry.compatID == "figma" {
            return (compatOptions["mode"] ?? "api") == "desktop"
                ? "mcp.catalog.figma.desktop_hint"
                : "mcp.catalog.figma.api_hint"
        }
        if entry.compatID == "context7" { return "mcp.catalog.context7.hint" }
        return "library.secrets"
    }

    private func compatFieldLabel(_ key: String) -> LocalizedStringKey {
        switch key {
        case "mode": "mcp.catalog.field.mode"
        case "CONTEXT7_API_KEY": "mcp.catalog.field.context7_key"
        case "FIGMA_API_KEY": "mcp.catalog.field.figma_key"
        case "endpoint": "mcp.catalog.field.figma_endpoint"
        default: "library.field"
        }
    }

    private func compatChoiceLabel(fieldKey: String, choice: String) -> LocalizedStringKey {
        if fieldKey == "mode" {
            return choice == "desktop" ? "mcp.catalog.figma.mode.desktop" : "mcp.catalog.figma.mode.api"
        }
        return "library.field"
    }
}
