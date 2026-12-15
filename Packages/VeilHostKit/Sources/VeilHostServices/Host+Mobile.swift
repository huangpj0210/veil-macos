import Foundation
import VeilEngine
import VeilProtocol

/// The VP calls of one feature, with exactly the host services they use.
struct MobileRoutes {
    let mobiles: MobileDevices
    let processor: CommandProcessor
    let store: EngineStore
    let localServices: WorkspaceAutomationRoutes

    init(_ host: HostContext) {
        mobiles = host.mobiles
        processor = host.processor
        store = host.store
        localServices = WorkspaceAutomationRoutes(host)
    }

    /// Routes for mobile devices. Failures other than domain errors read as a failed device action.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.mobileList) { host, _, _ in await host.mobiles.inventory() }
        routes.on(.mobilePreview) { host, request, _ in try await Self(host).mobileFailures { try await host.mobiles.preview(request) } }
        routes.on(.mobileAction) { host, request, call in try await Self(host).mobileFailures { try await Self(host).handleMobileAction(request, call) } }
    }

    private func mobileFailures<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch let error as DomainError { throw error } catch { throw DomainError(VPErrorCode.mobileActionFailed) }
    }

    func handleMobileAction(_ action: VPMobileAction, _ call: CallContext) async throws -> VPEmpty {
        var ports = Set<UInt32>()
        if action.operation == .reverse {
            let query = VPLocalServiceListRequest.with { $0.threadID = action.threadID }
            ports = Set(try await localServices.handleLocalServices(query, call).services.map(\.port))
        }
        var grant: MobilePermission?
        if action.operation == .grant {
            let thread: ThreadID = try HostContext.id(action.threadID, "thread_id")
            grant = try await MobilePermission.resolve(thread: thread, session: nil, processor: processor, store: store)
        }
        if let transition = try await mobiles.perform(action, allowedPorts: ports, grant: grant) {
            _ = try? await processor.submit(
                .recordMobileControl(threadID: transition.threadID, previous: transition.previous, outcome: transition.outcome),
                origin: .local
            )
        }
        return VPEmpty()
    }
}
