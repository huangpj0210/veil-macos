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
}
