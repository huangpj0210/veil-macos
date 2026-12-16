import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The most members a chat can have; the host refuses more.
enum TeamLimits {
    static let membersPerChat = 16
}

/// The sheets of the chats page (MA-51): making a group, and changing one.
struct TeamSheetView: View {
    let target: TeamSheet

    var body: some View {
        switch target {
        case .newGroup: GroupEditor(chat: nil)
        case let .groupSettings(chat): GroupEditor(chat: chat)
        case let .rule(chat, target): RuleEditor(chat: chat, target: target)
        }
    }
}

/// A group is one project and the members in it. The lead answers what names
/// nobody. Nothing reaches the host until the sheet is saved.
struct GroupEditor: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let chat: VPTeamChat?

    @State private var title: String
    @State private var projectID: String
    @State private var memberIDs: [String]
    @State private var leadMemberID: String
    @State private var firstMessage = ""
    @State private var attempt = FormAttempt<VPChatCreateRequest>()
    @State private var saving = false
    @State private var errorText: String?

    init(chat: VPTeamChat?) {
        self.chat = chat
        _title = State(initialValue: chat?.title ?? "")
        _projectID = State(initialValue: chat?.projectID ?? "")
        _memberIDs = State(initialValue: chat?.memberIds ?? [])
        _leadMemberID = State(initialValue: chat?.leadMemberID ?? "")
    }

    private var isNew: Bool { chat == nil }
    private var projects: [VPProject] {
        let projects = host.shell.projects
        return projects.values.sorted {
            $0.displayName(in: projects).localizedStandardCompare($1.displayName(in: projects)) == .orderedAscending
        }
    }
    /// The members chosen, in the order they are listed.
    private var chosen: [VPTeamMember] { host.team.members.filter { memberIDs.contains($0.id) } }
    private var rosterFull: Bool { memberIDs.count >= TeamLimits.membersPerChat }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedMessage: String { firstMessage.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !saving && host.connection == .connected && !chosen.isEmpty && chosen.count == memberIDs.count
            && (!isNew || host.shell.projects[projectID] != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "team.group.new_title" : "team.group.settings_title")
                .font(.title3.weight(.semibold))
            Form {
                Section {
                    TextField("team.group.name", text: $title, prompt: Text(verbatim: defaultName))
                        .accessibilityIdentifier("team.group.name")
                    if isNew {
                        Picker("team.group.project", selection: $projectID) {
                            Text("team.group.choose_project").tag("")
                            ForEach(projects, id: \.id) { project in
                                Text(verbatim: project.displayName(in: host.shell.projects)).tag(project.id)
                            }
                        }
                        .accessibilityIdentifier("team.group.project")
                    } else if let project = host.shell.projects[projectID] {
                        LabeledContent("team.group.project", value: project.displayName(in: host.shell.projects))
                    }
                }
                Section {
                    ForEach(host.team.members, id: \.id) { member in
                        Toggle(isOn: membership(member.id)) {
                            HStack(spacing: 8) {
                                MemberAvatarView(member.author, size: 22)
                                Text(verbatim: member.name).foregroundStyle(VeilTheme.primaryText)
                                if !member.duty.isEmpty {
                                    Text(verbatim: member.duty)
                                        .font(.callout)
                                        .foregroundStyle(VeilTheme.secondaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .disabled(!memberIDs.contains(member.id) && rosterFull)
                        .accessibilityIdentifier("team.group.member.\(member.id)")
                    }
                    if host.team.members.isEmpty {
                        Text("team.group.no_members").foregroundStyle(VeilTheme.secondaryText)
                    } else if rosterFull {
                        Text("team.group.roster_full").foregroundStyle(VeilTheme.secondaryText)
                    }
                } header: {
                    Text("team.group.members")
                }
                Section {
                    Picker("team.group.lead", selection: leadBinding) {
                        ForEach(chosen, id: \.id) { member in
                            Text(verbatim: member.name).tag(member.id)
                        }
                    }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("team.group.lead")
                } footer: {
                    Text("team.group.lead_explain")
                }
                if isNew {
                    Section {
                        TextEditor(text: $firstMessage)
                            .font(.body)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
                            .accessibilityLabel(Text("team.group.first_message"))
                            .accessibilityIdentifier("team.group.first_message")
                        if !trimmedMessage.isEmpty,
                           let recipient = TeamPlan.groupRecipient(message: trimmedMessage, members: chosen, leadID: leadBinding.wrappedValue) {
                            Label("team.group.recipient \(recipient.name)", systemImage: "arrow.turn.down.right")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("team.group.first_message")
                    } footer: {
                        Text("team.group.first_message_explain")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            if chosen.count != memberIDs.count {
                Button("team.group.remove_missing") { memberIDs = chosen.map(\.id) }.disabled(saving)
            }
            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("orchestration.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(isNew ? "team.group.create" : "orchestration.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityIdentifier("team.group.save")
            }
        }
        .padding(22)
        .interactiveDismissDisabled(saving)
        .frame(width: 570, height: min(isNew ? 720 : 600, (NSScreen.main?.visibleFrame.height ?? 800) - 90))
    }

    /// The name a new group gets when its own is left empty: the project's.
    private var defaultName: String {
        isNew ? (host.shell.projects[projectID]?.name ?? "") : ""
    }

    private func membership(_ id: String) -> Binding<Bool> {
        Binding(
            get: { memberIDs.contains(id) },
            set: { on in
                if on {
                    if !rosterFull, !memberIDs.contains(id) { memberIDs.append(id) }
                } else {
                    memberIDs.removeAll { $0 == id }
                }
            }
        )
    }

    /// The lead is always one of the members: the first when theirs leaves.
    private var leadBinding: Binding<String> {
        Binding(
            get: { chosen.contains { $0.id == leadMemberID } ? leadMemberID : chosen.first?.id ?? "" },
            set: { leadMemberID = $0 }
        )
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                if let chat {
                    _ = try await host.save(chat: .with {
                        $0.id = chat.id
                        $0.kind = chat.kind
                        $0.projectID = chat.projectID
                        $0.memberID = chat.memberID
                        $0.title = trimmedTitle
                        $0.memberIds = memberIDs
                        $0.leadMemberID = leadBinding.wrappedValue
                        $0.muted = chat.muted
                    })
                } else {
                    let addressed = TeamPlan.mentioned(in: trimmedMessage, among: chosen)?.id ?? ""
                    var request = VPChatCreateRequest.with {
                        $0.kind = .group
                        $0.projectID = projectID
                        $0.title = trimmedTitle
                        $0.memberIds = memberIDs
                        $0.leadMemberID = leadBinding.wrappedValue
                        $0.initialMemberID = addressed
                        if !trimmedMessage.isEmpty {
                            $0.initialMessage = .with {
                                $0.text = trimmedMessage
                            }
                        }
                    }
                    let commandID = attempt.command(for: request)
                    if request.hasInitialMessage { request.initialMessage.clientMessageID = commandID }
                    let response = try await host.createChat(request, commandID: commandID)
                    if !response.threadID.isEmpty { window.go(.chats(chatID: response.threadID)) }
                }
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = ErrorText.describe(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
