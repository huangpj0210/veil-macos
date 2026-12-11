import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension MCPExternalServerWorkspace {
    // MARK: Tab 1 — Compatible & Incompatible Agents

    var agentsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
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
                if !compatibleProviders.isEmpty {
                    HStack(spacing: 8) {
                        Button("mcp.agents.select_all") {
                            updateServer { $0.excludedInstances = [] }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(!server.isActiveAnywhere || library.saving || enabledCompatibleCount == compatibleEnvs.count)

                        Button("mcp.agents.exclude_all") {
                            let allCompatIDs = compatibleEnvs.map(\.instanceID).sorted()
                            updateServer { $0.excludedInstances = allCompatIDs }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(!server.isActiveAnywhere || library.saving || enabledCompatibleCount == 0)
                    }
                }
            }

            if !server.isActiveAnywhere {
                mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                    Text("mcp.disabled.banner")
                }
            }

            if compatibleProviders.isEmpty {
                Text("library.no.compatible")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 8)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 10)], spacing: 10) {
                    ForEach(compatibleProviders, id: \.0.id) { provider, env in
                        let included = !server.excludedInstances.contains(env.instanceID)
                        Toggle(isOn: Binding(
                            get: { included },
                            set: { _ in toggleInstance(env.instanceID) }
                        )) {
                            HStack(spacing: 9) {
                                AgentLogo(provider.driver, size: 18)
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(verbatim: VeilLabels.instance(provider))
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(VeilTheme.primaryText)
                                        .lineLimit(1)
                                    Text(included ? "mcp.agent.included" : "mcp.agent.excluded")
                                        .font(.system(size: 11))
                                        .foregroundStyle(included ? VeilTheme.added : VeilTheme.secondaryText)
                                }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(library.saving || !server.isActiveAnywhere)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                        .opacity(server.isActiveAnywhere ? 1 : 0.6)
                    }
                }
            }

            if !incompatibleProviders.isEmpty {
                Divider().padding(.top, 4)
                DisclosureGroup("mcp.incompatible.title \(incompatibleProviders.count)", isExpanded: $showIncompatible) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10)], spacing: 8) {
                        ForEach(incompatibleProviders, id: \.0.id) { provider, env in
                            HStack(spacing: 8) {
                                AgentLogo(provider.driver, size: 16)
                                Text(verbatim: VeilLabels.instance(provider))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                Text(verbatim: server.incompatibilityReason(for: env))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .multilineTextAlignment(.trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
            }
        }
    }

    // MARK: Tab 1b — Per-Project Overrides

    var projectsTab: some View {
        ProjectOverridesEditor(
            globalEnabled: server.enabled,
            overrides: server.projectOverrides,
            projects: Array(host.shell.projects.values),
            disabled: library.saving || host.connection != .connected,
            onChange: { updated in
                updateServer { $0.projectOverrides = updated }
            }
        )
    }

    // MARK: Tab 2 — Tools & Connection Test

    var toolsTab: some View {
        let isTesting = library.testing.contains(server.id)
        let q = toolQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 14) {
            switch library.results[server.id] {
            case .success(let tools):
                let visible = q.isEmpty ? tools : tools.filter { $0.localizedCaseInsensitiveContains(q) }
                mcpCalloutBanner(icon: "checkmark.circle.fill", tint: VeilTheme.added, checkedAt: library.testedAt[server.id]) {
                    HStack {
                        Text("library.tools \(tools.count)")
                        Spacer(minLength: 8)
                        Button("mcp.retest") {
                            Task { await library.test(host, id: server.id) }
                        }
                        .buttonStyle(.plain)
                        .underline()
                        .disabled(isTesting || host.connection != .connected)
                    }
                }

                if !tools.isEmpty {
                    HStack {
                        Text("mcp.tools.copy_hint")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer(minLength: 8)
                        mcpSearchField(text: $toolQuery, placeholder: "mcp.tools.search")
                            .frame(maxWidth: 220)
                    }

                    if visible.isEmpty {
                        Text("mcp.tools.search_empty")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    } else {
                        FlowWrap(spacing: 8) {
                            ForEach(visible, id: \.self) { tool in
                                Button {
                                    copyToPasteboard(tool)
                                    copiedTool = tool
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(verbatim: tool)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(VeilTheme.primaryText)
                                        Image(systemName: copiedTool == tool ? "checkmark" : "doc.on.doc")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(copiedTool == tool ? VeilTheme.added : VeilTheme.tertiaryText)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            case .failure(let failure):
                VStack(alignment: .leading, spacing: 10) {
                    mcpCalloutBanner(icon: "xmark.octagon.fill", tint: VeilTheme.danger, checkedAt: library.testedAt[server.id]) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("mcp.test.failed_title").fontWeight(.semibold)
                            Text(verbatim: VeilLabels.error(failure.error))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 8) {
                        Button("mcp.retest") {
                            Task { await library.test(host, id: server.id) }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(isTesting || host.connection != .connected)
                        Button("mcp.config.edit") { onEdit(server) }
                            .buttonStyle(SecondaryCapsuleStyle())
                    }
                }
            case nil:
                VStack(spacing: 10) {
                    Text("mcp.tools.untested_title")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("mcp.tools.untested_hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .multilineTextAlignment(.center)
                    Button {
                        Task { await library.test(host, id: server.id) }
                    } label: {
                        HStack(spacing: 6) {
                            if isTesting { ProgressView().controlSize(.mini) }
                            Text(isTesting ? "mcp.testing" : "library.test")
                        }
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(isTesting || host.connection != .connected)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            }
        }
    }

    // MARK: Tab 3 — Connection Config & Keychain Secrets

    var configTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("mcp.config.title")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("mcp.config.subtitle")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 8)
                Button("mcp.config.edit") { onEdit(server) }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(library.saving || host.connection != .connected)
            }

            VStack(alignment: .leading, spacing: 0) {
                configRow("library.transport") {
                    Text(server.isCompat ? "mcp.transport.compat_full" : (server.isRemote ? "mcp.transport.http_full" : "library.stdio"))
                        .font(.system(size: 12.5, weight: .medium))
                }
                Divider()
                if server.isCompat {
                    configRow("mcp.config.compat_service") {
                        Text(verbatim: server.compatID)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if server.compatID == "figma" {
                        Divider()
                        configRow("mcp.config.compat_mode") {
                            Text(server.compatOptions["mode"] == "desktop" ? "mcp.catalog.figma.mode.desktop" : "mcp.catalog.figma.mode.api")
                                .font(.system(size: 12.5))
                        }
                    }
                    Divider()
                    configRow("mcp.config.compat_upstream") {
                        Text(verbatim: server.fullEndpoint)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                } else if server.isRemote {
                    configRow("library.url") {
                        Text(verbatim: server.url)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                } else {
                    configRow("library.command") {
                        Text(verbatim: server.command)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Divider()
                    configRow("mcp.config.args \(server.arguments.count)") {
                        if server.arguments.isEmpty {
                            Text("mcp.config.no_args")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                        } else {
                            FlowWrap(spacing: 6) {
                                ForEach(Array(server.arguments.enumerated()), id: \.offset) { index, arg in
                                    HStack(spacing: 5) {
                                        Text(verbatim: "#\(index + 1)")
                                            .foregroundStyle(VeilTheme.tertiaryText)
                                        Text(verbatim: arg)
                                            .foregroundStyle(VeilTheme.primaryText)
                                            .textSelection(.enabled)
                                    }
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                                }
                            }
                        }
                    }
                }
            }
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))

            VStack(alignment: .leading, spacing: 8) {
                Text(LocalizedStringKey(server.isCompat ? "mcp.config.compat_secrets" : (server.isRemote ? "library.headers" : "library.env")))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)

                if server.secretKeys.isEmpty {
                    Text("mcp.config.no_secrets")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(server.secretKeys.enumerated()), id: \.element) { idx, key in
                            if idx > 0 { Divider() }
                            HStack(spacing: 10) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                Text(verbatim: key)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .textSelection(.enabled)
                                Spacer(minLength: 8)
                                mcpBadge("library.saved", tint: VeilTheme.added)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                        }
                    }
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                }

                Text("library.secrets")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func configRow<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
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
}
