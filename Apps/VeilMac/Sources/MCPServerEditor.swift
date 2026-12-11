import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct MCPServerEditor: View {
    private struct ArgRow: Identifiable {
        let id = UUID()
        var value = ""
    }
    private struct Field: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""
        var savedKey: String?
    }
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    var onSaved: ((String?) -> Void)? = nil
    @State private var server: VPMcpServer
    @State private var remote: Bool
    @State private var argRows: [ArgRow]
    @State private var fields: [Field]
    @State private var choices: [MCPImport] = []
    @State private var selected = 0
    @State private var transportCleared = false
    @State private var problem: String?
    @State private var revision: UInt64?

    init(server: VPMcpServer, onSaved: ((String?) -> Void)? = nil) {
        self.onSaved = onSaved
        _server = State(initialValue: server)
        _remote = State(initialValue: !server.url.isEmpty)
        let initialArgs = server.arguments.map { ArgRow(value: $0) }
        _argRows = State(initialValue: initialArgs.isEmpty ? [ArgRow()] : initialArgs)
        _fields = State(initialValue: server.secretKeys.map { Field(key: $0, savedKey: $0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(LocalizedStringKey(server.id.isEmpty ? "library.add" : "library.edit")).font(.title2.weight(.semibold))
                Spacer()
                Button("library.paste") { paste() }.buttonStyle(SecondaryCapsuleStyle())
            }
            if choices.count > 1 {
                Picker("library.choose", selection: $selected) {
                    ForEach(choices.indices, id: \.self) { index in Text(verbatim: choices[index].server.name).tag(index) }
                }.onChange(of: selected) { if choices.indices.contains(selected) { apply(choices[selected]) } }
            }
            Form {
                Section {
                    TextField(String(localized: "library.name"), text: $server.name)
                    Picker("library.transport", selection: Binding(get: { remote }, set: { value in
                        // A manual change must never recast saved headers as environment variables.
                        if remote != value {
                            remote = value
                            if !fields.isEmpty {
                                fields = []
                                transportCleared = true
                            }
                        }
                    })) {
                        Text("library.stdio").tag(false)
                        Text("library.http").tag(true)
                    }.pickerStyle(.segmented)
                    if transportCleared {
                        Text("mcp.editor.transport_cleared")
                            .font(.caption)
                            .foregroundStyle(VeilTheme.warning)
                    }
                    if remote {
                        TextField(String(localized: "library.url"), text: $server.url)
                    } else {
                        TextField(String(localized: "library.command"), text: $server.command)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("mcp.editor.args").foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    argRows.append(ArgRow())
                                } label: {
                                    Label("mcp.editor.add_arg", systemImage: "plus")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                            }
                            ForEach($argRows) { $row in
                                HStack(spacing: 6) {
                                    TextField(String(localized: "mcp.editor.arg_placeholder"), text: $row.value)
                                        .font(.system(.body, design: .monospaced))
                                        .textFieldStyle(.roundedBorder)
                                    Button {
                                        if argRows.count > 1 {
                                            argRows.removeAll { $0.id == row.id }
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
                Section {
                    ForEach($fields) { $field in
                        HStack(spacing: 8) {
                            TextField(String(localized: "library.field"), text: $field.key).frame(maxWidth: 180)
                            SecureField(field.savedKey == field.key ? String(localized: "library.saved") : String(localized: "library.value"),
                                        text: $field.value)
                            Button { fields.removeAll { $0.id == field.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).accessibilityLabel(Text("library.remove"))
                        }.textFieldStyle(.roundedBorder)
                    }
                    Button { fields.append(Field()) } label: {
                        Label { Text(LocalizedStringKey(remote ? "library.add.header" : "library.add.env")) } icon: { Image(systemName: "plus") }
                    }
                } header: {
                    Text(LocalizedStringKey(remote ? "library.headers" : "library.env"))
                } footer: {
                    Text("library.secrets")
                }
                Section {
                    Toggle("library.enabled", isOn: $server.enabled)
                } footer: { Text("library.scope") }
            }.formStyle(.grouped)
            if let problem { Text(verbatim: problem).font(.callout).foregroundStyle(VeilTheme.danger).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("setup.confirm.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("library.save") { save() }.keyboardShortcut(.defaultAction)
                    .disabled(server.name.isEmpty || (remote ? server.url.isEmpty : server.command.isEmpty) || host.agentLibrary.saving)
            }
        }
        .padding(20).frame(width: 590, height: 570)
        .onAppear { revision = host.agentLibrary.catalog.revision }
    }

    private func paste() {
        guard let text = NSPasteboard.general.string(forType: .string), let parsed = try? MCPImport.parse(text), let first = parsed.first else {
            problem = String(localized: "library.invalid.json")
            return
        }
        choices = parsed
        selected = 0
        apply(first)
    }

    private func apply(_ choice: MCPImport) {
        problem = nil
        transportCleared = false
        let id = server.id, excluded = server.excludedInstances, enabled = server.enabled
        server = choice.server
        server.id = id; server.excludedInstances = excluded; server.enabled = enabled
        remote = !server.url.isEmpty
        let rows = server.arguments.map { ArgRow(value: $0) }
        argRows = rows.isEmpty ? [ArgRow()] : rows
        fields = choice.fields.sorted { $0.key < $1.key }.map { Field(key: $0.key, value: $0.value) }
    }

    private func save() {
        let keys = fields.map(\.key)
        guard Set(keys).count == keys.count, !keys.contains("") else {
            problem = String(localized: "library.invalid.keys")
            return
        }
        guard revision == host.agentLibrary.catalog.revision else {
            problem = VeilLabels.error(VPVeilError(code: VPErrorCode.libraryConflict))
            return
        }
        var item = server
        if remote { item.arguments = []; item.command = "" }
        else {
            item.url = ""
            item.arguments = argRows
                .flatMap { $0.value.components(separatedBy: .newlines) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        item.secretKeys = keys
        let existingIDs = Set(host.agentLibrary.catalog.servers.map(\.id))
        let request = VPLibraryRequest.with {
            $0.id = item.id; $0.server = item
            for field in fields where field.savedKey != field.key || !field.value.isEmpty { $0.secrets[field.key] = field.value }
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
}
