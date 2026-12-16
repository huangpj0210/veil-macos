import Foundation

extension MemberBrief {
    /// What a member doing a task is told (MA-53). `from` is the member who
    /// handed the task out; the task itself is the message that follows.
    public struct Task: Sendable, Equatable {
        public var member: MemberRef
        public var duty: String
        public var handbook: String
        public var from: String
        /// The conversation the task was handed out in.
        public var chatTitle: String
        /// The task has a worktree of its own; otherwise a scratch folder.
        public var worktree: Bool
        public var notes: [Note] = []

        public init(member: MemberRef, duty: String, handbook: String, from: String, chatTitle: String, worktree: Bool,
                    notes: [Note] = []) {
            self.member = member
            self.duty = duty
            self.handbook = handbook
            self.from = from
            self.chatTitle = chatTitle
            self.worktree = worktree
            self.notes = notes
        }
    }

    /// A task is not a conversation: nothing is asked here, and the last
    /// message is the result. There is no state to catch up on.
    public static func make(task input: Task) -> MemberBrief {
        let from = Handoff.neutralizeDelimiters(input.from)
        let place = input.worktree
            ? "You are in a worktree made for this task: make the change here, run the checks that apply, and stop when it is done or blocked."
              + " The project's main checkout is not yours to edit. Other tasks have separate worktrees."
              + " Respect read-only assignments. For implementation, deliver independent changes before spending time on unrelated setup."
              + " If a check is blocked, try a focused alternative and distinguish local evidence from pending integration checks."
            : "You are in a scratch folder made for this task: write whatever the task needs here."
        var rules = [
            "\(from) handed you this task in the team conversation \"\(Handoff.neutralizeDelimiters(input.chatTitle))\"."
            + " The message that follows is the task itself.",
            place,
            "Your last message is the result. It goes back to \(from) on its own, so say what you changed, what you checked and"
            + " what is left. Nobody answers questions here: a decision only the user can make is a reason to stop, explained in that message.",
        ]
        let notes = noteLines(input.notes, budget: noteLimit)
        if !notes.isEmpty { rules.append("Notes you keep for this project:\n" + notes.map { "- " + $0 }.joined(separator: "\n")) }
        let who = "You are \"\(Handoff.neutralizeDelimiters(input.member.name))\""
            + (input.duty.isEmpty ? "" : ", the team's \(Handoff.neutralizeDelimiters(input.duty))") + ", doing a task for the team."
        let instructions = ([who, input.handbook.isEmpty ? nil : input.handbook, "How this task works:"] + rules.map { "- " + $0 })
            .compactMap { $0 }.joined(separator: "\n\n")
        return MemberBrief(instructions: instructions, update: nil, digest: digest(instructions))
    }

    /// What a member doing a user-assigned engineering task is told (HS-02, doc 06 §6.3).
    public struct UserTask: Sendable, Equatable {
        public var member: MemberRef
        public var duty: String
        public var handbook: String
        public var taskTitle: String
        public var acceptanceCriteria: String
        public var workspaceMode: WorkspaceMode
        public var branch: String?
        public var notes: [Note] = []

        public init(member: MemberRef, duty: String, handbook: String, taskTitle: String,
                    acceptanceCriteria: String = "", workspaceMode: WorkspaceMode, branch: String? = nil,
                    notes: [Note] = []) {
            self.member = member
            self.duty = duty
            self.handbook = handbook
            self.taskTitle = taskTitle
            self.acceptanceCriteria = acceptanceCriteria
            self.workspaceMode = workspaceMode
            self.branch = branch
            self.notes = notes
        }
    }

    public static func make(userTask input: UserTask) -> MemberBrief {
        let place: String = switch input.workspaceMode {
        case .worktree:
            "You are in a dedicated git worktree" + (input.branch.map { " (\($0))" } ?? "")
                + " created for this task: make changes here, run relevant checks, and stop when ready for human review."
        case .main:
            "You are working in the project directory: keep changes focused on this task and do not switch branches while running."
        case .scratch:
            "You are in a dedicated scratch directory for this task."
        }
        var rules = [
            "The user assigned you the task \"\(Handoff.neutralizeDelimiters(input.taskTitle))\".",
            place,
            "When you finish, summarize what you changed, what checks you ran, and any remaining caveats. The user will review your delivery before merging.",
            "If you encounter an ambiguity or decision only the user can make, use the question request tool instead of guessing or ending silently.",
        ]
        if !input.acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rules.append("Acceptance criteria:\n\(Handoff.neutralizeDelimiters(input.acceptanceCriteria))")
        }
        let notes = noteLines(input.notes, budget: noteLimit)
        if !notes.isEmpty {
            rules.append("Notes you keep for this project:\n" + notes.map { "- " + $0 }.joined(separator: "\n"))
        }
        let who = "You are \"\(Handoff.neutralizeDelimiters(input.member.name))\""
            + (input.duty.isEmpty ? "" : ", the team's \(Handoff.neutralizeDelimiters(input.duty))") + ", executing an assigned task."
        let instructions = ([who, input.handbook.isEmpty ? nil : input.handbook, "How this task works:"] + rules.map { "- " + $0 })
            .compactMap { $0 }.joined(separator: "\n\n")
        return MemberBrief(instructions: instructions, update: nil, digest: digest(instructions))
    }
}
