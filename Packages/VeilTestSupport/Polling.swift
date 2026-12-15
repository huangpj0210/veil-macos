import Testing

/// A condition that did not hold before its deadline.
public struct WaitTimedOut: Error, CustomStringConvertible {
    public let label: String
    public var description: String { "Timed out waiting for \(label)" }
}

/// Polls `condition` until it holds. Use it instead of a fixed sleep: a passing
/// test continues as soon as the condition holds, a failing one records an issue
/// at the caller and stops. Runs on the caller's actor, so the condition may read
/// main-actor state.
public func waitUntil(
    _ label: String = "condition",
    timeout: Duration = .seconds(2),
    every interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool,
    onTimeout: () -> Void = {}
) async throws {
    let deadline = ContinuousClock.now + timeout
    while true {
        if try await condition() { return }
        if ContinuousClock.now >= deadline {
            onTimeout()
            Issue.record("Timed out waiting for \(label)", sourceLocation: sourceLocation)
            throw WaitTimedOut(label: label)
        }
        try await Task.sleep(for: interval)
    }
}
