import Foundation
import VeilEngine

extension BrowserService {
    /// SRF-08: agent browser use is gated by host and project settings, and
    /// the first use in a consent scope waits for the person's explicit yes.
    /// The yes is remembered on the host; no is not, so a later attempt asks again.
    func ensureAccess(_ thread: ThreadID) async throws {
        guard let context = await context(thread) else { throw StepFailure("surface_not_allowed") }
        let scope = SurfaceAccessStore.scope(projectID: context.projectID, workspacePath: context.workspacePath, threadID: thread)
        let hostMode = accessStore.modes().browser
        switch SurfaceAccessResolution.resolve(host: hostMode, project: context.access) {
        case .allow:
            return
        case .deny:
            throw StepFailure("surface_not_allowed")
        case .ask:
            if context.runtimeMode == .fullAccess || accessStore.hasGrant(kind: .browser, scope: scope) { return }
        }

        _ = try await processor.submit(.browser(.requestAccess(thread: thread, kind: .browser, scope: scope)))
        guard let request = await processor.read({ state in
            state.requests.values.first { $0.nativeID == "surface-access:browser:\(scope)" && $0.status == .open }
        }) else { throw StepFailure("surface_not_allowed") }

        // This is an approval like any other: the tool call waits in place,
        // interruption cancels the request, and the person may answer from any client.
        guard await waitForApproval(request) else { throw StepFailure("surface_not_allowed") }
        accessStore.grant(kind: .browser, scope: scope)
    }

    func waitForApproval(_ request: RequestRecord) async -> Bool {
        let (busID, stream) = processor.bus.subscribe()
        defer { processor.bus.unsubscribe(busID) }

        func decisionIfSettled() async -> Bool? {
            guard let current = await processor.read({ $0.requests[request.id] }) else { return false }
            guard current.status != .open else { return nil }
            let decision = current.resolution?.decision.kind
            return decision == .accept || decision == .acceptForSession
        }

        if let settled = await decisionIfSettled() { return settled }
        for await notification in stream {
            if Task.isCancelled { return false }
            let touched = notification.events.contains { event in
                if case let .request(updated) = event.payload { return updated.id == request.id }
                return false
            }
            if touched, let settled = await decisionIfSettled() { return settled }
        }
        return false
    }
}
