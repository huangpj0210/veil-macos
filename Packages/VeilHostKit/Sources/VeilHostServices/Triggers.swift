import Foundation
import VeilEngine
import VeilProtocol
import VeilWorkspace

extension HostContext {
    /// Lists repository-defined `.veil/pipelines/*.json` workflows (MA-45).
    func listCustomPipelines(_ request: VPCustomPipelineListRequest) async throws -> VPCustomPipelineListResponse {
        let projects: [ProjectRecord]
        if request.projectID.isEmpty {
            projects = await processor.read { Array($0.projects.values).sorted { $0.id < $1.id } }
        } else {
            let projectID: ProjectID = try Self.id(request.projectID, "project_id")
            guard let project = await processor.read({ $0.projects[projectID] }) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
            projects = [project]
        }

        var definitions: [VPCustomPipelineDefinition] = []
        var seenIDs: Set<String> = []
        for project in projects {
            for spec in CustomPipelineLoader.loadAll(projectRoot: project.rootPath) {
                guard seenIDs.insert(spec.id).inserted else { continue }
                definitions.append(.with {
                    $0.id = spec.id
                    $0.name = spec.name
                    $0.description_p = spec.description ?? ""
                    $0.stages = spec.stages
                    $0.verifyCommand = spec.verifyCommand ?? ""
                })
            }
        }
        return .with {
            $0.pipelines = definitions
        }
    }

    /// Starts a new thread from an external trigger event such as a webhook, PR, or issue (MA-46).
    func fireTrigger(_ request: VPTriggerEventRequest, commandID: String, origin: Origin) async throws -> VPTriggerEventResponse {

        let rawKind = request.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind = rawKind.isEmpty ? "webhook" : rawKind
        let allowedKinds: Set<String> = ["webhook", "pr", "issue", "ci", "custom"]
        guard allowedKinds.contains(kind) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "kind"])
        }

        let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 240 else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "title"])
        }

        let projectID: ProjectID? = request.projectID.isEmpty ? nil : try Self.id(request.projectID, "project_id")
        if let projectID {
            let exists = await processor.read { $0.projects[projectID] != nil }
            guard exists else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": projectID.rawValue])
            }
        }

        let instances = await processor.read { Array($0.instances.values) }
        let runnable = instances.filter { $0.state.isRunnable }
        let preferred = runnable.filter { !$0.capabilities.isSynthetic }
        let pool = preferred.isEmpty ? runnable : preferred
        guard let target = pool.sorted(by: {
            ($0.isDefault ? 0 : 1, $0.createdAt ?? .distantPast, $0.id)
                < ($1.isDefault ? 0 : 1, $1.createdAt ?? .distantPast, $1.id)
        }).first else {
            throw DomainError(VPErrorCode.providerNotFound)
        }

        var sections: [String] = ["[Trigger: \(kind)] \(title)"]
        let sourceRef = request.sourceRef.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sourceRef.isEmpty {
            sections.append("Reference: \(sourceRef)")
        }
        let body = request.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            sections.append(body)
        }

        let spec = NewThread(
            projectID: projectID,
            title: title,
            workspaceMode: projectID == nil ? .scratch : .main,
            selection: ModelSelection(instance: target.id, model: target.preferences.defaultModel),
            runtimeMode: target.preferences.defaultRuntimeMode ?? .autoAcceptEdits,
            initialMessage: MessageInput(text: sections.joined(separator: "\n\n"))
        )
        let receipt = try await submit(.createThread(spec), commandID: commandID, origin: origin)
        guard case let .thread(threadID, _) = receipt.result else {
            throw DomainError(VPErrorCode.hostInternal)
        }
        return .with {
            $0.threadID = threadID.rawValue
        }
    }
}
