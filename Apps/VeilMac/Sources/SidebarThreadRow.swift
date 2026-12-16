import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct SidebarThreadRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let indent: CGFloat
    var fallback: VPThreadSummary? = nil
    var showProjectSubtitle = false
    @State private var hovering = false
    @State private var dropTargeted = false

    private var selected: Bool { window.selectedThread == threadID }

    var body: some View {
        // A lazy row can move from its project to Needs You on the same update.
        // Observe its current summary even when SwiftUI reuses the row by ID.
        if let thread = host.shell.threads[threadID] ?? fallback {
            row(for: thread)
        }
    }

    private func row(for thread: VPThreadSummary) -> some View {
        let task = thread.taskID.isEmpty ? nil : host.shell.tasks[thread.taskID]
        let taskMember = task.flatMap { TaskStageStyle.assigneeMember(for: $0, host: host) }
            ?? (!thread.taskID.isEmpty && !thread.memberID.isEmpty ? host.team.member(id: thread.memberID) : nil)
        let title = VeilLabels.title(thread)
        let projectName = thread.projectID.isEmpty ? nil : host.shell.projects[thread.projectID]?.displayName(in: host.shell.projects)
        let details = [
            taskMember?.name ?? VeilLabels.driver(thread.driver),
            thread.pinned ? VeilLabels.group(.pinned) : "",
            thread.taskID.isEmpty ? "" : String(localized: "launch.intent.task"),
            task.map { TaskStageStyle.localizedTitle(for: $0.stage) } ?? ""
        ].filter { !$0.isEmpty }.joined(separator: ", ")
        return Button { window.go(.thread(thread.id)) } label: {
            HStack(spacing: 8) {
                Group {
                    if let taskMember {
                        MemberAvatarView(taskMember.author, size: 15, animate: false)
                    } else {
                        AgentLogo(thread.driver, size: 14)
                    }
                }
                .frame(width: 18)
                .foregroundStyle(VeilTheme.secondaryText)
                if showProjectSubtitle {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: title)
                            .font(.system(size: 13, weight: selected ? .medium : .regular))
                            .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.primaryText.opacity(0.92))
                            .lineLimit(1)
                        if let projectName {
                            Text(verbatim: projectName)
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("new.project.scratch")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.primaryText.opacity(0.92))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if thread.pinned || !thread.taskID.isEmpty {
                    HStack(spacing: 5) {
                        if thread.pinned {
                            Image(systemName: "pin.fill").font(.system(size: 10))
                                .help(Text(verbatim: VeilLabels.group(.pinned)))
                        }
                        if !thread.taskID.isEmpty {
                            Image(systemName: "checklist").font(.system(size: 11))
                                .help(Text("launch.intent.task"))
                        }
                        if let task {
                            Circle()
                                .fill(TaskStageStyle.tint(for: task.stage))
                                .frame(width: 6, height: 6)
                                .help(Text(TaskStageStyle.title(for: task.stage)))
                        }
                    }
                    .foregroundStyle(VeilTheme.secondaryText)
                }
                ThreadIndicator(thread: thread).fixedSize()
            }
            .padding(.leading, 10 + indent)
            .padding(.trailing, 10)
            .padding(.vertical, showProjectSubtitle ? 5 : 0)
            .frame(minHeight: showProjectSubtitle ? 38 : 30, maxHeight: showProjectSubtitle ? nil : 30)
            .background(selected ? VeilTheme.rowSelected : (hovering ? VeilTheme.rowHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.rowRadius, style: .continuous)
                    .strokeBorder(VeilTheme.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            ComposerDropHelper.handleDrop(
                providers: providers,
                onFiles: { urls in
                    host.enqueueDroppedURLs(urls, for: thread.id)
                    window.go(.thread(thread.id))
                },
                onImageData: { _ in }
            )
        }
        .help(Text(verbatim: tooltip(for: thread, title: title, projectName: projectName)))
        .accessibilityLabel(Text(verbatim: accessibilityLabel(title: title, projectName: projectName)))
        .accessibilityValue(Text(verbatim: details))
        .contextMenu { ThreadActions(thread: thread) }
    }

    private func projectLabel(projectName: String?) -> String {
        projectName ?? String(localized: "new.project.scratch")
    }

    private func accessibilityLabel(title: String, projectName: String?) -> String {
        showProjectSubtitle ? "\(title), \(projectLabel(projectName: projectName))" : title
    }

    private func tooltip(for thread: VPThreadSummary, title: String, projectName: String?) -> String {
        var parts: [String] = [title]
        if showProjectSubtitle {
            parts.append(projectLabel(projectName: projectName))
        }
        if !thread.initialPrompt.isEmpty, thread.initialPrompt != thread.title {
            parts.append(thread.initialPrompt)
        }
        if !thread.completionSummary.isEmpty {
            parts.append(thread.completionSummary)
        } else {
            parts.append(VeilLabels.status(thread.status))
        }
        return parts.joined(separator: "\n")
    }
}
