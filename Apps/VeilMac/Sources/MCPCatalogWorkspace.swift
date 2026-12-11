import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Built-in zero-Node/npm compatibility MCP catalog workspace (Context7 & Figma).
struct MCPCatalogWorkspace: View {
    @Environment(HostStore.self) private var host
    let onConfigure: (VPMcpCatalogEntry, VPMcpServer?) -> Void
    let onInspectServer: (String) -> Void

    private var library: AgentLibraryModel { host.agentLibrary }
    private var catalog: VPAgentLibrary { library.catalog }

    private var compatibleAgentCount: Int {
        catalog.environments.filter { $0.http || $0.stdio }.count
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heroCard
                if catalog.mcpCatalog.isEmpty {
                    Text("mcp.catalog.empty")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
                } else {
                    ForEach(catalog.mcpCatalog, id: \.compatID) { entry in
                        entryCard(entry)
                    }
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("mcp.catalog.title")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        mcpBadge("mcp.catalog.zero_node", tint: VeilTheme.added)
                    }
                    Text("mcp.catalog.subtitle")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 16) {
                Label("mcp.catalog.benefit.universal \(compatibleAgentCount)", systemImage: "checkmark.shield")
                Label("mcp.catalog.benefit.keychain", systemImage: "lock.shield")
            }
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.secondaryText)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func entryCard(_ entry: VPMcpCatalogEntry) -> some View {
        let existing = catalog.servers.first { $0.compatID == entry.compatID }
        let requiresSecret = entry.fields.contains { $0.isSecret && $0.required }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: Self.iconName(for: entry.compatID))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(VeilTheme.accent)
                    .frame(width: 40, height: 40)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(Self.titleKey(for: entry.compatID))
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        mcpBadge("mcp.transport.compat_tag", tint: VeilTheme.accent)
                        mcpBadge("mcp.catalog.zero_node", tint: VeilTheme.secondaryText)
                        if existing != nil {
                            mcpBadge("mcp.catalog.added_badge", tint: VeilTheme.added)
                        }
                    }
                    Text(Self.summaryKey(for: entry.compatID))
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if let existing {
                        Button("mcp.catalog.inspect") {
                            onInspectServer(existing.id)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        Button("mcp.config.edit") {
                            onConfigure(entry, existing)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(library.saving || host.connection != .connected)
                    } else {
                        Button("mcp.catalog.configure") {
                            onConfigure(entry, nil)
                        }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(library.saving || host.connection != .connected)
                    }
                }
            }

            HStack(spacing: 12) {
                Label("mcp.catalog.agents_count \(compatibleAgentCount)", systemImage: "cpu")
                Label(
                    requiresSecret ? "mcp.catalog.auth_required" : "mcp.catalog.auth_optional",
                    systemImage: requiresSecret ? "key" : "checkmark.circle"
                )
            }
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.secondaryText)

            if !entry.expectedTools.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("mcp.catalog.expected_tools")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.tertiaryText)
                    FlowWrap(spacing: 6) {
                        ForEach(entry.expectedTools, id: \.self) { tool in
                            Text(verbatim: tool)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(VeilTheme.primaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private static func iconName(for compatID: String) -> String {
        switch compatID {
        case "context7": "books.vertical"
        case "figma": "paintbrush.pointed"
        default: "bolt.shield"
        }
    }

    private static func titleKey(for compatID: String) -> LocalizedStringKey {
        switch compatID {
        case "context7": "mcp.catalog.context7.title"
        case "figma": "mcp.catalog.figma.title"
        default: "mcp.catalog.unknown.title"
        }
    }

    private static func summaryKey(for compatID: String) -> LocalizedStringKey {
        switch compatID {
        case "context7": "mcp.catalog.context7.summary"
        case "figma": "mcp.catalog.figma.summary"
        default: "mcp.catalog.unknown.summary"
        }
    }
}
