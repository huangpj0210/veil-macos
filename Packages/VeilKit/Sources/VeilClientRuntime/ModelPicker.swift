import Foundation
import VeilProtocol

extension VPProviderInstance {
    /// Can run turns now (the host's runnable states).
    public var isReady: Bool { [.ready, .updateAvailable, .cannotAutoUpdate].contains(state) }

    /// Synthetic/example provider (e.g. replay) that is never user-configured.
    public var isSynthetic: Bool { capabilities.isSynthetic }

    /// Offered by pickers: it runs now, or the Agents page can set it up.
    /// Agents this host cannot drive, and states this client does not know, are left out.
    public var isOffered: Bool {
        isReady || [.checking, .notInstalled, .installing, .notLoggedIn, .loggingIn, .versionTooLow, .error].contains(state)
    }
}

/// The model picker's rules (THR-01, MA-20): agent, then model, then the
/// options that model publishes. Pure, so the Mac and iPhone pickers agree.
public enum ModelCatalog {
    /// Picker order: agents that can run first, the example agent last among
    /// them. Agents this host has no adapter for are left out (PRV-07).
    public static func ordered(_ providers: some Sequence<VPProviderInstance>) -> [VPProviderInstance] {
        providers.filter { $0.state != .unsupported }.sorted {
            ($0.isReady ? 0 : 1, $0.isSynthetic ? 1 : 0, $0.driver, $0.isDefault ? 0 : 1, $0.displayName.localizedLowercase, $0.id)
                < ($1.isReady ? 0 : 1, $1.isSynthetic ? 1 : 0, $1.driver, $1.isDefault ? 0 : 1, $1.displayName.localizedLowercase, $1.id)
        }
    }

    /// The model a selection runs: the named one, or the agent's default.
    public static func model(of selection: VPModelSelection, in provider: VPProviderInstance?) -> VPModelInfo? {
        guard let provider else { return nil }
        return selection.model.isEmpty ? provider.models.first(where: \.isDefault) : provider.models.first { $0.id == selection.model }
    }

    /// The effort the next turn runs with: the chosen one, else the model's default.
    public static func effort(of selection: VPModelSelection, model: VPModelInfo?) -> String? {
        if let chosen = selection.options[VPSelectionOption.effort] { return chosen }
        guard let model, !model.defaultEffort.isEmpty else { return nil }
        return model.defaultEffort
    }

    /// The tier the next turn runs on; empty is the standard tier.
    public static func serviceTier(of selection: VPModelSelection, model: VPModelInfo?) -> String {
        selection.options[VPSelectionOption.serviceTier] ?? model?.defaultServiceTier ?? ""
    }

    /// Fast as a binary choice: the model publishes exactly one tier (such as
    /// Codex's `priority` "Fast"), so a toggle can stand in for a picker. A
    /// model with several tiers keeps the picker; one with none has no fast.
    public static func fastTier(of model: VPModelInfo?) -> VPServiceTier? {
        guard let model, model.serviceTiers.count == 1 else { return nil }
        return model.serviceTiers.first
    }

    /// The fast toggle. Off writes the standard tier explicitly rather than
    /// dropping the key: the agent keeps a thread's earlier tier when the key
    /// is absent, so only an explicit empty value returns the turn to standard.
    public static func settingFast(_ enabled: Bool, tier: VPServiceTier, in selection: VPModelSelection) -> VPModelSelection {
        setting(VPSelectionOption.serviceTier, to: enabled ? tier.id : "", in: selection)
    }

    /// Picks `model` of `provider` (nil: the agent's default when it publishes
    /// no catalog). Explicit choices carry over where the new model offers
    /// them; otherwise they reset to its defaults, so a turn never asks for
    /// an effort or tier the model lacks. Options this picker does not know
    /// belong to the previous model and are dropped.
    public static func choose(_ model: VPModelInfo?, of provider: VPProviderInstance, from current: VPModelSelection) -> VPModelSelection {
        let modelID = model?.id ?? ""
        if current.instanceID == provider.id, current.model == modelID { return current }
        var next = VPModelSelection.with {
            $0.instanceID = provider.id
            $0.model = modelID
        }
        if let effort = current.options[VPSelectionOption.effort] {
            if let model, model.efforts.contains(effort) {
                next.options[VPSelectionOption.effort] = effort
            } else if let model, !model.defaultEffort.isEmpty {
                next.options[VPSelectionOption.effort] = model.defaultEffort
            }
        }
        if let tier = current.options[VPSelectionOption.serviceTier] {
            let offered = model?.serviceTiers.contains { $0.id == tier } ?? false
            next.options[VPSelectionOption.serviceTier] = tier.isEmpty || offered ? tier : ""
        }
        return next
    }

    public static func setting(_ key: String, to value: String, in selection: VPModelSelection) -> VPModelSelection {
        var next = selection
        next.options[key] = value
        return next
    }
}

/// One choosable line of the picker: a model of an agent, or the agent's
/// default when it publishes no catalog (`model` is nil).
public struct ModelPickerRow: Identifiable, Hashable, Sendable {
    public let provider: VPProviderInstance
    public let model: VPModelInfo?

    public init(provider: VPProviderInstance, model: VPModelInfo?) {
        self.provider = provider
        self.model = model
    }

    public var id: String { FavoriteModels.key(provider.id, model?.id ?? "") }

    public func isSelected(_ selection: VPModelSelection) -> Bool {
        guard selection.instanceID == provider.id else { return false }
        guard let model else { return selection.model.isEmpty }
        return selection.model.isEmpty ? model.isDefault : selection.model == model.id
    }
}

public enum ModelPickerRows {
    public struct ModelProvider: Identifiable, Equatable, Sendable {
        public let id: String
        public let name: String
    }

    /// Upstream providers advertised by one agent, in catalog order. Their
    /// labels are user-defined and may collide. Never parse a model's title.
    public static func modelProviders(of provider: VPProviderInstance) -> [ModelProvider] {
        var seen = Set<String>()
        let options = provider.models.compactMap { model -> ModelProvider? in
            guard !model.hidden, !model.providerID.isEmpty, seen.insert(model.providerID).inserted else { return nil }
            return ModelProvider(id: model.providerID, name: model.providerName.isEmpty ? model.providerID : model.providerName)
        }
        let byName = Dictionary(grouping: options, by: \.name)
        return options.map { option in
            guard let matches = byName[option.name], matches.count > 1,
                  let index = matches.firstIndex(of: option) else { return option }
            return ModelProvider(id: option.id, name: "\(option.name) (\(index + 1))")
        }
    }

    /// The agent's own default list: models it flags as hidden are internal or
    /// special-purpose (Codex's reserve and auto-review), so they never appear.
    public static func of(_ provider: VPProviderInstance, modelProviderID: String = "") -> [ModelPickerRow] {
        guard !provider.models.isEmpty else { return [ModelPickerRow(provider: provider, model: nil)] }
        return provider.models.filter { !$0.hidden && (modelProviderID.isEmpty || $0.providerID == modelProviderID) }
            .map { ModelPickerRow(provider: provider, model: $0) }
    }

    /// Search words can span the agent, upstream provider and model, in any order.
    public static func search(_ query: String, in providers: [VPProviderInstance], modelProviderID: String = "",
                              agentName: (VPProviderInstance) -> String,
                              driverName: (String) -> String = { $0 }) -> [ModelPickerRow] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        return providers.filter(\.isReady).flatMap { provider -> [ModelPickerRow] in
            let name = agentName(provider)
            let driver = driverName(provider.driver)
            let remaining = terms.filter {
                !name.localizedStandardContains($0) && !driver.localizedStandardContains($0) && !provider.driver.localizedStandardContains($0)
            }
            let rows = of(provider, modelProviderID: modelProviderID)
            guard !remaining.isEmpty else { return rows }
            return rows.filter { row in
                guard let model = row.model else { return false }
                return remaining.allSatisfy { term in
                    model.displayName.localizedStandardContains(term) || model.id.localizedStandardContains(term)
                        || model.providerName.localizedStandardContains(term)
                }
            }
        }
    }
}

/// Starred models, kept on this device in the order they were starred.
public struct FavoriteModels: Equatable, Sendable {
    public private(set) var keys: [String]

    /// `stored`: one `instance<TAB>model` per line, as written by `stored`.
    public init(stored: String) {
        var seen: Set<String> = []
        keys = stored.split(separator: "\n").map(String.init).filter { $0.contains("\t") && seen.insert($0).inserted }
    }

    public var stored: String { keys.joined(separator: "\n") }

    static func key(_ instance: String, _ model: String) -> String { "\(instance)\t\(model)" }

    public func contains(_ row: ModelPickerRow) -> Bool { keys.contains(row.id) }

    public mutating func toggle(_ row: ModelPickerRow) {
        if let index = keys.firstIndex(of: row.id) { keys.remove(at: index) } else { keys.append(row.id) }
    }

    /// Favorites that still resolve to a visible model of a ready agent.
    public func rows(in providers: [VPProviderInstance]) -> [ModelPickerRow] {
        let ready = providers.filter(\.isReady)
        return keys.compactMap { key in
            for provider in ready {
                for row in ModelPickerRows.of(provider) where row.id == key { return row }
            }
            return nil
        }
    }
}

/// Summarizes capability differences before switching a draft or a thread to another agent (MA-25).
public struct ModelPickerSwitchDiff: Equatable, Sendable {
    public var fallbackMode: VPRuntimeMode?
    public var nativeModeLabel: String?
    public var losesMCP: Bool
    public var losesImageInput: Bool
    public var losesSlashCommands: Bool
    public var losesCompaction: Bool

    public init(
        fallbackMode: VPRuntimeMode? = nil,
        nativeModeLabel: String? = nil,
        losesMCP: Bool = false,
        losesImageInput: Bool = false,
        losesSlashCommands: Bool = false,
        losesCompaction: Bool = false
    ) {
        self.fallbackMode = fallbackMode
        self.nativeModeLabel = nativeModeLabel
        self.losesMCP = losesMCP
        self.losesImageInput = losesImageInput
        self.losesSlashCommands = losesSlashCommands
        self.losesCompaction = losesCompaction
    }

    /// A non-nil result needs confirmation before the model and permission mode
    /// change together (APR-08). Only a new draft takes the instance's default.
    public static func modeChange(from instanceID: String, to target: VPProviderInstance,
                                  mode: VPRuntimeMode, inThread: Bool) -> VPRuntimeMode? {
        guard instanceID != target.id else { return nil }
        let resolved: VPRuntimeMode
        if inThread {
            guard !target.capabilities.permissionModes.isEmpty else { return nil }
            resolved = AgentsDirectory.supportedRuntimeMode(mode, for: target)
        } else {
            resolved = AgentsDirectory.defaultRuntimeMode(for: target, fallback: mode)
        }
        return resolved == mode ? nil : resolved
    }

    public static func compare(
        from current: VPProviderInstance?,
        to target: VPProviderInstance,
        mode: VPRuntimeMode,
        inThread: Bool = true
    ) -> ModelPickerSwitchDiff {
        let fallbackMode = modeChange(from: current?.id ?? "", to: target, mode: mode, inThread: inThread)
        var nativeLabel: String?
        if let resolved = fallbackMode {
            let resolvedEntry = target.capabilities.modeSupport.first { $0.mode == resolved }
            if let name = resolvedEntry?.nativeName, !name.isEmpty {
                nativeLabel = name
            } else if let id = resolvedEntry?.nativeID, !id.isEmpty {
                nativeLabel = id
            }
        }
        let currentMCP = current?.capabilities.mcp ?? .none
        let targetMCP = target.capabilities.mcp
        let losesMCP = currentMCP != .none && currentMCP != .unspecified && (targetMCP == .none || targetMCP == .unspecified)
        let losesImageInput = (current?.capabilities.imageInput ?? false) && !target.capabilities.imageInput
        let losesSlashCommands = !(current?.slashCommands.isEmpty ?? true) && target.slashCommands.isEmpty
        let losesCompaction = (current?.capabilities.compaction ?? false) && !target.capabilities.compaction
        return ModelPickerSwitchDiff(
            fallbackMode: fallbackMode,
            nativeModeLabel: nativeLabel,
            losesMCP: losesMCP,
            losesImageInput: losesImageInput,
            losesSlashCommands: losesSlashCommands,
            losesCompaction: losesCompaction
        )
    }
}
