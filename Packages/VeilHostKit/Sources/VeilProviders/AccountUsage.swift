import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// PRV-09. Only CLI commands or read-only isolated local credential lookups
/// belong here. ACP usage_update and a turn's token counts do not describe
/// account limits.
public struct ACPUsageCommand: Sendable {
    public let arguments: [String]
    public let map: @Sendable (JSONValue) throws -> AccountInfo?

    public init(arguments: [String], map: @escaping @Sendable (JSONValue) throws -> AccountInfo?) {
        self.arguments = arguments
        self.map = map
    }
}

public typealias ACPUsageFetcher = @Sendable (ProbeContext) async throws -> AccountInfo?

extension ACPDriver {
    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        if let fetcher = profile.usageFetcher {
            return try await fetcher(context)
        }
        guard let command = profile.usageCommand else { return nil }
        return try await Self.runUsageCommand(command, context: context)
    }

    static func runUsageCommand(_ command: ACPUsageCommand, context: ProbeContext) async throws -> AccountInfo? {
        guard let path = context.executablePath else { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
        let output = try await CommandRunner.run(path, command.arguments, environment: context.environment,
                                                 timeout: .seconds(15), maxOutputBytes: 512 << 10)
        guard output.succeeded else {
            let combined = output.stderr + "\n" + output.stdout
            if combined.localizedCaseInsensitiveContains("please sign in") ||
                combined.localizedCaseInsensitiveContains("not authenticated") {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
            }
            throw UsageMapping.Failure.unavailable
        }
        return try command.map(JSONValue.parse(Data(output.stdout.utf8)))
    }
}

typealias UsageHTTPFetch = @Sendable (URLRequest) async throws -> (statusCode: Int, data: Data)

private final class RejectUsageRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum UsageHTTP {
    private static let redirectDelegate = RejectUsageRedirects()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
    }()

    static let live: UsageHTTPFetch = { request in
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UsageMapping.Failure.unavailable
        }
        return (http.statusCode, data)
    }
}

extension ClaudeDriver {
    public func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        guard let path = context.executablePath else { throw ProviderFailure(VPErrorCode.providerNotInstalled) }
        // --bare skips the CLI's own subscription login. Instead disable all
        // hooks and MCP servers; send control requests only, never a user frame.
        var arguments = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                         "--no-session-persistence", "--settings", #"{"disableAllHooks":true}"#]
        if !FileManager.default.fileExists(atPath: "/Library/Application Support/ClaudeCode/managed-mcp.json") {
            arguments.append("--strict-mcp-config")
        }
        let oauthAccount = Self.readOAuthAccount(environment: context.environment)
        return try await withManagedProcess(
            executable: path,
            arguments: arguments,
            environment: context.environment,
            directory: context.environment["HOME"],
            driver: kind,
            owner: context.instanceID.rawValue,
            observer: context.processObserver
        ) { process, _ in
            let connection = ClaudeConnection(process: process, trace: nil)
            let initReply = try await connection.control("initialize", timeout: .seconds(10))
            return try UsageMapping.claude(
                await connection.control("get_usage", ["skipBehaviors": true], timeout: .seconds(15)),
                oauthAccount: oauthAccount,
                initAccount: initReply["account"]
            )
        }
    }

    static func readOAuthAccount(environment: [String: String]) -> JSONValue? {
        guard let homeURL = try? IsolatedStorage.verifiedHome(in: environment) else { return nil }
        let isolated = environment["VEIL_AGENT_INSTANCE"] != nil
        var candidates: [URL] = []
        if let cfgDir = environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !cfgDir.isEmpty {
            guard let dirURL = try? IsolatedStorage.resolvePath(cfgDir, inside: homeURL, isolated: isolated) else {
                return nil
            }
            candidates.append(dirURL.appendingPathComponent(".claude.json"))
        } else {
            candidates.append(homeURL.appendingPathComponent(".claude.json"))
            candidates.append(homeURL.appendingPathComponent(".claude/.claude.json"))
        }
        for url in candidates {
            guard (try? IsolatedStorage.verifyAncestors(url, inside: homeURL, isolated: isolated)) != nil,
                  let data = try? IsolatedStorage.readRegularFile(url), !data.isEmpty,
                  let root = try? JSONValue.parse(data),
                  let oauth = root["oauthAccount"], oauth.object != nil else {
                continue
            }
            return oauth
        }
        return nil
    }
}

enum UsageMapping {
    enum Failure: Error { case unavailable }

    static func epoch(_ value: JSONValue?) -> Date? {
        let seconds: Double? = switch value {
        case let .int(n): Double(n)
        case let .double(n) where n.isFinite: n
        default: nil
        }
        guard let seconds, seconds >= 1, seconds <= 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func epochMillis(_ value: JSONValue?) -> Date? {
        let ms: Double? = switch value {
        case let .int(n): Double(n)
        case let .double(n) where n.isFinite: n
        default: nil
        }
        guard let ms, ms >= 1_000, ms <= 253_402_300_799_000 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func date(_ value: JSONValue?) -> Date? {
        guard let text = value?.string else { return nil }
        let parsed = (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        guard let parsed, parsed.timeIntervalSince1970 > 0 else { return nil }
        return parsed
    }

    static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case let .int(n) where n >= 0: Double(n)
        case let .double(n) where n.isFinite && n >= 0: n
        default: nil
        }
    }

    static func percent(_ value: Double) -> Double? {
        guard value.isFinite, value >= 0, value <= Double(UInt32.max) else { return nil }
        return value
    }

    static func usedPercent(_ value: JSONValue?) -> Double? {
        number(value).flatMap(percent)
    }

    static func spend(used: JSONValue?, limit: JSONValue?) -> Double? {
        guard let used = number(used), let limit = number(limit), limit > 0 else { return nil }
        return percent(100 * used / limit)
    }

    static func antigravity(_ result: JSONValue) throws -> AccountInfo? {
        if let status = result["status"]?.string, status != "SUCCESS" { throw Failure.unavailable }
        if let cmdName = result["command"]?["name"]?.string, cmdName != "usage" { throw Failure.unavailable }
        guard let groups = result["command"]?["data"]?["groups"]?.array else { throw Failure.unavailable }
        var windows: [AccountInfo.UsageWindow] = []
        for group in groups {
            let rawGroup = group["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let groupName = rawGroup?.isEmpty == false ? rawGroup : nil
            let groupDescription = group["description"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = groupDescription?.isEmpty == false ? groupDescription : nil
            for bucket in group["buckets"]?.array ?? [] {
                guard bucket["disabled"]?.bool != true,
                      let remaining = number(bucket["remaining_fraction"]),
                      let used = percent(max(0, min(100, 100 - 100 * remaining))) else { continue }
                let minutes: Int? = switch bucket["window"]?.string {
                case "5h": 300
                case "weekly": 10080
                case "daily": 1440
                default: nil
                }
                let rawBucket = bucket["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
                let bucketName = rawBucket?.isEmpty == false ? rawBucket : nil
                windows.append(.init(
                    usedPercent: used,
                    windowMinutes: minutes,
                    resetsAt: date(bucket["reset_time"]),
                    scope: groupName ?? bucketName ?? bucket["id"]?.string,
                    subtitle: subtitle
                ))
            }
        }
        guard !windows.isEmpty else { throw Failure.unavailable }
        return AccountInfo(kind: "", usage: windows, layout: .poolMatrix, accent: .indigo)
    }

    static func grok(_ result: JSONValue) throws -> AccountInfo? {
        guard result["status"]?.string == "ok" else { throw Failure.unavailable }
        var windows: [AccountInfo.UsageWindow] = []
        if let used = usedPercent(result["usedPercent"]) {
            let period = result["period"]?.string?.lowercased()
            let minutes: Int? = switch period {
            case "5h", "five_hour": 300
            case "daily": 1440
            case "weekly": 10080
            default: nil
            }
            windows.append(.init(usedPercent: used, windowMinutes: minutes, resetsAt: date(result["resetsAt"]),
                                 kind: period == "monthly" ? .monthly : nil))
        }
        if let pay = result["payAsYouGo"], let used = spend(used: pay["usedCents"], limit: pay["limitCents"]) {
            windows.append(.init(usedPercent: used, kind: .spending))
        }
        return AccountInfo(kind: "", plan: result["plan"]?.string, usage: windows, layout: .burnPace, accent: .amber)
    }

    /// Claude get_usage returns 0–100 percentages, unlike streaming utilization.
    static func claude(_ result: JSONValue, oauthAccount: JSONValue? = nil, initAccount: JSONValue? = nil) throws -> AccountInfo? {
        guard let available = result["rate_limits_available"]?.bool else { throw Failure.unavailable }
        let rawPlan = result["subscription_type"]?.string ?? initAccount?["subscriptionType"]?.string
        let plan = normalizeClaudeOrgType(rawPlan) ?? normalizeClaudeOrgType(oauthAccount?["organizationType"]?.string)
        let identity = AccountIdentity.resolve(
            email: oauthAccount?["emailAddress"]?.string ?? initAccount?["email"]?.string,
            username: oauthAccount?["displayName"]?.string ?? oauthAccount?["fullName"]?.string,
            id: oauthAccount?["accountUuid"]?.string
        )
        var account = AccountInfo(
            kind: "",
            plan: plan,
            accountName: identity?.name,
            accountNameKind: identity?.kind,
            layout: .structuredStack,
            accent: .terracotta
        )
        guard available else { return account }
        guard let limits = result["rate_limits"], limits.object != nil else { throw Failure.unavailable }
        func append(_ window: JSONValue?, minutes: Int, scope: String? = nil) {
            guard let window, let used = usedPercent(window["utilization"]).map({ min(100, $0) }) else { return }
            account.usage.append(.init(usedPercent: used, windowMinutes: minutes, resetsAt: date(window["resets_at"]), scope: scope))
        }
        append(limits["five_hour"], minutes: 300)
        append(limits["seven_day"], minutes: 10080)
        for model in limits["model_scoped"]?.array ?? [] {
            guard let name = model["display_name"]?.string, !name.isEmpty else { continue }
            append(model, minutes: 10080, scope: name)
        }
        if let cap = limits["spend"], cap["enabled"]?.bool == true,
           let used = cap["used"], let limit = cap["limit"],
           let currency = used["currency"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !currency.isEmpty,
           currency == limit["currency"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           let exponent = used["exponent"]?.int, exponent == limit["exponent"]?.int,
           let amount = spend(used: used["amount_minor"], limit: limit["amount_minor"]).map({ min(100, $0) }) {
            account.usage.append(.init(usedPercent: amount, kind: .spending))
        } else if let extra = limits["extra_usage"], extra["is_enabled"]?.bool == true {
            let zeroCap = number(extra["monthly_limit"]) == 0
            if let amount = (spend(used: extra["used_credits"], limit: extra["monthly_limit"])
                             ?? usedPercent(extra["utilization"])
                             ?? (zeroCap ? 100.0 : nil)).map({ min(100, $0) }) {
                account.usage.append(.init(usedPercent: amount, kind: .spending))
            }
        }
        return account
    }

    private static func normalizeClaudeOrgType(_ raw: String?) -> String? {
        guard var clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !clean.isEmpty else { return nil }
        if clean.hasPrefix("claude_") { clean = String(clean.dropFirst("claude_".count)) }
        if clean.hasSuffix("_subscription") { clean = String(clean.dropLast("_subscription".count)) }
        switch clean {
        case "max_5x", "max5": return "max_5x"
        case "max_20x", "max20": return "max_20x"
        default: return clean
        }
    }
}
