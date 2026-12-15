import Foundation

/// How a team conversation reads to a member who catches up on it (MA-51),
/// and to a member who is handed it as background (MA-53, MA-54). An
/// ordinary thread's handoff speaks of agents and the user; here the speakers
/// are members, a rule speaks for the user only with its own instruction, and
/// what came from outside (a repository event) never reads as anyone's word.
public enum TeamCatchUp {
    /// One line of the conversation for an entry, or nil when it is not part
    /// of what a member is told. `member` is the current name of the member
    /// whose turn the entry belongs to; `fallback` names the speaker otherwise.
    public static func line(_ entry: Handoff.Entry, member: String?, cause: TurnCause.Kind?, fallback: String, limit: Int) -> String? {
        let item = entry.item
        let name = member.map(Handoff.neutralizeDelimiters)
        func body(_ text: String) -> String { Handoff.neutralizeDelimiters(Handoff.clip(text, limit)) }
        switch item.kind {
        case .userMessage:
            guard item.status != .interrupted, !entry.text.isEmpty else { return nil }
            guard cause == .rule else { return (name.map { "User (to \($0))" } ?? "User") + ": " + body(entry.text) }
            // The rule's instruction is the user's; the events it brought were shown to its member only.
            let (instruction, events) = withoutSourceEvents(entry.text)
            guard !instruction.isEmpty || events else { return nil }
            return "Rule (for \(name ?? "a member")): " + body(instruction)
                + (events ? " [It came with repository events from GitHub, shown only to \(name ?? "that member").]" : "")
        case .assistantMessage:
            guard !entry.text.isEmpty else { return nil }
            let note = item.status == .interrupted ? " (interrupted)" : ""
            return "Agent (\(name ?? Handoff.neutralizeDelimiters(fallback)))\(note): " + body(entry.text)
        case .notice:
            guard let notice = item.notice, let thread = notice.args["thread"].map(Handoff.neutralizeDelimiters) else { return nil }
            let other = notice.args["member"].map(Handoff.neutralizeDelimiters) ?? "another member"
            switch notice.code {
            case "role.returned":
                return "Team: a task handed out by \(name ?? other) came back to them (thread \(thread))."
            case "member.answered":
                let from = notice.args["from"].map(Handoff.neutralizeDelimiters) ?? "Another member"
                return "Team: \(from) answered a question \(name ?? other) had asked (thread \(thread))."
            case "member.exchange":
                return "Team: \(name ?? "A member") asked \(other) a question (thread \(thread))."
            default:
                return nil
            }
        default:
            return nil
        }
    }

    private static let sourceEvent = try! NSRegularExpression(pattern: "<veil_source_event>.*?</veil_source_event>\\s*",
                                                              options: [.caseInsensitive, .dotMatchesLineSeparators])

    /// A rule's message without the repository events that were put ahead of
    /// its instruction (MA-57), and whether there were any.
    public static func withoutSourceEvents(_ text: String) -> (text: String, removed: Bool) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard sourceEvent.firstMatch(in: text, range: range) != nil else { return (text, false) }
        let rest = sourceEvent.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return (rest.trimmingCharacters(in: .whitespacesAndNewlines), true)
    }
}
