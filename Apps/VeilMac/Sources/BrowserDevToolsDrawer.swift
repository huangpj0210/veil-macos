import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Collapsible Console + Network diagnostics drawer inside BrowserPanel (BRW-09).
struct BrowserDevToolsDrawer: View {
    @Environment(HostStore.self) private var host
    let surfaceID: String
    let isActive: Bool

    @State private var selectedKind = "all"
    @State private var sinceSeq: UInt32 = 0
    @State private var entries: [VPSurfaceDiagnosticEntry] = []
    @State private var loading = false
    @State private var copied = false
    @State private var searchQuery = ""

    private var filteredEntries: [VPSurfaceDiagnosticEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        return entries.filter { entry in
            entry.text.localizedCaseInsensitiveContains(q)
                || entry.url.localizedCaseInsensitiveContains(q)
                || entry.kind.localizedCaseInsensitiveContains(q)
                || entry.level.localizedCaseInsensitiveContains(q)
                || (entry.status > 0 && String(entry.status).localizedCaseInsensitiveContains(q))
        }
    }

    private var errorCount: Int {
        filteredEntries.count { $0.level == "error" || $0.status >= 400 }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(VeilTheme.separator)
            HStack(spacing: 8) {
                Picker("browser.devtools.filter", selection: $selectedKind) {
                    Text("browser.devtools.all").tag("all")
                    Text("browser.devtools.console").tag("console")
                    Text("browser.devtools.network").tag("network")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)

                if errorCount > 0 {
                    Text("browser.devtools.errors \(errorCount)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.danger)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VeilTheme.danger.opacity(0.12), in: Capsule())
                }

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    TextField("browser.devtools.search", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .frame(minWidth: 110, maxWidth: 190)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(VeilTheme.border)
                )

                Spacer()

                Button(copied ? "settings.copied" : "browser.devtools.copy") {
                    copyDiagnostics()
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(filteredEntries.isEmpty)

                Button {
                    Task { await openDevToolsWindow() }
                } label: {
                    Label("browser.devtools.open_window", systemImage: "macwindow.badge.plus")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .help("browser.devtools.open_window")
                .accessibilityLabel(Text("browser.devtools.open_window"))

                Button("browser.devtools.refresh") {
                    Task { await pollDiagnostics(enableCapture: true) }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(loading)

                Button("browser.devtools.clear") {
                    if let maxSeq = entries.map(\.seq).max() {
                        sinceSeq = maxSeq
                    }
                    entries = []
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(entries.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(VeilTheme.surface)

            Divider().overlay(VeilTheme.separator)

            if entries.isEmpty {
                Text("browser.devtools.empty")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            } else if filteredEntries.isEmpty {
                Text("browser.devtools.no_matches")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredEntries, id: \.seq) { entry in
                            diagnosticRow(entry)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .frame(height: 180)
        .background(VeilTheme.background)
        .task(id: "\(surfaceID)|\(selectedKind)|\(isActive)") {
            await pollDiagnostics(enableCapture: true)
            while !Task.isCancelled && isActive {
                try? await Task.sleep(for: .seconds(1.5))
                if Task.isCancelled || !isActive { break }
                await pollDiagnostics(enableCapture: false)
            }
        }
    }

    private func diagnosticRow(_ entry: VPSurfaceDiagnosticEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: entry.kind.uppercased())
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(entry.level == "error" ? VeilTheme.danger : VeilTheme.secondaryText)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 4))

            if entry.status > 0 {
                Text(verbatim: "\(entry.status)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(entry.status >= 400 ? VeilTheme.danger : VeilTheme.secondaryText)
            }

            Text(verbatim: entry.text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(entry.level == "error" ? VeilTheme.danger : VeilTheme.primaryText)
                .lineLimit(2)

            Spacer(minLength: 4)

            if !entry.url.isEmpty {
                Text(verbatim: entry.url)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(VeilTheme.surface.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
        .contextMenu {
            Button("browser.devtools.copy_entry") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(formatEntry(entry), forType: .string)
            }
        }
    }

    private func pollDiagnostics(enableCapture: Bool) async {
        loading = true
        defer { loading = false }
        guard let client = host.surfaceClient else { return }
        if let response: VPSurfaceDiagnosticsResponse = try? await client.call(
            .surfaceDiagnostics,
            VPSurfaceDiagnosticsRequest.with {
                $0.surfaceID = surfaceID
                $0.kind = selectedKind
                $0.sinceSeq = sinceSeq
                $0.enableCapture = enableCapture
            }
        ) {
            entries = response.entries
        }
    }

    private func formatEntry(_ entry: VPSurfaceDiagnosticEntry) -> String {
        var parts = ["[\(entry.kind.uppercased())/\(entry.level)]"]
        if entry.status > 0 { parts.append("HTTP \(entry.status)") }
        parts.append(entry.text)
        if !entry.url.isEmpty { parts.append("(\(entry.url))") }
        return parts.joined(separator: " ")
    }

    private func copyDiagnostics() {
        let formatted = filteredEntries.map(formatEntry).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    private func openDevToolsWindow() async {
        guard let client = host.surfaceClient else { return }
        _ = try? await client.call(
            .surfaceDevToolsWindow,
            VPSurfaceDevToolsWindowRequest.with {
                $0.surfaceID = surfaceID
                $0.open = true
            },
            as: VPEmpty.self
        )
    }
}
