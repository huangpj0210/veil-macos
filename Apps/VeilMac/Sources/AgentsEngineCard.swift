import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

// MARK: - Layer 1: Shared CLI Engine Card

struct AgentEngineHeaderCard: View {
    @Environment(HostStore.self) private var host
    let group: AgentEngineGroup
    let environment: VPAgentEnvironment?
    let setup: SetupStore
    let onRefresh: () -> Void
    let onDiagnostics: () -> Void
    let onPrimarySetup: () -> Void
    let onShowOutput: () -> Void

    private var primary: VPProviderInstance { group.primary }
    private var next: SetupNextStep? { SetupNextStep.of(primary, running: setup.isRunning) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            metadataGrid
            statusCallout
            Divider()
            capabilitiesMatrix
        }
        .padding(18)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var headerRow: some View {
        HStack(alignment: .top, spacing: 14) {
            AgentTile(group.driver, size: 46)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: VeilLabels.driver(group.driver))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    if let environment, environment.isolated {
                        Label("agents.engine.isolated_badge", systemImage: "lock.shield")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.added)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(VeilTheme.added.opacity(0.12), in: Capsule())
                    }
                    if primary.state == .updateAvailable {
                        Text("agents.engine.non_disruptive_update")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(VeilTheme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if let intro = VeilLabels.agentIntro(group.driver) {
                    Text(verbatim: intro)
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) {
                if !group.isSynthetic {
                    Button(action: onDiagnostics) {
                        HStack(spacing: 5) {
                            Image(systemName: "stethoscope")
                            Text("agents.diagnostics")
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                }
                engineActionControl
            }
        }
    }

    @ViewBuilder private var engineActionControl: some View {
        if setup.isRunning {
            HStack(spacing: 6) {
                Button("setup.output.show", action: onShowOutput)
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("setup.action.cancel") {
                    Task { await host.cancelSetup(instance: primary.id) }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
        } else if primary.state == .unsupported {
            Text("agents.coming_soon")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .overlay(Capsule().strokeBorder(VeilTheme.border))
        } else if group.isSynthetic {
            EmptyView()
        } else if primary.state == .notLoggedIn && !primary.availableVersion.isEmpty {
            Button("setup.action.update", action: onPrimarySetup)
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(host.connection != .connected)
        } else if let next, [.setUp, .update, .copyCommand, .retry].contains(next) {
            Button(action: {
                if next == .retry { onRefresh() } else { onPrimarySetup() }
            }) {
                Text(next.title)
            }
            .buttonStyle(AnyCapsule(primary: next.isProminent))
            .disabled(host.connection != .connected)
        } else {
            Button(action: onRefresh) {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.clockwise")
                    Text("agents.refresh")
                }
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .disabled(host.connection != .connected)
        }
    }

    private var metadataGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 185), spacing: 10, alignment: .top)], spacing: 10) {
            metaBox(title: "agents.detail.version") {
                if !primary.availableVersion.isEmpty {
                    Text(verbatim: String(localized: "agents.version_arrow \(primary.updateFromVersion) \(primary.availableVersion)"))
                        .foregroundStyle(VeilTheme.accent)
                } else if !primary.updateFromVersion.isEmpty {
                    Text(verbatim: primary.updateFromVersion)
                } else {
                    Text("agents.engine.not_installed")
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
            metaBox(title: "agents.detail.source") {
                if let source = VeilLabels.installSource(primary.installSource) {
                    Text(verbatim: source)
                } else if group.isSynthetic {
                    Text("agents.engine.builtin")
                } else {
                    Text("agents.engine.unknown_source").foregroundStyle(VeilTheme.secondaryText)
                }
            }
            metaBox(title: "agents.detail.path") {
                if primary.executablePath.isEmpty {
                    Text("agents.engine.no_path").foregroundStyle(VeilTheme.secondaryText)
                } else {
                    let displayPath = (primary.executablePath as NSString).abbreviatingWithTildeInPath
                    HStack(spacing: 6) {
                        Text(verbatim: displayPath)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: primary.executablePath))
                        Spacer(minLength: 0)
                        Button {
                            copy(primary.executablePath)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .help(Text("agents.copy_path"))
                        .accessibilityLabel(Text("agents.copy_path"))
                    }
                }
            }
            metaBox(title: "agents.detail.checked") {
                if primary.checkedAtMs > 0 {
                    Text(Date(timeIntervalSince1970: TimeInterval(primary.checkedAtMs) / 1000), format: .relative(presentation: .named))
                } else {
                    Text("agents.engine.never_checked").foregroundStyle(VeilTheme.secondaryText)
                }
            }
        }
    }

    private func metaBox<Content: View>(title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.secondaryText)
            content()
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(VeilTheme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
    }

    @ViewBuilder private var statusCallout: some View {
        if primary.state == .cannotAutoUpdate {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VeilTheme.warning)
                Text(verbatim: String(localized: "agents.manual_update \(VeilLabels.installSource(primary.installSource) ?? VeilLabels.installSource(.unknown) ?? "")"))
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 8)
                Button("setup.action.copy_command", action: onPrimarySetup)
                    .buttonStyle(SecondaryCapsuleStyle())
            }
            .padding(10)
            .background(VeilTheme.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        } else if primary.hasError && primary.state != .notLoggedIn {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(primary.state == .error ? VeilTheme.danger : VeilTheme.warning)
                Text(verbatim: ErrorText.describe(primary.error))
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background((primary.state == .error ? VeilTheme.danger : VeilTheme.warning).opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    private var capabilitiesMatrix: some View {
        let caps = primary.capabilities
        let allModes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("agents.capabilities.modes")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                FlowWrap(spacing: 6) {
                    ForEach(allModes, id: \.self) { mode in
                        let supported = caps.permissionModes.contains(mode)
                        let native = caps.modeSupport.nativeModeLabel(for: mode)
                        capabilityPill(
                            label: Text(verbatim: VeilLabels.mode(mode)),
                            supported: supported,
                            tooltip: supported ? (native ?? VeilLabels.mode(mode)) : String(localized: "agents.capabilities.unsupported")
                        )
                    }
                }
            }
            HStack(spacing: 6) {
                Text("agents.capabilities.features")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                FlowWrap(spacing: 6) {
                    featureChip("agents.cap.steer", supported: caps.steer)
                    featureChip("agents.cap.resume", supported: caps.resume)
                    featureChip("agents.cap.compaction", supported: caps.compaction)
                    featureChip("agents.cap.images", supported: caps.imageInput)
                    featureChip("agents.cap.subagents", supported: caps.nativeSubagents)
                    featureChip(mcpLabel(caps.mcp), supported: caps.mcp != .none)
                    featureChip("agents.cap.account_usage", supported: caps.accountUsage)
                }
            }
        }
    }

    private func mcpLabel(_ mcp: VPMcpSupport) -> LocalizedStringKey {
        switch mcp {
        case .http: "agents.cap.mcp_http"
        case .stdio: "agents.cap.mcp_stdio"
        default: "agents.cap.mcp_none"
        }
    }

    private func featureChip(_ key: LocalizedStringKey, supported: Bool) -> some View {
        capabilityPill(label: Text(key), supported: supported, tooltip: nil)
    }

    private func capabilityPill(label: Text, supported: Bool, tooltip: String?) -> some View {
        let chip = HStack(spacing: 4) {
            Image(systemName: supported ? "checkmark" : "minus")
                .font(.system(size: 9.5, weight: .bold))
            label
                .strikethrough(!supported, color: VeilTheme.tertiaryText)
        }
        .font(.system(size: 11.5, weight: supported ? .medium : .regular))
        .foregroundStyle(supported ? VeilTheme.primaryText : VeilTheme.tertiaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(supported ? VeilTheme.background : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border.opacity(supported ? 1 : 0.6)))
        .opacity(supported ? 1 : 0.7)

        return Group {
            if let tooltip { chip.help(Text(verbatim: tooltip)) } else { chip }
        }
    }
}
