import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct MCPExternalServerWorkspace: View {
    @Environment(HostStore.self) var host
    let server: VPMcpServer
    @Binding var activeTab: MCPInspectorTab
    let onEdit: (VPMcpServer) -> Void
    let onRemove: (VPMcpServer) -> Void

    @State var toolQuery = ""
    @State private var copiedEndpoint = false
    @State var copiedTool: String?
    @State var showIncompatible = false

    var library: AgentLibraryModel { host.agentLibrary }

    var compatibleEnvs: [VPAgentEnvironment] {
        library.catalog.environments.filter { server.supports($0) }
    }

    var incompatibleEnvs: [VPAgentEnvironment] {
        library.catalog.environments.filter { !server.supports($0) }
    }

    var compatibleProviders: [(VPProviderInstance, VPAgentEnvironment)] {
        let map = Dictionary(uniqueKeysWithValues: compatibleEnvs.map { ($0.instanceID, $0) })
        return AgentOrder.sorted(compatibleEnvs.compactMap { host.shell.providers[$0.instanceID] })
            .compactMap { provider in map[provider.id].map { (provider, $0) } }
    }

    var incompatibleProviders: [(VPProviderInstance, VPAgentEnvironment)] {
        let map = Dictionary(uniqueKeysWithValues: incompatibleEnvs.map { ($0.instanceID, $0) })
        return AgentOrder.sorted(incompatibleEnvs.compactMap { host.shell.providers[$0.instanceID] })
            .compactMap { provider in map[provider.id].map { (provider, $0) } }
    }

    var enabledCompatibleCount: Int {
        compatibleEnvs.filter { !server.excludedInstances.contains($0.instanceID) }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                heroHeader
                mcpInspectorTabBar(
                    activeTab: $activeTab,
                    scopeBadge: scopeBadge,
                    toolsBadge: toolsBadge,
                    configLabel: "mcp.tab.config",
                    configBadge: server.secretKeys.isEmpty ? nil : "\(server.secretKeys.count)"
                )
                tabBody
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: server.id) {
            toolQuery = ""
            copiedEndpoint = false
            copiedTool = nil
        }
    }

    private var scopeBadge: String {
        let base = "\(enabledCompatibleCount)/\(compatibleEnvs.count)"
        return server.projectOverrides.isEmpty ? base : "\(base) · +\(server.projectOverrides.count)"
    }

    private var toolsBadge: String? {
        switch library.results[server.id] {
        case .success(let tools): return "\(tools.count)"
        case .failure: return "!"
        case nil: return nil
        }
    }

    private var heroHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: server.isCompat ? "bolt.shield" : (server.isRemote ? "cloud" : "terminal"))
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(server.isCompat ? VeilTheme.accent : VeilTheme.primaryText)
                    .frame(width: 44, height: 44)
                    .background(server.isCompat ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(server.isCompat ? VeilTheme.accent.opacity(0.28) : VeilTheme.border))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(verbatim: server.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        mcpBadge(
                            server.isCompat ? "mcp.transport.compat_full" : (server.isRemote ? "mcp.transport.http_full" : "library.stdio"),
                            tint: server.isCompat ? VeilTheme.accent : VeilTheme.secondaryText
                        )
                        statusBadge
                        if !server.enabled {
                            mcpBadge("mcp.status.disabled", tint: VeilTheme.warning)
                        }
                    }
                    Group {
                        if server.enabled {
                            Text("mcp.hero.active_summary \(enabledCompatibleCount) \(compatibleEnvs.count)")
                        } else if !server.projectOverrides.isEmpty {
                            Text("mcp.hero.project_only_summary")
                        } else {
                            Text("mcp.hero.disabled_summary")
                        }
                    }
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    Toggle("library.enabled", isOn: Binding(
                        get: { server.enabled },
                        set: { value in updateServer { $0.enabled = value } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(library.saving || host.connection != .connected)

                    if library.testing.contains(server.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("library.test") {
                            Task { await library.test(host, id: server.id) }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(host.connection != .connected)
                    }

                    Button("library.edit") { onEdit(server) }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(library.saving || host.connection != .connected)

                    Button("library.remove", role: .destructive) { onRemove(server) }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(library.saving || host.connection != .connected)
                }
            }

            HStack(spacing: 10) {
                Text(verbatim: server.fullEndpoint)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button {
                    copyToPasteboard(server.fullEndpoint)
                    copiedEndpoint = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedEndpoint ? "checkmark" : "doc.on.doc")
                        Text(copiedEndpoint ? "agents.copied" : "mcp.copy")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(copiedEndpoint ? VeilTheme.added : VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))

            if case let .failure(failure) = library.results[server.id] {
                persistentErrorCallout(failure)
            }
        }
    }

    private func persistentErrorCallout(_ failure: VPRemoteError) -> some View {
        let isTesting = library.testing.contains(server.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.danger)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("mcp.test.failed_title")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.danger)
                    Text(verbatim: VeilLabels.error(failure.error))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.danger)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button("mcp.retest") {
                        Task { await library.test(host, id: server.id) }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .controlSize(.small)
                    .disabled(isTesting || host.connection != .connected)

                    Button("mcp.config.edit") { onEdit(server) }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .controlSize(.small)
                        .disabled(library.saving || host.connection != .connected)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(VeilTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.danger.opacity(0.28)))
    }

    @ViewBuilder private var statusBadge: some View {
        switch library.results[server.id] {
        case .success(let tools):
            mcpBadge("library.tools \(tools.count)", tint: VeilTheme.added)
        case .failure:
            mcpBadge("mcp.status.failed", tint: VeilTheme.danger)
        case nil:
            mcpBadge("mcp.status.untested", tint: VeilTheme.secondaryText)
        }
    }

    @ViewBuilder private var tabBody: some View {
        switch activeTab {
        case .scope:
            scopeTab
        case .tools:
            toolsTab
        case .config:
            configTab
        }
    }

    func toggleInstance(_ instanceID: String) {
        updateServer { next in
            var ids = Set(next.excludedInstances)
            if !ids.insert(instanceID).inserted {
                ids.remove(instanceID)
            }
            next.excludedInstances = ids.sorted()
        }
    }

    func updateServer(_ mutate: (inout VPMcpServer) -> Void) {
        var next = server
        mutate(&next)
        let request = VPLibraryRequest.with {
            $0.id = next.id
            $0.server = next
        }
        Task { await library.save(host, .mcpPut, request) }
    }
}
