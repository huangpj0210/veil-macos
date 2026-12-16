import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces

extension HostToolDispatcher {
    /// `veil_delegate_task` in a team chat (MA-53): the member speaking hands
    /// the task to itself or to the member it names. The task runs as that
    /// member in a workspace of its own and reports back to the one who
    /// delegated.
    func teamDelegation(_ args: JSON, _ id: ThreadID, parent: ThreadRecord, turn: TurnRecord,
                        instances: [InstanceID: InstanceRecord]) async throws -> HostToolResult {
        guard let team, let speaker = turn.role, let ref = speaker.member, ref.actsForItself else {
            return errorResult("not_team_member")
        }
        guard ref.canDelegate else { return errorResult("member_cannot_delegate") }
        // A task of a group changes the project's code, so it gets a worktree;
        // a direct chat has no project, so its tasks work in a scratch folder.
        let worktree = parent.projectID != nil
        // Team members cannot override the workspace or model.
        let schema = HostToolCatalog.chatDelegation.schema
        guard let fields = args.object, let properties = schema["properties"]?.object,
              fields.allSatisfy({ key, value in properties[key] != nil && value.string != nil }),
              let task = args["task"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !task.isEmpty, task.utf8.count <= 65536 else {
            return HostToolResult(json: ["ok": false, "error": "invalid_delegation", "inputSchema": schema], isError: true)
        }
        var role: RoleAssignment
        var memberName = ref.name
        if let query = args["member"]?.string, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let member = try await team.member(named: query) else { return errorResult("unknown_member") }
            role = try TeamService.task(for: member, below: speaker.ceiling, instances: instances, now: Date(), isolated: worktree)
            role.member = MemberRef(id: member.id, name: member.name, revision: Int(member.revision), canDelegate: member.canDelegate)
            memberName = member.name
        } else {
            role = speaker
            role.readOnly = false
            role.isolated = worktree
        }
        let now = Date()
        // The project's delegation limits apply to members as they do to roles.
        let config = OrchestrationStore(store: store, resolver: RoleResolver(instances: instances, now: now))
        let profile = try config.read(thread: id).effective
        var job = Delegation.teamTask(parent: id, source: turn.id, role: role,
                                      maxSeconds: profile.hasMaxSeconds ? Int(profile.maxSeconds) : nil,
                                      maxTokens: profile.hasMaxTokens ? profile.maxTokens : nil)
        job.returnTo = turn.role
        let title = Self.taskTitle(args["title"]?.string, task: task)
        var spec = NewThread(projectID: parent.projectID, title: title, workspaceMode: worktree ? .worktree : .main,
                             selection: role.selection, runtimeMode: role.ceiling, initialMessage: MessageInput(text: task))
        spec.delegation = job
        do {
            let receipt = try await processor.submit(
                .delegate(spec, maxDepth: profile.hasMaxDepth ? Int(profile.maxDepth) : 2,
                          maxFanout: profile.hasMaxFanout ? Int(profile.maxFanout) : 4), origin: .agent(id))
            guard case let .thread(child, _) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            let childTaskID = await processor.read { $0.threads[child]?.taskID?.rawValue }
            var out: [String: JSON] = [
                "ok": true, "thread_id": JSON(child.rawValue), "title": JSON(title), "member": JSON(memberName),
                "instance_id": JSON(role.selection.instance.rawValue), "model": JSON(role.selection.model ?? ""),
                "fallback": JSON(role.fallback), "automatic_return": true,
            ]
            if let childTaskID { out["task_id"] = JSON(childTaskID) }
            return jsonResult(.object(out))
        } catch let error as DomainError where error.code == VPErrorCode.threadBusy {
            return errorResult(error.args["limit"] == "depth" ? "depth_limit" : "fanout_limit")
        }
    }

    /// MA-53. A delegated thread already has a single return path. A caller
    /// passing its ID to the board waiter must not register another wake-up.
    func delegatedWait(_ child: ThreadID, parent: ThreadID, session: SessionID?) async -> HostToolResult {
        let result = await processor.read { state -> JSON? in
            guard let session, let active = state.threads[parent]?.activeTurnID,
                  let turn = state.turns[active], turn.sessionID == session, turn.status.isActive,
                  let owner = turn.role?.member?.id, let task = state.threads[child], task.parentThreadID == parent,
                  let job = task.delegation, job.parent == parent, job.returnTo?.member?.id == owner,
                  job.question != true, job.managed != true else { return nil }
            return ["ok": true, "thread_id": JSON(child.rawValue), "armed": false,
                    "automatic_return": JSON(!job.cancelled && !job.returned),
                    "returned": JSON(job.returned), "cancelled": JSON(job.cancelled)]
        }
        guard let result else { return errorResult(VPErrorCode.taskNotFound) }
        return jsonResult(result)
    }

    /// A task's title: the one asked for, else the first line of the task.
    static func taskTitle(_ asked: String?, task: String) -> String {
        let wanted = asked?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let line = (wanted.isEmpty ? String(task.split(whereSeparator: \.isNewline).first ?? "") : wanted)
            .replacingOccurrences(of: "\t", with: " ")
        return line.count <= 80 ? line : String(line.prefix(79)) + "…"
    }
}
