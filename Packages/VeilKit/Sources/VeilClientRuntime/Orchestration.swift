import VeilProtocol

public enum OrchestrationOverrides {
    public static func changes(from state: VPOrchestratorState, to value: VPOrchestratorProfile) -> VPOrchestratorProfile {
        let old = state.effective
        var patch = state.overrides
        if value.primary != old.primary { patch.primary = value.primary }
        if value.instructions != old.instructions { patch.instructions = value.instructions }
        if value.maxDepth != old.maxDepth { patch.maxDepth = value.maxDepth }
        if value.maxFanout != old.maxFanout { patch.maxFanout = value.maxFanout }
        if value.maxSeconds != old.maxSeconds { patch.maxSeconds = value.maxSeconds }
        if value.maxTokens != old.maxTokens { patch.maxTokens = value.maxTokens }
        for role in value.roles where !old.roles.contains(role) {
            patch.roles.removeAll { $0.id == role.id }
            patch.roles.append(role)
        }
        return patch
    }
}

/// MA-10–15. Recommendations are drafts. No inferred cross-account fallback,
/// and no promotion to a stronger permission mode to make a role available.
public enum OrchestrationRecommendations {
    public enum Strategy: String, CaseIterable, Sendable { case balanced, saving, quality }

    public static func profile(_ strategy: Strategy, name: String, providers: [VPProviderInstance],
                               roleNames: [String: String]) -> VPOrchestratorProfile? {
        let ready = ModelCatalog.ordered(providers.filter { $0.isReady && !$0.isSynthetic })
        guard let primary = ready.first(where: {
            [.http, .stdio].contains($0.capabilities.mcp) && $0.capabilities.permissionModes.contains(.autoAcceptEdits)
                && ModelCatalog.model(of: AgentsDirectory.defaultSelection(for: $0), in: $0)?.excludesExternalMcp != true
        }) ?? ready.first(where: {
            [.http, .stdio].contains($0.capabilities.mcp) && $0.capabilities.permissionModes.contains(.supervised)
                && ModelCatalog.model(of: AgentsDirectory.defaultSelection(for: $0), in: $0)?.excludesExternalMcp != true
        }) else { return nil }
        let read = ready.first { $0.capabilities.supervisedReadOnly && $0.capabilities.permissionModes.contains(.supervised) }
        let utility = ready.first { $0.capabilities.toolFreeGeneration }
        let edit = ready.first { $0.capabilities.permissionModes.contains(.autoAcceptEdits) } ?? primary
        func pick(_ target: VPProviderInstance) -> VPModelSelection {
            var value = AgentsDirectory.defaultSelection(for: target)
            if let model = ModelCatalog.model(of: value, in: target) {
                if model.hidden { return .with { $0.instanceID = target.id } }
                // Only choose advertised levels whose semantics are known.
                let levels = strategy == .saving ? ["low", "minimal"] : strategy == .quality ? ["high", "xhigh"] : []
                if let level = levels.first(where: model.efforts.contains) { value.options[VPSelectionOption.effort] = level }
            }
            return value
        }
        let policies: [(String, VPRoleWorkspace)] = [
            ("explore", .readOnly), ("plan", .readOnly), ("code", .worktree), ("review", .readOnly),
            ("verify", .shared), ("docs", .shared), ("utility", .toolFree)
        ]
        return .with {
            $0.name = name
            $0.primary = pick(primary)
            $0.maxDepth = 2
            $0.maxFanout = strategy == .saving ? 2 : 4
            $0.maxSeconds = 1800
            $0.maxTokens = strategy == .saving ? 50_000 : 200_000
            $0.roles = policies.map { id, policy in
                let restricted = policy == .readOnly || policy == .toolFree
                return .with {
                    $0.id = id
                    $0.name = roleNames[id] ?? id
                    $0.workspace = policy
                    $0.selection = pick(policy == .toolFree ? (utility ?? primary) : restricted ? (read ?? primary) : edit)
                    $0.ceiling = restricted || !edit.capabilities.permissionModes.contains(.autoAcceptEdits) ? .supervised : .autoAcceptEdits
                    $0.maxConcurrent = policy == .readOnly && strategy != .saving ? 2 : 1
                }
            }
        }
    }

    public static func selectable(_ state: VPOrchestratorState?) -> [VPRoleProfile] {
        guard let state else { return [] }
        return state.effective.roles.filter {
            $0.workspace != .toolFree && (state.issues[$0.id] == nil || state.issues[$0.id] == "fallback")
        }
    }

    public static func resolvedFallback(for role: VPRoleProfile, providers: [VPProviderInstance]) -> VPModelSelection? {
        for candidate in role.fallbacks {
            guard let provider = providers.first(where: { $0.id == candidate.instanceID && $0.isReady }) else { continue }
            if !candidate.model.isEmpty {
                guard provider.models.contains(where: { $0.id == candidate.model && !$0.hidden }) else { continue }
            }
            return candidate
        }
        return nil
    }
}
