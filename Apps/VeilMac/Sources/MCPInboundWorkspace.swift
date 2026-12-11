import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Modal sheet for configuring Veil's opt-in local Inbound MCP server ("开放给其他应用").
struct MCPInboundSheet: View {
    @Environment(\.dismiss) private var dismiss
    var onStatusChange: ((VPInboundMcpAccessLevel) -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(VeilTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("mcp.inbound.sheet_title")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("mcp.inbound.sheet_subtitle")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer()
                Button("agents.done") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            MCPInboundWorkspace(onStatusChange: onStatusChange)
                .background(VeilTheme.background)
        }
        .frame(width: 720, height: 600)
    }
}

/// Dedicated management workspace for Veil's opt-in local Inbound MCP server.
struct MCPInboundWorkspace: View {
    @Environment(HostStore.self) private var host
    var onStatusChange: ((VPInboundMcpAccessLevel) -> Void)? = nil

    @State private var status: VPInboundMcpStatus?
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var revealToken = false
    @State private var confirmRotate = false
    @State private var copiedKind: CopiedKind?
    @State private var snippetTab: SnippetTab = .stdio

    private enum CopiedKind: Equatable {
        case token, snippet
    }

    private enum SnippetTab: String, CaseIterable, Identifiable {
        case stdio, http
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let error {
                    mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.danger) {
                        Text(verbatim: error)
                    }
                }
                if let status {
                    directionCard(status)
                    accessTiersGrid(status)
                    if status.accessLevel == .disabled {
                        disabledPlaceholderCard
                    } else {
                        credentialsCard(status)
                        snippetsCard(status)
                        toolsCard(status)
                    }
                } else if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 180)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: host.connection == .connected) {
            if host.connection == .connected {
                await load(includeToken: revealToken)
            }
        }
    }

    private func directionCard(_ status: VPInboundMcpStatus) -> some View {
        HStack(spacing: 8) {
            Text("mcp.inbound.flow.clients")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))

            Image(systemName: "arrow.right")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)

            Text("mcp.inbound.flow.transport")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(VeilTheme.accent)

            Image(systemName: "arrow.right")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)

            Text("mcp.inbound.flow.veil \(status.tools.count)")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))

            Spacer(minLength: 4)
            mcpBadge(levelBadgeKey(status.accessLevel), tint: levelTint(status.accessLevel))
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func accessTiersGrid(_ status: VPInboundMcpStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("mcp.inbound.access.title")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            HStack(alignment: .top, spacing: 10) {
                tierCard(.disabled, titleKey: "mcp.inbound.level.disabled", descKey: "mcp.inbound.level.disabled.desc", current: status.accessLevel)
                tierCard(.readOnly, titleKey: "mcp.inbound.level.read_only", descKey: "mcp.inbound.level.read_only.desc", current: status.accessLevel)
                tierCard(.supervised, titleKey: "mcp.inbound.level.supervised", descKey: "mcp.inbound.level.supervised.desc", current: status.accessLevel)
            }
        }
    }

    private func tierCard(
        _ level: VPInboundMcpAccessLevel,
        titleKey: LocalizedStringKey,
        descKey: LocalizedStringKey,
        current: VPInboundMcpAccessLevel
    ) -> some View {
        let selected = current == level
        let tint = levelTint(level)
        return Button {
            guard level != current else { return }
            Task { await setAccess(level) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(titleKey)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 4)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(selected ? tint : VeilTheme.tertiaryText)
                }
                Text(descKey)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? tint : VeilTheme.border, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saving || host.connection != .connected)
    }

    private var disabledPlaceholderCard: some View {
        VStack(spacing: 6) {
            Text("mcp.inbound.disabled_placeholder.title")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text("mcp.inbound.disabled_placeholder.body")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .padding(.horizontal, 16)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    private func credentialsCard(_ status: VPInboundMcpStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("mcp.inbound.token.title")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("mcp.inbound.token.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button(revealToken ? "mcp.inbound.token.hide" : "mcp.inbound.token.reveal") {
                    revealToken.toggle()
                    if revealToken && status.token.isEmpty {
                        Task { await load(includeToken: true) }
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(!status.hasToken_p || saving)

                Button("mcp.inbound.token.rotate") {
                    confirmRotate = true
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(saving || host.connection != .connected)
            }

            HStack(spacing: 10) {
                if revealToken && !status.token.isEmpty {
                    Text(verbatim: status.token)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.primaryText)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text(status.hasToken_p ? "mcp.inbound.token.masked" : "mcp.inbound.token.none")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 8)
                if status.hasToken_p {
                    Button {
                        Task { await copyToken() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedKind == .token ? "checkmark" : "doc.on.doc")
                            Text(copiedKind == .token ? "agents.copied" : "mcp.copy")
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(copiedKind == .token ? VeilTheme.added : VeilTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
        .alert("mcp.inbound.rotate.title", isPresented: $confirmRotate) {
            Button("mcp.inbound.token.rotate", role: .destructive) {
                Task { await rotateToken() }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: {
            Text("mcp.inbound.rotate.detail")
        }
    }

    private func snippetsCard(_ status: VPInboundMcpStatus) -> some View {
        let activeCode = snippetTab == .stdio ? stdioJSON(status) : httpJSON(status)
        let hintKey: LocalizedStringKey = snippetTab == .stdio ? "mcp.inbound.config.stdio_hint" : "mcp.inbound.config.http_hint"

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("mcp.inbound.config.title")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(hintKey)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Picker("", selection: $snippetTab) {
                    Text("mcp.inbound.config.stdio").tag(SnippetTab.stdio)
                    Text("mcp.inbound.config.http").tag(SnippetTab.http)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer()
                    Button {
                        copyToPasteboard(activeCode)
                        copiedKind = .snippet
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedKind == .snippet ? "checkmark" : "doc.on.doc")
                            Text(copiedKind == .snippet ? "agents.copied" : "mcp.copy")
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(copiedKind == .snippet ? VeilTheme.added : VeilTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
                Text(verbatim: activeCode)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func toolsCard(_ status: VPInboundMcpStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("mcp.tab.tools")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                mcpBadge("library.tools \(status.tools.count)", tint: VeilTheme.added)
            }
            FlowWrap(spacing: 8) {
                ForEach(status.tools, id: \.self) { name in
                    Text(verbatim: name)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.primaryText)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func levelBadgeKey(_ level: VPInboundMcpAccessLevel) -> LocalizedStringKey {
        switch level {
        case .readOnly: "mcp.inbound.level.read_only"
        case .supervised: "mcp.inbound.level.supervised"
        default: "mcp.inbound.level.disabled"
        }
    }

    private func levelTint(_ level: VPInboundMcpAccessLevel) -> Color {
        switch level {
        case .readOnly: VeilTheme.accent
        case .supervised: VeilTheme.added
        default: VeilTheme.secondaryText
        }
    }

    private func stdioJSON(_ status: VPInboundMcpStatus) -> String {
        let token = (revealToken && !status.token.isEmpty) ? status.token : "<YOUR_VEIL_INBOUND_TOKEN>"
        let payload: [String: Any] = [
            "mcpServers": [
                "veil-control": [
                    "command": status.bridgeCommand,
                    "args": status.bridgeArguments,
                    "env": ["VEIL_MCP_TOKEN": token],
                ]
            ]
        ]
        return prettyJSON(payload)
    }

    private func httpJSON(_ status: VPInboundMcpStatus) -> String {
        let token = (revealToken && !status.token.isEmpty) ? status.token : "<YOUR_VEIL_INBOUND_TOKEN>"
        let url = status.endpointURL.isEmpty ? "http://127.0.0.1:<port>/inbound/mcp" : status.endpointURL
        let payload: [String: Any] = [
            "mcpServers": [
                "veil-control": [
                    "type": "http",
                    "url": url,
                    "headers": ["Authorization": "Bearer \(token)"],
                ]
            ]
        ]
        return prettyJSON(payload)
    }

    private func prettyJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func load(includeToken: Bool) async {
        loading = true
        defer { loading = false }
        do {
            let next = try await host.inboundMCPStatus(includeToken: includeToken)
            status = next
            onStatusChange?(next.accessLevel)
            error = nil
        } catch {
            self.error = AgentLibraryModel.message(error)
        }
    }

    private func setAccess(_ level: VPInboundMcpAccessLevel) async {
        saving = true
        defer { saving = false }
        do {
            let next = try await host.setInboundMCPAccess(level, includeToken: revealToken)
            status = next
            onStatusChange?(next.accessLevel)
            if !next.token.isEmpty { revealToken = true }
            error = nil
        } catch {
            self.error = AgentLibraryModel.message(error)
        }
    }

    private func rotateToken() async {
        saving = true
        defer { saving = false }
        do {
            let next = try await host.rotateInboundMCPToken()
            status = next
            onStatusChange?(next.accessLevel)
            revealToken = true
            error = nil
        } catch {
            self.error = AgentLibraryModel.message(error)
        }
    }

    private func copyToken() async {
        if let token = status?.token, !token.isEmpty {
            copyToPasteboard(token)
            copiedKind = .token
            return
        }
        do {
            let fresh = try await host.inboundMCPStatus(includeToken: true)
            status = fresh
            if !fresh.token.isEmpty {
                copyToPasteboard(fresh.token)
                copiedKind = .token
            }
        } catch {
            self.error = AgentLibraryModel.message(error)
        }
    }
}
