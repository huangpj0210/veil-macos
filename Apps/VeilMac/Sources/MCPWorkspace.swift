import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Built-in Browser MCP Workspace

struct MCPBuiltinWorkspace: View {
    @Environment(HostStore.self) private var host
    let server: VPBuiltinMcpServer
    let hasExternalServers: Bool
    let onAddServer: () -> Void
    let onOpenImport: () -> Void
    let onOpenCatalog: () -> Void

    @State private var toolQuery = ""
    @State private var copiedTool: String?

    private var library: AgentLibraryModel { host.agentLibrary }

    private var assignedProviders: [VPProviderInstance] {
        AgentOrder.sorted(server.instanceIds.compactMap { host.shell.providers[$0] })
    }

    private var excludedProviders: [VPProviderInstance] {
        let assigned = Set(server.instanceIds)
        return AgentOrder.sorted(library.catalog.environments.compactMap { env in
            assigned.contains(env.instanceID) ? nil : host.shell.providers[env.instanceID]
        })
    }

    private var filteredTools: [String] {
        let q = toolQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return server.tools }
        return server.tools.filter { name in
            if name.localizedCaseInsensitiveContains(q) { return true }
            if let desc = Self.toolDescription(name) {
                return desc.localizedCaseInsensitiveContains(q)
            }
            return false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !hasExternalServers {
                    emptyExternalInviteCard
                }
                heroCard
                instancesCard
                toolsCard
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    private var emptyExternalInviteCard: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("mcp.empty.banner.title")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("library.mcp.hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            HStack(spacing: 8) {
                if !library.catalog.mcpCatalog.isEmpty {
                    Button("mcp.catalog.browse", action: onOpenCatalog)
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(host.connection != .connected || library.saving)
                }
                Button("library.paste", action: onOpenImport)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected || library.saving)
                Button("library.add", action: onAddServer)
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected || library.saving)
            }
        }
        .padding(16)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "globe")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("library.builtin")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(verbatim: server.name)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                        mcpBadge(
                            server.available ? "library.builtin.automatic" : "mcp.status.unavailable",
                            tint: server.available ? VeilTheme.added : VeilTheme.warning
                        )
                    }
                    Text("library.builtin.detail")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                if server.available {
                    if library.testing.contains(server.name) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("library.test") {
                            Task { await library.test(host, id: server.name) }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(host.connection != .connected)
                        .accessibilityIdentifier("mcp.builtin.test")
                    }
                }
            }

            if !server.available {
                mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                    Text("library.builtin.unavailable")
                }
            } else if server.tools.isEmpty {
                mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.warning) {
                    Text("library.builtin.noTools")
                }
            } else if let result = library.results[server.name] {
                switch result {
                case .success(let tools):
                    mcpCalloutBanner(icon: "checkmark.circle.fill", tint: VeilTheme.added, checkedAt: library.testedAt[server.name]) {
                        Text("library.tools \(tools.count)")
                    }
                case .failure(let failure):
                    mcpCalloutBanner(icon: "xmark.octagon.fill", tint: VeilTheme.danger, checkedAt: library.testedAt[server.name]) {
                        Text(verbatim: VeilLabels.error(failure.error))
                    }
                }
            }
        }
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var instancesCard: some View {
        let envs = Dictionary(uniqueKeysWithValues: library.catalog.environments.map { ($0.instanceID, $0) })
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("mcp.builtin.instances \(assignedProviders.count)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 8)
                Text("mcp.builtin.instances_hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }

            if assignedProviders.isEmpty {
                Text("library.no.compatible")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
                    ForEach(assignedProviders, id: \.id) { provider in
                        let env = envs[provider.id]
                        let transportKey: LocalizedStringKey = (env?.http == true) ? "mcp.transport.http_full" : "mcp.transport.stdio_bridge"
                        HStack(spacing: 10) {
                            AgentLogo(provider.driver, size: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: VeilLabels.instance(provider))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.primaryText)
                                    .lineLimit(1)
                                Text(transportKey)
                                    .font(.system(size: 11))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            Spacer(minLength: 4)
                            Circle()
                                .fill(server.available ? VeilTheme.added : VeilTheme.warning)
                                .frame(width: 6, height: 6)
                        }
                        .padding(10)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                        .help(VeilLabels.instance(provider) + " · " + VeilLabels.providerState(provider))
                    }
                }
            }

            if !excludedProviders.isEmpty {
                HStack(spacing: 8) {
                    Text("mcp.builtin.excluded_label")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    FlowWrap(spacing: 6) {
                        ForEach(excludedProviders, id: \.id) { provider in
                            let env = envs[provider.id]
                            let reason: String = {
                                if let env, !env.isolated, !env.reason.isEmpty {
                                    return VeilLabels.error(VPVeilError(code: env.reason))
                                }
                                return String(localized: "mcp.incompatible.no_mcp")
                            }()
                            HStack(spacing: 5) {
                                Text(verbatim: VeilLabels.instance(provider))
                                    .fontWeight(.medium)
                                    .foregroundStyle(VeilTheme.primaryText)
                                Text(verbatim: "· \(reason)")
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            .font(.system(size: 11.5))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var toolsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("mcp.builtin.tools_title \(server.tools.count)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("mcp.tools.copy_hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 8)
                if !server.tools.isEmpty {
                    mcpSearchField(text: $toolQuery, placeholder: "mcp.tools.search")
                        .frame(maxWidth: 220)
                }
            }

            if server.tools.isEmpty {
                Text(server.available ? "library.builtin.noTools" : "library.builtin.unavailable")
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
                        Button {
                            copyToPasteboard(name)
                            copiedTool = name
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(verbatim: name)
                                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(VeilTheme.primaryText)
                                    Spacer(minLength: 4)
                                    Image(systemName: copiedTool == name ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 11))
                                        .foregroundStyle(copiedTool == name ? VeilTheme.added : VeilTheme.tertiaryText)
                                }
                                if let desc = Self.toolDescription(name) {
                                    Text(verbatim: desc)
                                        .font(.system(size: 12))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private static func toolDescription(_ name: String) -> String? {
        switch name {
        case "veil_browser_open": String(localized: "mcp.builtin.tool.open")
        case "veil_browser_navigate": String(localized: "mcp.builtin.tool.navigate")
        case "veil_browser_pages": String(localized: "mcp.builtin.tool.pages")
        case "veil_browser_snapshot": String(localized: "mcp.builtin.tool.snapshot")
        case "veil_browser_act": String(localized: "mcp.builtin.tool.act")
        case "veil_browser_screenshot": String(localized: "mcp.builtin.tool.screenshot")
        case "veil_browser_record": String(localized: "mcp.builtin.tool.record")
        case "veil_browser_console": String(localized: "mcp.builtin.tool.console")
        case "veil_browser_handoff": String(localized: "mcp.builtin.tool.handoff")
        case "veil_browser_finish": String(localized: "mcp.builtin.tool.finish")
        case "veil_browser_query": String(localized: "mcp.builtin.tool.query")
        case "veil_browser_inspect": String(localized: "mcp.builtin.tool.inspect")
        case "veil_browser_viewport": String(localized: "mcp.builtin.tool.viewport")
        case "veil_browser_present": String(localized: "mcp.builtin.tool.present")
        case "veil_browser_clipboard": String(localized: "mcp.builtin.tool.clipboard")
        case "veil_browser_assets": String(localized: "mcp.builtin.tool.assets")
        case "veil_browser_read": String(localized: "mcp.builtin.tool.read")
        case "veil_browser_webmcp": String(localized: "mcp.builtin.tool.webmcp")
        case "veil_browser_eval": String(localized: "mcp.builtin.tool.eval")
        case "veil_thread_read": String(localized: "mcp.builtin.tool.thread_read")
        case "veil_wait_start": String(localized: "mcp.builtin.tool.wait_start")
        case "veil_wait_list": String(localized: "mcp.builtin.tool.wait_list")
        case "veil_wait_cancel": String(localized: "mcp.builtin.tool.wait_cancel")
        case "veil_wait_transfer": String(localized: "mcp.builtin.tool.wait_transfer")
        case "veil_window_run": String(localized: "mcp.builtin.tool.window_run")
        case "veil_share": String(localized: "mcp.builtin.tool.share")
        case "veil_share_show": String(localized: "mcp.builtin.tool.share_show")
        case "veil_task_create": String(localized: "mcp.builtin.tool.task_create")
        case "veil_task_list": String(localized: "mcp.builtin.tool.task_list")
        case "veil_task_update": String(localized: "mcp.builtin.tool.task_update")
        case "veil_task_slots": String(localized: "mcp.builtin.tool.task_slots")
        case "veil_schedule_create": String(localized: "mcp.builtin.tool.schedule_create")
        case "veil_schedule_list": String(localized: "mcp.builtin.tool.schedule_list")
        case "veil_schedule_update": String(localized: "mcp.builtin.tool.schedule_update")
        case "veil_schedule_delete": String(localized: "mcp.builtin.tool.schedule_delete")
        case "veil_secret_exec": String(localized: "mcp.builtin.tool.secret_exec")
        default: nil
        }
    }
}

// MARK: - Shared MCP Helpers

func mcpBadge(_ key: LocalizedStringKey, tint: Color) -> some View {
    Text(key)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.12), in: Capsule())
}

func mcpSearchField(text: Binding<String>, placeholder: LocalizedStringKey) -> some View {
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

func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}
