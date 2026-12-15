import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

extension HostContext {
    /// Routes for the agent library, thread drafts and agent setup flows.
    static func registerLibrary(_ routes: inout HostRouter.Builder) {
        routes.on(.environmentList) { host, _, _ in
            let records = Array(await host.instanceMap().values)
            return host.withBuiltinMCP(await host.library.list(records), records: records)
        }
        routes.on(.skillPreview) { host, request, _ in try await host.library.preview(request.id) }
        routes.on(.mcpTest) { host, request, _ in
            if request.id == McpEndpoint.serverName {
                guard let mcp = host.mcp else { throw DomainError(VPErrorCode.mcpConnection) }
                return try await mcp.test(observer: host.observer)
            }
            return try await host.library.test(request.id, mcp: host.mcp, observer: host.observer)
        }
        for op: VPOp<VPLibraryRequest, VPAgentLibrary> in [.environmentPut, .skillPut, .skillDelete, .mcpPut, .mcpDelete, .mcpBuiltinPut] {
            routes.on(op) { host, request, call in try await host.handleLibraryChange(op.operation, request, call) }
        }
        routes.on(.threadDraftGet) { host, request, call in try await host.handleThreadDraftGet(request, call) }
        routes.on(.threadDraftPut) { host, request, call in try await host.handleThreadDraftPut(request, call) }
        routes.on(.providerSetupStart) { host, request, _ in
            guard let action = VPMap.action(request.action) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "action"]) }
            try await host.setup.start(try Self.id(request.instanceID, "instance_id"), action: action, loginTarget: request.loginTarget)
            return VPEmpty()
        }
        routes.on(.providerSetupCancel) { host, request, _ in
            await host.setup.cancel(try Self.id(request.instanceID, "instance_id"))
            return VPEmpty()
        }
        routes.on(.providerSetupInput) { host, request, _ in
            await host.setup.input(try Self.id(request.instanceID, "instance_id"), request.data, promptID: request.promptID)
            return VPEmpty()
        }
    }

    func handleLibraryChange(_ op: VPOperation, _ request: VPLibraryRequest, _ call: CallContext) async throws -> VPAgentLibrary {
        let records = Array(await instanceMap().values)
        let knownProjects = Set((try? store.projects())?.map(\.id.rawValue) ?? [])
        let response = try await library.change(op, request: request, records: records, knownProjects: knownProjects, command: call.commandID)
        try await processor.submit(.environmentRevisions(await library.revisions(records)))
        return withBuiltinMCP(response, records: records)
    }

    func handleThreadDraftGet(_ request: VPThreadDraftGetRequest, _ call: CallContext) async throws -> VPThreadDraftResponse {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let result = try store.threadDraft(id) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": id.rawValue]) }
        return try Self.draftResponse(result, includingDraft: true)
    }

    func handleThreadDraftPut(_ request: VPThreadDraftPutRequest, _ call: CallContext) async throws -> VPThreadDraftResponse {
        let id: ThreadID = try Self.id(request.threadID, "thread_id")
        let data = request.hasDraft ? try request.draft.serializedData() : nil
        guard let result = try store.putThreadDraft(id, data: data, expectedRevision: request.expectedRevision, commandID: call.commandID) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": id.rawValue])
        }
        // A conflict sends back the draft that won, so the client can merge.
        return try Self.draftResponse(result, includingDraft: result.conflict)
    }

    private static func draftResponse(_ result: EngineStore.ThreadDraft, includingDraft: Bool) throws -> VPThreadDraftResponse {
        try VPThreadDraftResponse.with {
            $0.revision = result.revision
            $0.conflict = result.conflict
            if let data = result.data, includingDraft { $0.draft = try VPThreadDraft(serializedBytes: data) }
        }
    }
}
