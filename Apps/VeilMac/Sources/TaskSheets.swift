import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Inline rename sheet for threads (and synced task titles, THR-18).
struct RenameThreadSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary

    @State private var title: String
    @State private var saving = false
    @FocusState private var focused: Bool

    init(thread: VPThreadSummary) {
        self.thread = thread
        _title = State(initialValue: VeilLabels.title(thread))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("thread.rename.title")
                .font(.system(size: 15, weight: .semibold))
            TextField("thread.rename.placeholder", text: $title)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { save() }
            HStack {
                Spacer()
                Button("action.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("action.save") { save() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func save() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            if await host.renameThread(id: thread.id, title: trimmed) {
                dismiss()
            }
        }
    }
}

/// Converts an existing ordinary top-level thread into a tracked task in place (THR-19).
struct ConvertThreadToTaskSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary

    @State private var title: String
    @State private var acceptanceCriteria = ""
    @State private var saving = false
    @FocusState private var focused: Bool

    init(thread: VPThreadSummary) {
        self.thread = thread
        _title = State(initialValue: VeilLabels.title(thread))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("thread.convert_task.title")
                .font(.system(size: 15, weight: .semibold))
            Text("thread.convert_task.subtitle")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("task.field.title")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("task.title.placeholder", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("launch.criteria.label")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("launch.criteria.placeholder", text: $acceptanceCriteria, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
            }
            HStack {
                Spacer()
                Button("action.cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("thread.action.convert_to_task") { convert() }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { focused = true }
    }

    private func convert() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            let req = VPTaskCreateRequest.with {
                $0.trackThreadID = thread.id
                $0.projectID = thread.projectID
                $0.title = trimmed
                $0.acceptanceCriteria = acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.source = .with {
                    $0.kind = .thread
                    $0.threadID = thread.id
                }
            }
            if let detail = await host.createTask(req) {
                if window.route == .board { window.boardTaskID = detail.summary.id }
                dismiss()
            }
        }
    }
}

/// MA-68: Inline assignee selector for Todo tasks (including tasks left unassigned after a member is deleted).
struct TaskTodoAssigneeBar: View {
    @Environment(HostStore.self) private var host
    let summary: VPTaskSummary
    let onUpdated: (VPTaskDetail) -> Void

    @State private var saving = false

    private var readyProviders: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
    }

    private var unassigned: Bool {
        !summary.hasAssignee || summary.substate == .unassigned
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: unassigned ? "person.crop.circle.badge.exclamationmark" : "person.crop.circle")
                .foregroundStyle(unassigned ? VeilTheme.warning : VeilTheme.secondaryText)
            Text(unassigned ? "task.todo.reassign_hint" : "chat.task.assignee")
                .font(.system(size: 12))
                .foregroundStyle(unassigned ? VeilTheme.warning : VeilTheme.secondaryText)
            Spacer()
            Menu {
                if !host.team.members.isEmpty {
                    Section("picker.members") {
                        ForEach(host.team.members, id: \.id) { member in
                            Button {
                                assignMember(member.id)
                            } label: {
                                if summary.assignee.kind == .member && summary.assignee.memberID == member.id {
                                    Label(member.name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: member.name)
                                }
                            }
                        }
                    }
                }
                if !readyProviders.isEmpty {
                    Section("agents.title") {
                        ForEach(readyProviders, id: \.id) { provider in
                            Button {
                                assignProvider(provider)
                            } label: {
                                let name = VeilLabels.instance(provider)
                                if summary.assignee.kind == .agent && summary.assignee.selection.instanceID == provider.id {
                                    Label(name, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: name)
                                }
                            }
                        }
                    }
                }
            } label: {
                Text(unassigned ? "task.todo.choose_assignee" : TaskStageStyle.assigneeName(for: summary, host: host))
                    .font(.system(size: 12, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .disabled(saving || !host.isConnected)
        }
        .padding(10)
        .background((unassigned ? VeilTheme.warning.opacity(0.08) : VeilTheme.surface), in: RoundedRectangle(cornerRadius: 8))
    }

    private func assignMember(_ memberID: String) {
        saving = true
        Task {
            defer { saving = false }
            let req = VPTaskUpdateRequest.with {
                $0.taskID = summary.id
                $0.setAssignee = true
                $0.assigneeMemberID = memberID
            }
            if let updated = await host.updateTask(req) {
                onUpdated(updated)
            }
        }
    }

    private func assignProvider(_ provider: VPProviderInstance) {
        saving = true
        Task {
            defer { saving = false }
            let req = VPTaskUpdateRequest.with {
                $0.taskID = summary.id
                $0.setAssignee = true
                $0.assigneeSelection = AgentsDirectory.defaultSelection(for: provider)
            }
            if let updated = await host.updateTask(req) {
                onUpdated(updated)
            }
        }
    }
}
