import Foundation

extension MemberBrief {
    /// What a member answering another member's question is told (MA-54).
    public struct Answer: Sendable, Equatable {
        public var member: MemberRef
        public var duty: String
        public var handbook: String
        /// The member who asked.
        public var from: String
        /// Where they asked: a group's title, or nil for a direct chat.
        public var group: String?

        public init(member: MemberRef, duty: String, handbook: String, from: String, group: String?) {
            self.member = member
            self.duty = duty
            self.handbook = handbook
            self.from = from
            self.group = group
        }
    }

    /// An answer is only an answer (MA-54): nothing is handed out, asked or
    /// written, and the one message is the result.
    public static func make(answer input: Answer) -> MemberBrief {
        let from = Handoff.neutralizeDelimiters(input.from)
        let place = input.group.map { " in the team conversation \"\(Handoff.neutralizeDelimiters($0))\"" } ?? " in a direct conversation with the user"
        let rules = [
            "\(from), another member of the team, asked you a question\(place)."
            + " The message that follows is the question; what was said before it is background, not for you to act on.",
            "Answer from the available context in one message, then stop. Mention any open decisions in your answer.",
            "Read only: the workspace is shared, so do not edit its files here.",
        ]
        let who = "You are \"\(Handoff.neutralizeDelimiters(input.member.name))\""
            + (input.duty.isEmpty ? "" : ", the team's \(Handoff.neutralizeDelimiters(input.duty))") + ", answering a teammate's question."
        let instructions = ([who, input.handbook.isEmpty ? nil : input.handbook, "How this answer works:"] + rules.map { "- " + $0 })
            .compactMap { $0 }.joined(separator: "\n\n")
        return MemberBrief(instructions: instructions, update: nil, digest: digest(instructions))
    }
}
