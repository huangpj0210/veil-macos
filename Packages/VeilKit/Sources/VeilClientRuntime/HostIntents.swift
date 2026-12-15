import Foundation
import VeilProtocol

/// What a person asks the host to do, named for the action rather than the wire
/// message. The Mac app and the CLI both go through these, so the same action
/// sends the same request from every client (§16.1).
extension VPClient {
    /// Answers a runtime request: an approval, a question or a gate.
    public func respond(to request: String, decision: VPDecision, fromNotification: Bool = false) async throws {
        let _: VPEmpty = try await call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request
            $0.decision = decision
            $0.fromNotification = fromNotification
        })
    }

    /// Stops the running turn; queued turns stay queued.
    public func interrupt(thread: String) async throws {
        let _: VPEmpty = try await call(.turnInterrupt, VPTurnInterruptRequest.with { $0.threadID = thread })
    }

    /// Withdraws a queued turn (or a pending steer) before it starts.
    public func cancelQueuedTurn(thread: String, turn: String, steer: Bool = false) async throws {
        let _: VPEmpty = try await call(.turnCancelQueued, VPTurnCancelQueuedRequest.with {
            $0.threadID = thread
            $0.turnID = turn
            $0.steer = steer
        })
    }

    /// Archives, completes or reopens a thread, or pins it; `nil` leaves a field as it is.
    public func setLifecycle(thread: String, _ lifecycle: VPThreadLifecycle? = nil, pinned: Bool? = nil) async throws {
        let _: VPEmpty = try await call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
            $0.threadID = thread
            if let lifecycle { $0.lifecycle = lifecycle }
            if let pinned { $0.pinned = pinned }
        })
    }

    /// Dismiss only the interruption caused by a host restart.
    public func dismissRestartInterruption(thread: String) async throws {
        let _: VPEmpty = try await call(.threadDismissRestartInterruption, VPThreadDismissRestartInterruptionRequest.with { $0.threadID = thread })
    }

    /// Continues a turn a host restart interrupted.
    public func resume(thread: String, turn: String) async throws {
        let _: VPEmpty = try await call(.threadResume, VPThreadResumeRequest.with { $0.threadID = thread; $0.turnID = turn })
    }

    /// Whether a thread stopped by a usage limit continues by itself after the reset.
    public func resumeOnReset(thread: String, enabled: Bool) async throws {
        let _: VPEmpty = try await call(.threadResumeOnReset, VPThreadResumeOnResetRequest.with { $0.threadID = thread; $0.enabled = enabled })
    }

    public func providers() async throws -> [VPProviderInstance] {
        try await call(.providerList).providers
    }

    public func projects() async throws -> [VPProject] {
        try await call(.projectList).projects
    }
}
