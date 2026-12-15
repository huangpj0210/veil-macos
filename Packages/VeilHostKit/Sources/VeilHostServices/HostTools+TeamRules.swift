import Foundation
import VeilEngine
import VeilProtocol
import VeilSurfaces

extension HostToolCatalog {
    static let directRule = rule(group: false)

    static func rule(group: Bool) -> Tool {
        var fields: [String: JSON] = [
            "name": ["type": "string", "maxLength": 80],
            "instructions": ["type": "string", "maxLength": 4096, "description": "What the member does on each run."],
            "every": ["type": "string", "enum": group ? ["day", "week", "pr_merged", "ci_failed"] : ["day", "week"]],
            "at": ["type": "string", "description": "Required for day and week. Local time of day, HH:mm."],
            "weekdays": ["type": "array", "minItems": 1, "items": ["type": "integer", "minimum": 1, "maximum": 7],
                         "description": "Required for week. ISO weekdays, Monday (1) to Sunday (7)."],
        ]
        if group {
            fields["branch"] = ["type": "string", "maxLength": 200, "description": "For repository events only. Defaults to all branches."]
            fields["member"] = ["type": "string", "description": "Member in this chat by name or ID. Defaults to yourself."]
        }
        return Tool(name: "veil_rule_propose",
                    description: "Propose a rule for this chat. It runs only after the user confirms the proposal.",
                    schema: obj(fields, required: ["name", "instructions", "every"] + (group ? [] : ["at"])), readOnly: false)
    }
}

extension HostToolDispatcher {
    static let maxRuleName = 80
    static let maxRuleBytes = 4_096

    /// `veil_rule_propose` (MA-56): a member sets out a rule for this chat.
    /// It becomes a card in the conversation; the rule starts only when the
    /// user confirms it there, so a member never switches one on by itself.
    func rulePropose(_ args: JSON, _ id: ThreadID, parent: ThreadRecord, turn: TurnRecord) async throws -> HostToolResult {
        guard let team, let speaker = turn.role?.member, speaker.actsForItself, parent.chat != nil else {
            return errorResult("not_team_member")
        }
        func trimmed(_ value: JSON?) -> String? { value?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let name = trimmed(args["name"]), !name.isEmpty, name.count <= Self.maxRuleName,
              let instruction = trimmed(args["instructions"]), !instruction.isEmpty, instruction.utf8.count <= Self.maxRuleBytes,
              let every = args["every"]?.string else { return errorResult("invalid_rule") }
        // A rule for what happens in the repository (MA-57) has a branch, not a time.
        var branch = ""
        if VPEventKind(proposal: every) != nil {
            guard let chat = try await team.chat(threadID: id), chat.kind == .group else { return errorResult("not_a_group") }
            branch = trimmed(args["branch"]) ?? ""
            guard branch.count <= TeamService.maxRuleBranch, !branch.hasPrefix("-") else { return errorResult("invalid_rule") }
        } else {
            guard every == "day" || every == "week", let at = trimmed(args["at"]), Self.clock(at) != nil else {
                return errorResult("invalid_rule")
            }
        }
        var weekdays: [Int] = []
        if every == "week" {
            guard let days = args["weekdays"]?.array else { return errorResult("invalid_rule") }
            for item in days {
                guard let day = item.int, (1...7).contains(day) else { return errorResult("invalid_rule") }
                weekdays.append(day)
            }
            guard !weekdays.isEmpty else { return errorResult("invalid_rule") }
            weekdays = Array(Set(weekdays)).sorted()
        }
        // The rule runs as the member it names, or as the one proposing.
        var member = speaker
        if let query = trimmed(args["member"]), !query.isEmpty {
            guard let found = try await team.member(named: query), let chat = try await team.chat(threadID: id),
                  chat.memberIds.contains(found.id) else { return errorResult("unknown_member") }
            member = MemberRef(id: found.id, name: found.name, revision: Int(found.revision), canDelegate: found.canDelegate)
        }
        _ = try await processor.submit(.chat(.proposal(chat: id, source: turn.id, fields: [
            "name": name, "instructions": instruction, "every": every, "at": trimmed(args["at"]) ?? "",
            "weekdays": weekdays.map(String.init).joined(separator: ","), "branch": branch,
            "member": member.id, "member_name": member.name, "from": speaker.name,
        ])), origin: .system)
        return jsonResult(["ok": true, "status": JSON("proposed"),
                           "note": JSON("The rule is now proposed to the user in the conversation. It starts only when they confirm it.")])
    }

    /// `HH:mm`, or `H:mm`.
    static func clock(_ text: String) -> (hour: Int, minute: Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour),
              (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }
}
