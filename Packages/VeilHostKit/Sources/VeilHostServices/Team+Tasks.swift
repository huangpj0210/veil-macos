import Foundation
import VeilEngine
import VeilProtocol

extension TeamService {
    /// The member a tool argument names: by id, or by name regardless of case.
    func member(named query: String) throws -> VPTeamMember? {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        if let member = try member(id: wanted) { return member }
        return try members().first { $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
    }

    /// The frozen assignment a task for `member` runs under (MA-52): the
    /// member's own model, at no more permission than `ceiling` allows and its
    /// agent honours, in a workspace of its own. The instructions stay empty:
    /// the member is told what the task is when it starts (`taskBrief(for:)`).
    static func task(for member: VPTeamMember, below ceiling: RuntimeMode, instances: [InstanceID: InstanceRecord],
                     now: Date, isolated: Bool) throws -> RoleAssignment {
        // Check the parent's limit while trying candidates, so an incompatible
        // primary cannot hide a fallback that can run the task safely.
        var role = try assign(member, instances: instances, now: now, parentCeiling: ceiling)
        role.isolated = isolated
        return role
    }

    /// What a member doing a task is told (MA-52, HS-02): either a teammate-delegated
    /// task/answer, or a user-assigned engineering task.
    func taskBrief(for effect: StartTurnEffect, member: VPTeamMember) async throws -> MemberBrief? {
        guard let ref = effect.member else { return nil }
        let threadID = effect.threadID
        let current = MemberRef(id: member.id, name: member.name, revision: Int(member.revision),
                                canDelegate: ref.canDelegate && member.canDelegate, exchangeDepth: ref.exchangeDepth)
        let notes = Self.notes(try memoryText(memberID: member.id, projectID: effect.projectID?.rawValue ?? ""))

        let context = await processor.read { state -> (delegation: (from: String?, chat: ThreadID?, worktree: Bool, question: Bool)?,
                                                       userTask: (title: String, criteria: String, workspaceMode: WorkspaceMode, branch: String?)?) in
            guard let thread = state.threads[threadID] else { return (nil, nil) }
            if let job = thread.delegation {
                return ((job.returnTo?.member?.name ?? state.turns[job.source]?.role?.member?.name,
                         job.parent, thread.projectID != nil, job.question == true), nil)
            }
            if let taskID = thread.taskID, let task = state.tasks[taskID] {
                return (nil, (task.title, task.acceptanceCriteria, thread.workspaceMode, thread.workspace.branch))
            }
            return (nil, nil)
        }

        if let handed = context.delegation {
            let chat = try handed.chat.flatMap { try self.chat(threadID: $0) }
            if handed.question {
                return MemberBrief.make(answer: .init(member: current, duty: member.duty, handbook: member.handbook,
                                                       from: handed.from ?? member.name, group: chat?.kind == .group ? chat?.title : nil))
            }
            return MemberBrief.make(task: .init(member: current, duty: member.duty, handbook: member.handbook,
                                                from: handed.from ?? member.name, chatTitle: chat?.title ?? "", worktree: handed.worktree,
                                                notes: notes))
        }
        if let userTask = context.userTask {
            return MemberBrief.make(userTask: .init(
                member: current, duty: member.duty, handbook: member.handbook,
                taskTitle: userTask.title, acceptanceCriteria: userTask.criteria,
                workspaceMode: userTask.workspaceMode, branch: userTask.branch, notes: notes
            ))
        }
        return nil
    }
}
