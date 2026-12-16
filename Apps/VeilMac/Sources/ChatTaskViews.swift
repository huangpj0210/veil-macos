import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-87 / MA-88: Anchored popover beside a chat message that converts the message into a task
/// in at most 3 clicks, prefilling title, assignee (mention -> author -> lead/DM partner), project,
/// workspace mode, requirements, optional acceptance criteria, and "Attach prior discussion".
struct ChatToTaskPopover: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss

    let chat: VPTeamChat
    let messageItemID: String
    let messageText: String
    let authorMemberID: String?

    @State private var title: String
    @State private var assigneeMemberID: String
    @State private var projectID: String
    @State private var workspaceMode: VPWorkspaceMode
    @State private var requirements: String
    @State private var acceptanceCriteria = ""
    @State private var attachDiscussion = false
    @State private var submitting = false
    @State private var errorText: String?
    @State private var attempt = FormAttempt<VPTaskCreateRequest>()

    init(chat: VPTeamChat, messageItemID: String, messageText: String, authorMemberID: String?, members: [VPTeamMember]) {
        self.chat = chat
        self.messageItemID = messageItemID
        self.messageText = messageText
        self.authorMemberID = authorMemberID
        let defaultAssignee = TeamPlan.defaultChatTaskAssignee(
            messageText: messageText,
            authorMemberID: authorMemberID,
            chat: chat,
            members: members
        ) ?? ""
        _title = State(initialValue: Self.suggestedTitle(from: messageText))
        _assigneeMemberID = State(initialValue: defaultAssignee)
        _projectID = State(initialValue: chat.kind == .group ? chat.projectID : "")
        _workspaceMode = State(initialValue: .worktree)
        _requirements = State(initialValue: messageText)
    }

    private var chatMembers: [VPTeamMember] {
        let ids = chat.kind == .group ? chat.memberIds : [chat.memberID]
        let list = ids.compactMap { host.team.member(id: $0) }
        return list.isEmpty ? host.team.members : list
    }

    private var otherMembers: [VPTeamMember] {
        let inChat = Set(chatMembers.map(\.id))
        return host.team.members.filter { !inChat.contains($0.id) }
    }

    private var orderedProjects: [VPProject] {
        host.shell.projects.values.sorted {
            $0.displayName(in: host.shell.projects).localizedCaseInsensitiveCompare($1.displayName(in: host.shell.projects)) == .orderedAscending
        }
    }

    private var selectedProject: VPProject? {
        projectID.isEmpty ? nil : host.shell.projects[projectID]
    }

    private var isGitProject: Bool {
        selectedProject?.isGitRepo == true
    }

    private var trimmedRequirements: String {
        requirements.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSubmit: Bool {
        host.isConnected && !submitting && !trimmedRequirements.isEmpty && !assigneeMemberID.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("chat.task.convert_title", systemImage: "checklist")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityLabel(Text("action.close"))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("task.field.title")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("task.title.placeholder", text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("chat.task.assignee")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Picker("chat.task.assignee", selection: $assigneeMemberID) {
                        ForEach(chatMembers, id: \.id) { member in
                            Text(verbatim: member.name).tag(member.id)
                        }
                        if !otherMembers.isEmpty {
                            Divider()
                            ForEach(otherMembers, id: \.id) { member in
                                Text(verbatim: member.name).tag(member.id)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("chat.task.project")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Picker("chat.task.project", selection: $projectID) {
                        Text("new.project.scratch").tag("")
                        ForEach(orderedProjects, id: \.id) { project in
                            Text(verbatim: project.displayName(in: host.shell.projects)).tag(project.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(selectedProject.map { Text(verbatim: $0.rootPath) } ?? Text("new.project.scratch"))
                }
            }

            if isGitProject {
                HStack(spacing: 8) {
                    Text("chat.task.workspace")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Picker("chat.task.workspace", selection: $workspaceMode) {
                        Text("new.workspace.worktree").tag(VPWorkspaceMode.worktree)
                        Text("new.workspace.main").tag(VPWorkspaceMode.main)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 220)
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("task.section.requirements")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextEditor(text: $requirements)
                    .font(.system(size: 12.5))
                    .frame(height: 84)
                    .padding(4)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VeilTheme.border))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("task.section.criteria")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("launch.criteria.placeholder", text: $acceptanceCriteria, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
            }

            Toggle("chat.task.attach_discussion", isOn: $attachDiscussion)
                .font(.system(size: 12.5))

            if let errorText {
                Text(verbatim: errorText)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
            }

            HStack(spacing: 8) {
                Button("action.cancel") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("launch.save_todo") { submit(startNow: false) }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(!canSubmit)
                Button("launch.start_now") { submit(startNow: true) }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(!canSubmit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 440)
        .onAppear {
            if assigneeMemberID.isEmpty, let first = chatMembers.first {
                assigneeMemberID = first.id
            }
        }
    }

    private func submit(startNow: Bool) {
        guard canSubmit else { return }
        let effectiveWorkspace: VPWorkspaceMode = if projectID.isEmpty {
            .scratch
        } else if isGitProject {
            workspaceMode
        } else {
            .main
        }
        let req = VPTaskCreateRequest.with {
            $0.projectID = projectID
            $0.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.requirements = trimmedRequirements
            $0.acceptanceCriteria = acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.assigneeMemberID = assigneeMemberID
            if attachDiscussion {
                $0.threadRefs = [chat.id]
            }
            $0.source = .with {
                $0.kind = .chatMessage
                $0.chatID = chat.id
                $0.messageItemID = messageItemID
            }
            $0.launch = .with {
                $0.workspaceMode = effectiveWorkspace
                $0.runtimeMode = .auto
                $0.workMode = .direct
            }
            $0.startNow = startNow
        }
        let commandID = attempt.command(for: req)
        submitting = true
        errorText = nil
        Task {
            defer { submitting = false }
            do {
                _ = try await host.createTaskOrThrow(req, commandID: commandID)
                attempt.clear()
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = ErrorText.describe(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }

    private static func suggestedTitle(from text: String) -> String {
        let body = TeamPlan.replyParts(text).body
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        return firstLine.count > 48 ? String(firstLine.prefix(48)) : firstLine
    }
}

private struct ChatTerminalTasksByMessageKey: EnvironmentKey {
    static let defaultValue: [String: [VPTaskSummary]] = [:]
}

extension EnvironmentValues {
    /// Chat-level terminal tasks indexed by source message item ID (MA-90 / MA-93).
    var chatTerminalTasksByMessage: [String: [VPTaskSummary]] {
        get { self[ChatTerminalTasksByMessageKey.self] }
        set { self[ChatTerminalTasksByMessageKey.self] = newValue }
    }
}

/// MA-90 / MA-93: Clickable task badges shown directly under a source chat message.
/// Merges active tasks from `host.shell` with chat-level shared terminal tasks.
struct ChatSourceTaskBadges: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.chatTerminalTasksByMessage) private var terminalTasksByMessage

    let messageItemID: String
    var alignTrailing: Bool = false

    private var tasks: [VPTaskSummary] {
        var merged: [String: VPTaskSummary] = [:]
        for task in terminalTasksByMessage[messageItemID] ?? [] where !task.archived {
            merged[task.id] = task
        }
        for task in host.shell.tasks(forSourceMessage: messageItemID) where !task.archived {
            merged[task.id] = task
        }
        return merged.values.sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    var body: some View {
        let tasks = self.tasks
        if !tasks.isEmpty {
            HStack(spacing: 6) {
                if alignTrailing { Spacer(minLength: 0) }
                ForEach(tasks, id: \.id) { task in
                    Button {
                        window.presentedTaskID = task.id
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(TaskStageStyle.tint(for: task.stage))
                                .frame(width: 6, height: 6)
                            Text(verbatim: task.title)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                            Text(TaskStageStyle.title(for: task.stage))
                                .font(.system(size: 10.5))
                                .foregroundStyle(TaskStageStyle.tint(for: task.stage))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(VeilTheme.surfaceRaised, in: Capsule())
                        .overlay(Capsule().strokeBorder(VeilTheme.border))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat.source.task.\(task.id)")
                }
                if !alignTrailing { Spacer(minLength: 0) }
            }
            .padding(.top, 2)
        }
    }
}

/// MA-89: Secondary composer button in team chat that dispatches the draft directly as a task
/// without starting a chat turn.
struct ChatDispatchTaskButton: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let chat: ThreadChatConfig
    let draft: ThreadDraftModel
    let enabled: Bool

    @State private var dispatching = false
    @State private var showingProjectPicker = false

    private var trimmedText: String {
        draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var targetMemberID: String? {
        guard let teamChat = host.team.chat(id: chat.chatID) else { return chat.members.first?.id }
        return TeamPlan.defaultChatTaskAssignee(
            messageText: draft.text,
            authorMemberID: nil,
            chat: teamChat,
            members: chat.members
        )
    }

    private var sortedProjectIDs: [String] {
        let projects = host.shell.projects
        return projects.keys.sorted { lhs, rhs in
            let leftName = projects[lhs]?.displayName(in: projects) ?? lhs
            let rightName = projects[rhs]?.displayName(in: projects) ?? rhs
            let comparison = leftName.localizedStandardCompare(rightName)
            if comparison != .orderedSame {
                return comparison == .orderedAscending
            }
            return lhs < rhs
        }
    }

    private var canDispatch: Bool {
        enabled
            && !dispatching
            && !trimmedText.isEmpty
            && targetMemberID != nil
            && draft.attachments.allSatisfy(\.isReady)
    }

    var body: some View {
        Button {
            if chat.projectID.isEmpty && !host.shell.projects.isEmpty {
                showingProjectPicker = true
            } else {
                dispatch(projectID: chat.projectID)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "checklist")
                    .font(.system(size: 11))
                Text("chat.action.dispatch_task")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(canDispatch ? VeilTheme.primaryText : VeilTheme.tertiaryText)
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(VeilTheme.surfaceRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(VeilTheme.border))
        }
        .buttonStyle(.plain)
        .disabled(!canDispatch)
        .help(Text("chat.action.dispatch_task.help"))
        .accessibilityIdentifier("chat.composer.dispatch_task")
        .confirmationDialog(
            Text("chat.task.project"),
            isPresented: $showingProjectPicker,
            titleVisibility: .visible
        ) {
            ForEach(sortedProjectIDs, id: \.self) { projectID in
                if let project = host.shell.projects[projectID] {
                    Button {
                        dispatch(projectID: projectID)
                    } label: {
                        Text(verbatim: project.displayName(in: host.shell.projects))
                    }
                }
            }
            Button("new.project.scratch") {
                dispatch(projectID: "")
            }
        }
    }

    private func dispatch(projectID: String) {
        guard canDispatch, let assigneeID = targetMemberID else { return }
        let workspaceMode: VPWorkspaceMode
        if projectID.isEmpty {
            workspaceMode = .scratch
        } else {
            guard let project = host.shell.projects[projectID] else { return }
            workspaceMode = project.isGitRepo == true ? .worktree : .main
        }
        let submittedContents = draft.contents
        let body = trimmedText
        let attachments = draft.attachments.compactMap(\.attachment)
        let refs = draft.threadRefs.map(\.id)
        let req = VPTaskCreateRequest.with {
            $0.projectID = projectID
            $0.requirements = body
            $0.attachments = attachments
            $0.threadRefs = refs
            $0.assigneeMemberID = assigneeID
            $0.source = .with {
                $0.kind = .chatComposer
                $0.chatID = chat.chatID
            }
            $0.launch = .with {
                $0.workspaceMode = workspaceMode
                $0.runtimeMode = .auto
                $0.workMode = .direct
            }
            $0.startNow = true
        }
        dispatching = true
        Task {
            defer { dispatching = false }
            if await host.createTask(req) != nil, draft.contents == submittedContents {
                draft.text = ""
                draft.attachments = []
                draft.threadRefs = []
            }
        }
    }
}
