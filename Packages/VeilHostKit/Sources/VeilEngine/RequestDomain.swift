import Foundation

public struct DecisionOption: Codable, Sendable, Equatable {
    /// The agent's native option id, passed through unchanged.
    public var id: String
    public var kind: DecisionKind
    /// Agent-authored; shown only when the client does not know `kind`.
    public var label: String?

    public init(id: String, kind: DecisionKind, label: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
    }
}

public struct QuestionRecord: Codable, Sendable, Equatable {
    public struct Option: Codable, Sendable, Equatable {
        public var label: String
        public var description: String?
        public var recommended: Bool

        public init(label: String, description: String? = nil, recommended: Bool = false) {
            self.label = label
            self.description = description
            self.recommended = recommended
        }
    }

    public var id: String
    public var header: String?
    public var text: String
    public var options: [Option]
    public var allowOther: Bool
    public var secret: Bool
    public var multiSelect: Bool
    public var multiline: Bool
    public var prefill: String?
    public var placeholder: String?

    public init(id: String, header: String? = nil, text: String, options: [Option] = [],
                allowOther: Bool = true, secret: Bool = false, multiSelect: Bool = false,
                multiline: Bool = false, prefill: String? = nil, placeholder: String? = nil) {
        self.id = id
        self.header = header
        self.text = text
        self.options = options
        self.allowOther = allowOther
        self.secret = secret
        self.multiSelect = multiSelect
        self.multiline = multiline
        self.prefill = prefill
        self.placeholder = placeholder
    }
}

public struct RequestDecision: Codable, Sendable, Equatable {
    public struct Answer: Codable, Sendable, Equatable {
        public var questionID: String
        public var values: [String]
        public init(questionID: String, values: [String]) { self.questionID = questionID; self.values = values }
    }

    public var kind: DecisionKind
    public var optionID: String?
    public var feedback: String?
    public var answers: [Answer]

    public init(kind: DecisionKind, optionID: String? = nil, feedback: String? = nil, answers: [Answer] = []) {
        self.kind = kind
        self.optionID = optionID
        self.feedback = feedback
        self.answers = answers
    }
}

/// APR-03/05. An answer and its delivery are separate facts. A write to a
/// pipe alone never proves that the provider acted on it.
public enum DecisionDelivery: String, Codable, Sendable, Equatable {
    case pending, sent, confirmed, failed, uncertain
}

public struct Resolution: Codable, Sendable, Equatable {
    public var decision: RequestDecision
    public var resolvedAt: Date

    /// Absent for host-local decisions.
    public var delivery: DecisionDelivery?

    public init(decision: RequestDecision, resolvedAt: Date, delivery: DecisionDelivery? = nil) {
        self.delivery = delivery
        self.decision = decision
        self.resolvedAt = resolvedAt
    }
}

/// An agent-reported scope for presentation only. No free-form inputs, query
/// text, or authorization decisions cross the protocol boundary here.
public struct ThreadReadScope: Codable, Sendable, Equatable {
    public var target: ThreadID?
    public var afterOrdinal: Int64?
    public var beforeOrdinal: Int64?
    public var limit: Int64?
    public var queryHidden = false
    public var incomplete = true
    public init() {}
}

public struct RequestRecord: Codable, Sendable, Equatable {
    public var id: RequestID
    public var threadID: ThreadID
    /// The top-most ancestor that presents the request (§8.4).
    public var presentThreadID: ThreadID
    public var turnID: TurnID?
    public var itemID: ItemID?
    public var sessionID: SessionID?
    public var nativeID: String
    public var kind: RequestKind
    public var risk: Risk
    public var status: RequestStatus
    public var command: String?
    public var cwd: String?
    public var reason: String?
    public var paths: [String]
    public var options: [DecisionOption]
    public var questions: [QuestionRecord]
    public var sourceLabel: String?
    public var threadReadScope: ThreadReadScope?
    public var resolution: Resolution?
    public var cancelReason: String?
    public var createdAt: Date
    public var autoApproveAfterGuardrails: Bool
    public var builtinVeilMCP: Bool

    public init(id: RequestID, threadID: ThreadID, presentThreadID: ThreadID, turnID: TurnID? = nil,
                itemID: ItemID? = nil, sessionID: SessionID? = nil, nativeID: String, kind: RequestKind,
                risk: Risk, status: RequestStatus, command: String? = nil, cwd: String? = nil,
                reason: String? = nil, paths: [String] = [], options: [DecisionOption] = [],
                questions: [QuestionRecord] = [], sourceLabel: String? = nil,
                resolution: Resolution? = nil, cancelReason: String? = nil, createdAt: Date,
                autoApproveAfterGuardrails: Bool = false, builtinVeilMCP: Bool = false) {
        self.id = id
        self.threadID = threadID
        self.presentThreadID = presentThreadID
        self.turnID = turnID
        self.itemID = itemID
        self.sessionID = sessionID
        self.nativeID = nativeID
        self.kind = kind
        self.risk = risk
        self.status = status
        self.command = command
        self.cwd = cwd
        self.reason = reason
        self.paths = paths
        self.options = options
        self.questions = questions
        self.sourceLabel = sourceLabel
        self.resolution = resolution
        self.cancelReason = cancelReason
        self.createdAt = createdAt
        self.autoApproveAfterGuardrails = autoApproveAfterGuardrails
        self.builtinVeilMCP = builtinVeilMCP
    }

}
