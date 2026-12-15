import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The notes a member keeps for this chat (MA-55): read them, edit them,
/// undo the latest change. A group's notes are for its project; a direct
/// chat has the one general note.
struct TeamMemoryTab: View {
    let notes: TeamNoteSessions
    let editorHeight: CGFloat
    let members: [VPTeamMember]
    /// The project the notes are for; empty for the general note.
    let scope: String
    /// The member whose notes are shown; nil is the first.
    @Binding var memberID: String?

    private var member: VPTeamMember? { members.first { $0.id == (memberID ?? "") } ?? members.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if members.count > 1, let member {
                Picker("team.panel.member", selection: Binding(get: { member.id }, set: { memberID = $0 })) {
                    ForEach(members, id: \.id) { candidate in
                        Text(verbatim: candidate.name).tag(candidate.id)
                    }
                }
            }
            if let member {
                MemberMemoryEditor(member: member, scope: scope, editorHeight: editorHeight,
                                   session: notes.session(member: member.id, scope: scope))
                    .id("\(member.id)|\(scope)")
            }
        }
    }
}

// Owned by ChatsPage so tab and member changes preserve edits and pending saves.
@MainActor final class TeamNoteSessions {
    private var sessions: [String: [String: Session]] = [:]

    @Observable final class Session {
        var draft = TeamMemoryDraft()
        var saving = false
        var errorText: String?
    }

    func session(member: String, scope: String) -> Session {
        if let existing = sessions[member]?[scope] { return existing }
        let session = Session()
        sessions[member, default: [:]][scope] = session
        return session
    }
}

/// Scope the state and in-flight callbacks to one note, even if the user
/// switches to another member or project before the host responds.
private struct MemberMemoryEditor: View {
    @Environment(HostStore.self) private var host
    let member: VPTeamMember
    let scope: String
    let editorHeight: CGFloat
    let session: TeamNoteSessions.Session
    @FocusState private var focused: Bool

    private var memory: VPMemory? { host.team.memory(memberID: member.id, projectID: scope) }
    private var trimmed: String { session.draft.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(scope.isEmpty ? "team.memory.title_general" : "team.memory.title_project",
                      systemImage: "note.text")
                    .font(.headline)
                Spacer()
                if session.saving || (memory == nil && session.errorText == nil) {
                    ProgressView().controlSize(.small)
                } else if memory == nil {
                    Button("host.retry") {
                        session.errorText = nil
                        Task { await load() }
                    }
                    .controlSize(.small)
                }
            }
            ZStack(alignment: .topLeading) {
                TextEditor(text: Binding(get: { session.draft.text }, set: { session.draft.edit($0) }))
                    .disabled(memory == nil)
                    .font(.system(size: 12.5))
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .frame(height: editorHeight)
                    .accessibilityLabel(Text(scope.isEmpty ? "team.memory.title_general" : "team.memory.title_project"))
                    .accessibilityIdentifier("team.memory.editor")
                if session.draft.text.isEmpty, memory != nil {
                    Text("team.memory.placeholder")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 11)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(focused ? VeilTheme.chatAccent : VeilTheme.border, lineWidth: focused ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
            if let errorText = session.errorText {
                Text(verbatim: errorText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let memory, session.draft.isDirty, session.draft.baseRevision != memory.revisionID, !session.saving {
                DisclosureGroup("team.memory.conflict") {
                    Text(verbatim: memory.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout)
                HStack {
                    Button("team.memory.reload") {
                        session.draft = TeamMemoryDraft()
                        session.draft.receive(memory)
                        session.errorText = nil
                    }
                    Spacer()
                    Button("team.memory.overwrite", role: .destructive) {
                        change(undo: false, revision: memory.revisionID)
                    }
                    .disabled(host.connection != .connected)
                }
                .controlSize(.small)
            } else {
                HStack(spacing: 8) {
                    if let memory, memory.revisionID > 0 || !memory.earlier.isEmpty {
                        Button("team.memory.undo") { change(undo: true, revision: memory.revisionID) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(Text(verbatim: memory.earlier.first?.text ?? ""))
                            .disabled(session.saving || session.draft.isDirty || host.connection != .connected)
                    }
                    Spacer()
                    Button("team.memory.save") { change(undo: false, revision: session.draft.baseRevision) }
                        .keyboardShortcut(focused ? KeyboardShortcut(.return, modifiers: .command) : nil)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(session.saving || memory == nil || host.connection != .connected || trimmed == (memory?.text ?? ""))
                        .accessibilityIdentifier("team.memory.save")
                }
            }
            Text("team.memory.hint")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: host.connection == .connected) { await load() }
        .onChange(of: memory, initial: true) { _, memory in
            if let memory, !session.saving { session.draft.receive(memory) }
        }
    }

    private func load() async {
        guard memory == nil else { return }
        session.errorText = nil
        do {
            try await host.loadMemory(memberID: member.id, projectID: scope)
        } catch {
            if !Task.isCancelled { show(error) }
        }
    }

    private func change(undo: Bool, revision: Int64) {
        guard !session.saving else { return }
        let submitted = session.draft.editCount
        let text = trimmed
        session.saving = true
        session.errorText = nil
        Task {
            defer { session.saving = false }
            do {
                let saved = if undo {
                    try await host.undoMemory(memberID: member.id, projectID: scope, revision: revision)
                } else {
                    try await host.saveMemory(memberID: member.id, projectID: scope, text: text, revision: revision)
                }
                session.draft.receive(saved, acknowledging: submitted)
                if let memory { session.draft.receive(memory) }
            } catch {
                show(error)
                if let memory { session.draft.receive(memory) }
            }
        }
    }

    private func show(_ error: Error) {
        session.errorText = ErrorText.describe((error as? VPRemoteError)?.error ?? VPVeilError(code: VPErrorCode.connectionClosed))
    }
}
