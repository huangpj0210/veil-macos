import Foundation
import VeilEngine

/// Antigravity-specific ACP extensions extracted from `ACPMapping` and `ACPSession`.
enum ACPAntigravitySupport {
    private static let warningLimit = 512

    /// Exact diagnostic observed on agy 1.5.28. Neither a sign-out nor an
    /// exhausted quota can be inferred from a rejected product license.
    static let licenseWarning = "⚠ You do not have a valid license of this product. "
        + "Please contact your administrator to request a license. If you are not an enterprise user "
        + "and believe you are receiving this message as an error, please try using the latest version "
        + "and logging in again. (#3501)"

    /// Native Antigravity user-input questions arrive over `session/request_permission`
    /// with `interaction_` toolCallIds; their options are question answers, not approvals.
    static func isUserInputRequest(_ params: JSONValue) -> Bool {
        guard let toolCallID = params["toolCall"]?["toolCallId"]?.string else { return false }
        return toolCallID.hasPrefix("interaction_")
    }

    static func userInputRequest(native: String, params: JSONValue) -> AgentRequest? {
        guard isUserInputRequest(params),
              let toolCallID = params["toolCall"]?["toolCallId"]?.string,
              let rawOptions = params["options"]?.array, !rawOptions.isEmpty else {
            return nil
        }
        var seen = Set<String>()
        var questionOptions: [QuestionRecord.Option] = []
        for entry in rawOptions {
            guard let optionID = entry["optionId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !optionID.isEmpty,
                  seen.insert(optionID).inserted else {
                return nil
            }
            let rawName = entry["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (rawName?.isEmpty == false ? rawName! : optionID)
            let boundedLabel = label.count > 240 ? String(label.prefix(237)) + "..." : label
            questionOptions.append(QuestionRecord.Option(label: boundedLabel, description: boundedLabel == optionID ? nil : optionID))
        }
        let rawTitle = params["toolCall"]?["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = (rawTitle?.isEmpty == false ? rawTitle! : nil) ?? "Choose an option."
        let question = QuestionRecord(
            id: toolCallID,
            header: "Question",
            text: prompt,
            options: questionOptions,
            allowOther: false,
            secret: false
        )
        return AgentRequest(
            nativeID: native,
            kind: .question,
            nativeItemID: toolCallID,
            reason: prompt,
            questions: [question]
        )
    }

    static func userInputResponse(options: [JSONValue], decision: RequestDecision) -> JSONValue {
        if decision.kind == .cancel || decision.kind == .decline || decision.kind == .declineForSession {
            return ["outcome": ["outcome": "cancelled"]]
        }
        let chosenValue = decision.answers.first?.values.first
            ?? decision.optionID
            ?? decision.feedback
        if let chosenValue, !chosenValue.isEmpty {
            if let direct = options.first(where: { $0["optionId"]?.string == chosenValue })?["optionId"]?.string {
                return ["outcome": ["outcome": "selected", "optionId": .string(direct)]]
            }
            if let byName = options.first(where: {
                $0["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) == chosenValue
            })?["optionId"]?.string {
                return ["outcome": ["outcome": "selected", "optionId": .string(byName)]]
            }
        }
        return ["outcome": ["outcome": "cancelled"]]
    }

    /// Reads Antigravity's `_meta["agy.security.warning"]` (`message` or `title`).
    static func securityWarning(option: JSONValue) -> String? {
        guard let warning = option["_meta"]?["agy.security.warning"] else { return nil }
        let rawMessage = warning["message"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = warning["title"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = (rawMessage?.isEmpty == false ? rawMessage : nil)
            ?? (rawTitle?.isEmpty == false ? rawTitle : nil)
        guard let text else { return nil }
        if text.count > warningLimit {
            return String(text.prefix(warningLimit - 3)) + "..."
        }
        return text
    }

    static func isCommandFailure(_ call: JSONValue, exitCode: Int32?) -> Bool {
        guard call["kind"]?.string == "execute",
              call["status"]?.string == "completed",
              let exitCode, exitCode != 0,
              call["rawInput"]?["IsDaemon"]?.bool != true else {
            return false
        }
        return true
    }

    enum UpdateStepsOutcome {
        case passThrough
        case suppress
        case plan([PlanDetails.Step])
    }

    /// `agy` reports its `update_steps` checklist as `Run update_steps` tool calls rather than ACP `plan` updates.
    struct UpdateStepsTracker: Sendable {
        private var trackedCallIDs: Set<String> = []

        mutating func reset() {
            trackedCallIDs.removeAll()
        }

        mutating func inspect(_ update: JSONValue) -> UpdateStepsOutcome {
            let kind = update["sessionUpdate"]?.string
            guard kind == "tool_call" || kind == "tool_call_update",
                  let toolCallID = update["toolCallId"]?.string else {
                return .passThrough
            }
            let callKind = update["kind"]
            let matchesKind = callKind == nil || callKind?.isNull == true || callKind?.string == "other"
            if update["title"]?.string == "Run update_steps", matchesKind {
                trackedCallIDs.insert(toolCallID)
            }
            guard trackedCallIDs.contains(toolCallID) else { return .passThrough }
            let status = update["status"]?.string
            if status == "completed" || status == "failed" || status == "cancelled" {
                trackedCallIDs.remove(toolCallID)
            }
            guard let steps = update["rawInput"]?["steps"]?.array else {
                return .suppress
            }
            let mapped: [PlanDetails.Step] = steps.compactMap { entry in
                guard let title = entry["title"]?.string else { return nil }
                let stepStatus: PlanStepStatus = switch entry["status"]?.string {
                case "done", "completed": .completed
                case "in_progress", "inProgress": .inProgress
                default: .pending
                }
                return PlanDetails.Step(text: title, status: stepStatus)
            }
            return .plan(mapped)
        }
    }
}
