import Foundation
import VeilEngine

/// The model can be selected before its option is advertised. The effort
/// select becomes usable only once the agent reports that exact model.
public struct ACPDeferredSelection: Sendable {
    let modelID: String
    let effortID: String
    let fallbackDefault: String
    let modeID: String
    let modes: [RuntimeMode: String]
    let readMetadata: @Sendable (JSONValue, inout ModelInfo) -> Void

    static let kiro = Self(modelID: "model", effortID: "effortLevel", fallbackDefault: "auto",
                           modeID: "autopilot", modes: [.supervised: "off", .fullAccess: "on"],
                           readMetadata: KiroCatalog.readMetadata)
}

enum KiroCatalog {
    /// The passive list carries no levels. Match only listed IDs with native
    /// levels verified against Kiro CLI 2.32.0.
    /// The live select still has the last word before a write.
    private static func defaults(_ id: String) -> (levels: [String], preferred: String?) {
        let full = ["low", "medium", "high", "xhigh", "max"]
        switch id {
        case "claude-fable-5.1", "claude-opus-5", "claude-opus-4.8", "claude-sonnet-5.5", "claude-sonnet-5":
            return (full, "high")
        case "claude-opus-5.5": return (full, "medium")
        case "claude-opus-4.7": return (full, "xhigh")
        case "claude-opus-4.6", "claude-sonnet-4.6": return (["low", "medium", "high", "max"], "high")
        case "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna": return (["none"] + full, "high")
        case "kimi-k3": return (["low", "high", "max"], "max")
        default: return ([], nil)
        }
    }

    static func models(_ json: JSONValue) -> [ModelInfo] {
        let defaultID = json["default_model"]?.string ?? "auto"
        var seen = Set<String>()
        var result: [ModelInfo] = (json["models"]?.array ?? []).compactMap { entry in
            guard let id = entry["model_id"]?.string, !id.isEmpty, seen.insert(id).inserted else { return nil }
            var model = ModelInfo(id: id, displayName: entry["model_name"]?.string, isDefault: id == defaultID)
            model.effortOptionsKnown = true
            if !model.isDefault, id != "auto" {
                (model.efforts, model.defaultEffort) = defaults(id)
                readMetadata(entry, into: &model)
            }
            return model
        }
        if !defaultID.isEmpty, !seen.contains(defaultID) {
            var synthesized = ModelInfo(id: defaultID, displayName: defaultID, isDefault: true)
            synthesized.effortOptionsKnown = true
            result.insert(synthesized, at: 0)
        }
        return result
    }

    static func readMetadata(_ entry: JSONValue, into model: inout ModelInfo) {
        guard let meta = entry["_meta"]?["kiro"] else { return }
        let disabled = meta["hasEffort"]?.bool == false
        guard disabled || meta["effortLevels"]?.array != nil else { return }
        var seen = Set<String>()
        let levels = (meta["effortLevels"]?.array ?? []).compactMap(\.string).filter { !$0.isEmpty && seen.insert($0).inserted }
        model.efforts = disabled ? [] : levels
        model.defaultEffort = meta["defaultEffortLevel"]?.string.flatMap { model.efforts.contains($0) ? $0 : nil }
        model.effortOptionsKnown = true
    }
}

extension ACPDriver {
    /// Read per-model options only in a scratch session. Bound each 24-model
    /// batch to 30 seconds. A refusal, stale echo or timeout proves nothing
    /// about that model and must never copy the previous model's select.
    static func discoverModelOptions(rpc: JSONRPCConnection, sessionID: String, initial: [String: JSONValue],
                                     catalog: inout [ModelInfo],
                                     latestOptions: (@Sendable () async -> [String: JSONValue])? = nil) async {
        guard let model = ACPMapping.configOption(initial, category: "model"),
              let configID = model["id"]?.string, let original = model["currentValue"]?.string, !original.isEmpty,
              !ACPMapping.choices(model["options"]).isEmpty else { return }
        let candidates = catalog.indices.filter { catalog[$0].id != original }
        guard !candidates.isEmpty else { return }

        func select(_ id: String, _ value: String, timeout: Duration) async throws -> [String: JSONValue] {
            let result = try await rpc.request("session/set_config_option", [
                "sessionId": .string(sessionID), "configId": .string(id), "value": .string(value),
            ], timeout: timeout)
            var options: [String: JSONValue] = [:]
            ACPMapping.absorb(result["configOptions"], into: &options)
            if options.isEmpty, let latestOptions {
                options = await latestOptions()
            }
            return options
        }

        var deadline = ContinuousClock.now
        for (offset, index) in candidates.enumerated() {
            if offset.isMultiple(of: 24) { deadline = .now + .seconds(30) }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero, !Task.isCancelled else { break }
            let id = catalog[index].id
            do {
                let options = try await select(configID, id, timeout: remaining)
                guard ACPMapping.configOption(options, category: "model")?["currentValue"]?.string == id else { continue }
                ACPMapping.readThinking(options, into: &catalog[index])
            } catch is JSONRPCConnection.RemoteError {
                continue
            } catch { break }
        }

        // A timed-out switch may have taken effect. Restore even if the last
        // known model still looks right. Agy may also reset the original level.
        guard let restored = try? await select(configID, original, timeout: .seconds(5)),
              ACPMapping.configOption(restored, category: "model")?["currentValue"]?.string == original,
              let level = ACPMapping.thinking(initial)?["currentValue"]?.string,
              let option = ACPMapping.thinking(restored), let id = option["id"]?.string,
              option["currentValue"]?.string != level, ACPMapping.values(option["options"]).contains(level) else { return }
        _ = try? await select(id, level, timeout: .seconds(5))
    }
}
