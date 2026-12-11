import Foundation
import VeilEngine
import VeilSystem

/// Kiro-specific ACP helpers (`_meta.kiro`, permission filtering, `fetch_cloud_config`, and `whoami`).
enum ACPKiroSupport {
    static func hasAPIKey(_ environment: [String: String]) -> Bool {
        environment["KIRO_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    static func isInternalCloudConfigCall(_ update: JSONValue) -> Bool {
        update["_meta"]?["kiro"]?["toolId"]?.string == "fetch_cloud_config"
    }

    static func mcpServerName(_ call: JSONValue) -> String? {
        let server = call["_meta"]?["kiro"]?["serverName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return server?.isEmpty == false ? server : nil
    }

    static func mcpToolID(_ call: JSONValue) -> String? {
        let toolID = call["rawInput"]?["tool_id"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        return toolID?.isEmpty == false ? toolID : nil
    }

    /// Kiro's `allow_always` persists workspace-wide consent rules across threads.
    /// Offer it only when `allow_once` is absent, and never expose `reject_always`.
    static func filteredOptions(_ options: [JSONValue]) -> [DecisionOption] {
        let hasAllowOnce = options.contains {
            $0["kind"]?.string == "allow_once"
                && !($0["optionId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        return options.compactMap { option -> DecisionOption? in
            guard let id = option["optionId"]?.string, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let rawKind = option["kind"]?.string else {
                return nil
            }
            let kind: DecisionKind
            switch rawKind {
            case "allow_once":
                kind = .accept
            case "allow_always":
                guard !hasAllowOnce else { return nil }
                kind = .acceptForSession
            case "reject_once":
                kind = .decline
            case "reject_always":
                return nil
            default:
                kind = .decline
            }
            return DecisionOption(id: id, kind: kind, label: option["name"]?.string)
        }
    }

    /// Automatic approval may only use `allow_once`; never persist workspace consent silently.
    static func canAutoApprove(_ options: [JSONValue]) -> JSONValue? {
        options.first {
            $0["kind"]?.string == "allow_once"
                && !($0["optionId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }?["optionId"]
    }

    static func approvalRequest(native: String, params: JSONValue, call: JSONValue, workspace: String) -> AgentRequest? {
        let rawOptions = params["options"]?.array ?? []
        let filtered = filteredOptions(rawOptions)
        let kiro = params["_meta"]?["kiro"]
        let item = call["toolCallId"]?.string
        let base = ACPMapping.request(native: native, call: call, options: rawOptions, workspace: workspace)

        if kiro?["type"]?.string == "turn_approval" {
            var seen = Set<String>()
            var paths: [String] = []
            for entry in kiro?["files"]?.array ?? [] {
                let raw = entry.string ?? entry["path"]?.string
                guard let raw else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let rel = ACPMapping.relative(trimmed, workspace)
                if seen.insert(rel).inserted { paths.append(rel) }
            }
            return AgentRequest(
                nativeID: native,
                kind: .fileChangeApproval,
                nativeItemID: item,
                reason: call["title"]?.string,
                paths: paths,
                options: filtered
            )
        }

        if let subject = params["subject"], subject["type"]?.string == "command",
           let cmd = subject["command"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty {
            return AgentRequest(
                nativeID: native,
                kind: .commandApproval,
                nativeItemID: item,
                command: cmd,
                cwd: workspace,
                options: filtered
            )
        }

        if let consent = kiro?["consent"],
           let resource = consent["resource"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resource.isEmpty {
            let cap = consent["capability"]?.string ?? kiro?["toolId"]?.string
            let callKind = call["kind"]?.string
            if callKind == nil || !["execute", "edit", "delete", "move", "read"].contains(callKind) {
                if cap == "fs_write" {
                    return AgentRequest(
                        nativeID: native,
                        kind: .fileChangeApproval,
                        nativeItemID: item,
                        paths: [ACPMapping.relative(resource, workspace)],
                        options: filtered
                    )
                }
                if cap == "fs_read" {
                    return AgentRequest(
                        nativeID: native,
                        kind: .permissionApproval,
                        nativeItemID: item,
                        reason: "Read \(resource)",
                        options: filtered
                    )
                }
            }
        }

        var updated = base
        updated.options = filtered
        return updated
    }

    static func firstJSONLine(in output: String) -> JSONValue? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let parsed = try? JSONValue.parse(Data(trimmed.utf8)) else { continue }
            return parsed
        }
        return nil
    }

    /// Returns `true` when authenticated, `false` when definitively signed out,
    /// or `nil` when `whoami` could not run/timed out transiently.
    static func whoamiSignedIn(executable: String, environment: [String: String]) async -> Bool? {
        if hasAPIKey(environment) { return true }
        guard let output = try? await CommandRunner.run(executable, ["whoami", "--format", "json"], environment: environment, timeout: .seconds(20)) else {
            return nil
        }
        let parsed = firstJSONLine(in: output.stdout)
        if output.exitCode == 0 {
            if let parsed, parsed["account"]?.isNull == true, parsed["accountType"]?.string != "ApiKey" {
                return false
            }
            return true
        }
        let combined = (output.stdout + "\n" + output.stderr).lowercased()
        if combined.contains("not logged in") || combined.contains("unauthenticated")
            || combined.contains("no active") || combined.contains("not signed in") {
            return false
        }
        return false
    }
}
