import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Built-in Functional MCP Workspace

struct MCPBuiltinGroupWorkspace: View {
    @Environment(HostStore.self) private var host
    let group: VPBuiltinMcpGroup
    let builtin: VPBuiltinMcpServer
    let policy: VPBuiltinMcpPolicy
    @Binding var activeTab: MCPInspectorTab

    @State private var toolQuery = ""
    @State private var copiedTool: String?
    @State private var showIncompatible = false

    private var library: AgentLibraryModel { host.agentLibrary }

    private var groupTools: [String] {
        VPBuiltinMcpGroup.tools(in: group, from: builtin.tools)
    }

    private var filteredTools: [String] {
        let q = toolQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return groupTools }
        return groupTools.filter { BuiltinToolLabel.matches($0, query: q) }
    }

    private var emptyToolsMessage: LocalizedStringKey {
        if !builtin.available { return "library.builtin.unavailable" }
        return group == .browser ? "mcp.builtin.group.browser.noTools" : "mcp.builtin.tools.empty"
    }

    private var compatibleEnvs: [VPAgentEnvironment] {
        library.catalog.environments.filter { $0.isolated && ($0.http || $0.stdio) }
    }

    private var incompatibleEnvs: [VPAgentEnvironment] {
        library.catalog.environments.filter { !($0.isolated && ($0.http || $0.stdio)) }
    }

    private var compatibleProviders: [(VPProviderInstance, VPAgentEnvironment)] {
        let map = Dictionary(uniqueKeysWithValues: compatibleEnvs.map { ($0.instanceID, $0) })
        return AgentOrder.sorted(compatibleEnvs.compactMap { host.shell.providers[$0.instanceID] })
            .compactMap { provider in map[provider.id].map { (provider, $0) } }
    }

    private var incompatibleProviders: [(VPProviderInstance, VPAgentEnvironment)] {
        let map = Dictionary(uniqueKeysWithValues: incompatibleEnvs.map { ($0.instanceID, $0) })
        return AgentOrder.sorted(incompatibleEnvs.compactMap { host.shell.providers[$0.instanceID] })
            .compactMap { provider in map[provider.id].map { (provider, $0) } }
    }

    private var enabledCompatibleCount: Int {
        compatibleEnvs.filter { !policy.excludedInstances.contains($0.instanceID) }.count
    }

    private var isAvailable: Bool {
        builtin.available && !groupTools.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                heroHeader
                mcpInspectorTabBar(
                    activeTab: $activeTab,
                    scopeBadge: scopeBadge,
                    toolsBadge: "\(groupTools.count)",
                    configLabel: "mcp.tab.builtin_config",
                    configBadge: nil
                )
                tabBody
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: group) {
            toolQuery = ""
            copiedTool = nil
        }
    }

    private var scopeBadge: String {
        let base = "\(enabledCompatibleCount)/\(compatibleEnvs.count)"
        return policy.projectOverrides.isEmpty ? base : "\(base) · +\(policy.projectOverrides.count)"
    }

    private var heroHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                MCPIcon(artwork: group.artwork, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 10) {
                        FlowWrap(spacing: 7) {
                            Text(group.title)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(VeilTheme.primaryText)
                            mcpBadge("mcp.transport.builtin_full", tint: VeilTheme.link)
                            if isAvailable {
                                mcpBadge("mcp.status.ready_tools \(groupTools.count)", tint: VeilTheme.added)
                            } else {
                                mcpBadge("mcp.status.unavailable", tint: VeilTheme.warning)
                            }
                            if !policy.isActiveAnywhere {
                                mcpBadge("mcp.status.disabled", tint: VeilTheme.warning)
                            }
                        }
                        groupControls.fixedSize()
                    }

                    Text(group.summary)
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    Group {
                        if policy.enabled {
                            Text("mcp.hero.active_summary \(enabledCompatibleCount) \(compatibleEnvs.count)")
                        } else if policy.isActiveAnywhere {
                            Text("mcp.hero.project_only_summary")
                        } else {
                            Text("mcp.hero.disabled_summary")
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                }
            }

            if !isAvailable {
                mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                    Text(emptyToolsMessage)
                }
            }
        }
    }

    private var groupControls: some View {
        HStack(spacing: 8) {
            Toggle("library.enabled", isOn: Binding(
                get: { policy.enabled },
                set: { value in updatePolicy { $0.enabled = value } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(library.saving || host.connection != .connected)

            if builtin.available {
                if library.testing.contains(builtin.name) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("mcp.builtin.verify_channel") {
                        activeTab = .tools
                        Task { await library.test(host, id: builtin.name) }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                    .accessibilityIdentifier("mcp.builtin.test")
                }
            }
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

    private var scopeTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !policy.isActiveAnywhere {
                mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                    Text("mcp.disabled.banner")
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                mcpScopeTabHeader(
                    hasCompatibleProviders: !compatibleProviders.isEmpty,
                    selectAllDisabled: !policy.isActiveAnywhere || library.saving || enabledCompatibleCount == compatibleEnvs.count,
                    excludeAllDisabled: !policy.isActiveAnywhere || library.saving || enabledCompatibleCount == 0,
                    onSelectAll: { updatePolicy { $0.excludedInstances = [] } },
                    onExcludeAll: {
                        let allCompatIDs = compatibleEnvs.map(\.instanceID).sorted()
                        updatePolicy { $0.excludedInstances = allCompatIDs }
                    }
                )

                if compatibleProviders.isEmpty {
                    Text("library.no.compatible")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.vertical, 8)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                        ForEach(compatibleProviders, id: \.0.id) { provider, env in
                            let included = !policy.excludedInstances.contains(env.instanceID)
                            mcpAgentSwitchCard(
                                provider: provider,
                                included: included,
                                transportKey: env.http ? "mcp.transport.http_direct" : "mcp.transport.stdio_bridge",
                                disabled: library.saving || !policy.isActiveAnywhere,
                                onToggle: { toggleInstance(env.instanceID) }
                            )
                        }
                    }
                }

                if !incompatibleProviders.isEmpty {
                    Divider().padding(.top, 2)
                    DisclosureGroup("mcp.incompatible.title \(incompatibleProviders.count)", isExpanded: $showIncompatible) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10)], spacing: 8) {
                            ForEach(incompatibleProviders, id: \.0.id) { provider, env in
                                let reason = (!env.isolated && !env.reason.isEmpty)
                                    ? VeilLabels.error(VPVeilError(code: env.reason))
                                    : String(localized: "mcp.incompatible.no_mcp")
                                mcpIncompatibleRow(provider: provider, reason: reason)
                            }
                        }
                        .padding(.top, 8)
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            .padding(18)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))

            ProjectOverridesEditor(
                globalEnabled: policy.enabled,
                overrides: policy.projectOverrides,
                projects: Array(host.shell.projects.values),
                disabled: library.saving || host.connection != .connected,
                onChange: { updated in
                    updatePolicy { $0.projectOverrides = updated }
                }
            )
            .padding(18)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var toolsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let result = library.results[builtin.name] {
                switch result {
                case .success(let verified):
                    let count = VPBuiltinMcpGroup.tools(in: group, from: verified).count
                    mcpCalloutBanner(icon: "checkmark.circle.fill", tint: VeilTheme.added, checkedAt: library.testedAt[builtin.name]) {
                        Text("library.tools \(count)")
                    }
                case .failure(let failure):
                    mcpCalloutBanner(icon: "xmark.octagon.fill", tint: VeilTheme.danger, checkedAt: library.testedAt[builtin.name]) {
                        Text(verbatim: VeilLabels.error(failure.error))
                    }
                }
            }

            if !groupTools.isEmpty {
                HStack(spacing: 10) {
                    Text("mcp.builtin.tools.copy_hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 8)
                    mcpSearchField(text: $toolQuery, placeholder: "mcp.tools.search")
                        .frame(maxWidth: 220)
                }
            }

            if groupTools.isEmpty {
                Text(emptyToolsMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 12)
            } else if filteredTools.isEmpty {
                Text("mcp.tools.search_empty")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 18)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 10, alignment: .top)], spacing: 10) {
                    ForEach(filteredTools, id: \.self) { name in
                        mcpToolCard(
                            name: name,
                            label: BuiltinToolLabel.byName[name],
                            copied: copiedTool == name,
                            onCopy: {
                                copyToPasteboard(name)
                                copiedTool = name
                            }
                        )
                    }
                }
            }
        }
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var configTab: some View {
        let httpCount = compatibleEnvs.filter(\.http).count
        let stdioCount = compatibleEnvs.filter { !$0.http && $0.stdio }.count
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    MCPIcon(artwork: .mcpBuiltin, size: 28)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("library.builtin")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text("mcp.builtin.channel_subtitle")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    mcpBadge("mcp.builtin.hosted_badge", tint: VeilTheme.link)
                }

                VStack(alignment: .leading, spacing: 0) {
                    mcpSpecRow("mcp.builtin.spec.server") {
                        Text(verbatim: builtin.name)
                            .font(.system(size: 12.5, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Divider()
                    mcpSpecRow("mcp.builtin.spec.group") {
                        Text(group.title)
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    Divider()
                    mcpSpecRow("mcp.builtin.spec.tools") {
                        Text("library.builtin.count \(groupTools.count)")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                    }
                    Divider()
                    mcpSpecRow("mcp.builtin.spec.matrix") {
                        Text("mcp.builtin.spec.matrix_value \(httpCount) \(stdioCount)")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
            .padding(18)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))

            VStack(alignment: .leading, spacing: 8) {
                Label("mcp.builtin.policy_title", systemImage: "lock.shield")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text(group.policyKey)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private func toggleInstance(_ instanceID: String) {
        updatePolicy { next in
            var ids = Set(next.excludedInstances)
            if !ids.insert(instanceID).inserted {
                ids.remove(instanceID)
            }
            next.excludedInstances = ids.sorted()
        }
    }

    private func updatePolicy(_ mutate: (inout VPBuiltinMcpPolicy) -> Void) {
        var next = policy
        next.groupID = group.rawValue
        mutate(&next)
        let request = VPLibraryRequest.with {
            $0.builtinPolicy = next
        }
        Task { await library.save(host, .mcpBuiltinPut, request) }
    }
}

// MARK: - Shared MCP UI Helpers

func mcpBadge(_ key: LocalizedStringKey, tint: Color) -> some View {
    Text(key)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.12), in: Capsule())
}

@MainActor func mcpSearchField(text: Binding<String>, placeholder: LocalizedStringKey) -> some View {
    HStack(spacing: 6) {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
        if !text.wrappedValue.isEmpty {
            Button { text.wrappedValue = "" } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
        }
    }
    .padding(.horizontal, 9)
    .padding(.vertical, 5)
    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
}

func mcpCalloutBanner<Content: View>(
    icon: String,
    tint: Color,
    checkedAt: Date? = nil,
    @ViewBuilder content: () -> Content
) -> some View {
    HStack(alignment: .top, spacing: 9) {
        Image(systemName: icon)
            .font(.system(size: 13))
            .foregroundStyle(tint)
            .padding(.top, 1)
        content()
            .font(.system(size: 12.5))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let checkedAt {
            Text(verbatim: checkedAt.formatted(date: .omitted, time: .standard))
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(tint.opacity(0.85))
        }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 10)
    .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.25)))
}

@MainActor func mcpInspectorTabBar(
    activeTab: Binding<MCPInspectorTab>,
    scopeBadge: String,
    toolsBadge: String?,
    configLabel: LocalizedStringKey,
    configBadge: String?
) -> some View {
    VStack(spacing: 0) {
        HStack(spacing: 4) {
            ForEach(MCPInspectorTab.allCases) { tab in
                let selected = activeTab.wrappedValue == tab
                let title: LocalizedStringKey = tab == .config ? configLabel : tab.title
                let badge: String? = switch tab {
                case .scope: scopeBadge
                case .tools: toolsBadge
                case .config: configBadge
                }
                Button {
                    activeTab.wrappedValue = tab
                } label: {
                    HStack(spacing: 5) {
                        Text(title)
                        if let badge {
                            Text(verbatim: badge)
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(badge == "!" ? VeilTheme.danger : (selected ? VeilTheme.primaryText : VeilTheme.tertiaryText))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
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
        Divider()
    }
}

@MainActor func mcpAgentSwitchCard(
    provider: VPProviderInstance,
    included: Bool,
    transportKey: LocalizedStringKey,
    disabled: Bool,
    onToggle: @escaping () -> Void
) -> some View {
    HStack(spacing: 10) {
        AgentLogo(provider.driver, size: 18)
        VStack(alignment: .leading, spacing: 1.5) {
            Text(verbatim: VeilLabels.instance(provider))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(included ? "mcp.agent.included" : "mcp.agent.excluded")
                    .foregroundStyle(included ? VeilTheme.added : VeilTheme.secondaryText)
                Text(verbatim: "·")
                    .foregroundStyle(VeilTheme.tertiaryText)
                Text(transportKey)
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .font(.system(size: 11))
            .lineLimit(1)
        }
        Spacer(minLength: 4)
        Toggle("", isOn: Binding(get: { included }, set: { _ in onToggle() }))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(disabled)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(included ? VeilTheme.accent.opacity(0.35) : VeilTheme.border))
    .opacity(disabled ? 0.6 : 1)
}

@MainActor func mcpIncompatibleRow(provider: VPProviderInstance, reason: String) -> some View {
    HStack(spacing: 8) {
        AgentLogo(provider.driver, size: 16)
        Text(verbatim: VeilLabels.instance(provider))
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(VeilTheme.primaryText)
            .lineLimit(1)
        Spacer(minLength: 6)
        Text(verbatim: reason)
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)
            .multilineTextAlignment(.trailing)
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 8)
    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
}

@MainActor func mcpToolCard(name: String, label: BuiltinToolLabel? = nil, copied: Bool, onCopy: @escaping () -> Void) -> some View {
    Button(action: onCopy) {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: label?.title ?? name)
                    .font(.system(size: 12.5, weight: .semibold, design: label == nil ? .monospaced : .default))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(label == nil ? 1 : 2)
                    .multilineTextAlignment(.leading)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(copied ? VeilTheme.added : VeilTheme.tertiaryText)
            }
            if let label {
                Text(verbatim: name)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: label.summary)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
}

func mcpSpecRow<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
    HStack(alignment: .top, spacing: 12) {
        Text(label)
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.secondaryText)
            .frame(width: 120, alignment: .leading)
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
}

func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

@MainActor
@ViewBuilder
func mcpScopeTabHeader(
    hasCompatibleProviders: Bool,
    selectAllDisabled: Bool,
    excludeAllDisabled: Bool,
    onSelectAll: @escaping () -> Void,
    onExcludeAll: @escaping () -> Void
) -> some View {
    HStack(alignment: .top, spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
            Text("library.assignments")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("library.scope")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 8)
        if hasCompatibleProviders {
            HStack(spacing: 8) {
                Button("mcp.agents.select_all", action: onSelectAll)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(selectAllDisabled)

                Button("mcp.agents.exclude_all", action: onExcludeAll)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(excludeAllDisabled)
            }
        }
    }
}
