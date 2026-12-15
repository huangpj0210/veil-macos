import Foundation
import VeilEngine
import VeilProtocol

/// The VP calls of one feature, with exactly the host services they use.
struct ThreadToolRoutes {
    let processor: CommandProcessor
    let store: EngineStore

    init(_ host: HostContext) {
        processor = host.processor
        store = host.store
    }

    /// Routes for threadResume, threadSearch, threadSideChat.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.threadSearch) { host, request, call in try await Self(host).handleThreadSearch(request, call) }
        routes.on(.threadSideChat) { host, request, call in try await Self(host).handleThreadSideChat(request, call) }
        routes.on(.threadResume) { host, request, call in try await Self(host).handleThreadResume(request, call) }
    }

    func handleThreadSearch(_ request: VPThreadSearchRequest, _ call: CallContext) async throws -> VPThreadSearchResponse {
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 512, !query.contains("\0") else { throw DomainError(VPErrorCode.invalidArgument) }
        let excerpts = try store.searchExcerpts(query)
        let (threads, instances, projects) = await processor.read { ($0.threads, $0.instances, $0.projects) }
        let projectsFound = Set(projects.values.filter { $0.name.localizedCaseInsensitiveContains(query) }.map(\.id))
        let hits = threads.values.filter { row in
            if excerpts[row.id] != nil || row.title?.localizedCaseInsensitiveContains(query) == true { return true }
            if let id = row.projectID, projectsFound.contains(id) { return true }
            if case let .ready(_, branch, _) = row.workspace { return branch?.localizedCaseInsensitiveContains(query) == true }
            return false
        }.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        return VPThreadSearchResponse.with {
            $0.matches = hits.prefix(100).map { row in
                .with {
                    $0.thread = VPMap.thread(row, instances: instances)
                    $0.excerpt = excerpts[row.id] ?? ""
                }
            }
        }
    }

    func handleThreadSideChat(_ input: VPSideChatRequest, _ call: CallContext) async throws -> VPThreadCreateResponse {
        let id: ThreadID = try HostContext.id(input.threadID, "thread_id")
        guard let parent = try store.thread(id), !input.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              input.question.utf8.count <= 32768 else { throw DomainError(VPErrorCode.invalidArgument) }
        guard await processor.read({ $0.instances[parent.selection.instance]?.capabilities.permissionModes.contains(.supervised) == true })
        else { throw DomainError(VPErrorCode.providerUnsupportedMode) }
        // THR-08. No parent workspace, session or conversation writes.
        var spec = NewThread(projectID: nil, workspaceMode: .scratch, selection: parent.selection, runtimeMode: .supervised,
                             initialMessage: .init(text: input.question, threadRefs: [id]))
        spec.sideChatParent = id
        let receipt = try await processor.submit(.createThread(spec), commandID: call.commandID, origin: .local)
        guard case let .thread(thread, turn) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPThreadCreateResponse.with { $0.threadID = thread.rawValue; $0.turnID = turn?.rawValue ?? "" }
    }

    func handleThreadResume(_ input: VPThreadResumeRequest, _ call: CallContext) async throws -> VPEmpty {
        let id: ThreadID = try HostContext.id(input.threadID, "thread_id")
        let turn: TurnID = try HostContext.id(input.turnID, "turn_id")
        let context = try await ThreadRefReader(store: store).briefs(for: [id])
        let receipt = try await processor.submit(.resumeAfterRestart(id, turn, context), commandID: call.commandID, origin: .local)
        guard case .sent = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
        return VPEmpty()
    }
}
