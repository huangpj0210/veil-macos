import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum MCPFilter: String, CaseIterable, Identifiable {
    case all, enabled, stdio, http

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .all: "mcp.filter.all"
        case .enabled: "mcp.filter.enabled"
        case .stdio: "mcp.filter.stdio"
        case .http: "mcp.filter.http"
        }
    }
}

enum MCPSelection: Hashable {
    case builtin
    case catalog
    case inbound
    case server(String)
}

enum MCPInspectorTab: String, CaseIterable, Identifiable {
    case agents, projects, tools, config

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .agents: "mcp.tab.agents"
        case .projects: "mcp.tab.projects"
        case .tools: "mcp.tab.tools"
        case .config: "mcp.tab.config"
        }
    }
}

extension VPMcpServer {
    var isCompat: Bool { !compatID.isEmpty }
    var isRemote: Bool { !isCompat && !url.isEmpty }

    var fullEndpoint: String {
        if isCompat {
            switch compatID {
            case "context7":
                return "https://mcp.context7.com/mcp"
            case "figma":
                if compatOptions["mode"] == "desktop" {
                    let custom = compatOptions["endpoint"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return custom.isEmpty ? "http://127.0.0.1:3845/mcp" : custom
                }
                return "https://api.figma.com/v1"
            default:
                return compatID
            }
        }
        return isRemote ? url : ([command] + arguments).filter { !$0.isEmpty }.joined(separator: " ")
    }

    var shortEndpoint: String {
        if isCompat {
            switch compatID {
            case "context7":
                return "mcp.context7.com/mcp"
            case "figma":
                if compatOptions["mode"] == "desktop" {
                    let full = fullEndpoint
                    if let parsed = URL(string: full), let host = parsed.host {
                        let port = parsed.port.map { ":\($0)" } ?? ""
                        let path = parsed.path == "/" ? "" : parsed.path
                        return host + port + path
                    }
                    return full
                }
                return "api.figma.com/v1"
            default:
                return compatID
            }
        }
        if isRemote {
            if let parsed = URL(string: url), let host = parsed.host {
                let path = parsed.path == "/" ? "" : parsed.path
                return host + path
            }
            return url
        }
        let binary = (command as NSString).lastPathComponent
        return ([binary] + arguments).filter { !$0.isEmpty }.joined(separator: " ")
    }

    func supports(_ environment: VPAgentEnvironment) -> Bool {
        if isCompat { return environment.http || environment.stdio }
        return isRemote ? environment.http : environment.stdio
    }

    func incompatibilityReason(for environment: VPAgentEnvironment) -> String {
        if !environment.isolated && !environment.reason.isEmpty {
            return VeilLabels.error(VPVeilError(code: environment.reason))
        }
        if !environment.stdio && !environment.http {
            return String(localized: "mcp.incompatible.no_mcp")
        }
        if isRemote && !environment.http {
            return String(localized: "mcp.incompatible.no_http")
        }
        return String(localized: "mcp.incompatible.no_stdio")
    }
}

/// Master-detail MCP management workbench aligned with AgentsPage (PRV-15).
struct MCPPage: View {
    @Environment(HostStore.self) private var host
    @State private var search = ""
    @State private var filter: MCPFilter = .all
    @State private var selection: MCPSelection = .builtin
    @State private var activeTab: MCPInspectorTab = .agents
    @State private var editorTarget: EditorTarget?
    @State private var compatSetupTarget: CompatSetupTarget?
    @State private var showImportSheet = false
    @State private var removalServer: VPMcpServer?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }

    private var enabledServerCount: Int {
        catalog.servers.filter(\.enabled).count
    }

    private var discoveredToolCount: Int {
        let builtinCount = (catalog.hasBuiltinMcp && catalog.builtinMcp.available) ? catalog.builtinMcp.tools.count : 0
        let externalCount = catalog.servers.reduce(0) { sum, server in
            guard server.enabled, case let .success(tools) = library.results[server.id] else { return sum }
            return sum + tools.count
        }
        return builtinCount + externalCount
    }

    private var errorCount: Int {
        let builtinDown = (catalog.hasBuiltinMcp && !catalog.builtinMcp.available) ? 1 : 0
        let serverErrors = catalog.servers.filter {
            if case .failure = library.results[$0.id] { return true }
            return false
        }.count
        return builtinDown + serverErrors
    }

    private var showBuiltinInList: Bool {
        guard catalog.hasBuiltinMcp, filter != .http else { return false }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let builtin = catalog.builtinMcp
        let providerNames = builtin.instanceIds.compactMap { host.shell.providers[$0] }.map { VeilLabels.instance($0) }
        let fields = [builtin.name, String(localized: "library.builtin"), String(localized: "library.builtin.detail")]
            + builtin.tools + providerNames
        return fields.contains { $0.localizedCaseInsensitiveContains(q) }
    }

    private var filteredServers: [VPMcpServer] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.servers.filter { server in
            switch filter {
            case .all: break
            case .enabled: guard server.enabled else { return false }
            case .stdio: guard server.isCompat || !server.isRemote else { return false }
            case .http: guard server.isCompat || server.isRemote else { return false }
            }
            guard !q.isEmpty else { return true }
            var fields = [server.name, server.command, server.url, server.compatID] + server.arguments + server.secretKeys + Array(server.compatOptions.values)
            if case let .success(tools) = library.results[server.id] {
                fields.append(contentsOf: tools)
            }
            return fields.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if let error = library.error {
                errorStrip(error)
            }
            if !library.loaded && library.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    MCPMasterList(
                        search: $search,
                        filter: $filter,
                        selection: $selection,
                        showBuiltin: showBuiltinInList,
                        servers: filteredServers,
                        onAddServer: { openAddEditor() },
                        onOpenImport: { showImportSheet = true },
                        onOpenCatalog: { selection = .catalog }
                    )
                    .zIndex(1)
                    detailWorkspace
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(VeilTheme.background)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .loadAgentLibrary(from: host)
        .onAppear { syncSelection() }
        .onChange(of: catalog.servers.map(\.id)) { syncSelection() }
        .onChange(of: catalog.hasBuiltinMcp) { syncSelection() }
        .sheet(item: $editorTarget) { target in
            MCPServerEditor(server: target.server) { savedID in
                if let savedID {
                    selection = .server(savedID)
                    activeTab = .agents
                }
            }
            .environment(host)
        }
        .sheet(item: $compatSetupTarget) { target in
            MCPCompatSetupSheet(entry: target.entry, existing: target.existing) { savedID in
                if let savedID {
                    selection = .server(savedID)
                    activeTab = .tools
                    Task { await library.test(host, id: savedID) }
                }
            }
            .environment(host)
        }
        .sheet(isPresented: $showImportSheet) {
            MCPJSONImportSheet { createdIDs in
                if let first = createdIDs.first {
                    selection = .server(first)
                    activeTab = .agents
                }
            }
            .environment(host)
        }
        .alert("library.remove.title", isPresented: Binding(get: { removalServer != nil }, set: { if !$0 { removalServer = nil } }), presenting: removalServer) { server in
            Button("library.remove", role: .destructive) {
                Task {
                    await library.save(host, .mcpDelete, .with { $0.id = server.id })
                    syncSelection()
                }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: { server in
            Text("library.remove.detail \(server.name)")
        }
    }

    private var topBar: some View {
        TopBar {
            HStack(spacing: 10) {
                GlobalPageTitle(image: Image(systemName: AgentLibrarySection.mcp.icon), title: "library.mcp")
                if library.loaded {
                    HStack(spacing: 6) {
                        summaryPill(String(localized: "mcp.summary.enabled \(enabledServerCount) \(catalog.servers.count)"))
                        summaryPill(String(localized: "mcp.summary.tools \(discoveredToolCount)"))
                        if errorCount > 0 {
                            summaryPill(String(localized: "mcp.summary.errors \(errorCount)"), tint: VeilTheme.danger)
                        }
                    }
                }
            }
        } trailing: {
            HStack(spacing: 8) {
                if !catalog.mcpCatalog.isEmpty {
                    Button {
                        selection = .catalog
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkles.rectangle.stack")
                            Text("mcp.catalog.browse")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(!library.loaded || host.connection != .connected)
                }

                Button {
                    showImportSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.on.clipboard")
                        Text("library.paste")
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(!library.loaded || library.saving || host.connection != .connected)

                Button {
                    Task { await library.testAll(host) }
                } label: {
                    HStack(spacing: 5) {
                        if library.batchTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                        }
                        Text(library.batchTesting ? "mcp.testing" : "mcp.test_all")
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(!library.loaded || library.batchTesting || host.connection != .connected || (!catalog.hasBuiltinMcp && enabledServerCount == 0))

                Button {
                    openAddEditor()
                } label: {
                    Label { Text("library.add") } icon: { Image(systemName: "plus") }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(!library.loaded || library.saving || host.connection != .connected)

                ChromeButton("arrow.clockwise", help: "library.refresh") {
                    Task { await library.load(host) }
                }
                .disabled(host.connection != .connected || library.saving)
            }
        }
    }

    private func errorStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(VeilTheme.danger)
            Text(verbatim: message)
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.danger)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                library.error = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("library.clear"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(VeilTheme.danger.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder private var detailWorkspace: some View {
        switch selection {
        case .builtin:
            if catalog.hasBuiltinMcp {
                MCPBuiltinWorkspace(
                    server: catalog.builtinMcp,
                    hasExternalServers: !catalog.servers.isEmpty,
                    onAddServer: { openAddEditor() },
                    onOpenImport: { showImportSheet = true },
                    onOpenCatalog: { selection = .catalog }
                )
            } else if let first = catalog.servers.first {
                MCPExternalServerWorkspace(
                    server: first,
                    activeTab: $activeTab,
                    onEdit: { openEdit($0) },
                    onRemove: { removalServer = $0 }
                )
            } else {
                emptyPlaceholder
            }
        case .catalog:
            MCPCatalogWorkspace(
                onConfigure: { entry, existing in
                    compatSetupTarget = CompatSetupTarget(entry: entry, existing: existing)
                },
                onInspectServer: { id in
                    selection = .server(id)
                    activeTab = .tools
                }
            )
        case .inbound:
            MCPInboundWorkspace()
        case .server(let id):
            if let server = catalog.servers.first(where: { $0.id == id }) {
                MCPExternalServerWorkspace(
                    server: server,
                    activeTab: $activeTab,
                    onEdit: { openEdit($0) },
                    onRemove: { removalServer = $0 }
                )
            } else if catalog.hasBuiltinMcp {
                MCPBuiltinWorkspace(
                    server: catalog.builtinMcp,
                    hasExternalServers: !catalog.servers.isEmpty,
                    onAddServer: { openAddEditor() },
                    onOpenImport: { showImportSheet = true },
                    onOpenCatalog: { selection = .catalog }
                )
            } else {
                emptyPlaceholder
            }
        }
    }

    private var emptyPlaceholder: some View {
        ContentUnavailableView {
            Label("library.mcp.empty", systemImage: AgentLibrarySection.mcp.icon)
        } description: {
            Text("library.mcp.hint")
        } actions: {
            HStack(spacing: 10) {
                if !catalog.mcpCatalog.isEmpty {
                    Button("mcp.catalog.browse") { selection = .catalog }
                        .buttonStyle(PrimaryCapsuleStyle())
                }
                Button("library.paste") { showImportSheet = true }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("library.add") { openAddEditor() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryPill(_ text: String, tint: Color? = nil) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: tint != nil ? .semibold : .medium))
            .monospacedDigit()
            .foregroundStyle(tint ?? VeilTheme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background((tint ?? VeilTheme.surface).opacity(tint != nil ? 0.12 : 1), in: Capsule())
    }

    private func openAddEditor() {
        editorTarget = EditorTarget(server: .with { $0.enabled = true })
    }

    private func openEdit(_ server: VPMcpServer) {
        if server.isCompat, let entry = catalog.mcpCatalog.first(where: { $0.compatID == server.compatID }) {
            compatSetupTarget = CompatSetupTarget(entry: entry, existing: server)
        } else {
            editorTarget = EditorTarget(server: server)
        }
    }

    private func syncSelection() {
        switch selection {
        case .builtin:
            if !catalog.hasBuiltinMcp, let first = catalog.servers.first {
                selection = .server(first.id)
            }
        case .catalog:
            if catalog.mcpCatalog.isEmpty {
                if catalog.hasBuiltinMcp {
                    selection = .builtin
                } else if let first = catalog.servers.first {
                    selection = .server(first.id)
                }
            }
        case .inbound:
            break
        case .server(let id):
            if !catalog.servers.contains(where: { $0.id == id }) {
                if catalog.hasBuiltinMcp {
                    selection = .builtin
                } else if let first = catalog.servers.first {
                    selection = .server(first.id)
                }
            }
        }
    }
}

private struct EditorTarget: Identifiable {
    let id = UUID()
    let server: VPMcpServer
}

private struct CompatSetupTarget: Identifiable {
    let id = UUID()
    let entry: VPMcpCatalogEntry
    let existing: VPMcpServer?
}
