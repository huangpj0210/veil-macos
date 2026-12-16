import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Read-only overview of checked-in `.veil/project.json` overrides and how they
/// narrow host-level surface policies (OPS-01, WS-07).
struct SettingsProjectsSection: View {
    @Environment(HostStore.self) private var host
    let settings: VPHostSettings?
    let save: (VPHostSettings) -> Void
    let hostConnected: Bool
    let loading: Bool
    let retry: () -> Void
    @State private var renamingProject: ProjectSheetItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if host.isConnected, let settings { CleanupPolicyCard(settings: settings, save: save) }
            SettingsCard(
                title: "settings.projects",
                subtitle: "settings.projects.explain",
                scope: .project,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if let settings {
                    if settings.projectConfigs.isEmpty {
                        Text("settings.projects.empty")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                    } else {
                        VStack(spacing: 10) {
                            ForEach(settings.projectConfigs, id: \.projectID) { overview in
                                projectCard(overview, hostBrowser: settings.browserAccess)
                            }
                        }
                    }
                }
            }
        }
        .sheet(item: $renamingProject) { item in
            RenameProjectSheet(project: item.project).environment(host)
        }
    }

    @ViewBuilder
    private func projectCard(_ overview: VPProjectConfigOverview, hostBrowser: VPSurfaceAccess) -> some View {
        let project = host.shell.projects[overview.projectID]
        let name = project?.displayName(in: host.shell.projects) ?? overview.projectID
        let rootPath = project?.rootPath ?? ""
        let effectiveBrowser = narrowedBrowserAccess(host: hostBrowser, project: overview.browserOverride)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: overview.hasConfigFile_p ? "folder.badge.gearshape" : "folder")
                    .font(.system(size: 14))
                    .foregroundStyle(overview.hasConfigFile_p ? VeilTheme.accent : VeilTheme.secondaryText)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(verbatim: name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Text(overview.hasConfigFile_p ? LocalizedStringKey("settings.projects.configured") : LocalizedStringKey("settings.projects.inheriting"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(overview.hasConfigFile_p ? VeilTheme.added : VeilTheme.secondaryText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (overview.hasConfigFile_p ? VeilTheme.added : VeilTheme.secondaryText).opacity(0.12),
                                in: Capsule()
                            )
                    }
                    if !rootPath.isEmpty {
                        Text(verbatim: (rootPath as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 11.5).monospaced())
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if let project {
                    Button("sidebar.project.rename") {
                        renamingProject = ProjectSheetItem(project: project)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                if overview.hasConfigFile_p, !rootPath.isEmpty {
                    Button("settings.projects.open_config") {
                        let url = URL(fileURLWithPath: rootPath).appendingPathComponent(".veil/project.json")
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
            }

            if host.isConnected, project?.isGitRepo == true {
                WorktreeManagerButton(projectID: overview.projectID)
            }
            if overview.hasConfigFile_p {
                Divider().overlay(VeilTheme.separator)

                HStack(spacing: 10) {
                    Label("settings.projects.effective_browser", systemImage: "safari")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 8)
                    Text(accessLabelKey(effectiveBrowser))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accessTint(effectiveBrowser))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(accessTint(effectiveBrowser).opacity(0.12), in: Capsule())
                }

                if host.isConnected, overview.hasConfigFile_p {
                    ProjectSetupControl(projectID: overview.projectID)
                }
                if hasSummaryDetails(overview) {
                    VStack(alignment: .leading, spacing: 4) {
                        if !overview.defaultDriver.isEmpty {
                            detailRow("settings.projects.default_driver", value: VeilLabels.driver(overview.defaultDriver))
                        }
                        if overview.defaultRuntimeMode != .unspecified {
                            detailRow("settings.projects.default_mode", value: VeilLabels.mode(overview.defaultRuntimeMode))
                        }
                        if !overview.worktreeCopyFiles.isEmpty {
                            detailRow("settings.projects.worktree_copy", value: "\(overview.worktreeCopyFiles.count)")
                        }
                        if !overview.actionNames.isEmpty {
                            detailRow("settings.projects.actions", value: overview.actionNames.joined(separator: " · "))
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func detailRow(_ title: LocalizedStringKey, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func hasSummaryDetails(_ overview: VPProjectConfigOverview) -> Bool {
        !overview.defaultDriver.isEmpty
            || overview.defaultRuntimeMode != .unspecified
            || !overview.worktreeCopyFiles.isEmpty
            || !overview.actionNames.isEmpty
    }

    private func narrowedBrowserAccess(host: VPSurfaceAccess, project: VPSurfaceAccess) -> VPSurfaceAccess {
        let h = host == .unspecified ? .ask : host
        if h == .deny || project == .deny { return .deny }
        if h == .ask || project == .ask { return .ask }
        return .allow
    }

    private func accessLabelKey(_ access: VPSurfaceAccess) -> LocalizedStringKey {
        switch access {
        case .allow: "settings.surface_access.mode.allow"
        case .deny: "settings.surface_access.mode.deny"
        default: "settings.surface_access.mode.ask"
        }
    }

    private func accessTint(_ access: VPSurfaceAccess) -> Color {
        switch access {
        case .allow: VeilTheme.added
        case .deny: VeilTheme.danger
        default: VeilTheme.warning
        }
    }
}
