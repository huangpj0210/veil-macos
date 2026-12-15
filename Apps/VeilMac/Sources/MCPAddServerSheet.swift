import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private enum MCPAddTab: String, CaseIterable, Identifiable {
    case json, manual

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .json: "mcp.add.tab.json"
        case .manual: "mcp.add.tab.manual"
        }
    }
}

/// Import or manually configure external servers. Host integrations live in the main list.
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

    @State private var activeTab: MCPAddTab = .json

    @State private var jsonText = ""
    @State private var excludedJSONIndices: Set<Int> = []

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
        .onAppear { revision = library.catalog.revision }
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
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
    }

    // MARK: Batch JSON Import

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

    // MARK: Manual STDIO / HTTP Config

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
}
