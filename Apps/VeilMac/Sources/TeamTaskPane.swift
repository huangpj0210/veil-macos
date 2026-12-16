import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private struct CloseTeamTaskKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable () -> Void)? = nil
}

extension EnvironmentValues {
    var closeTeamTask: (@MainActor @Sendable () -> Void)? {
        get { self[CloseTeamTaskKey.self] }
        set { self[CloseTeamTaskKey.self] = newValue }
    }
}

/// A task's thread beside the chat it was handed out in (MA-53): what the
/// member did, without leaving the conversation. Opens as a thread of its own.
struct TeamTaskPane: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let columns: WorkspaceColumns
    var selectTask: (String) -> Void
    var close: @MainActor @Sendable () -> Void

    private var thread: VPThreadSummary? { host.shell.threads[threadID] }

    private func taskPicker(_ current: VPThreadSummary) -> some View {
        let chatID = !current.parentThreadID.isEmpty
            ? current.parentThreadID
            : (host.shell.task(forThread: current.id)?.source.chatID ?? "")
        let chatTasks = chatID.isEmpty ? [:] : TeamPlan.chatTasks(for: chatID, shell: host.shell.model)
        let groups = TeamPlan.tasks(in: current.parentThreadID, threads: Array(host.shell.threads.values))
        return Menu {
            if !chatTasks.isEmpty {
                ForEach(TeamPlan.ChatTaskGroup.allCases, id: \.self) { group in
                    if let tasks = chatTasks[group], !tasks.isEmpty {
                        Section(group.title) {
                            ForEach(tasks.filter { !$0.threadID.isEmpty }, id: \.id) { task in
                                let name = TaskStageStyle.assigneeName(for: task, host: host)
                                let label = [name, task.title].filter { !$0.isEmpty }.joined(separator: " · ")
                                Button { selectTask(task.threadID) } label: {
                                    if task.threadID == threadID {
                                        Label { Text(verbatim: label) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(verbatim: label)
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                ForEach(TeamPlan.TaskGroup.allCases, id: \.self) { group in
                    if let tasks = groups[group] {
                        Section(group.title) {
                            ForEach(tasks, id: \.id) { task in
                                let name = TeamPlan.roleDisplay(for: task, in: host.team.model)?.text ?? ""
                                let label = [name, VeilLabels.title(task)].filter { !$0.isEmpty }.joined(separator: " · ")
                                Button { selectTask(task.id) } label: {
                                    if task.id == threadID {
                                        Label { Text(verbatim: label) } icon: { Image(systemName: "checkmark") }
                                    } else {
                                        Text(verbatim: label)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            Text(verbatim: VeilLabels.title(current))
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .help(Text("team.panel.tasks"))
        .accessibilityIdentifier("team.task.switch")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                let member = thread.flatMap { host.team.member(id: $0.memberID) }
                if thread != nil, let member {
                    MemberAvatarView(member.author, size: 20)
                }
                if let thread {
                    taskPicker(thread)
                }
                Spacer(minLength: 8)
                if let taskID = thread?.taskID, !taskID.isEmpty {
                    Button("task.action.details") { window.presentedTaskID = taskID }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button("team.task.open_thread") { window.go(.thread(threadID)) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                ChromeButton("xmark", help: "split.close") { close() }
                    .accessibilityIdentifier("team.task.close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Divider()
            if thread != nil {
                ThreadPage(store: host.threadStore(for: threadID), columns: columns)
                    .id(threadID)
                    .environment(\.isSecondarySplitPane, true)
                    .environment(\.closeTeamTask, close)
            }
        }
        .background(VeilTheme.background)
        .overlay(alignment: .leading) {
            Rectangle().fill(VeilTheme.separator).frame(width: 1).allowsHitTesting(false)
        }
    }
}
