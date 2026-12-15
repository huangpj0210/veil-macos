import Foundation
import os
import VeilEngine
import VeilProtocol

extension ACPSession {
    // MARK: Configuration options

    /// Updates the live runtime mode on the ACP session immediately so both
    /// active-turn approvals and next-turn defaults stay synchronized.
    func setRuntimeMode(_ mode: RuntimeMode) async throws {
        state.withLock { $0.runtimeMode = mode }
        if let deferred = profile.deferredSelection,
           let value = deferred.modes[mode],
           let option = state.withLock({ $0.configOptions[deferred.modeID] }),
           option["type"]?.string == "select",
           ACPMapping.values(option["options"]).contains(value),
           option["currentValue"]?.string != value {
            try await setConfig(id: deferred.modeID, value: value)
        }
        try await applyMode(mode)
    }

    /// `session/set_config_option` answers the full refreshed set; option
    /// availability is dynamic (recorded on agy: the "auto" mode and the
    /// thought levels depend on the selected model and the account).
    func setConfig(_ option: JSONValue, value: String) async throws {
        guard let id = option["id"]?.string else { return }
        try await setConfig(id: id, value: value)
    }

    func setConfig(id: String, value: String, ignoreRefusal: Bool = false) async throws {
        let revision = state.withLock(\.configRevision)
        let result: JSONValue
        do {
            // Apply preceding config notifications before checking the refreshed mode.
            result = try await rpc.request("session/set_config_option",
                                           ["sessionId": sessionID, "configId": .string(id), "value": .string(value)],
                                           timeout: .seconds(30), orderedReply: true)
        } catch let error as JSONRPCConnection.RemoteError {
            if ignoreRefusal { return }
            throw ProviderFailure(ACPMapping.failure(error, driver: profile.kind, instance: instanceID))
        }
        state.withLock { state in
            // A notification for the new model can beat a stale RPC answer.
            guard state.configRevision == revision else { return }
            ACPMapping.absorb(result["configOptions"], into: &state.configOptions)
        }
        publishCatalog()
    }

    func applyModel(_ model: String) async throws {
        guard let option = state.withLock({ ACPMapping.configOption($0.configOptions, category: "model") }) else {
            // ACP v1 legacy fallback: try session/set_model when listed in availableModels.
            let legacy = state.withLock { ($0.legacyModels?["currentModelId"]?.string, $0.legacyModels?["availableModels"]?.array) }
            guard legacy.0 != model else { return }
            if legacy.1?.contains(where: { $0["modelId"]?.string == model }) == true {
                do {
                    _ = try await rpc.request("session/set_model", ["sessionId": sessionID, "modelId": .string(model)], timeout: .seconds(30))
                    state.withLock {
                        var obj = $0.legacyModels?.object ?? [:]
                        obj["currentModelId"] = .string(model)
                        $0.legacyModels = .object(obj)
                    }
                    return
                } catch let error as JSONRPCConnection.RemoteError {
                    if error.code == -32601 || error.code == -32602 {
                        throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": profile.kind, "model": model])
                    }
                    throw ProviderFailure(ACPMapping.failure(error, driver: profile.kind, instance: instanceID, isSessionSetup: false))
                }
            }
            if let current = legacy.0, current != model {
                throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": profile.kind, "model": model])
            }
            return
        }
        guard option["currentValue"]?.string != model else { return }
        guard ACPMapping.values(option["options"]).contains(model) else {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": profile.kind, "model": model])
        }
        try await setConfig(option, value: model)
        if profile.probeModelOptions,
           state.withLock({ ACPMapping.configOption($0.configOptions, category: "model")?["currentValue"]?.string }) != model {
            throw ProviderFailure(VPErrorCode.providerModelUnavailable, ["driver": profile.kind, "model": model])
        }
    }

    func applyEffort(_ effort: String) async throws {
        guard let option = state.withLock({ ACPMapping.thinking($0.configOptions) }),
              option["currentValue"]?.string != effort,
              ACPMapping.values(option["options"]).contains(effort) else {
            return
        }
        try await setConfig(option, value: effort)
    }

    func applyDeferredSelection(_ config: ACPDeferredSelection, turn: TurnStart) async throws {
        let defaultID = accountDefault ?? config.fallbackDefault
        let model = turn.selection.model.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 } ?? defaultID
        let (option, previous) = state.withLock { (ACPMapping.configOption($0.configOptions, category: "model"), $0.requestedModel) }
        // A fresh session already runs the account default. After a model
        // write, returning to default must explicitly select the native ID.
        if option?["currentValue"]?.string != model, model != defaultID || option != nil || previous != nil {
            try await setConfig(id: option?["id"]?.string ?? config.modelID, value: model)
            state.withLock {
                $0.requestedModel = model
                $0.deferredEffortOverridden = false
            }
        }
        if model != defaultID, model != config.fallbackDefault {
            if let effort = turn.selection.options[VPSelectionOption.effort], !effort.isEmpty {
                let applied = try await applyDeferredEffort(config, model: model, effort: effort)
                if applied { state.withLock { $0.deferredEffortOverridden = true } }
            } else if state.withLock(\.deferredEffortOverridden) {
                let fallbackEffort = state.withLock { state -> String? in
                    let catalog = ACPMapping.catalog(models: state.legacyModels, configOptions: state.configOptions,
                                                   profile: profile, accountDefault: accountDefault)
                    return catalog.first { $0.id == model }?.defaultEffort
                }
                if let fallbackEffort, !fallbackEffort.isEmpty {
                    _ = try await applyDeferredEffort(config, model: model, effort: fallbackEffort)
                    state.withLock { $0.deferredEffortOverridden = false }
                }
            }
        }
        if let value = config.modes[turn.runtimeMode],
           let option = state.withLock({ $0.configOptions[config.modeID] }),
           option["type"]?.string == "select",
           ACPMapping.values(option["options"]).contains(value),
           option["currentValue"]?.string != value {
            try await setConfig(id: config.modeID, value: value)
        }
    }

    @discardableResult
    func applyDeferredEffort(_ config: ACPDeferredSelection, model: String, effort: String) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            let options = state.withLock(\.configOptions)
            if ACPMapping.configOption(options, category: "model")?["currentValue"]?.string == model {
                guard let option = options[config.effortID], option["type"]?.string == "select",
                      option["currentValue"]?.string != effort, ACPMapping.values(option["options"]).contains(effort) else { return false }
                try await setConfig(id: config.effortID, value: effort, ignoreRefusal: true)
                return true
            }
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func applyMode(_ mode: RuntimeMode) async throws {
        let effective = profile.modeFallbacks[mode] ?? mode
        let explicitModeID = profile.sessionModes[effective]
        let fallbackModeID = (explicitModeID == nil && profile.approvesEverything.contains(effective))
            ? profile.sessionModes[.supervised]
            : nil
        guard let modeID = explicitModeID ?? fallbackModeID else { return }
        if let option = state.withLock({ ACPMapping.configOption($0.configOptions, category: "mode") }) {
            guard option["currentValue"]?.string != modeID else { return }
            let supported = ACPMapping.values(option["options"]).contains(modeID)
            if !supported {
                if fallbackModeID != nil { return }
                throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": profile.kind, "mode": modeID])
            }
            try await setConfig(option, value: modeID)
            // A successful RPC can still report the previous permissive mode.
            // Do not send a supervised prompt until the session confirms the switch.
            if effective == .supervised,
               state.withLock({ ACPMapping.configOption($0.configOptions, category: "mode")?["currentValue"]?.string }) != modeID {
                throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": profile.kind, "mode": modeID])
            }
            return
        }
        let (modes, current) = state.withLock { ($0.legacyModeIDs, $0.legacyModeCurrent) }
        guard current != modeID else { return }
        if !modes.isEmpty, !modes.contains(modeID) {
            if fallbackModeID != nil { return }
            throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": profile.kind, "mode": modeID])
        }
        if modes.isEmpty, effective == .supervised || fallbackModeID != nil { return }
        do {
            _ = try await rpc.request("session/set_mode", ["sessionId": sessionID, "modeId": .string(modeID)], timeout: .seconds(30))
            state.withLock { $0.legacyModeCurrent = modeID }
        } catch let error as JSONRPCConnection.RemoteError {
            if error.code == -32601 || error.code == -32602 {
                if fallbackModeID != nil { return }
                throw ProviderFailure(VPErrorCode.providerUnsupportedMode, ["driver": profile.kind, "mode": modeID])
            }
            throw ProviderFailure(ACPMapping.failure(error, driver: profile.kind, instance: instanceID, isSessionSetup: false))
        }
    }
}
