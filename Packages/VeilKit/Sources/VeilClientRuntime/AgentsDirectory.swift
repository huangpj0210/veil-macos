import Foundation
import VeilProtocol

extension VPProviderInstance {
    /// A discovery probe can see a binary before its installer has exited.
    /// Keep the catalog intact and mask early readiness only in the setup UI.
    public func presentingInstallation(_ pending: Bool) -> Self {
        guard pending else { return self }
        var copy = self
        copy.state = .installing
        copy.executablePath = ""
        copy.version = ""
        copy.installedAppVersion = ""
        copy.availableVersion = ""
        copy.availableVersionChecked = false
        return copy
    }

    /// Policy hints can offer an update without predicting what will be installed.
    public var checkedUpdateVersion: String { availableVersionChecked ? availableVersion : "" }
    public var updateFromVersion: String { installedAppVersion.isEmpty ? version : installedAppVersion }
}

/// Filter pills for the master engine list on the Mac Agents page.
public enum AgentEngineFilter: String, CaseIterable, Sendable {
    case all
    case attention
    case updatable
}

/// One agent engine (driver) and all of its isolated accounts (PRV-08).
public struct AgentEngineGroup: Identifiable, Equatable, Sendable {
    public var id: String { driver }
    public let driver: String
    public let accounts: [VPProviderInstance]
    public let primary: VPProviderInstance

    init(driver: String, accounts: [VPProviderInstance]) {
        self.driver = driver
        self.accounts = accounts
        self.primary = accounts[0]
    }

    public var isSynthetic: Bool { primary.isSynthetic }
    public var isUnsupported: Bool { accounts.allSatisfy { $0.state == .unsupported } }
    public var isInstalled: Bool { accounts.contains { !$0.executablePath.isEmpty } }

    public var needsAttention: Bool {
        !isSynthetic && !isUnsupported && accounts.contains {
            [.notInstalled, .notLoggedIn, .versionTooLow, .error].contains($0.state) || $0.hasError
        }
    }

    // Keep a login discoverable when the user opened it from Attention.
    public var inAttentionFilter: Bool { needsAttention || accounts.contains { $0.state == .loggingIn } }

    public var hasUpdate: Bool {
        !isSynthetic && !isUnsupported && accounts.contains {
            !$0.availableVersion.isEmpty || [.updateAvailable, .versionTooLow, .cannotAutoUpdate].contains($0.state)
        }
    }

    public var isAutoUpdatable: Bool {
        !isSynthetic && !isUnsupported && primary.state == .updateAvailable
    }

    public var unloggedInCount: Int {
        accounts.filter { $0.state == .notLoggedIn }.count
    }

    public var readyCount: Int {
        accounts.filter(\.isReady).count
    }
}

/// Pure engine-grouping and per-account preference resolution rules.
public enum AgentsDirectory {
    /// Groups provider instances by driver. Runnable engines appear first,
    /// unsupported next, and `replay` last. Within each engine, the default
    /// account appears first.
    public static func groups(from providers: some Sequence<VPProviderInstance>,
                              driverName: (String) -> String = { $0 }) -> [AgentEngineGroup] {
        let grouped = Dictionary(grouping: providers, by: \.driver)
        return grouped.compactMap { driver, items -> AgentEngineGroup? in
            guard !items.isEmpty else { return nil }
            let sortedAccounts = items.sorted {
                ($0.isDefault ? 0 : 1, $0.displayName.localizedLowercase, $0.id)
                    < ($1.isDefault ? 0 : 1, $1.displayName.localizedLowercase, $1.id)
            }
            return AgentEngineGroup(driver: driver, accounts: sortedAccounts)
        }
        .sorted {
            (rank($0), driverName($0.driver).localizedLowercase, $0.driver)
                < (rank($1), driverName($1.driver).localizedLowercase, $1.driver)
        }
    }

    private static func rank(_ group: AgentEngineGroup) -> Int {
        if group.isSynthetic { return 2 }
        if group.isUnsupported { return 1 }
        return 0
    }

    public static func filtered(_ groups: [AgentEngineGroup], by filter: AgentEngineFilter) -> [AgentEngineGroup] {
        switch filter {
        case .all:
            groups
        case .attention:
            groups.filter(\.inAttentionFilter)
        case .updatable:
            groups.filter(\.hasUpdate)
        }
    }

    /// Builds an initial `VPModelSelection` from an account's host-stored preferences.
    public static func defaultSelection(for provider: VPProviderInstance) -> VPModelSelection {
        var selection = VPModelSelection.with { $0.instanceID = provider.id }
        let prefs = provider.preferences
        let resolvedModel: VPModelInfo?
        if !prefs.defaultModel.isEmpty, let match = provider.models.first(where: { $0.id == prefs.defaultModel && !$0.hidden }) {
            selection.model = match.id
            resolvedModel = match
        } else if let catalogDefault = provider.models.first(where: { $0.isDefault && !$0.hidden }) {
            selection.model = catalogDefault.id
            resolvedModel = catalogDefault
        } else {
            resolvedModel = nil
        }

        if let model = resolvedModel {
            if !prefs.defaultEffort.isEmpty, model.efforts.contains(prefs.defaultEffort) {
                selection.options[VPSelectionOption.effort] = prefs.defaultEffort
            }
            if !prefs.defaultServiceTier.isEmpty {
                if prefs.defaultServiceTier == "standard", !model.defaultServiceTier.isEmpty {
                    selection.options[VPSelectionOption.serviceTier] = ""
                } else if model.serviceTiers.contains(where: { $0.id == prefs.defaultServiceTier }) {
                    selection.options[VPSelectionOption.serviceTier] = prefs.defaultServiceTier
                }
            }
        }
        return selection
    }

    /// Resolves the initial runtime mode for a provider, honoring its saved
    /// preference when natively supported.
    public static func defaultRuntimeMode(for provider: VPProviderInstance,
                                          fallback: VPRuntimeMode = .autoAcceptEdits) -> VPRuntimeMode {
        let preferred = provider.preferences.defaultRuntimeMode
        if preferred != .unspecified, provider.capabilities.permissionModes.contains(preferred) {
            return preferred
        }
        return supportedRuntimeMode(fallback, for: provider)
    }

    /// A saved instance preference cannot override an existing thread or an
    /// explicit request. Fall back only to modes advertised by this target.
    public static func supportedRuntimeMode(_ requested: VPRuntimeMode, for provider: VPProviderInstance) -> VPRuntimeMode {
        let available = provider.capabilities.permissionModes
        guard !available.isEmpty else { return .supervised }
        if available.contains(requested) { return requested }
        if let mapped = provider.capabilities.modeSupport.first(where: { $0.mode == requested })?.fallback,
           mapped != .unspecified, available.contains(mapped) {
            return mapped
        }
        let byPermission: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        return byPermission.first(where: available.contains) ?? available[0]
    }

    /// Candidates eligible for "Set up all" in Onboarding step 2 (ONB-01 §5.3).
    /// Preserves input order, skips synthetic/unsupported/already-runnable/running
    /// instances, and deduplicates CLI installs or minimum-version updates by driver.
    public static func setupAllCandidates(from providers: [VPProviderInstance],
                                          runningIDs: Set<String> = []) -> [VPProviderInstance] {
        var seenBinaryDrivers: Set<String> = []
        var result: [VPProviderInstance] = []
        for provider in providers {
            guard !provider.isSynthetic,
                  provider.state != .unsupported,
                  !runningIDs.contains(provider.id) else {
                continue
            }
            switch provider.state {
            case .notInstalled, .versionTooLow:
                guard seenBinaryDrivers.insert(provider.driver).inserted else { continue }
                result.append(provider)
            case .notLoggedIn:
                guard provider.capabilities.loginTargetKind != .modelProvider else { continue }
                result.append(provider)
            default:
                continue
            }
        }
        return result
    }
}

/// Resolves initial defaults for a new thread (`THR-01`), layering `.veil/project.json`
/// project overrides on top of the client's remembered last selection.
public enum NewThreadDefaultsResolver {
    public struct Resolved: Equatable, Sendable {
        public var instanceID: String
        public var selection: VPModelSelection
        public var worktree: Bool
        public var runtimeMode: VPRuntimeMode

        public init(instanceID: String, selection: VPModelSelection, worktree: Bool, runtimeMode: VPRuntimeMode) {
            self.instanceID = instanceID
            self.selection = selection
            self.worktree = worktree
            self.runtimeMode = runtimeMode
        }
    }

    public static func resolve(
        project: VPProject?,
        providers: [VPProviderInstance],
        lastInstanceID: String,
        lastSelection: VPModelSelection?,
        lastWorktree: Bool,
        lastMode: VPRuntimeMode
    ) -> Resolved {
        var chosen = providers.first { $0.id == lastInstanceID }
            ?? providers.first { !$0.isSynthetic }
            ?? providers.first

        var instanceID = chosen?.id ?? ""
        var selection: VPModelSelection
        if let chosen, let lastSelection, lastSelection.instanceID == chosen.id,
           lastSelection.model.isEmpty || chosen.models.isEmpty || ModelCatalog.model(of: lastSelection, in: chosen) != nil {
            selection = lastSelection
        } else if let chosen {
            selection = AgentsDirectory.defaultSelection(for: chosen)
        } else {
            selection = .with { $0.instanceID = instanceID }
        }

        var worktree = (project?.isGitRepo == true) ? lastWorktree : false
        var runtimeMode = chosen.map { AgentsDirectory.defaultRuntimeMode(for: $0, fallback: lastMode) } ?? .supervised

        guard let project, project.hasDefaults else {
            return Resolved(instanceID: instanceID, selection: selection, worktree: worktree, runtimeMode: runtimeMode)
        }

        let defaults = project.defaults
        var switchedInstance = false
        if !defaults.driver.isEmpty {
            let matching = providers.filter { $0.driver.caseInsensitiveCompare(defaults.driver) == .orderedSame }
            if let target = matching.first(where: \.isDefault) ?? matching.first {
                switchedInstance = target.id != chosen?.id
                chosen = target
                instanceID = target.id
                if switchedInstance {
                    selection = AgentsDirectory.defaultSelection(for: target)
                    runtimeMode = AgentsDirectory.defaultRuntimeMode(for: target, fallback: lastMode)
                }
            }
        }

        if !defaults.model.isEmpty, let chosen {
            if let match = chosen.models.first(where: {
                $0.id.caseInsensitiveCompare(defaults.model) == .orderedSame
                    || $0.displayName.caseInsensitiveCompare(defaults.model) == .orderedSame
            }) {
                var nextSelection = VPModelSelection.with {
                    $0.instanceID = chosen.id
                    $0.model = match.id
                }
                if selection.instanceID == chosen.id, selection.model == match.id {
                    nextSelection.options = selection.options
                }
                selection = nextSelection
            } else if switchedInstance {
                selection = AgentsDirectory.defaultSelection(for: chosen)
            }
        }

        if project.isGitRepo {
            switch defaults.workspaceMode {
            case .worktree: worktree = true
            case .main: worktree = false
            default: break
            }
        } else {
            worktree = false
        }

        if defaults.runtimeMode != .unspecified, let chosen {
            runtimeMode = supportedMode(defaults.runtimeMode, for: chosen)
        }

        return Resolved(instanceID: instanceID, selection: selection, worktree: worktree, runtimeMode: runtimeMode)
    }

    private static func supportedMode(_ requested: VPRuntimeMode, for provider: VPProviderInstance) -> VPRuntimeMode {
        let available = provider.capabilities.permissionModes
        guard !available.isEmpty else { return .supervised }
        if available.contains(requested) { return requested }
        if let mapped = provider.capabilities.modeSupport.first(where: { $0.mode == requested })?.fallback,
           mapped != .unspecified, available.contains(mapped) {
            return mapped
        }
        return available.contains(.autoAcceptEdits) ? .autoAcceptEdits
            : (available.contains(.supervised) ? .supervised : available[0])
    }
}
