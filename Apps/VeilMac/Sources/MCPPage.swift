import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum MCPFilter: String, CaseIterable, Identifiable {
    case all, enabled, error, builtin, stdio, http

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .all: "mcp.filter.all"
        case .enabled: "mcp.filter.enabled"
        case .error: "mcp.filter.error"
        case .builtin: "mcp.filter.builtin"
        case .stdio: "mcp.filter.stdio"
        case .http: "mcp.filter.http"
        }
    }
}

enum MCPSelection: Hashable {
    case builtin(VPBuiltinMcpGroup)
    case server(String)
}

enum MCPInspectorTab: String, CaseIterable, Identifiable {
    case scope, tools, config

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .scope: "mcp.tab.scope"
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

/// Flat master-detail MCP workbench uniting functional built-in MCPs and external servers.
struct MCPPage: View {
    @Environment(HostStore.self) private var host
    @State private var search = ""
    @State private var filter: MCPFilter = .all
    @State private var selection: MCPSelection = .builtin(.browser)
    @State private var activeTab: MCPInspectorTab = .scope
    @State private var editorTarget: EditorTarget?
    @State private var compatSetupTarget: CompatSetupTarget?
    @State private var showAddSheet = false
    @State private var showInboundSheet = false
    @State private var inboundLevel: VPInboundMcpAccessLevel = .disabled
    @State private var removalServer: VPMcpServer?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }

    private var totalItemCount: Int {
        (catalog.hasBuiltinMcp ? VPBuiltinMcpGroup.allCases.count : 0) + catalog.servers.count
    }

    private var enabledItemCount: Int {
        let builtinEnabled = catalog.hasBuiltinMcp
            ? VPBuiltinMcpGroup.allCases.filter { builtinPolicy(for: $0).isActiveAnywhere }.count
            : 0
        return builtinEnabled + catalog.servers.filter(\.isActiveAnywhere).count
    }

    private var discoveredToolCount: Int {
        let builtinCount: Int = {
            guard catalog.hasBuiltinMcp, catalog.builtinMcp.available else { return 0 }
            return VPBuiltinMcpGroup.allCases.reduce(0) { sum, group in
                guard builtinPolicy(for: group).isActiveAnywhere else { return sum }
                return sum + VPBuiltinMcpGroup.tools(in: group, from: catalog.builtinMcp.tools).count
            }
        }()
        let externalCount = catalog.servers.reduce(0) { sum, server in
            guard server.isActiveAnywhere, case let .success(tools) = library.results[server.id] else { return sum }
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

    private var filteredBuiltinGroups: [VPBuiltinMcpGroup] {
        guard catalog.hasBuiltinMcp else { return [] }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let builtin = catalog.builtinMcp
        let providerNames = builtin.instanceIds.compactMap { host.shell.providers[$0] }.map { VeilLabels.instance($0) }
        return VPBuiltinMcpGroup.allCases.filter { group in
            let policy = builtinPolicy(for: group)
            let tools = VPBuiltinMcpGroup.tools(in: group, from: builtin.tools)
            let available = builtin.available && !tools.isEmpty
            switch filter {
            case .all, .builtin, .stdio, .http: break
            case .enabled: guard policy.isActiveAnywhere else { return false }
            case .error:
                let failed: Bool = {
                    if !available { return true }
                    if case .failure = library.results[builtin.name] { return true }
                    return false
                }()
                guard failed else { return false }
            }
            guard !q.isEmpty else { return true }
            let toolDescs = tools.compactMap { MCPBuiltinGroupWorkspace.toolDescription($0) }
            let fields = [group.localizedTitle, group.localizedSummary, String(localized: "mcp.transport.builtin_tag")]
                + tools + toolDescs + providerNames
            return fields.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    private var filteredServers: [VPMcpServer] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.servers.filter { server in
            switch filter {
            case .all: break
            case .enabled: guard server.isActiveAnywhere else { return false }
            case .error:
                guard case .failure = library.results[server.id] else { return false }
            case .builtin: return false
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
                        builtinGroups: filteredBuiltinGroups,
                        servers: filteredServers,
                        policyForGroup: builtinPolicy(for:),
                        onAddServer: { showAddSheet = true }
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
        .task(id: host.connection == .connected) {
            if host.connection == .connected,
               let status = try? await host.inboundMCPStatus(includeToken: false) {
                inboundLevel = status.accessLevel
            }
        }
        .onAppear { syncSelection() }
        .onChange(of: catalog.servers.map(\.id)) { syncSelection() }
        .onChange(of: catalog.hasBuiltinMcp) { syncSelection() }
        .sheet(isPresented: $showAddSheet) {
            MCPAddServerSheet { savedID in
                if let savedID {
                    selection = .server(savedID)
                    activeTab = .scope
                }
            }
            .environment(host)
        }
        .sheet(isPresented: $showInboundSheet) {
            MCPInboundSheet { level in
                inboundLevel = level
            }
            .environment(host)
        }
        .sheet(item: $editorTarget) { target in
            MCPServerEditor(server: target.server) { savedID in
                if let savedID {
                    selection = .server(savedID)
                    activeTab = .scope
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
                        summaryPill(String(localized: "mcp.summary.enabled \(enabledItemCount) \(totalItemCount)"))
                        summaryPill(String(localized: "mcp.summary.tools \(discoveredToolCount)"))
                        if errorCount > 0 {
                            Button {
                                jumpToFirstError()
                            } label: {
                                HStack(spacing: 5) {
                                    Circle().fill(VeilTheme.danger).frame(width: 6, height: 6)
                                    Text(verbatim: String(localized: "mcp.summary.errors \(errorCount)"))
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.danger)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(VeilTheme.danger.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        } trailing: {
            HStack(spacing: 8) {
                Button {
                    showInboundSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(inboundDotTint).frame(width: 6, height: 6)
                        Text("mcp.inbound.open_button")
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
                .accessibilityIdentifier("mcp.inbound.open")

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
                .disabled(!library.loaded || library.batchTesting || host.connection != .connected || (!catalog.hasBuiltinMcp && enabledItemCount == 0))

                Button {
                    showAddSheet = true
                } label: {
                    Label { Text("mcp.add_short") } icon: { Image(systemName: "plus") }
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

    private var inboundDotTint: Color {
        switch inboundLevel {
        case .readOnly: VeilTheme.accent
        case .supervised: VeilTheme.added
        default: VeilTheme.tertiaryText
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
        case .builtin(let group):
            if catalog.hasBuiltinMcp {
                MCPBuiltinGroupWorkspace(
                    group: group,
                    builtin: catalog.builtinMcp,
                    policy: builtinPolicy(for: group),
                    activeTab: $activeTab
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
        case .server(let id):
            if let server = catalog.servers.first(where: { $0.id == id }) {
                MCPExternalServerWorkspace(
                    server: server,
                    activeTab: $activeTab,
                    onEdit: { openEdit($0) },
                    onRemove: { removalServer = $0 }
                )
            } else if catalog.hasBuiltinMcp {
                MCPBuiltinGroupWorkspace(
                    group: .browser,
                    builtin: catalog.builtinMcp,
                    policy: builtinPolicy(for: .browser),
                    activeTab: $activeTab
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
            Button("library.add") { showAddSheet = true }
                .buttonStyle(PrimaryCapsuleStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryPill(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 11.5, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(VeilTheme.surface, in: Capsule())
    }

    private func builtinPolicy(for group: VPBuiltinMcpGroup) -> VPBuiltinMcpPolicy {
        if let existing = catalog.builtinPolicies.first(where: { $0.groupID == group.rawValue }) {
            return existing
        }
        return .with {
            $0.groupID = group.rawValue
            $0.enabled = true
        }
    }

    private func jumpToFirstError() {
        filter = .error
        if let failing = catalog.servers.first(where: {
            if case .failure = library.results[$0.id] { return true }
            return false
        }) {
            selection = .server(failing.id)
        } else if catalog.hasBuiltinMcp {
            selection = .builtin(.browser)
        }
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
        case .server(let id):
            if !catalog.servers.contains(where: { $0.id == id }) {
                if catalog.hasBuiltinMcp {
                    selection = .builtin(.browser)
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
