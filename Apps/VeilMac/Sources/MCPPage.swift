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
        supports(http: environment.http, stdio: environment.stdio)
    }

    func supports(http: Bool, stdio: Bool) -> Bool {
        if isCompat { return http || stdio }
        return isRemote ? http : stdio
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
    @State private var selection: MCPListItem.ID = .builtin(.browser)
    @State private var activeTab: MCPInspectorTab = .scope
    @State private var editorTarget: EditorTarget?
    @State private var compatSetupTarget: CompatSetupTarget?
    @State private var showAddSheet = false
    @State private var showInboundSheet = false
    @State private var inboundLevel: VPInboundMcpAccessLevel = .disabled
    @State private var removalServer: VPMcpServer?

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }

    private func discoveredToolCount(_ items: [MCPListItem]) -> Int {
        items.reduce(0) { count, item in
            switch item {
            case .builtin(let group, let policy) where catalog.builtinMcp.available && policy.isActiveAnywhere:
                return count + VPBuiltinMcpGroup.tools(in: group, from: catalog.builtinMcp.tools).count
            case .server(let server, _) where server.isActiveAnywhere:
                guard case .success(let tools) = library.results[server.id] else { return count }
                return count + tools.count
            default: return count
            }
        }
    }

    private func matches(_ item: MCPListItem, filter: MCPFilter) -> Bool {
        switch item {
        case .builtin(let group, let policy):
            switch filter {
            case .all, .builtin, .stdio, .http: return true
            case .enabled: return policy.isActiveAnywhere
            case .error:
                let builtin = catalog.builtinMcp
                if case .failure = library.results[builtin.name] { return true }
                return !builtin.available || VPBuiltinMcpGroup.tools(in: group, from: builtin.tools).isEmpty
            }
        case .pending:
            // Only configured services have a transport, activation state or test result.
            return filter == .all || filter == .builtin
        case .server(let server, _):
            switch filter {
            case .all: return true
            case .enabled: return server.isActiveAnywhere
            case .error:
                if case .failure = library.results[server.id] { return true }
                return false
            case .builtin: return server.isCompat
            case .stdio: return server.supports(http: false, stdio: true)
            case .http: return server.supports(http: true, stdio: false)
            }
        }
    }

    private func matches(_ item: MCPListItem, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        switch item {
        case .builtin(let group, _):
            let builtin = catalog.builtinMcp
            let fields = [
                String(localized: group.title), String(localized: group.summary),
                String(localized: "mcp.transport.builtin_full"), String(localized: "library.builtin"), builtin.name
            ] + builtin.instanceIds.compactMap { host.shell.providers[$0] }.map { VeilLabels.instance($0) }
            return fields.contains { $0.localizedCaseInsensitiveContains(query) }
                || VPBuiltinMcpGroup.tools(in: group, from: builtin.tools).contains { BuiltinToolLabel.matches($0, query: query) }
        case .pending(let entry):
            return entry.matches(query)
        case .server(let server, let entry):
            if entry?.matches(query) == true { return true }
            var fields = [server.name, server.command, server.url, server.compatID] + server.arguments + server.secretKeys + Array(server.compatOptions.values)
            if case let .success(tools) = library.results[server.id] {
                fields.append(contentsOf: tools)
            }
            return fields.contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    var body: some View {
        let items = MCPListItem.items(in: catalog)
        let counts = Dictionary(uniqueKeysWithValues: MCPFilter.allCases.map { category in
            (category, items.filter { matches($0, filter: category) }.count)
        })
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = items.filter { matches($0, filter: filter) && matches($0, query: query) }
        VStack(spacing: 0) {
            topBar(counts: counts, tools: discoveredToolCount(items))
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
                        items: visible,
                        counts: counts,
                        onAddServer: { showAddSheet = true }
                    )
                    .zIndex(1)
                    detailWorkspace(
                        visible.first { $0.id == selection } ?? visible.first,
                        hasItems: !items.isEmpty
                    )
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
        .onChange(of: items.map(\.id), initial: true) {
            guard !items.contains(where: { $0.id == selection }) else { return }
            if case .pending(let compatID) = selection,
               let saved = catalog.servers.first(where: { $0.compatID == compatID }) {
                selection = .server(saved.id)
            } else if let first = items.first {
                selection = first.id
            }
        }
        .onChange(of: visible.map(\.id), initial: true) {
            guard !visible.contains(where: { $0.id == selection }) else { return }
            if case .pending(let compatID) = selection,
               let saved = catalog.servers.first(where: { $0.compatID == compatID }),
               visible.contains(where: { $0.id == .server(saved.id) }) {
                selection = .server(saved.id)
            } else if let first = visible.first {
                selection = first.id
            }
        }
        .sheet(isPresented: $showAddSheet) {
            MCPAddServerSheet { savedID in
                if let savedID {
                    revealServer(savedID, tab: .scope)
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
                    revealServer(savedID, tab: .scope)
                }
            }
            .environment(host)
        }
        .sheet(item: $compatSetupTarget) { target in
            MCPIntegrationSetup(entry: target.entry, existing: target.existing, onSaved: integrationSaved)
                .environment(host)
        }
        .alert("library.remove.title", isPresented: Binding(get: { removalServer != nil }, set: { if !$0 { removalServer = nil } }), presenting: removalServer) { server in
            Button("library.remove", role: .destructive) {
                Task {
                    if await library.save(host, .mcpDelete, .with { $0.id = server.id }), server.isCompat,
                       catalog.mcpCatalog.contains(where: { $0.compatID == server.compatID }) {
                        if let other = catalog.servers.first(where: { $0.compatID == server.compatID }) {
                            selection = .server(other.id)
                        } else {
                            selection = .pending(server.compatID)
                        }
                    }
                }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: { server in
            Text("library.remove.detail \(server.name)")
        }
    }

    private func topBar(counts: [MCPFilter: Int], tools: Int) -> some View {
        let enabledItemCount = counts[.enabled, default: 0]
        let totalItemCount = counts[.all, default: 0]
        let errorCount = counts[.error, default: 0]
        return TopBar {
            HStack(spacing: 10) {
                GlobalPageTitle(image: AgentLibrarySection.mcp.icon, title: "library.mcp")
                if library.loaded {
                    HStack(spacing: 6) {
                        summaryPill(String(localized: "mcp.summary.enabled \(enabledItemCount) \(totalItemCount)"))
                        summaryPill(String(localized: "mcp.summary.tools \(tools)"))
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

    @ViewBuilder private func detailWorkspace(_ item: MCPListItem?, hasItems: Bool) -> some View {
        switch item {
        case .builtin(let group, let policy):
            MCPBuiltinGroupWorkspace(
                group: group,
                builtin: catalog.builtinMcp,
                policy: policy,
                activeTab: $activeTab
            )
        case .pending(let entry):
            MCPIntegrationSetup(entry: entry, existing: nil, onSaved: integrationSaved)
                .id(entry.compatID)
        case .server(let server, let entry):
            MCPExternalServerWorkspace(
                server: server,
                entry: entry,
                activeTab: $activeTab,
                onEdit: { openEdit($0) },
                onRemove: { removalServer = $0 }
            )
        case nil:
            if hasItems {
                filteredEmptyPlaceholder
            } else {
                emptyPlaceholder
            }
        }
    }

    private func integrationSaved(_ id: String) {
        revealServer(id, tab: .tools)
        Task { await library.test(host, id: id) }
    }

    private func revealServer(_ id: String, tab: MCPInspectorTab) {
        if let item = MCPListItem.items(in: catalog).first(where: { $0.id == .server(id) }),
           !(matches(item, filter: filter) && matches(item, query: search.trimmingCharacters(in: .whitespacesAndNewlines))) {
            search = ""
            filter = .all
        }
        selection = .server(id)
        activeTab = tab
    }

    private var filteredEmptyPlaceholder: some View {
        ContentUnavailableView {
            Label("mcp.filter.empty", systemImage: "magnifyingglass")
        } actions: {
            Button("mcp.filter.reset") {
                filter = .all
                search = ""
            }
            .buttonStyle(SecondaryCapsuleStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyPlaceholder: some View {
        ContentUnavailableView {
            Label { Text("library.mcp.empty") } icon: { MCPIcon(artwork: .mcpBuiltin, size: 44) }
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

    private func jumpToFirstError() {
        search = ""
        filter = .error
        if let failing = MCPListItem.items(in: catalog).first(where: { matches($0, filter: .error) }) {
            selection = failing.id
        }
    }

    private func openEdit(_ server: VPMcpServer) {
        if server.isCompat, let entry = catalog.mcpCatalog.first(where: { $0.compatID == server.compatID }) {
            compatSetupTarget = CompatSetupTarget(entry: entry, existing: server)
        } else {
            editorTarget = EditorTarget(server: server)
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
    let existing: VPMcpServer
}
