import Foundation
import VeilEngine
import VeilProtocol

/// PRV-09 read-only Devin quota & balance reader.
/// Reads `credentials.toml` (or `WINDSURF_API_KEY`) strictly inside the instance's
/// verified isolated environment and queries the official `GetUserStatus` endpoint.
enum DevinAccountUsage {
    private static let defaultServerURL = URL(string: "https://server.codeium.com")!
    private static let officialHostSuffixes = [".codeium.com", ".windsurf.com", ".devin.ai"]
    private static let officialExactHosts: Set<String> = ["codeium.com", "windsurf.com", "devin.ai"]

    static func fetch(
        _ context: ProbeContext,
        httpFetch: UsageHTTPFetch = UsageHTTP.live
    ) async throws -> AccountInfo? {
        let env = context.environment
        let isolated = env["VEIL_AGENT_INSTANCE"] != nil
        let homeURL = try IsolatedStorage.verifiedHome(in: env)
        let boundaryURL = isolated ? homeURL.deletingLastPathComponent() : homeURL
        if isolated {
            guard boundaryURL.resolvingSymlinksInPath().standardizedFileURL.path == boundaryURL.standardizedFileURL.path else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }

        let dataURL: URL
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            dataURL = try IsolatedStorage.resolvePath(xdg, inside: boundaryURL, isolated: isolated)
        } else {
            dataURL = homeURL.appendingPathComponent(".local/share", isDirectory: true)
            try IsolatedStorage.verifyAncestors(dataURL, inside: boundaryURL, isolated: isolated)
        }

        let credsURL = dataURL.appendingPathComponent("devin/credentials.toml", isDirectory: false)
        try IsolatedStorage.verifyAncestors(credsURL, inside: boundaryURL, isolated: isolated)

        let creds: [String: String]
        if let data = try IsolatedStorage.readRegularFile(credsURL), !data.isEmpty,
           let text = String(data: data, encoding: .utf8) {
            creds = parseCredentialsTOML(text)
        } else {
            creds = [:]
        }

        let envKey = env["WINDSURF_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileKey = (creds["windsurf_api_key"] ?? creds["api_key"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let apiKey = [envKey, fileKey].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }

        let serverURL = try resolveServerURL(creds["api_server_url"])
        let endpoint = serverURL.appendingPathComponent("exa.seat_management_pb.SeatManagementService/GetUserStatus")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONValue.object([
            "metadata": [
                "apiKey": .string(apiKey),
                "ideName": "windsurf",
                "ideVersion": "1.0.0",
                "extensionVersion": "1.0.0",
            ],
        ]).serialized()

        let response = try await httpFetch(request)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard response.statusCode == 200 else {
            if let errorJSON = try? JSONValue.parse(response.data),
               errorJSON["code"]?.string?.lowercased() == "unauthenticated" {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
            }
            throw UsageMapping.Failure.unavailable
        }
        return try UsageMapping.devin(JSONValue.parse(response.data))
    }

    static func resolveServerURL(_ raw: String?) throws -> URL {
        guard let raw else { return defaultServerURL }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultServerURL }
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              officialExactHosts.contains(host) || officialHostSuffixes.contains(where: { host.hasSuffix($0) }) else {
            throw UsageMapping.Failure.unavailable
        }
        while components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        guard let url = components.url else {
            throw UsageMapping.Failure.unavailable
        }
        return url
    }

    static func parseCredentialsTOML(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var inTopLevel = true
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                inTopLevel = false
                continue
            }
            guard inTopLevel, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            } else if let hash = value.firstIndex(of: "#") {
                value = value[..<hash].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            result[key] = value
        }
        return result
    }
}

extension UsageMapping {
    static func devin(_ result: JSONValue) throws -> AccountInfo? {
        guard let userStatus = result["userStatus"], userStatus.object != nil else {
            throw Failure.unavailable
        }
        let planStatus = userStatus["planStatus"]
        let planInfo = planStatus?["planInfo"] ?? result["planInfo"]
        let identity = AccountIdentity.resolve(
            email: userStatus["email"]?.string,
            username: userStatus["name"]?.string,
            id: userStatus["userId"]?.string
        )

        let plan = resolveDevinPlan(planInfo: planInfo, userStatus: userStatus)
        var windows: [AccountInfo.UsageWindow] = []
        var credits: AccountInfo.CreditBalance?

        let strategy = planInfo?["billingStrategy"]?.string
        if strategy == "BILLING_STRATEGY_QUOTA" {
            let hideDaily = planInfo?["hideDailyQuota"]?.bool == true
            let hideWeekly = planInfo?["hideWeeklyQuota"]?.bool == true
            if !hideDaily,
               planStatus?["dailyQuotaRemainingPercent"] != nil || unixSeconds(planStatus?["dailyQuotaResetAtUnix"]) != nil {
                let remaining = max(0, min(100, doubleValue(planStatus?["dailyQuotaRemainingPercent"]) ?? 0))
                windows.append(.init(
                    usedPercent: max(0, min(100, 100 - remaining)),
                    windowMinutes: 1440,
                    resetsAt: unixSeconds(planStatus?["dailyQuotaResetAtUnix"])
                ))
            }
            if !hideWeekly,
               planStatus?["weeklyQuotaRemainingPercent"] != nil || unixSeconds(planStatus?["weeklyQuotaResetAtUnix"]) != nil {
                let remaining = max(0, min(100, doubleValue(planStatus?["weeklyQuotaRemainingPercent"]) ?? 0))
                windows.append(.init(
                    usedPercent: max(0, min(100, 100 - remaining)),
                    windowMinutes: 10080,
                    resetsAt: unixSeconds(planStatus?["weeklyQuotaResetAtUnix"])
                ))
            }
            if let micros = int64Value(planStatus?["overageBalanceMicros"]), micros > 0 {
                credits = AccountInfo.CreditBalance(
                    amount: formatDecimal(Double(micros) / 1_000_000),
                    unlimited: false,
                    hasCredits: true
                )
            }
        } else if strategy == "BILLING_STRATEGY_ACU" {
            let resetsAt = date(planStatus?["planEnd"])
            if let used = doubleValue(planStatus?["acuConsumed"]),
               let limit = doubleValue(planStatus?["acuLimit"]) ?? doubleValue(planStatus?["primaryAcuLimit"]),
               limit > 0, used >= 0 {
                windows.append(.init(
                    usedPercent: min(100, max(0, 100 * used / limit)),
                    resetsAt: resetsAt,
                    kind: .monthly,
                    usedAmount: "\(formatDecimal(used)) ACU",
                    limitAmount: "\(formatDecimal(limit)) ACU",
                    remainingAmount: "\(formatDecimal(max(0, limit - used))) ACU"
                ))
            } else if let used = doubleValue(planStatus?["dollarsConsumed"]),
                      let limit = doubleValue(planStatus?["dollarsLimit"]) ?? doubleValue(planStatus?["primaryDollarsLimit"]),
                      limit > 0, used >= 0 {
                windows.append(.init(
                    usedPercent: min(100, max(0, 100 * used / limit)),
                    resetsAt: resetsAt,
                    kind: .spending,
                    usedAmount: "$\(formatDecimal(used))",
                    limitAmount: "$\(formatDecimal(limit))",
                    remainingAmount: "$\(formatDecimal(max(0, limit - used)))"
                ))
            }
        } else if strategy == "BILLING_STRATEGY_CREDITS" || (doubleValue(planStatus?["availablePromptCredits"]) ?? 0) > 0 {
            let resetsAt = date(planStatus?["planEnd"])
            if let availableRaw = doubleValue(planStatus?["availablePromptCredits"]), availableRaw > 0 {
                let usedRaw = max(0, doubleValue(planStatus?["usedPromptCredits"]) ?? doubleValue(userStatus["userUsedPromptCredits"]) ?? 0)
                let available = availableRaw / 100
                let used = usedRaw / 100
                let remaining = max(0, available - used)
                windows.append(.init(
                    usedPercent: min(100, max(0, 100 * usedRaw / availableRaw)),
                    resetsAt: resetsAt,
                    kind: .monthly,
                    usedAmount: formatDecimal(used),
                    limitAmount: formatDecimal(available),
                    remainingAmount: formatDecimal(remaining)
                ))
            }
            if let availableFlexRaw = doubleValue(planStatus?["availableFlexCredits"]), availableFlexRaw > 0 {
                let usedFlexRaw = max(0, doubleValue(planStatus?["usedFlexCredits"]) ?? 0)
                let remainingFlex = max(0, availableFlexRaw - usedFlexRaw) / 100
                credits = AccountInfo.CreditBalance(
                    amount: formatDecimal(remainingFlex),
                    unlimited: false,
                    hasCredits: remainingFlex > 0
                )
            }
        }

        return AccountInfo(
            kind: "",
            plan: plan,
            usage: windows,
            credits: credits,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .horizonTracks,
            accent: .emerald
        )
    }

    private static func resolveDevinPlan(planInfo: JSONValue?, userStatus: JSONValue) -> String? {
        if let rawName = planInfo?["planName"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty {
            if planInfo?["isDevin"]?.bool == true, !rawName.lowercased().hasPrefix("devin") {
                return "Devin \(rawName)"
            }
            return rawName
        }
        guard let tier = (planInfo?["teamsTier"]?.string ?? userStatus["teamsTier"]?.string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !tier.isEmpty, tier != "TEAMS_TIER_UNSPECIFIED" else {
            return nil
        }
        let stripped = tier.hasPrefix("TEAMS_TIER_") ? String(tier.dropFirst("TEAMS_TIER_".count)) : tier
        let words = stripped.split(separator: "_").map { $0.capitalized }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func unixSeconds(_ value: JSONValue?) -> Date? {
        guard let secs = doubleValue(value), secs > 0, secs <= 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: secs)
    }

    private static func int64Value(_ value: JSONValue?) -> Int64? {
        switch value {
        case let .int(n): Int64(n)
        case let .double(n) where n.isFinite: Int64(exactly: n.rounded(.towardZero))
        case let .string(s): Int64(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: nil
        }
    }

    private static func doubleValue(_ value: JSONValue?) -> Double? {
        switch value {
        case let .int(n): Double(n)
        case let .double(n) where n.isFinite: n
        case let .string(s):
            Double(s.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isFinite ? $0 : nil }
        default: nil
        }
    }
}
