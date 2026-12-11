import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Dedicated management workspace for Veil's opt-in local Inbound MCP server.
struct MCPInboundWorkspace: View {
    @Environment(HostStore.self) private var host
    @State private var status: VPInboundMcpStatus?
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var revealToken = false
    @State private var confirmRotate = false
    @State private var copiedKind: CopiedKind?

    private enum CopiedKind: Equatable {
        case token, stdio, http
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heroCard
                if let error {
                    mcpCalloutBanner(icon: "exclamationmark.triangle.fill", tint: VeilTheme.danger) {
                        Text(verbatim: error)
                    }
                }
                if let status {
                    accessCard(status)
                    if status.accessLevel != .disabled {
                        credentialsCard(status)
                        snippetsCard(status)
                        toolsCard(status)
                    }
                } else if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 160)
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .task(id: host.connection == .connected) {
            if host.connection == .connected {
                await load(includeToken: revealToken)
            }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "arrow.down.left.circle")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("mcp.inbound.title")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        if let status {
                            mcpBadge(levelBadgeKey(status.accessLevel), tint: levelTint(status.accessLevel))
                        }
                    }
                    Text("mcp.inbound.subtitle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("library.refresh") {
                    Task { await load(includeToken: revealToken) }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(loading || saving || host.connection != .connected)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func accessCard(_ status: VPInboundMcpStatus) -> some View {
        let selection = Binding<VPInboundMcpAccessLevel>(
            get: { status.accessLevel },
            set: { next in
                guard next != status.accessLevel else { return }
                Task { await setAccess(next) }
            }
        )
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("mcp.inbound.access.title")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text("mcp.inbound.access.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 10)
                Picker("", selection: selection) {
                    Text("mcp.inbound.level.disabled").tag(VPInboundMcpAccessLevel.disabled)
                    Text("mcp.inbound.level.read_only").tag(VPInboundMcpAccessLevel.readOnly)
                    Text("mcp.inbound.level.supervised").tag(VPInboundMcpAccessLevel.supervised)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 280)
                .disabled(saving || host.connection != .connected)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                levelDescriptionRow(.disabled, key: "mcp.inbound.level.disabled.desc", current: status.accessLevel)
                levelDescriptionRow(.readOnly, key: "mcp.inbound.level.read_only.desc", current: status.accessLevel)
                levelDescriptionRow(.supervised, key: "mcp.inbound.level.supervised.desc", current: status.accessLevel)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func levelDescriptionRow(_ level: VPInboundMcpAccessLevel, key: LocalizedStringKey, current: VPInboundMcpAccessLevel) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: current == level ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12))
                .foregroundStyle(current == level ? VeilTheme.accent : VeilTheme.tertiaryText)
                .padding(.top, 1)
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(current == level ? VeilTheme.primaryText : VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func credentialsCard(_ status: VPInboundMcpStatus) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("mcp.inbound.token.title")
                        .font(.system(size: 14, weight: .semibold))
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
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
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
        let stdioSnippet = stdioJSON(status)
        let httpSnippet = httpJSON(status)
        return VStack(alignment: .leading, spacing: 14) {
            Text("mcp.inbound.config.title")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            snippetBox(
                titleKey: "mcp.inbound.config.stdio",
                subtitleKey: "mcp.inbound.config.stdio_hint",
                code: stdioSnippet,
                kind: .stdio
            )

            snippetBox(
                titleKey: "mcp.inbound.config.http",
                subtitleKey: "mcp.inbound.config.http_hint",
                code: httpSnippet,
                kind: .http
            )
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func snippetBox(titleKey: LocalizedStringKey, subtitleKey: LocalizedStringKey, code: String, kind: CopiedKind) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleKey)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(subtitleKey)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 8)
                Button {
                    copyToPasteboard(code)
                    copiedKind = kind
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedKind == kind ? "checkmark" : "doc.on.doc")
                        Text(copiedKind == kind ? "agents.copied" : "mcp.copy")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(copiedKind == kind ? VeilTheme.added : VeilTheme.secondaryText)
                }
                .buttonStyle(.plain)
            }
            Text(verbatim: code)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(VeilTheme.primaryText)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private func toolsCard(_ status: VPInboundMcpStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("mcp.tab.tools")
                    .font(.system(size: 14, weight: .semibold))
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
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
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
            status = try await host.inboundMCPStatus(includeToken: includeToken)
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
            status = try await host.rotateInboundMCPToken()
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
