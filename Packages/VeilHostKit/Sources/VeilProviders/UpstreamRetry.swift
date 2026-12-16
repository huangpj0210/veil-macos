import Foundation
import VeilEngine

extension DomainError {
    /// Send an absolute deadline so reconnecting or reopening a thread never restarts the wait.
    static func upstreamRetry(detail: String? = nil, attempt: Int64? = nil, maximum: Int64? = nil,
                              delayMs: Int64? = nil, nextAtMs: Int64? = nil, now: Date = .now) -> DomainError {
        var args: [String: String] = [:]
        if let detail, !detail.isEmpty { args["detail"] = String(detail.prefix(240)) }
        if let attempt, attempt > 0 { args["attempt"] = String(attempt) }
        if let maximum, maximum > 0 { args["max"] = String(maximum) }
        if let nextAtMs, nextAtMs > 0 {
            args["retryAtMs"] = String(nextAtMs)
        } else if let delayMs, delayMs > 0 {
            let (deadline, overflow) = Int64(now.timeIntervalSince1970 * 1000).addingReportingOverflow(delayMs)
            if !overflow { args["retryAtMs"] = String(deadline) }
        }
        return DomainError("provider.upstream_retrying", args)
    }
}
