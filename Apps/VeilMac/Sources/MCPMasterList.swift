import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct MCPMasterList: View {
    @Environment(HostStore.self) private var host
    @Binding var search: String
    @Binding var filter: MCPFilter
    @Binding var selection: MCPSelection
    let builtinGroups: [VPBuiltinMcpGroup]
    let servers: [VPMcpServer]
    let policyForGroup: (VPBuiltinMcpGroup) -> VPBuiltinMcpPolicy
    let onAddServer: () -> Void

    @State private var showTrustDetail = false

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }
    private var allServers: [VPMcpServer] { catalog.servers }

    private var totalItemCount: Int {
        (catalog.hasBuiltinMcp ? VPBuiltinMcpGroup.allCases.count : 0) + allServers.count
    }

    private var enabledItemCount: Int {
        let builtinEnabled = catalog.hasBuiltinMcp
            ? VPBuiltinMcpGroup.allCases.filter { policyForGroup($0).isActiveAnywhere }.count
            : 0
        return builtinEnabled + allServers.filter(\.isActiveAnywhere).count
    }

    private var errorItemCount: Int {
        let builtinDown = (catalog.hasBuiltinMcp && !catalog.builtinMcp.available) ? 1 : 0
        let serverErrs = allServers.filter { isFailure($0.id) }.count
        return builtinDown + serverErrs
    }

    private var builtinCount: Int {
        catalog.hasBuiltinMcp ? VPBuiltinMcpGroup.allCases.count : 0
    }

    private var stdioCount: Int {
        builtinCount + allServers.filter { $0.isCompat || !$0.isRemote }.count
    }

    private var httpCount: Int {
        builtinCount + allServers.filter { $0.isCompat || $0.isRemote }.count
    }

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

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        filterPill(.all, count: totalItemCount)
                        filterPill(.enabled, count: enabledItemCount)
                        filterPill(.error, count: errorItemCount, alert: errorItemCount > 0)
                        filterPill(.builtin, count: builtinCount)
                        filterPill(.stdio, count: stdioCount)
                        filterPill(.http, count: httpCount)
                    }
                }
            }
            .padding(10)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if builtinGroups.isEmpty && servers.isEmpty {
                        emptyStateCard
                    } else {
                        ForEach(builtinGroups) { group in
                            builtinRow(group)
                        }
                        ForEach(servers, id: \.id) { server in
                            serverRow(server)
                        }
                    }
                }
                .padding(8)
            }

            Divider()
            footer
        }
        .frame(width: 288)
        .frame(maxHeight: .infinity)
        .background(VeilTheme.sidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(VeilTheme.separator)
                .frame(width: 1)
                .allowsHitTesting(false)
        }
    }

    private func filterPill(_ value: MCPFilter, count: Int, alert: Bool = false) -> some View {
        let active = filter == value
        let tint: Color = active ? VeilTheme.primaryText : (alert ? VeilTheme.danger : VeilTheme.secondaryText)
        let bg: Color = active ? VeilTheme.surfaceRaised : (alert ? VeilTheme.danger.opacity(0.1) : Color.clear)
        let border: Color = active ? VeilTheme.border : (alert ? VeilTheme.danger.opacity(0.28) : Color.clear)

        return Button {
            filter = value
        } label: {
            HStack(spacing: 3) {
                Text(value.label)
                Text(verbatim: "\(count)")
                    .monospacedDigit()
                    .foregroundStyle(active ? VeilTheme.primaryText : (alert ? VeilTheme.danger : VeilTheme.tertiaryText))
            }
            .font(.system(size: 11.5, weight: (active || alert) ? .semibold : .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(bg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(border))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func builtinRow(_ group: VPBuiltinMcpGroup) -> some View {
        let builtin = catalog.builtinMcp
        let policy = policyForGroup(group)
        let tools = VPBuiltinMcpGroup.tools(in: group, from: builtin.tools)
        let selected = selection == .builtin(group)
        let isTesting = library.testing.contains(builtin.name)
        let compatEnvs = catalog.environments.filter { $0.isolated && ($0.http || $0.stdio) }
        let enabledInstances = compatEnvs.filter { !policy.excludedInstances.contains($0.instanceID) }.count
        let enabledProjCount = policy.projectOverrides.values.filter { $0 }.count
        let available = builtin.available && !tools.isEmpty

        let dotTint: Color = {
            if !policy.isActiveAnywhere { return VeilTheme.tertiaryText }
            if !available { return VeilTheme.warning }
            if isFailure(builtin.name) { return VeilTheme.danger }
            return VeilTheme.added
        }()

        let scopeText: String = {
            if policy.enabled {
                return String(localized: "mcp.row.instances \(enabledInstances) \(compatEnvs.count)")
            } else if enabledProjCount > 0 {
                return String(localized: "mcp.row.projects_only \(enabledProjCount)")
            }
            return String(localized: "mcp.status.disabled")
        }()

        let scopeTint: Color = policy.enabled ? VeilTheme.secondaryText : (enabledProjCount > 0 ? VeilTheme.accent : VeilTheme.warning)

        return Button {
            selection = .builtin(group)
        } label: {
            masterRowBody(
                icon: group.iconName,
                highlighted: true,
                name: group.localizedTitle,
                tag: "mcp.transport.builtin_tag",
                isTesting: isTesting,
                dotTint: dotTint,
                scopeText: scopeText,
                scopeTint: scopeTint,
                hasSecrets: false,
                trailingText: available ? String(localized: "mcp.row.tools \(tools.count)") : String(localized: "mcp.status.unavailable"),
                trailingTint: available ? VeilTheme.secondaryText : VeilTheme.warning,
                selected: selected,
                dimmed: !policy.isActiveAnywhere
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mcp.builtin.\(group.rawValue)")
    }

    private func serverRow(_ server: VPMcpServer) -> some View {
        let selected = selection == .server(server.id)
        let isTesting = library.testing.contains(server.id)
        let compatEnvs = catalog.environments.filter { server.supports($0) }
        let enabledInstances = compatEnvs.filter { !server.excludedInstances.contains($0.instanceID) }.count
        let enabledProjCount = server.projectOverrides.values.filter { $0 }.count
        let result = library.results[server.id]

        let dotTint: Color = {
            if !server.isActiveAnywhere { return VeilTheme.tertiaryText }
            switch result {
            case .success: return VeilTheme.added
            case .failure: return VeilTheme.danger
            case nil: return VeilTheme.tertiaryText
            }
        }()

        let scopeText: String = {
            if case .failure = result, server.isActiveAnywhere {
                return String(localized: "mcp.status.failed")
            } else if server.enabled {
                return String(localized: "mcp.row.instances \(enabledInstances) \(compatEnvs.count)")
            } else if enabledProjCount > 0 {
                return String(localized: "mcp.row.projects_only \(enabledProjCount)")
            }
            return String(localized: "mcp.status.disabled")
        }()

        let scopeTint: Color = {
            if case .failure = result, server.isActiveAnywhere { return VeilTheme.danger }
            if server.enabled { return VeilTheme.secondaryText }
            if enabledProjCount > 0 { return VeilTheme.accent }
            return VeilTheme.warning
        }()

        let trailingText: String = {
            switch result {
            case .success(let tools): return String(localized: "mcp.row.tools \(tools.count)")
            case .failure: return String(localized: "mcp.row.diagnose")
            case nil: return String(localized: "mcp.row.untested")
            }
        }()

        let trailingTint: Color = {
            switch result {
            case .success: return VeilTheme.secondaryText
            case .failure: return VeilTheme.danger
            case nil: return VeilTheme.tertiaryText
            }
        }()

        return Button {
            selection = .server(server.id)
        } label: {
            masterRowBody(
                icon: server.isCompat ? "bolt.shield" : (server.isRemote ? "cloud" : "terminal"),
                highlighted: server.isCompat,
                name: server.name,
                tag: server.isCompat ? "mcp.transport.compat_tag" : (server.isRemote ? "mcp.transport.http_tag" : "mcp.transport.stdio_tag"),
                isTesting: isTesting,
                dotTint: dotTint,
                scopeText: scopeText,
                scopeTint: scopeTint,
                hasSecrets: !server.secretKeys.isEmpty,
                trailingText: trailingText,
                trailingTint: trailingTint,
                selected: selected,
                dimmed: !server.isActiveAnywhere
            )
        }
        .buttonStyle(.plain)
    }

    private func masterRowBody(
        icon: String,
        highlighted: Bool,
        name: String,
        tag: LocalizedStringKey,
        isTesting: Bool,
        dotTint: Color,
        scopeText: String,
        scopeTint: Color,
        hasSecrets: Bool,
        trailingText: String,
        trailingTint: Color,
        selected: Bool,
        dimmed: Bool
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(highlighted ? VeilTheme.accent : VeilTheme.secondaryText)
                .frame(width: 32, height: 32)
                .background(highlighted ? VeilTheme.accent.opacity(0.12) : VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    Text(verbatim: name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Text(tag)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(highlighted ? VeilTheme.accent : VeilTheme.secondaryText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(highlighted ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    Spacer(minLength: 4)
                    if isTesting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(dotTint).frame(width: 6, height: 6)
                    }
                }

                HStack(spacing: 6) {
                    Text(verbatim: scopeText)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(scopeTint)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if hasSecrets {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    Text(verbatim: trailingText)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(trailingTint)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .opacity(dimmed ? 0.72 : 1)
        .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.accent.opacity(0.55), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
    }

    private var emptyStateCard: some View {
        VStack(spacing: 8) {
            Text(totalItemCount == 0 ? "library.mcp.empty" : "mcp.filter.empty")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            if filter != .all || !search.isEmpty {
                Button("mcp.filter.reset") {
                    filter = .all
                    search = ""
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.link)
            } else {
                Button("library.add", action: onAddServer)
                    .buttonStyle(PrimaryCapsuleStyle())
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(VeilTheme.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .padding(.top, 4)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                showTrustDetail.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.added)
                    Text("mcp.footer.title")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    Text(showTrustDetail ? "mcp.footer.less" : "mcp.footer.more")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showTrustDetail {
                Text("mcp.footer.body")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func isFailure(_ id: String) -> Bool {
        if case .failure = library.results[id] { return true }
        return false
    }
}
