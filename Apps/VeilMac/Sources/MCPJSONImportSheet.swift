import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Dedicated batch JSON import sheet powered by `MCPImport.parse` (PRV-15).
struct MCPJSONImportSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let onImported: ([String]) -> Void

    @State private var jsonText = ""
    @State private var excludedIndices: Set<Int> = []
    @State private var problem: String?

    private var library: AgentLibraryModel { host.agentLibrary }

    private var parsedResult: Result<[MCPImport], Error>? {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Result { try MCPImport.parse(trimmed) }
    }

    private var parsedItems: [MCPImport] {
        guard case let .success(items) = parsedResult else { return [] }
        return items
    }

    private var selectedItems: [MCPImport] {
        parsedItems.enumerated().compactMap { idx, item in
            excludedIndices.contains(idx) ? nil : item
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("mcp.import.title")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("mcp.import.paste_clipboard") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        jsonText = text
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }

            Text("mcp.import.hint")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $jsonText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 140, maxHeight: 180)
                .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))

            if case .failure = parsedResult {
                Text("library.invalid.json")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !parsedItems.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("mcp.import.preview \(parsedItems.count)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer()
                        Text("mcp.import.selected \(selectedItems.count)")
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.secondaryText)
                    }

                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(parsedItems.enumerated()), id: \.offset) { idx, item in
                                if idx > 0 { Divider() }
                                previewRow(idx: idx, item: item)
                            }
                        }
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                    }
                    .frame(maxHeight: 160)
                }
            }

            if let problem {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                Button("setup.confirm.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("mcp.import.confirm \(selectedItems.count)") {
                    commitImport()
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(selectedItems.isEmpty || library.saving || host.connection != .connected)
            }
        }
        .padding(22)
        .frame(width: 620, height: 540)
        .onChange(of: jsonText) {
            excludedIndices.removeAll()
            problem = nil
        }
    }

    private func previewRow(idx: Int, item: MCPImport) -> some View {
        let server = item.server
        let checked = !excludedIndices.contains(idx)
        return Toggle(isOn: Binding(
            get: { checked },
            set: { value in
                if value { excludedIndices.remove(idx) }
                else { excludedIndices.insert(idx) }
            }
        )) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: server.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(server.isRemote ? "mcp.transport.http_tag" : "mcp.transport.stdio_tag")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    if !server.secretKeys.isEmpty {
                        Text("mcp.import.secrets \(server.secretKeys.count)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.added)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(VeilTheme.added.opacity(0.12), in: Capsule())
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

    private func commitImport() {
        let chosen = selectedItems
        guard !chosen.isEmpty else { return }
        Task {
            let created = await library.saveBatch(host, imports: chosen)
            if library.error == nil, !created.isEmpty {
                dismiss()
                onImported(created)
            } else {
                problem = library.error
            }
        }
    }
}
