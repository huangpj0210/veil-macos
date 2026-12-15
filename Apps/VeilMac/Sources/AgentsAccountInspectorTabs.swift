import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension AgentAccountInspector {
    // MARK: Tab 2 — Model Catalog

    var modelsTab: some View {
        let q = modelQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let showHidden = provider.preferences.showHiddenModels
        let list = provider.models.filter { model in
            (showHidden || !model.hidden)
                && (modelProviderFilter.isEmpty || model.providerID == modelProviderFilter)
                && (q.isEmpty || model.id.localizedCaseInsensitiveContains(q) || model.displayName.localizedCaseInsensitiveContains(q))
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(VeilTheme.secondaryText)
                    TextField(String(localized: "picker.search"), text: $modelQuery).textFieldStyle(.plain)
                    if !modelQuery.isEmpty {
                        Button { modelQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("picker.search.clear"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: 280)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VeilTheme.border))

                if provider.models.contains(where: \.hidden) {
                    Toggle("agents.config.show_hidden", isOn: Binding(
                        get: { provider.preferences.showHiddenModels },
                        set: { next in
                            var prefs = provider.preferences
                            prefs.showHiddenModels = next
                            savePreferences(prefs)
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                }
                Spacer(minLength: 8)
                if !isSynthetic {
                    Button {
                        refreshCatalog()
                    } label: {
                        HStack(spacing: 5) {
                            if refreshingCatalog { ProgressView().controlSize(.mini) }
                            else { Image(systemName: "arrow.clockwise") }
                            Text("picker.catalog.refresh")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(refreshingCatalog || host.connection != .connected)
                }
            }

            if list.isEmpty {
                Text(provider.models.isEmpty ? "agents.models.pending" : "picker.search.empty")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, model in
                        if idx > 0 { Divider() }
                        modelCatalogRow(model)
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    private func modelCatalogRow(_ model: VPModelInfo) -> some View {
        let isConfiguredDefault = provider.preferences.defaultModel == model.id
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: VeilLabels.model(model))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                    if isConfiguredDefault {
                        badgePill("agents.models.configured_default", tint: VeilTheme.accent)
                    } else if model.isDefault {
                        badgePill("agents.detail.default", tint: VeilTheme.secondaryText)
                    }
                    if model.hidden {
                        badgePill("agents.models.hidden", tint: VeilTheme.warning)
                    }
                }
                HStack(spacing: 8) {
                    Text(verbatim: model.id)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                    if !model.efforts.isEmpty {
                        Text(verbatim: model.efforts.map(VeilLabels.effort).joined(separator: " / "))
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    if !model.providerName.isEmpty {
                        Text(verbatim: model.providerName)
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                }
            }
            Spacer(minLength: 8)
            if !isSynthetic && !isConfiguredDefault {
                Button("agents.models.set_default") {
                    chooseDefaultModel(model.id)
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func badgePill(_ key: LocalizedStringKey, tint: Color) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
    }

    // MARK: Tab 3 — Isolation & Host Grants (PRV-14)

    @ViewBuilder var isolationTab: some View {
        let library = host.agentLibrary
        if isSynthetic {
            Text("agents.isolation.replay_note")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
        } else if let error = library.error {
            Text(verbatim: error).font(.system(size: 12.5)).foregroundStyle(VeilTheme.danger)
        } else if let row = environment {
            if row.isolated {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("library.isolated", systemImage: "lock.shield")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(verbatim: row.home)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 8)
                        Button("agents.copy_path") { copy(row.home) }
                            .buttonStyle(SecondaryCapsuleStyle())
                    }
                    .padding(14)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))

                    VStack(alignment: .leading, spacing: 0) {
                        grantRow("library.git", row: row, key: \.gitConfig)
                        Divider()
                        grantRow("library.ssh", row: row, key: \.sshAgent)
                        Divider()
                        grantRow("library.npm", row: row, key: \.npmConfig)
                    }
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                    .disabled(library.saving)

                    Text("library.grants.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            } else {
                Text(verbatim: VeilLabels.error(VPVeilError(code: row.reason)))
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.warning)
            }
        } else if !library.loaded {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else {
            Text("library.no.compatible").font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText)
        }
    }

    private func grantRow(_ label: LocalizedStringKey, row: VPAgentEnvironment,
                          key: WritableKeyPath<VPAgentEnvironment, Bool>) -> some View {
        Toggle(label, isOn: Binding(get: { row[keyPath: key] }, set: { value in
            var changed = row
            changed[keyPath: key] = value
            Task { await host.agentLibrary.save(host, .environmentPut, .with { $0.environment = changed }) }
        }))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Tabs 4–5 — Skills & MCP Scope (PRV-15)

    @ViewBuilder func resourcesTab(_ section: AgentLibrarySection) -> some View {
        let library = host.agentLibrary
        if isSynthetic {
            Text("agents.resources.replay_note")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
        } else if !library.loaded {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                switch section {
                case .skills:
                    skillsBox(skills: library.catalog.skills.filter(\.enabled), supported: environment?.skills ?? true)
                case .mcp:
                    mcpContent
                }

                Text("library.scope")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
    }

    @ViewBuilder private var mcpContent: some View {
        let catalog = host.agentLibrary.catalog
        let service = catalog.builtinMcp
        let supportsHttp = environment?.http ?? (provider.capabilities.mcp == .http)
        let supportsStdio = environment?.stdio ?? (provider.capabilities.mcp != .none)

        if service.instanceIds.contains(provider.id) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("mcp.filter.builtin").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(supportsHttp ? "agents.resources.transport_http" : "agents.resources.transport_stdio")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                ForEach(MCPListItem.items(in: catalog)) { item in
                    if case .builtin(let group, let policy) = item {
                        Divider()
                        builtinGroupRow(group, policy: policy, service: service)
                    }
                }
            }
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        }

        mcpBox(servers: catalog.servers.filter(\.enabled), supportsHttp: supportsHttp, supportsStdio: supportsStdio)
    }

    private func builtinGroupRow(_ group: VPBuiltinMcpGroup, policy: VPBuiltinMcpPolicy,
                                 service: VPBuiltinMcpServer) -> some View {
        let count = VPBuiltinMcpGroup.tools(in: group, from: service.tools).count
        let included = policy.isActiveAnywhere && !policy.excludedInstances.contains(provider.id)
        return HStack(spacing: 10) {
            MCPIcon(artwork: group.artwork, size: 24)
            Text(group.title).fontWeight(.medium)
            Text("library.builtin.count \(count)").foregroundStyle(VeilTheme.secondaryText)
            Spacer()
            if !included {
                Text("mcp.status.disabled").foregroundStyle(VeilTheme.secondaryText)
            } else if !service.available || count == 0 {
                Text("library.builtin.unavailable").foregroundStyle(VeilTheme.warning)
            } else if !policy.enabled {
                Text("mcp.hero.project_only_summary").foregroundStyle(VeilTheme.secondaryText)
            } else {
                Text("library.builtin.automatic").foregroundStyle(VeilTheme.added)
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func skillsBox(skills: [VPSkill], supported: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("library.skills").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("agents.resources.manage") { window.go(.library(.skills)) }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(VeilTheme.link)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if !supported || skills.isEmpty {
                Text(supported ? "library.skills.empty" : "library.no.compatible")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(14)
            } else {
                ForEach(Array(skills.enumerated()), id: \.element.id) { idx, skill in
                    if idx > 0 { Divider() }
                    Toggle(isOn: Binding(
                        get: { !skill.excludedInstances.contains(provider.id) },
                        set: { _ in toggleSkill(skill) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: skill.name).font(.system(size: 12.5, weight: .medium))
                            if !skill.summary.isEmpty {
                                Text(verbatim: skill.summary).font(.system(size: 11.5)).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
                            }
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .disabled(host.agentLibrary.saving)
    }

    private func mcpBox(servers: [VPMcpServer], supportsHttp: Bool, supportsStdio: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("mcp.section.external").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("agents.resources.manage") { window.go(.library(.mcp)) }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(VeilTheme.link)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if servers.isEmpty {
                Text("library.mcp.empty")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(14)
            } else {
                ForEach(Array(servers.enumerated()), id: \.element.id) { idx, server in
                    if idx > 0 { Divider() }
                    let compatible = server.supports(http: supportsHttp, stdio: supportsStdio)
                    let entry = host.agentLibrary.catalog.mcpCatalog.first { $0.compatID == server.compatID }
                    Toggle(isOn: Binding(
                        get: { compatible && !server.excludedInstances.contains(provider.id) },
                        set: { _ in toggleServer(server) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                MCPIcon(artwork: server.artwork, size: 18)
                                Text(verbatim: server.displayName(entry: entry)).font(.system(size: 12.5, weight: .medium))
                                if !compatible {
                                    Text("agents.resources.incompatible")
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(VeilTheme.warning)
                                }
                            }
                            Text(verbatim: server.shortEndpoint)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .disabled(!compatible)
                    .opacity(compatible ? 1 : 0.55)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .disabled(host.agentLibrary.saving)
    }
}
