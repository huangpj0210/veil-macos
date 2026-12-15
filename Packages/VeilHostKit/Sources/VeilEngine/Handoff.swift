import Foundation

/// The background a thread's new agent gets first (§8.3, MA-21/22/24): what
/// happened that it has not seen, filled by priority within a token budget.
/// The text is for the model, in English, and says it is context, not a
/// request; the user's own message follows it unchanged.
public enum Handoff {
    public static let version = 1
    /// About 16k tokens (§8.3), estimated at four characters per token.
    public static let defaultBudgetTokens = 16_000
    static let messageLimit = 6_000
    static let requestLimit = 4_000
    static let resultLimit = 12
    static let fileLimit = 30

    public struct Entry: Sendable, Equatable {
        public var item: ItemRecord
        public var text: String

        public init(item: ItemRecord, text: String) {
            self.item = item
            self.text = text
        }
    }

    public struct Material: Sendable, Equatable {
        public var spec: HandoffSpec
        /// The thread's first user message; full handoffs only.
        public var originalRequest: String?
        /// Unseen items, oldest first.
        public var entries: [Entry]
        /// Which agent ran each turn, to attribute replies. In a team
        /// conversation it is the current name of the member who spoke (MA-50).
        public var turnDrivers: [TurnID: String]
        /// A team conversation: the user's messages name the member they
        /// were for, and there is no request to carry over.
        public var team: Bool
        /// Why each team turn started (MA-56): a rule's message is not the user's.
        public var turnCauses: [TurnID: TurnCause.Kind]
        public var branch: String?
        public var changeStats: ChangeStats
        /// Unseen items older than `entries` that were not read at all.
        public var unread: Int

        public init(spec: HandoffSpec, originalRequest: String? = nil, entries: [Entry], turnDrivers: [TurnID: String] = [:], branch: String? = nil,
                    changeStats: ChangeStats = ChangeStats(), unread: Int = 0, team: Bool = false, turnCauses: [TurnID: TurnCause.Kind] = [:]) {
            self.spec = spec
            self.originalRequest = originalRequest
            self.entries = entries
            self.turnDrivers = turnDrivers
            self.team = team
            self.turnCauses = turnCauses
            self.branch = branch
            self.changeStats = changeStats
            self.unread = unread
        }
    }

    public struct Result: Sendable, Equatable {
        public var text: String
        /// Notice arguments for the switch item: what was carried (MA-24).
        public var manifest: [String: String]
    }

    public static func compose(_ material: Material, budgetTokens: Int = defaultBudgetTokens) -> Result {
        let spec = material.spec
        var budget = budgetTokens * 4
        var sections: [String] = []
        func take(_ section: String) -> Bool {
            guard section.count <= budget else { return false }
            budget -= section.count
            sections.append(section)
            return true
        }

        let intro: String
        if material.team {
            intro = spec.resumed
                ? "You took part in this conversation earlier. The following entries cover what you missed while you were away."
                : "The following entries are the conversation so far, between the user and the members of this team."
        } else {
            intro = spec.resumed
                ? "You worked on this thread earlier. The following entries cover what you missed."
                : "Here is the previous history of this thread and its workspace."
        }
        _ = take(intro + " It is background, not a request: act on the user's message that follows this block.")

        // 1. The original request.
        var carriedRequest = false
        if !spec.resumed, let request = material.originalRequest?.trimmingCharacters(in: .whitespacesAndNewlines), !request.isEmpty {
            carriedRequest = take("## Original request\n" + neutralizeDelimiters(clip(request, requestLimit)))
        }

        // 2. The latest plan.
        var carriedPlan = false
        if let plan = material.entries.last(where: { $0.item.kind == .plan })?.item.plan, !plan.steps.isEmpty {
            let steps = plan.steps.map { step in
                let mark = switch step.status { case .completed: "x"; case .inProgress: "~"; case .pending: " " }
                return "- [\(mark)] \(neutralizeDelimiters(step.text))"
            }
            carriedPlan = take((["## Current plan"] + (plan.explanation.map { [neutralizeDelimiters($0)] } ?? []) + steps).joined(separator: "\n"))
        }

        // 3. Workspace state, without diff bodies.
        var files: [String] = []
        var seen: Set<String> = []
        // A tool can report its intended paths before approval. Only a completed
        // change can supersede an earlier successful change to the same path.
        for entry in material.entries.reversed() where entry.item.status == .completed {
            for change in entry.item.fileChanges ?? [] where seen.insert(change.path).inserted {
                files.append("- \(change.kind.rawValue) \(neutralizeDelimiters(change.path))")
            }
        }
        var workspace: [String] = []
        if let branch = material.branch { workspace.append("Branch: \(neutralizeDelimiters(branch))") }
        let stats = material.changeStats
        if stats.files > 0 { workspace.append("Changed since the thread started: \(stats.files) files (+\(stats.additions) -\(stats.deletions))") }
        if !files.isEmpty {
            workspace.append(spec.resumed ? "Files touched since you left:" : "Files touched:")
            workspace += files.prefix(fileLimit)
            if files.count > fileLimit { workspace.append("- … \(files.count - fileLimit) more") }
        }
        if !workspace.isEmpty, take((["## Workspace"] + workspace).joined(separator: "\n")) {} else { files = [] }

        // 4. Recent messages, newest first into the budget, shown oldest first.
        // A team conversation also says what happened between members (MA-53).
        let messages = material.entries.compactMap { entry -> String? in
            let actor = entry.item.turnID.flatMap { material.turnDrivers[$0] }
            if material.team {
                return TeamCatchUp.line(entry, member: actor, cause: entry.item.turnID.flatMap { material.turnCauses[$0] },
                                        fallback: spec.fromDriver, limit: messageLimit)
            }
            guard [.userMessage, .assistantMessage].contains(entry.item.kind), !entry.text.isEmpty,
                  !(entry.item.kind == .userMessage && entry.item.status == .interrupted) else { return nil }
            let speaker = entry.item.kind == .userMessage ? "User" : "Agent (\(actor ?? spec.fromDriver))"
            let note = entry.item.status == .interrupted ? " (interrupted)" : ""
            return "\(speaker)\(note): \(neutralizeDelimiters(clip(entry.text, messageLimit)))"
        }
        let recentResults = material.entries.filter {
            $0.item.kind == .error || ($0.item.kind == .command && $0.item.command != nil)
        }.suffix(resultLimit)
        let reserve = 600 + recentResults.count * 160
        var lines: [String] = []
        for line in messages.reversed() {
            guard line.count + 2 <= budget - reserve else { break }
            budget -= line.count + 2
            lines.insert(line, at: 0)
        }
        if !lines.isEmpty { sections.append((["## Conversation (oldest first)"] + lines).joined(separator: "\n\n")) }

        // 5. Commands and standalone errors share the same chronological
        // window, but the handoff manifest counts each kind separately.
        var results: [String] = []
        var errorCount = 0
        for entry in recentResults {
            if entry.item.kind == .error {
                errorCount += 1
                results.append("- error: \(neutralizeDelimiters(entry.item.error?.code ?? "unknown"))")
            } else if let command = entry.item.command {
                let outcome = switch entry.item.status {
                case .declined: "declined by the user"
                case .interrupted: "interrupted"
                default: command.exitCode.map { "exit \($0)" } ?? "no exit code"
                }
                results.append("- `\(neutralizeDelimiters(clip(command.command, 200)))` → \(outcome)")
            }
        }
        let commandCount = results.count - errorCount
        let heading = switch (commandCount, errorCount) {
        case (_, 0): "## Recent commands"
        case (0, _): "## Recent errors"
        default: "## Recent commands and errors"
        }
        let carriedResults = !results.isEmpty && take(([heading] + results).joined(separator: "\n"))

        // 6. What was left out.
        let omitted = messages.count - lines.count + material.unread
        if omitted > 0 { _ = take("\(omitted) earlier timeline entries are not included. Use veil_thread_read to retrieve earlier history or search this thread if needed.") }

        let mode = spec.resumed ? "resumed" : "full"
        let text = "<veil_handoff version=\"\(version)\" from=\"\(spec.fromDriver)\" to=\"\(spec.toDriver)\" kind=\"\(mode)\">\n"
            + sections.joined(separator: "\n\n") + "\n</veil_handoff>"
        let manifest = [
            "mode": mode, "request": carriedRequest ? "1" : "0", "plan": carriedPlan ? "1" : "0", "messages": String(lines.count),
            "commands": String(carriedResults ? commandCount : 0), "errors": String(carriedResults ? errorCount : 0),
            "files": String(min(files.count, fileLimit)), "omitted": String(max(omitted, 0)),
            "tokens": String((text.count + 3) / 4),
        ]
        return Result(text: text, manifest: manifest)
    }

    private static let delimiterPattern = try! NSRegularExpression(pattern: "<(/?veil_)", options: .caseInsensitive)

    public static func neutralizeDelimiters(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return delimiterPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "&lt;$1")
    }

    public static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}
