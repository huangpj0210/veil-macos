import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct MCPMasterList: View {
    @Environment(HostStore.self) private var host
    @Binding var search: String
    @Binding var filter: MCPFilter
    @Binding var selection: MCPSelection
    let showBuiltin: Bool
    let servers: [VPMcpServer]
    let onAddServer: () -> Void
    let onOpenImport: () -> Void
    let onOpenCatalog: () -> Void

    private var library: AgentLibraryModel { host.agentLibrary }
    private var allServers: [VPMcpServer] { library.catalog.servers }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    TextField(String(localized: "mcp.search"), text: $search)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                    if !search.isEmpty {
                        Button { search = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("library.clear"))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))

                HStack(spacing: 4) {
                    filterPill(.all, count: allServers.count)
                    filterPill(.enabled, count: allServers.filter(\.enabled).count)
                    filterPill(.stdio, count: allServers.filter { $0.isCompat || !$0.isRemote }.count)
                    filterPill(.http, count: allServers.filter { $0.isCompat || $0.isRemote }.count)
                }
            }
            .padding(10)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if showBuiltin || !library.catalog.mcpCatalog.isEmpty {
                        sectionHeader("mcp.section.builtin")
                        if showBuiltin {
                            builtinRow(library.catalog.builtinMcp)
                        }
                        if !library.catalog.mcpCatalog.isEmpty {
                            catalogRow()
                        }
                        inboundRow()
                    }
                    sectionHeader("mcp.section.external", trailing: "\(servers.count)")
                        .padding(.top, 8)

                    if allServers.isEmpty {
                        emptySidebarCard
                    } else if servers.isEmpty {
                        Text("mcp.filter.empty")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(servers, id: \.id) { server in
                            serverRow(server)
                        }
                    }
                }
                .padding(10)
            }
            Divider()
            footer
        }
        .frame(width: 280)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(VeilTheme.separator)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
    }

    private func filterPill(_ value: MCPFilter, count: Int) -> some View {
        let active = filter == value
        return Button {
            filter = value
        } label: {
            HStack(spacing: 3) {
                Text(value.label)
                Text(verbatim: "\(count)")
                    .monospacedDigit()
                    .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.tertiaryText)
            }
            .font(.system(size: 11.5, weight: active ? .semibold : .medium))
            .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(active ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ key: LocalizedStringKey, trailing: String? = nil) -> some View {
        HStack {
            Text(key)
            Spacer(minLength: 0)
            if let trailing {
                Text(verbatim: trailing).monospacedDigit()
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(VeilTheme.tertiaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
    }

    private func builtinRow(_ builtin: VPBuiltinMcpServer) -> some View {
        let selected = selection == .builtin
        let isTesting = library.testing.contains(builtin.name)
        let tint: Color = !builtin.available ? VeilTheme.warning : (isFailure(builtin.name) ? VeilTheme.danger : VeilTheme.added)
        return Button {
            selection = .builtin
        } label: {
            HStack(spacing: 10) {
                rowIcon("globe", tint: VeilTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("library.builtin")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle().fill(tint).frame(width: 6, height: 6)
                        }
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: builtin.name)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text("library.builtin.automatic")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if builtin.available {
                            Text("library.builtin.count \(builtin.tools.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.secondaryText)
                        } else {
                            Text("mcp.status.unavailable")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.warning)
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mcp.builtin.disclosure")
    }

    private func catalogRow() -> some View {
        let selected = selection == .catalog
        let entries = library.catalog.mcpCatalog
        let configuredCount = entries.filter { entry in
            allServers.contains { $0.compatID == entry.compatID }
        }.count
        return Button {
            selection = .catalog
        } label: {
            HStack(spacing: 10) {
                rowIcon("sparkles.rectangle.stack", tint: VeilTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("mcp.catalog.sidebar_title")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(verbatim: "\(configuredCount)/\(entries.count)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(configuredCount > 0 ? VeilTheme.added : VeilTheme.secondaryText)
                    }
                    Text("mcp.catalog.zero_node")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mcp.catalog.row")
    }

    private func inboundRow() -> some View {
        let selected = selection == .inbound
        return Button {
            selection = .inbound
        } label: {
            HStack(spacing: 10) {
                rowIcon("arrow.down.left.circle", tint: VeilTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("mcp.inbound.sidebar_title")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Text("mcp.inbound.sidebar_subtitle")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mcp.inbound.row")
    }

    private func serverRow(_ server: VPMcpServer) -> some View {
        let selected = selection == .server(server.id)
        let isTesting = library.testing.contains(server.id)
        let compatEnvs = library.catalog.environments.filter { server.supports($0) }
        let enabledInstances = compatEnvs.filter { !server.excludedInstances.contains($0.instanceID) }.count
        let result = library.results[server.id]
        let dotTint: Color = {
            if !server.isActiveAnywhere { return VeilTheme.tertiaryText }
            switch result {
            case .success: return VeilTheme.added
            case .failure: return VeilTheme.danger
            case nil: return VeilTheme.tertiaryText
            }
        }()

        return Button {
            selection = .server(server.id)
        } label: {
            HStack(spacing: 10) {
                rowIcon(server.isCompat ? "bolt.shield" : (server.isRemote ? "cloud" : "terminal"), tint: server.isCompat ? VeilTheme.accent : VeilTheme.secondaryText)
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text(verbatim: server.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Text(server.isCompat ? "mcp.transport.compat_tag" : (server.isRemote ? "mcp.transport.http_tag" : "mcp.transport.stdio_tag"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Spacer(minLength: 4)
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle().fill(dotTint).frame(width: 6, height: 6)
                        }
                    }
                    Text(verbatim: server.shortEndpoint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        if server.enabled {
                            Text("mcp.row.instances \(enabledInstances) \(compatEnvs.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.tertiaryText)
                        } else if !server.projectOverrides.isEmpty {
                            Text("library.project_overrides.badge \(server.projectOverrides.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.accent)
                        } else {
                            Text("mcp.status.disabled")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.warning)
                        }
                        Spacer(minLength: 4)
                        if !server.secretKeys.isEmpty {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                        if case let .success(tools) = result {
                            Text("mcp.row.tools \(tools.count)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(VeilTheme.added)
                        } else if case .failure = result {
                            Text("mcp.status.failed")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.danger)
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .opacity(server.enabled ? 1 : 0.72)
            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.65), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rowIcon(_ systemName: String, tint: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 30, height: 30)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var emptySidebarCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("library.mcp.empty")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("mcp.empty.sidebar_hint")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if !library.catalog.mcpCatalog.isEmpty {
                    Button("mcp.catalog.browse", action: onOpenCatalog)
                        .buttonStyle(PrimaryCapsuleStyle())
                        .controlSize(.small)
                }
                Button("library.add", action: onAddServer)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .controlSize(.small)
                Button("library.paste", action: onOpenImport)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .controlSize(.small)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.top, 2)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("mcp.footer.title", systemImage: "lock.shield")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("mcp.footer.body")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func isFailure(_ id: String) -> Bool {
        if case .failure = library.results[id] { return true }
        return false
    }
}
