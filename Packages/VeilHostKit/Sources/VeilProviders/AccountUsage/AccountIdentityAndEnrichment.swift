import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// Resolves a single non-secret display identity in strict priority: Email > Username > ID.
enum AccountIdentity {
    static func resolve(email: String?, username: String?, id: String?) -> (name: String, kind: AccountInfo.AccountNameKind)? {
        if let clean = trimmed(email) { return (clean, .email) }
        if let clean = trimmed(username) { return (clean, .username) }
        if let clean = trimmed(id) { return (clean, .id) }
        return nil
    }

    static func apply(to info: inout AccountInfo, email: String?, username: String?, id: String?) {
        guard let resolved = resolve(email: email, username: username, id: id) else { return }
        info.accountName = resolved.name
        info.accountNameKind = resolved.kind
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// Decodes non-secret claims from a JWT payload segment in memory without storing or logging the token.
enum JWTClaims {
    static func decodePayload(from token: String) -> JSONValue? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64), !data.isEmpty else { return nil }
        return try? JSONValue.parse(data)
    }
}

/// Enriches `agy usage --json` output with Google AI membership tier and account email
/// from the verified isolated `antigravity-oauth-token` file and `loadCodeAssist`.
enum AntigravityAccountUsage {
    private static let loadCodeAssistURL = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    private static let fallbackLoadCodeAssistURL = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!

    static func fetch(
        _ context: ProbeContext,
        cliFallback: ACPUsageCommand,
        httpFetch: UsageHTTPFetch = UsageHTTP.live
    ) async throws -> AccountInfo? {
        var account = try await ACPDriver.runUsageCommand(cliFallback, context: context)
            ?? AccountInfo(kind: "", layout: .poolMatrix, accent: .indigo)

        guard let homeURL = try? IsolatedStorage.verifiedHome(in: context.environment) else {
            return account
        }
        let isolated = context.environment["VEIL_AGENT_INSTANCE"] != nil
        guard let tokenJSON = try? readOAuthJSON(environment: context.environment, homeURL: homeURL, isolated: isolated) else {
            return account
        }

        let email = tokenJSON["id_token_email"]?.string
        AccountIdentity.apply(to: &account, email: email, username: nil, id: nil)

        if let accessToken = tokenJSON["token"]?["access_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accessToken.isEmpty,
           let tier = await fetchMembershipTier(accessToken: accessToken, httpFetch: httpFetch) {
            account.plan = tier
        }
        account.layout = .poolMatrix
        account.accent = .indigo
        return account
    }

    private static func readOAuthJSON(environment: [String: String], homeURL: URL, isolated: Bool) throws -> JSONValue? {
        let geminiDir: URL
        if let override = environment["ANTIGRAVITY_GEMINI_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            geminiDir = try IsolatedStorage.resolvePath(override, inside: homeURL, isolated: isolated)
        } else {
            geminiDir = homeURL.appendingPathComponent(".gemini", isDirectory: true)
        }
        let tokenURL = geminiDir
            .appendingPathComponent("antigravity-cli", isDirectory: true)
            .appendingPathComponent("antigravity-oauth-token")
        try IsolatedStorage.verifyAncestors(tokenURL, inside: homeURL, isolated: isolated)
        guard let data = try IsolatedStorage.readRegularFile(tokenURL), !data.isEmpty else { return nil }
        return try? JSONValue.parse(data)
    }

    static func parseTier(from response: JSONValue) -> String? {
        for candidate in [
            response["paidTier"]?["name"]?.string,
            response["paidTier"]?["id"]?.string,
            response["currentTier"]?["name"]?.string,
            response["currentTier"]?["id"]?.string,
        ] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static func fetchMembershipTier(accessToken: String, httpFetch: UsageHTTPFetch) async -> String? {
        let body = (try? JSONValue.object([
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ],
        ]).serialized()) ?? Data("{}".utf8)

        for url in [loadCodeAssistURL, fallbackLoadCodeAssistURL] {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 8
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("antigravity/1.5.27 darwin/arm64", forHTTPHeaderField: "User-Agent")
            request.httpBody = body
            guard let (status, data) = try? await httpFetch(request), status == 200,
                  let json = try? JSONValue.parse(data),
                  let tier = parseTier(from: json) else {
                continue
            }
            return tier
        }
        return nil
    }
}
