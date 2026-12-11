import CryptoKit
import Darwin
import Foundation
import SQLite3
import VeilEngine
import VeilProtocol
import VeilSystem

// MARK: - Kiro

enum KiroAccountUsage {
    private static let tokenKeys = ["kirocli:social:token", "kirocli:odic:token", "kirocli:external-idp:token"]

    struct SQLiteAuthState {
        var tokenJSON: JSONValue
        var profileARN: String?
        var region: String
    }

    static func fetch(_ context: ProbeContext, httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws -> AccountInfo? {
        let homeURL = try IsolatedStorage.verifiedHome(in: context.environment)
        let isolated = context.environment["VEIL_AGENT_INSTANCE"] != nil
        let dbURL = homeURL.appendingPathComponent("Library/Application Support/kiro-cli/data.sqlite3")
        try IsolatedStorage.verifyAncestors(dbURL, inside: homeURL, isolated: isolated)
        guard var auth = try readAuthState(at: dbURL) else {
            if let key = context.environment["KIRO_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                return AccountInfo(kind: "api_key", layout: .creditVault, accent: .violet)
            }
            if let path = context.executablePath,
               let whoami = try? await CommandRunner.run(path, ["whoami", "--format", "json"],
                                                         environment: context.environment, timeout: .seconds(15), maxOutputBytes: 64 << 10),
               whoami.succeeded,
               let firstLine = whoami.stdout.split(whereSeparator: \.isNewline).first,
               let json = try? JSONValue.parse(Data(firstLine.utf8)),
               json["accountType"]?.string == "ApiKey" {
                return AccountInfo(kind: "api_key", layout: .creditVault, accent: .violet)
            }
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }

        var refreshedViaCLI = false
        if isExpiringSoon(auth.tokenJSON), let path = context.executablePath {
            refreshedViaCLI = true
            try await refreshViaCLI(executable: path, environment: context.environment)
            guard let updated = try readAuthState(at: dbURL) else {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
            }
            auth = updated
        }

        var response = try await requestUsageLimits(auth: auth, httpFetch: httpFetch)
        if (response.statusCode == 401 || response.statusCode == 403) && !refreshedViaCLI, let path = context.executablePath {
            try await refreshViaCLI(executable: path, environment: context.environment)
            if let updated = try readAuthState(at: dbURL) {
                response = try await requestUsageLimits(auth: updated, httpFetch: httpFetch)
            }
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard response.statusCode == 200 else {
            throw UsageMapping.Failure.unavailable
        }
        return try UsageMapping.kiro(JSONValue.parse(response.data))
    }

    static func readAuthState(at dbURL: URL) throws -> SQLiteAuthState? {
        var dbStat = stat()
        if lstat(dbURL.path, &dbStat) != 0 {
            if errno == ENOENT { return nil }
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        guard (dbStat.st_mode & S_IFMT) == S_IFREG,
              dbStat.st_uid == geteuid(),
              dbStat.st_nlink == 1 else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        for suffix in ["-wal", "-shm"] {
            let sidePath = dbURL.path + suffix
            var sideStat = stat()
            if lstat(sidePath, &sideStat) == 0 {
                guard (sideStat.st_mode & S_IFMT) == S_IFREG,
                      sideStat.st_uid == geteuid(),
                      sideStat.st_nlink == 1 else {
                    throw ProviderFailure(VPErrorCode.isolationFailed)
                }
            } else if errno != ENOENT {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            throw UsageMapping.Failure.unavailable
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)

        var tokens: [String: JSONValue] = [:]
        var stmt: OpaquePointer?
        let authSQL = "SELECT key, value FROM auth_kv WHERE key IN ('kirocli:social:token', 'kirocli:odic:token', 'kirocli:external-idp:token')"
        let authPrep = sqlite3_prepare_v2(db, authSQL, -1, &stmt, nil)
        if authPrep == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            var stepRC = sqlite3_step(stmt)
            while stepRC == SQLITE_ROW {
                guard let keyC = sqlite3_column_text(stmt, 0),
                      let valC = sqlite3_column_text(stmt, 1) else {
                    stepRC = sqlite3_step(stmt)
                    continue
                }
                let key = String(cString: keyC)
                let val = String(cString: valC)
                if let parsed = try? JSONValue.parse(Data(val.utf8)) {
                    tokens[key] = parsed
                }
                stepRC = sqlite3_step(stmt)
            }
            guard stepRC == SQLITE_DONE else {
                throw UsageMapping.Failure.unavailable
            }
        } else {
            let errMsg = sqlite3_errmsg(db).map { String(cString: $0) } ?? ""
            guard authPrep == SQLITE_ERROR, errMsg.contains("no such table") else {
                throw UsageMapping.Failure.unavailable
            }
        }

        var selected: JSONValue?
        for key in tokenKeys {
            if let candidate = tokens[key],
               let access = candidate["access_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !access.isEmpty {
                selected = candidate
                break
            }
        }
        guard let tokenJSON = selected else { return nil }

        var stateProfileARN: String?
        var stateStmt: OpaquePointer?
        let statePrep = sqlite3_prepare_v2(db, "SELECT value FROM state WHERE key = 'api.codewhisperer.profile'", -1, &stateStmt, nil)
        if statePrep == SQLITE_OK {
            defer { sqlite3_finalize(stateStmt) }
            let stepRC = sqlite3_step(stateStmt)
            if stepRC == SQLITE_ROW, let valC = sqlite3_column_text(stateStmt, 0) {
                let raw = String(cString: valC)
                if let parsed = try? JSONValue.parse(Data(raw.utf8)) {
                    stateProfileARN = parsed["arn"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } else if stepRC != SQLITE_DONE {
                throw UsageMapping.Failure.unavailable
            }
        } else {
            let errMsg = sqlite3_errmsg(db).map { String(cString: $0) } ?? ""
            guard statePrep == SQLITE_ERROR, errMsg.contains("no such table") else {
                throw UsageMapping.Failure.unavailable
            }
        }

        let tokenARN = tokenJSON["profile_arn"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileARN = (tokenARN?.isEmpty == false ? tokenARN : nil) ?? (stateProfileARN?.isEmpty == false ? stateProfileARN : nil)
        let region = try resolveRegion(profileARN: profileARN, tokenJSON: tokenJSON)
        return SQLiteAuthState(tokenJSON: tokenJSON, profileARN: profileARN, region: region)
    }

    static func resolveRegion(profileARN: String?, tokenJSON: JSONValue) throws -> String {
        var candidate: String?
        if let profileARN, profileARN.hasPrefix("arn:aws:codewhisperer:") {
            let parts = profileARN.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 4, !parts[3].isEmpty {
                candidate = String(parts[3])
            }
        }
        if candidate == nil, let tokenRegion = tokenJSON["region"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !tokenRegion.isEmpty {
            candidate = tokenRegion
        }
        let region = candidate ?? "us-east-1"
        guard region.range(of: "^[a-z]{2}(-[a-z0-9]+)+$", options: .regularExpression) != nil else {
            throw UsageMapping.Failure.unavailable
        }
        return region
    }

    private static func isExpiringSoon(_ tokenJSON: JSONValue) -> Bool {
        guard let expiresAt = UsageMapping.date(tokenJSON["expires_at"]) else { return false }
        return expiresAt <= Date().addingTimeInterval(60)
    }

    private static func refreshViaCLI(executable: String, environment: [String: String]) async throws {
        let output = try await CommandRunner.run(executable, ["whoami", "--format", "json"],
                                                 environment: environment, timeout: .seconds(15), maxOutputBytes: 64 << 10)
        guard output.succeeded else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
    }

    private static func requestUsageLimits(auth: SQLiteAuthState, httpFetch: UsageHTTPFetch) async throws -> (statusCode: Int, data: Data) {
        guard let accessToken = auth.tokenJSON["access_token"]?.string, !accessToken.isEmpty,
              let url = URL(string: "https://q.\(auth.region).amazonaws.com/") else {
            throw UsageMapping.Failure.unavailable
        }
        var payload: [String: JSONValue] = [
            "origin": "AI_EDITOR",
            "resourceType": "AGENTIC_REQUEST",
            "isEmailRequired": true,
        ]
        if let profileARN = auth.profileARN, !profileARN.isEmpty {
            payload["profileArn"] = .string(profileARN)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.0", forHTTPHeaderField: "Content-Type")
        request.setValue("AmazonCodeWhispererService.GetUsageLimits", forHTTPHeaderField: "x-amz-target")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONValue.object(payload).serialized()
        return try await httpFetch(request)
    }
}

// MARK: - ZCode

enum ZCodeAccountUsage {
    static func fetch(_ context: ProbeContext, httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws -> AccountInfo? {
        guard ZCodeStandalone.isIsolated(context.environment, for: context.instanceID) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let homeURL = try IsolatedStorage.verifiedHome(in: context.environment)
        guard let configPath = context.environment["XDG_CONFIG_HOME"] else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let instanceRoot = homeURL.deletingLastPathComponent()
        let keyURL = try IsolatedStorage.resolvePath((configPath as NSString).appendingPathComponent("zcode-store.key"),
                                                    inside: instanceRoot, isolated: true)
        let credsURL = homeURL.appendingPathComponent(".zcode/v2/credentials.json")
        try IsolatedStorage.verifyAncestors(credsURL, inside: homeURL, isolated: true)

        guard let keyData = try IsolatedStorage.readRegularFile(keyURL, maxBytes: 4096, requirePrivateMode: true, minBytes: 32),
              let credsData = try IsolatedStorage.readRegularFile(credsURL),
              !credsData.isEmpty,
              let credsJSON = try? JSONValue.parse(credsData),
              let credsObj = credsJSON.object else {
            return try handleMissingCredentials(homeURL: homeURL)
        }

        let (key, keyID) = deriveKeyMaterial(from: keyData)
        let loginTarget = ZCodeStandalone.loginTarget(in: context.environment)
        let activeProvider: String? = if let loginTarget {
            loginTarget
        } else if let rawActive = credsObj["oauth:active_provider"]?.string {
            try? decrypt(rawActive, key: key, keyID: keyID)
        } else {
            nil
        }

        guard let family = activeProvider, ["bigmodel", "zai"].contains(family),
              let rawToken = credsObj["oauth:\(family):access_token"]?.string else {
            return try handleMissingCredentials(homeURL: homeURL)
        }
        let accessToken: String
        do {
            accessToken = try decrypt(rawToken, key: key, keyID: keyID).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard !accessToken.isEmpty else {
            return try handleMissingCredentials(homeURL: homeURL)
        }

        let host = family == "zai" ? "https://api.z.ai" : "https://bigmodel.cn"
        let quotaURL = URL(string: "\(host)/api/monitor/usage/quota/limit")!
        var quotaReq = URLRequest(url: quotaURL)
        quotaReq.httpMethod = "GET"
        quotaReq.setValue(accessToken, forHTTPHeaderField: "Authorization")
        quotaReq.setValue("application/json", forHTTPHeaderField: "Accept")

        let (status, data) = try await httpFetch(quotaReq)
        if status == 401 || status == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard status == 200 else {
            throw UsageMapping.Failure.unavailable
        }
        let quotaJSON = try JSONValue.parse(data)
        if let code = quotaJSON["code"]?.int, [401, 403, 1001, 1002, 1003].contains(code) {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        if quotaJSON["success"]?.bool == false,
           let message = quotaJSON["msg"]?.string?.lowercased(),
           ["authorization", "auth", "token", "鉴权", "授权", "未登录"].contains(where: { message.contains($0) }) {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }

        var boosterJSON: JSONValue?
        let boosterURL = URL(string: "\(host)/api/biz/boosterPack/usage/remaining")!
        var boosterReq = URLRequest(url: boosterURL)
        boosterReq.httpMethod = "GET"
        boosterReq.setValue(accessToken, forHTTPHeaderField: "Authorization")
        boosterReq.setValue("application/json", forHTTPHeaderField: "Accept")
        if let boosterReply = try? await httpFetch(boosterReq), boosterReply.statusCode == 200 {
            boosterJSON = try? JSONValue.parse(boosterReply.data)
        }

        var userInfoJSON: JSONValue?
        if let rawUserInfo = credsObj["oauth:\(family):user_info"]?.string,
           let decryptedUserInfo = try? decrypt(rawUserInfo, key: key, keyID: keyID) {
            userInfoJSON = try? JSONValue.parse(Data(decryptedUserInfo.utf8))
        }

        return try UsageMapping.zcode(quotaJSON, booster: boosterJSON, userInfo: userInfoJSON, family: family)
    }

    private static func handleMissingCredentials(homeURL: URL) throws -> AccountInfo? {
        let providerConfigURL = homeURL.appendingPathComponent(".zcode/v2/provider_config.json")
        try IsolatedStorage.verifyAncestors(providerConfigURL, inside: homeURL, isolated: true)
        if let data = try IsolatedStorage.readRegularFile(providerConfigURL),
           let json = try? JSONValue.parse(data),
           let rules = json["config"]?["providerConfigRules"]?["providerRules"]?.array,
           !rules.isEmpty {
            return AccountInfo(kind: "")
        }
        throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
    }

    static func deriveKeyMaterial(from secret: Data) -> (key: SymmetricKey, keyID: String) {
        let keyBytes = Data(SHA256.hash(data: secret))
        let idBytes = Data(SHA256.hash(data: keyBytes)).prefix(12)
        let keyID = idBytes.map { String(format: "%02x", $0) }.joined()
        return (SymmetricKey(data: keyBytes), keyID)
    }

    static func decrypt(_ value: String, key: SymmetricKey, keyID: String) throws -> String {
        if value.hasPrefix("enc:v2:") {
            let body = value.dropFirst("enc:v2:".count)
            let parts = body.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  parts[0] == "env",
                  parts[1] == keyID else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            return try openAESGCM(payload: String(parts[2]), key: key)
        }
        if value.hasPrefix("enc:v1:") {
            let payload = String(value.dropFirst("enc:v1:".count))
            return try openAESGCM(payload: payload, key: key)
        }
        if value.hasPrefix("enc:") {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        return value
    }

    private static func openAESGCM(payload: String, key: SymmetricKey) throws -> String {
        let segments = payload.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3,
              let iv = decodeBase64URL(String(segments[0])), iv.count == 12,
              let tag = decodeBase64URL(String(segments[1])), tag.count == 16,
              let ciphertext = decodeBase64URL(String(segments[2])) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plaintext = try AES.GCM.open(sealed, using: key)
        guard let string = String(data: plaintext, encoding: .utf8) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        return string
    }

    private static func decodeBase64URL(_ input: String) -> Data? {
        var base64 = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

// MARK: - Response Mappings

extension UsageMapping {
    struct GrokMetadata {
        var email: String?
        var username: String?
        var userID: String?
        var tierPlan: String?
    }

    static func grokBilling(_ result: JSONValue, metadata: GrokMetadata? = nil) throws -> AccountInfo? {
        guard let config = result["config"], config.object != nil else { throw Failure.unavailable }
        var windows: [AccountInfo.UsageWindow] = []
        let resetsAt = date(config["currentPeriod"]?["end"]) ?? date(config["billingPeriodEnd"])
        if let used = usedPercent(config["creditUsagePercent"]) {
            let periodType = config["currentPeriod"]?["type"]?.string?.uppercased()
            let minutes: Int?
            let kind: AccountInfo.UsageWindow.Kind?
            switch periodType {
            case "USAGE_PERIOD_TYPE_DAILY":
                minutes = 1440; kind = nil
            case "USAGE_PERIOD_TYPE_WEEKLY":
                minutes = 10080; kind = nil
            case "USAGE_PERIOD_TYPE_MONTHLY":
                minutes = nil; kind = .monthly
            case "USAGE_PERIOD_TYPE_FIVE_HOUR", "USAGE_PERIOD_TYPE_5H":
                minutes = 300; kind = nil
            default:
                minutes = nil; kind = nil
            }
            let scope = config["productUsage"]?.array?.first?["product"]?.string
            windows.append(.init(usedPercent: used, windowMinutes: minutes, resetsAt: resetsAt, scope: scope, kind: kind))
        }

        if let onDemand = spend(used: config["onDemandUsed"]?["val"] ?? config["onDemandUsed"],
                                limit: config["onDemandCap"]?["val"] ?? config["onDemandCap"]) {
            windows.append(.init(usedPercent: onDemand, resetsAt: resetsAt, kind: .spending))
        } else if let extra = config["additionalUsageLimit"],
                  let state = extra["state"]?.string?.uppercased(),
                  state != "STATE_NONE",
                  let extraSpend = spend(used: extra["spent"]?["val"] ?? extra["spent"],
                                         limit: extra["limit"]?["val"] ?? extra["limit"]) {
            windows.append(.init(usedPercent: extraSpend, resetsAt: date(extra["resetsAt"]) ?? resetsAt, kind: .spending))
        }

        let rawPlan = result["subscription_tier"]?.string
            ?? result["subscriptionTier"]?.string
            ?? config["subscriptionTier"]?.string
            ?? config["subscription_tier"]?.string
            ?? config["plan"]?.string
            ?? metadata?.tierPlan
        let plan = rawPlan?.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = AccountIdentity.resolve(
            email: metadata?.email,
            username: metadata?.username,
            id: metadata?.userID
        )
        return AccountInfo(
            kind: "",
            plan: plan?.isEmpty == false ? plan : nil,
            usage: windows,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .burnPace,
            accent: .amber
        )
    }

    static func kimi(_ result: JSONValue, profile: JSONValue? = nil) throws -> AccountInfo? {
        guard let usages = result["usages"], usages.object != nil else { throw Failure.unavailable }
        var windows: [AccountInfo.UsageWindow] = []

        func ratio(_ value: JSONValue?) -> Double? {
            let raw: Double? = switch value {
            case let .int(n) where n >= 0: Double(n)
            case let .double(n) where n.isFinite && n >= 0: n
            case let .string(s):
                Double(s.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            default: nil
            }
            guard let raw else { return nil }
            return percent(raw * 100)
        }

        if let entry = usages["limit_5h"], let used = ratio(entry["used_ratio"]) {
            windows.append(.init(usedPercent: used, windowMinutes: 300, resetsAt: date(entry["reset_time"])))
        }
        if let entry = usages["limit_7d"], let used = ratio(entry["used_ratio"]) {
            windows.append(.init(usedPercent: used, windowMinutes: 10080, resetsAt: date(entry["reset_time"])))
        }
        if let entry = usages["limit_month_total"], let used = ratio(entry["used_ratio"]) {
            windows.append(.init(usedPercent: used, resetsAt: date(entry["reset_time"]), kind: .monthly))
        } else if let entry = usages["limit_month_code"], let used = ratio(entry["used_ratio"]) {
            windows.append(.init(usedPercent: used, resetsAt: date(entry["reset_time"]), scope: "Code", kind: .monthly))
        }

        var credits: AccountInfo.CreditBalance?
        let wallet = result["boosterWallet"] ?? result["booster_wallet"]
        if let wallet, wallet.object != nil {
            if let balance = wallet["balance"], balance["type"]?.string == "BOOSTER",
               let totalRaw = intValue(balance["amount"]), totalRaw > 0 {
                let leftRaw = intValue(balance["amountLeft"] ?? balance["amount_left"]) ?? 0
                let balanceCents = fixedPointToCents(leftRaw)
                credits = AccountInfo.CreditBalance(amount: formatCents(balanceCents), unlimited: false, hasCredits: balanceCents > 0)
            }
            let limitEnabled = (wallet["monthlyChargeLimitEnabled"] ?? wallet["monthly_charge_limit_enabled"])?.bool == true
            let limitObj = wallet["monthlyChargeLimit"] ?? wallet["monthly_charge_limit"]
            let usedObj = wallet["monthlyUsed"] ?? wallet["monthly_used"]
            if limitEnabled,
               let limitCents = intValue(limitObj?["priceInCents"] ?? limitObj?["price_in_cents"]), limitCents > 0,
               let usedCents = intValue(usedObj?["priceInCents"] ?? usedObj?["price_in_cents"]), usedCents >= 0,
               let pct = percent(100 * Double(usedCents) / Double(limitCents)) {
                windows.append(.init(usedPercent: pct, kind: .spending))
            }
        }

        let rawPlan = profile?["user_level_name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = rawPlan?.isEmpty == false ? rawPlan : nil
        let identity = AccountIdentity.resolve(
            email: profile?["email"]?.string,
            username: profile?["nickname"]?.string,
            id: profile?["user_id"]?.string ?? (wallet?["userId"] ?? wallet?["user_id"])?.string
        )
        return AccountInfo(
            kind: "",
            plan: plan,
            usage: windows,
            credits: credits,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .horizonTracks,
            accent: .cyan
        )
    }

    static func kiro(_ result: JSONValue) throws -> AccountInfo? {
        let breakdownList = result["usageBreakdownList"]?.array
        let subscription = result["subscriptionInfo"]
        guard breakdownList != nil || subscription?.object != nil else { throw Failure.unavailable }

        let plan: String? = switch subscription?["type"]?.string {
        case "Q_DEVELOPER_STANDALONE_FREE": "free"
        case "Q_DEVELOPER_STANDALONE_PRO": "pro"
        case "Q_DEVELOPER_STANDALONE_PRO_PLUS": "pro_plus"
        case "Q_DEVELOPER_STANDALONE_POWER": "power"
        case "Q_DEVELOPER_STANDALONE_PRO_MAX": "max"
        default:
            subscription?["subscriptionTitle"]?.string.flatMap { title in
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.caseInsensitiveCompare("KIRO FREE") == .orderedSame { return "free" }
                return trimmed.isEmpty ? nil : trimmed
            }
        }

        var windows: [AccountInfo.UsageWindow] = []
        let topReset = epoch(result["nextDateReset"])
        let overageEnabled = result["overageConfiguration"]?["overageStatus"]?.string?.uppercased() == "ENABLED"
        var totalRemainingCredits = 0.0
        var sawCredits = false
        let list = breakdownList ?? []

        for item in list {
            let itemReset = epoch(item["nextDateReset"]) ?? topReset
            if let used = number(item["currentUsageWithPrecision"]) ?? number(item["currentUsage"]),
               let limit = number(item["usageLimitWithPrecision"]) ?? number(item["usageLimit"]),
               limit > 0,
               let pct = percent(min(100, 100 * used / limit)) {
                let scope = list.count > 1 ? item["displayName"]?.string : nil
                let rem = max(0, limit - used)
                windows.append(.init(
                    usedPercent: pct,
                    resetsAt: itemReset,
                    scope: scope,
                    kind: .monthly,
                    usedAmount: formatDecimal(used),
                    limitAmount: formatDecimal(limit),
                    remainingAmount: formatDecimal(rem)
                ))
                totalRemainingCredits += rem
                sawCredits = true
            }

            if let trial = item["freeTrialInfo"],
               trial["freeTrialStatus"]?.string?.uppercased() == "ACTIVE",
               let used = number(trial["currentUsageWithPrecision"]) ?? number(trial["currentUsage"]),
               let limit = number(trial["usageLimitWithPrecision"]) ?? number(trial["usageLimit"]),
               limit > 0,
               let pct = percent(min(100, 100 * used / limit)) {
                let rem = max(0, limit - used)
                windows.append(.init(
                    usedPercent: pct,
                    resetsAt: epoch(trial["freeTrialExpiry"]),
                    scope: "Free trial",
                    usedAmount: formatDecimal(used),
                    limitAmount: formatDecimal(limit),
                    remainingAmount: formatDecimal(rem),
                    isBonus: true
                ))
                totalRemainingCredits += rem
                sawCredits = true
            }

            for bonus in item["bonuses"]?.array ?? [] {
                guard bonus["status"]?.string?.uppercased() == "ACTIVE",
                      let used = number(bonus["currentUsage"]),
                      let limit = number(bonus["usageLimit"]),
                      limit > 0,
                      let pct = percent(min(100, 100 * used / limit)) else { continue }
                let scope = bonus["displayName"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? "Bonus"
                let rem = max(0, limit - used)
                windows.append(.init(
                    usedPercent: pct,
                    resetsAt: epoch(bonus["expiresAt"]),
                    scope: scope,
                    usedAmount: formatDecimal(used),
                    limitAmount: formatDecimal(limit),
                    remainingAmount: formatDecimal(rem),
                    isBonus: true
                ))
                totalRemainingCredits += rem
                sawCredits = true
            }

            if overageEnabled,
               let overUsed = number(item["currentOveragesWithPrecision"]) ?? number(item["currentOverages"]),
               let overCap = number(item["overageCapWithPrecision"]) ?? number(item["overageCap"]),
               overCap > 0,
               let pct = percent(min(100, 100 * overUsed / overCap)) {
                windows.append(.init(usedPercent: pct, resetsAt: itemReset, kind: .spending))
            }
        }

        let credits: AccountInfo.CreditBalance? = sawCredits
            ? .init(amount: formatDecimal(totalRemainingCredits), unlimited: false, hasCredits: totalRemainingCredits > 0)
            : nil
        let identity = AccountIdentity.resolve(
            email: result["userInfo"]?["email"]?.string,
            username: nil,
            id: result["userInfo"]?["userId"]?.string
        )
        return AccountInfo(
            kind: "",
            plan: plan,
            usage: windows,
            credits: credits,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .creditVault,
            accent: .violet
        )
    }

    static func zcode(_ result: JSONValue, booster: JSONValue? = nil, userInfo: JSONValue? = nil, family: String) throws -> AccountInfo? {
        guard result["code"]?.int == 200 || result["success"]?.bool == true,
              let data = result["data"], data.object != nil else {
            throw Failure.unavailable
        }
        let plan = data["level"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var windows: [AccountInfo.UsageWindow] = []

        for item in data["limits"]?.array ?? [] {
            let derivedPercent: Double? = {
                if let direct = usedPercent(item["percentage"]) ?? spend(used: item["currentValue"], limit: item["usage"]) {
                    return direct
                }
                if let currentVal = number(item["currentValue"]), let remainingVal = number(item["remaining"]),
                   currentVal >= 0, remainingVal >= 0, currentVal + remainingVal > 0 {
                    return percent(min(100, 100 * currentVal / (currentVal + remainingVal)))
                }
                return nil
            }()
            guard let used = derivedPercent else { continue }
            let resetsAt = epochMillis(item["nextResetTime"])
            let type = item["type"]?.string
            let unit = item["unit"]?.int
            let count = max(1, Int(item["number"]?.int ?? 1))
            var minutes: Int?
            var kind: AccountInfo.UsageWindow.Kind?
            switch unit {
            case 3: minutes = count * 60
            case 4: minutes = count * 1440
            case 5: kind = .monthly
            case 6: minutes = count * 10080
            default:
                if type == "TOKENS_LIMIT" {
                    if item["number"]?.int == 5 { minutes = 300 }
                    else if item["number"]?.int == 7 { minutes = 10080 }
                }
            }
            let isMCP = type == "TIME_LIMIT" || type == "MCP_LIMIT"
            let scope = isMCP ? "MCP" : nil
            let usedAmount = isMCP ? number(item["currentValue"]).map(formatDecimal) : nil
            let limitAmount = isMCP ? number(item["usage"]).map(formatDecimal) : nil
            let remainingAmount = isMCP ? number(item["remaining"]).map(formatDecimal) : nil
            let details: [AccountInfo.UsageWindow.Detail] = (item["usageDetails"]?.array ?? []).compactMap { entry in
                guard let code = entry["modelCode"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !code.isEmpty,
                      let count = number(entry["usage"]) else { return nil }
                return AccountInfo.UsageWindow.Detail(label: code, value: formatDecimal(count))
            }
            windows.append(.init(
                usedPercent: used,
                windowMinutes: minutes,
                resetsAt: resetsAt,
                scope: scope,
                kind: kind,
                usedAmount: usedAmount,
                limitAmount: limitAmount,
                remainingAmount: remainingAmount,
                details: details
            ))
        }

        var credits: AccountInfo.CreditBalance?
        if let booster, booster["code"]?.int == 200, let bData = booster["data"], bData.object != nil {
            if let remaining = number(bData["remainingPercent"]), remaining <= 100,
               let used = percent(max(0, 100 - remaining)) {
                windows.append(.init(usedPercent: used, resetsAt: date(bData["nearestExpireTime"]), scope: "Booster", isBonus: true))
            }
            if let balance = number(bData["totalBalance"]), balance > 0 {
                credits = .init(amount: formatDecimal(balance), unlimited: false, hasCredits: true)
            }
        }

        let identity = AccountIdentity.resolve(
            email: userInfo?["rawProfile"]?["email"]?.string ?? userInfo?["email"]?.string,
            username: userInfo?["displayName"]?.string ?? userInfo?["username"]?.string ?? userInfo?["rawProfile"]?["name"]?.string,
            id: userInfo?["rawProfile"]?["user_id"]?.string ?? userInfo?["id"]?.string
        )
        return AccountInfo(
            kind: family,
            plan: plan?.isEmpty == false ? plan : nil,
            usage: windows,
            credits: credits,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .tieredRail,
            accent: .cobalt
        )
    }

    private static func intValue(_ value: JSONValue?) -> Int? {
        switch value {
        case let .int(n): Int(exactly: n)
        case let .double(n) where n.isFinite: Int(exactly: n.rounded(.towardZero))
        case let .string(s):
            Double(s.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isFinite ? Int(exactly: $0.rounded(.towardZero)) : nil
            }
        default: nil
        }
    }

    private static func fixedPointToCents(_ value: Int) -> Int {
        guard value > 0 else { return 0 }
        let cents = Double(value) / 1_000_000.0
        if cents > 0 && cents < 1 { return 1 }
        return Int(exactly: cents.rounded()) ?? Int.max
    }

    private static func formatCents(_ cents: Int) -> String {
        if cents % 100 == 0 {
            return String(cents / 100)
        }
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(cents) / 100.0)
    }

    private static func formatDecimal(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let rounded = (value * 100).rounded() / 100
        guard rounded.isFinite else { return "0" }
        if rounded == rounded.rounded(), let exact = Int64(exactly: rounded) {
            return String(exact)
        }
        let text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        if text.hasSuffix("0") { return String(text.dropLast()) }
        return text
    }
}
