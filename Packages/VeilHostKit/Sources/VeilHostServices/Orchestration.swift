import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilWorkspace

/// MA-14/16. Read a fresh snapshot at dispatch. Profiles have references to
/// instances only, never account credentials or the instance environment.
struct RoleResolver: Sendable {
    let instances: [InstanceID: InstanceRecord]
    let now: Date

    func target(_ candidate: VPModelSelection) throws -> (ModelSelection, InstanceRecord) {
        let selection = try VPMap.selection(candidate)
        guard let instance = instances[selection.instance] else { throw DomainError(VPErrorCode.providerNotFound) }
        guard instance.state.isRunnable else { throw instance.error ?? DomainError(VPErrorCode.threadCannotRun) }
        if let id = selection.model {
            guard let model = instance.models.first(where: { $0.id == id && !$0.hidden }) else {
                throw DomainError(VPErrorCode.providerModelUnavailable, ["model": id])
            }
            if let effort = candidate.options["effort"], !effort.isEmpty, !model.efforts.contains(effort) {
                throw DomainError(VPErrorCode.providerInvalidEffort)
            }
        }
        if instance.account?.usage.contains(where: {
            !$0.isBonus && $0.scope == nil && $0.usedPercent >= 100 && ($0.resetsAt ?? .distantPast) > now
        }) == true { throw DomainError(VPErrorCode.providerRateLimited) }
        return (selection, instance)
    }

    func validate(_ profile: VPOrchestratorProfile) throws {
        guard profile.roles.count <= 64, Set(profile.roles.map(\.id)).count == profile.roles.count,
              profile.instructions.utf8.count <= 8192, profile.name.count <= 128,
              !profile.hasMaxDepth || (1...8).contains(profile.maxDepth),
              !profile.hasMaxFanout || (1...32).contains(profile.maxFanout),
              !profile.hasMaxSeconds || (1...86400).contains(profile.maxSeconds),
              !profile.hasMaxTokens || profile.maxTokens > 0 else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "profile"])
        }
        if profile.hasPrimary { _ = try VPMap.selection(profile.primary) }
        for role in profile.roles {
            guard (1...48).contains(role.id.count), role.id.allSatisfy({ $0.isLetter || $0.isNumber || "_-".contains($0) }),
                  role.name.count <= 128, role.instructions.utf8.count <= 8192, role.fallbacks.count <= 16,
                  role.maxConcurrent <= 16, VPMap.mode(role.ceiling) != nil,
                  [.readOnly, .shared, .worktree, .toolFree].contains(role.workspace) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "role"])
            }
            var owners = [String: InstanceID]()
            for option in [role.selection] + role.fallbacks {
                let id = try VPMap.selection(option).instance
                guard let record = instances[id] else {
                    // Without identity proof we cannot validate a fallback chain.
                    if role.fallbacks.isEmpty { continue }
                    throw DomainError(VPErrorCode.providerNotFound)
                }
                if let prior = owners[record.driver], prior != id {
                    throw DomainError(VPErrorCode.invalidArgument, ["field": "fallbacks"])
                }
                owners[record.driver] = id
            }
        }
    }

    func resolve(_ role: VPRoleProfile, parent: RuntimeMode) throws -> RoleAssignment {
        try validate(.with { $0.roles = [role] })
        guard let ceiling = VPMap.mode(role.ceiling) else { throw DomainError(VPErrorCode.providerUnsupportedMode) }
        // Utility is reserved for the tool-free text generation path.
        guard role.workspace != .toolFree else { throw DomainError(VPErrorCode.providerUnsupported) }
        var reason: DomainError?
        for (index, candidate) in ([role.selection] + role.fallbacks).enumerated() {
            do {
                let (selection, instance) = try target(candidate)
                let readOnly = role.workspace == .readOnly
                let assignment = RoleAssignment(
                    id: role.id, selection: selection, ceiling: readOnly ? .supervised : min(parent, ceiling),
                    readOnly: readOnly, isolated: role.workspace == .worktree,
                    instructions: "Veil role: \(role.id).\n" + role.instructions,
                    concurrent: max(1, Int(role.maxConcurrent)), fallback: index > 0)
                _ = try assignment.allowedMode(on: instance, parent: parent)
                return assignment
            } catch let error as DomainError { reason = reason ?? error }
        }
        throw reason ?? DomainError(VPErrorCode.providerModelUnavailable)
    }

    static func merge(_ base: VPOrchestratorProfile, _ override: VPOrchestratorProfile) -> VPOrchestratorProfile {
        var merged = base
        if override.hasPrimary { merged.primary = override.primary }
        if override.hasInstructions { merged.instructions = override.instructions }
        if override.hasMaxDepth { merged.maxDepth = override.maxDepth }
        if override.hasMaxFanout { merged.maxFanout = override.maxFanout }
        if override.hasMaxSeconds { merged.maxSeconds = override.maxSeconds }
        if override.hasMaxTokens { merged.maxTokens = override.maxTokens }
        for role in override.roles {
            if let i = merged.roles.firstIndex(where: { $0.id == role.id }) { merged.roles[i] = role }
            else { merged.roles.append(role) }
        }
        return merged
    }
}

struct OrchestrationStore: Sendable {
    let store: EngineStore
    let resolver: RoleResolver
    static let key = "orchestrator.presets.v1"
    static func key(_ id: ThreadID) -> String { "orchestrator.thread." + id.rawValue }

    func read(thread: ThreadID? = nil, project: ProjectID? = nil, mode: RuntimeMode? = nil) throws -> VPOrchestratorState {
        var output = VPOrchestratorState()
        if let data = try store.setting(Self.key, as: Data.self) {
            output.settings = try VPOrchestratorSettings(serializedBytes: data)
        } else { output.settings.defaultMode = .direct }
        let record = try thread.map { id in
            guard let row = try store.thread(id) else { throw DomainError(VPErrorCode.threadNotFound) }
            return row
        }
        var profile = output.settings.presets.first { $0.name == output.settings.active } ?? VPOrchestratorProfile()
        if let projectID = record?.projectID ?? project {
            guard let project = try store.project(projectID) else { throw DomainError(VPErrorCode.projectNotFound) }
            let root = URL(fileURLWithPath: project.rootPath).resolvingSymlinksInPath()
            let url = root.appendingPathComponent(".veil/orchestrator.json")
            if FileManager.default.fileExists(atPath: url.path) {
                guard url.resolvingSymlinksInPath().path == url.path,
                      let size = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      size.isRegularFile == true, (size.fileSize ?? .max) <= 262144,
                      let data = try? Data(contentsOf: url), let overlay = try? VPOrchestratorProfile(jsonUTF8Data: data)
                else { throw DomainError(VPErrorCode.invalidArgument, ["field": ".veil/orchestrator.json"]) }
                try resolver.validate(overlay)
                profile = RoleResolver.merge(profile, overlay)
            }
        }
        if let thread, let data = try store.setting(Self.key(thread), as: Data.self), !data.isEmpty {
            output.overrides = try VPOrchestratorProfile(serializedBytes: data)
            profile = RoleResolver.merge(profile, output.overrides)
        }
        try resolver.validate(profile)
        output.effective = profile
        let cap = mode ?? record?.runtimeMode ?? .autoAcceptEdits
        let purposes = ["explore": "map unfamiliar code and dependencies", "plan": "design a plan before complex work",
                        "code": "implement focused changes in an isolated checkout", "review": "independently inspect changes and risks",
                        "verify": "run the appropriate tests and checks", "docs": "write and update documentation"]
        var available = [String]()
        for role in profile.roles where role.workspace != .toolFree {
            do {
                let resolved = try resolver.resolve(role, parent: cap)
                if resolved.fallback { output.issues[role.id] = "fallback" }
                let purpose = purposes[role.id] ?? role.name
                available.append(role.id + (purpose.isEmpty ? "" : " (\(purpose))"))
            } catch let error as DomainError { output.issues[role.id] = error.code }
        }
        output.prompt = """
        Veil orchestration v1. Available roles: \(available.joined(separator: ", ")).
        Use veil_delegate_task with role and task. Explore unfamiliar code before changing it.
        Parallelize independent work. Handle small tasks yourself. Finish your turn while waiting;
        results return automatically. Review and synthesize them. Never merge a child's changes without human approval.
        \(profile.instructions)
        """
        return output
    }

    func save(_ update: VPOrchestratorPutRequest) throws {
        if !update.threadID.isEmpty {
            let id: ThreadID = try HostContext.id(update.threadID, "thread_id")
            guard let row = try store.thread(id), row.delegation == nil else { throw DomainError(VPErrorCode.threadNotFound) }
            try resolver.validate(update.profile)
            try store.setSetting(Self.key(id), try update.profile.serializedData())
            return
        }
        let settings = update.settings
        guard settings.presets.count <= 32, [.direct, .orchestrated].contains(settings.defaultMode),
              Set(settings.presets.map(\.name)).count == settings.presets.count,
              settings.presets.contains(where: { $0.name == settings.active }) || (settings.presets.isEmpty && settings.defaultMode == .direct)
        else { throw DomainError(VPErrorCode.invalidArgument, ["field": "presets"]) }
        for profile in settings.presets {
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, profile.hasPrimary else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "primary"])
            }
            try resolver.validate(profile)
        }
        try store.setSetting(Self.key, try settings.serializedData())
    }

    func route(_ id: String, thread: ThreadID? = nil, project: ProjectID? = nil, mode: RuntimeMode) throws -> RoleAssignment {
        let state = try read(thread: thread, project: project, mode: mode)
        guard let role = state.effective.roles.first(where: { $0.id == id }) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "role_id"])
        }
        return try resolver.resolve(role, parent: mode)
    }
}
