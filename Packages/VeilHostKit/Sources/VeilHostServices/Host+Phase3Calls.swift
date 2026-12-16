import Foundation
import VeilEngine
import VeilProtocol

extension HostContext {
    /// Routes for historyImportRun, historyImportScan, pipelineCustomList, triggerFire, triggerWebhookConfigure, triggerWebhookStatus.
    static func registerPhase3(_ routes: inout HostRouter.Builder) {
        routes.on(.historyImportScan) { host, request, call in try await host.handleHistoryImportScan(request, call) }
        routes.on(.historyImportConfigure) { host, request, _ in
            try await host.configureHistory(request)
            return VPEmpty()
        }
        routes.on(.historyImportRun) { host, request, call in try await host.handleHistoryImportRun(request, call) }
        routes.on(.pipelineCustomList) { host, request, call in try await host.handlePipelineCustomList(request, call) }
        routes.on(.triggerFire) { host, request, call in try await host.handleTriggerFire(request, call) }
        routes.on(.triggerWebhookStatus) { host, request, call in try await host.handleTriggerWebhookStatus(request, call) }
        routes.on(.triggerWebhookConfigure) { host, request, call in try await host.handleTriggerWebhookConfigure(request, call) }
    }

    func handleHistoryImportScan(_ _: VPEmpty, _ call: CallContext) async throws -> VPHistoryImportScanResponse {
        return await scanHistoryImport(includePreview: call.peer == .macApp)
    }

    func handleHistoryImportRun(_ request: VPHistoryImportRunRequest, _ call: CallContext) async throws -> VPHistoryImportRunResponse {
        return try await runHistoryImport(
            request,
            commandID: call.commandID,
            origin: .local
        )
    }

    func handlePipelineCustomList(_ request: VPCustomPipelineListRequest, _ call: CallContext) async throws -> VPCustomPipelineListResponse {
        return try await listCustomPipelines(request)
    }

    func handleTriggerFire(_ request: VPTriggerEventRequest, _ call: CallContext) async throws -> VPTriggerEventResponse {
        return try await fireTrigger(
            request,
            commandID: call.commandID,
            origin: .local
        )
    }

    func handleTriggerWebhookStatus(_ _: VPEmpty, _ call: CallContext) async throws -> VPTriggerWebhookStatusResponse {
        return await webhook.status()
    }

    func handleTriggerWebhookConfigure(_ request: VPTriggerWebhookConfigureRequest, _ call: CallContext) async throws -> VPTriggerWebhookStatusResponse {
        return try await webhook.configure(request)
    }
}
