import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadWorkspacePlan {
    var symbol: String {
        if availability == .unavailable { return "folder.badge.questionmark" }
        switch kind {
        case .main: return "folder"
        case .worktree: return "arrow.triangle.branch"
        case .scratch: return "tray"
        }
    }

    var title: String {
        if sharesParent { return String(localized: "panel.workspace.shared") }
        switch kind {
        case .main: return String(localized: "panel.workspace.main")
        case .worktree: return String(localized: "panel.workspace.worktree")
        case .scratch: return String(localized: "panel.workspace.scratch")
        }
    }

    var notice: String? {
        switch availability {
        case .available: nil
        case .preparing: VeilLabels.status(.preparing)
        case .unavailable: String(localized: "panel.workspace.unavailable")
        }
    }
}

struct ThreadWorkspaceButton: View {
    @Environment(HostStore.self) private var host
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let thread: VPThreadSummary
    let project: VPProject?
    @Binding var missingPath: String?

    @State private var presented = false
    @State private var managing = false

    var body: some View {
        let path = thread.workspacePath
        let plan = ThreadWorkspacePlan(thread: thread, project: project,
                                       parent: host.shell.threads[thread.parentThreadID],
                                       directoryMissing: missingPath == path)
        let name = project?.displayName(in: host.shell.projects) ?? ""
        let branch = thread.branch.isEmpty ? "" : String(localized: "inspector.branch") + " " + thread.branch
        let summary = [name, plan.title, branch, plan.notice ?? "", path]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let tint = plan.availability == .unavailable ? VeilTheme.warning
            : (presented ? VeilTheme.link : VeilTheme.composerSecondaryText)
        Button { presented.toggle() } label: {
            Image(systemName: plan.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(presented ? VeilTheme.rowSelected : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: summary))
        .accessibilityLabel(Text("panel.workspace"))
        .accessibilityValue(Text(verbatim: summary))
        .accessibilityIdentifier("thread.workspace")
        .popover(isPresented: $presented, arrowEdge: .top) {
            ThreadWorkspaceDetails(thread: thread, plan: plan, projectName: name,
                                   canManage: project?.isGitRepo == true && project?.status != .unavailable) {
                presented = false
                managing = true
            }
        }
        .sheet(isPresented: $managing) { WorktreeManager(projectID: thread.projectID) }
        // Recheck on return from Finder or when opening the popover, never during layout.
        .task(id: "\(active)|\(presented)|\(path)") {
            guard !path.isEmpty else { return }
            let exists = await Task.detached(priority: .utility) {
                var directory: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
            }.value
            guard !Task.isCancelled else { return }
            let missing = exists ? nil : path
            if missingPath != missing { missingPath = missing }
        }
    }
}

private struct ThreadWorkspaceDetails: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary
    let plan: ThreadWorkspacePlan
    let projectName: String
    let canManage: Bool
    let manage: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Image(systemName: plan.symbol)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(plan.availability == .unavailable ? VeilTheme.warning : VeilTheme.link)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: projectName.isEmpty ? plan.title : projectName)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(2).truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                        if !projectName.isEmpty || !thread.branch.isEmpty {
                            HStack(spacing: 6) {
                                if !projectName.isEmpty { Text(verbatim: plan.title).fixedSize() }
                                if !thread.branch.isEmpty {
                                    if !projectName.isEmpty {
                                        Circle().frame(width: 2, height: 2).accessibilityHidden(true)
                                    }
                                    Text(verbatim: thread.branch)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .lineLimit(1).truncationMode(.middle)
                                        .help(Text(verbatim: thread.branch))
                                        .accessibilityLabel(Text("inspector.branch"))
                                        .accessibilityValue(Text(verbatim: thread.branch))
                                }
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.composerSecondaryText)
                        }
                    }
                }
                if !thread.workspacePath.isEmpty {
                    Text(verbatim: thread.workspacePath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .lineLimit(3).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .help(Text(verbatim: thread.workspacePath))
                }
                if let notice = plan.notice {
                    Text(verbatim: notice)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)

            if !thread.workspacePath.isEmpty || canManage { Divider().padding(.vertical, 4) }
            if !thread.workspacePath.isEmpty {
                action("sidebar.project.reveal", "folder") {
                    dismiss()
                    Finder.reveal(thread.workspacePath)
                }
                .accessibilityIdentifier("workspace.reveal")
                .disabled(plan.availability != .available)
                action(copied ? "settings.copied" : "settings.copy_path", copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(thread.workspacePath, forType: .string)
                }
                .accessibilityIdentifier("workspace.copy-path")
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled { copied = false }
                }
            }
            if canManage {
                action("trees.manage", "arrow.triangle.branch", perform: manage)
                    .accessibilityIdentifier("workspace.worktrees")
                    .disabled(!host.isConnected)
            } else if thread.canPromoteWorkspace {
                action("thread.action.promote", "folder.badge.plus") {
                    dismiss()
                    Task { await host.promote(thread: thread.id) }
                }
                .accessibilityIdentifier("workspace.promote")
                .disabled(!host.isConnected || plan.availability != .available)
            }
        }
        .lineLimit(nil)
        .foregroundStyle(VeilTheme.primaryText)
        .padding(8)
        .frame(width: 330)
        .background(VeilTheme.surfaceRaised)
        .onExitCommand { dismiss() }
    }

    private func action(_ title: LocalizedStringKey, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 9) {
                Image(systemName: icon).frame(width: 18).foregroundStyle(VeilTheme.composerSecondaryText)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 9)
            .frame(minHeight: 29)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
    }
}
