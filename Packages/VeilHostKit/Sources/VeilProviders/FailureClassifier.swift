import Foundation

/// One vocabulary for provider failures that arrive as free text. Adapters with
/// a structured signal (an HTTP status, a typed error name) use that first and
/// fall back to this for the message.
enum ProviderFailureKind: Sendable, Equatable {
    /// A resume named a native session the agent no longer has.
    case sessionNotFound
    case contextOverflow
    case rateLimited
    case authentication
    case modelUnavailable
    case unknown
}

enum ProviderFailureClassifier {
    /// Order matters. A missing session is reported with words that also occur
    /// in authentication errors ("invalid session"), and quota errors often
    /// mention credentials ("check your plan and API key"), so each earlier
    /// kind wins over the later ones.
    static func classify(_ text: String, attemptedResume: Bool = false) -> ProviderFailureKind {
        let lower = text.lowercased()
        if attemptedResume, matches(lower, sessionNotFound) { return .sessionNotFound }
        if matches(lower, modelUnavailable) { return .modelUnavailable }
        if matches(lower, contextOverflow) { return .contextOverflow }
        if isRateLimit(lower) { return .rateLimited }
        if isAuthentication(lower) { return .authentication }
        return .unknown
    }

    /// A JSON-RPC error: the kind the agent declares in `error.data` wins over
    /// the wording of its message.
    static func classify(message: String, data: JSONValue?, attemptedResume: Bool = false) -> ProviderFailureKind {
        if let declared = declaredKind(data) { return declared }
        return classify(text(message: message, data: data), attemptedResume: attemptedResume)
    }

    /// Read from the binaries: kimi 2.9.1 answers a failed prompt with
    /// `data.code` ("provider.rate_limit", "provider.overloaded",
    /// "context.overflow"); devin 3000.17 with `data["cognition.ai/errorKind"]`
    /// ("resource_exhausted", "unauthenticated").
    static func declaredKind(_ data: JSONValue?) -> ProviderFailureKind? {
        guard let data, !data.isNull else { return nil }
        let declared = [data["code"]?.string, data["cognition.ai/errorKind"]?.string, data["kind"]?.string, data["errorKind"]?.string]
            .compactMap { $0?.lowercased() }
        for value in declared {
            switch value {
            case "provider.rate_limit", "provider.overloaded", "rate_limit", "rate_limited", "overloaded", "resource_exhausted", "quota_exhausted":
                return .rateLimited
            case "context.overflow", "context_overflow", "context_window_exceeded":
                return .contextOverflow
            case "provider.auth_error", "auth", "unauthenticated":
                return .authentication
            case "session_not_found":
                return .sessionNotFound
            default:
                continue
            }
        }
        return nil
    }

    static func isRateLimit(_ lower: String) -> Bool {
        matches(lower, rateLimit)
    }

    static func isAuthentication(_ lower: String) -> Bool {
        if authPhrases.contains(where: { lower.contains($0) }) { return true }
        return lower.range(of: #"\bauth\b"#, options: .regularExpression) != nil
    }

    /// The agent's own message plus the cause some agents put in `error.data`
    /// (a string, or an object with `details` / `message` / `error`).
    static func text(message: String, data: JSONValue?) -> String {
        guard let detail = detail(data), !message.contains(detail) else { return message }
        return message.isEmpty ? detail : message + " — " + detail
    }

    static func detail(_ data: JSONValue?) -> String? {
        guard let data, !data.isNull else { return nil }
        let candidates: [String?] = [
            data.string, data["details"]?.string, data["detail"]?.string, data["message"]?.string,
            data["error"]?.string, data["error"]?["message"]?.string,
        ]
        let found = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return found.map { String($0.prefix(600)) }
    }

    private static func matches(_ lower: String, _ pattern: NSRegularExpression?) -> Bool {
        guard let pattern else { return false }
        return pattern.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil
    }

    private static func regex(_ parts: [String]) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: parts.joined(separator: "|"))
    }

    private static let sessionNotFound = regex([
        #"\bno (?:such )?(?:\w+ )?(?:conversation|session|thread|rollout)s?\b"#,
        #"\b(?:conversation|session|thread|rollout)s?(?: id)?\b[^\n]{0,40}?\b(?:not found|no longer exists?|do(?:es)? not exist|doesn't exist|has expired|is expired|is invalid|is unknown)\b"#,
        #"\b(?:invalid|unknown|expired|stale|malformed) (?:\w+ )?(?:conversation|session|thread)s?\b"#,
    ])

    private static let modelUnavailable = regex([
        #"invalidmodelerror"#, #"model[ _]not[ _]found"#, #"\bunknown model\b"#, #"\bmodel unavailable\b"#,
    ])

    private static let contextOverflow = regex([
        #"context window"#, #"context length"#, #"context_length_exceeded"#, #"maximum context"#,
        #"prompt is too long"#, #"input is too long"#, #"too many tokens"#,
    ])

    /// "quota" alone is too loose: executable paths and tool output contain it.
    /// So is "limit reached": step, output-token and recursion limits say that
    /// too, and none of them is the account's allowance.
    private static let rateLimit = regex([
        #"rate[ _-]?limit"#, #"\busage limit"#, #"too many requests"#, #"\b429\b"#,
        #"quota (?:exceeded|exhausted|reached|limit)"#, #"(?:exceeded|exhausted|out of|insufficient|reached)[^\n]{0,30}\bquota\b"#,
        #"insufficient_quota"#, #"resource_exhausted"#, #"\boverloaded\b"#, #"over capacity"#,
        #"credit balance is too low"#, #"(?:out of|insufficient|no remaining) credits?\b"#,
        #"\b(?:request|daily|weekly|monthly|hourly|plan|subscription|spend(?:ing)?|billing) limit\b"#,
    ])

    private static let authPhrases = [
        "not authenticated", "unauthenticated", "authentication required",
        "authentication failed", "unauthorized", "login required",
        "sign in", "please log in", "invalid api key", "api key",
        "expired token", "credentials",
    ]
}
