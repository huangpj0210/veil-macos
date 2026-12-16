import CryptoKit
import Foundation
import os
import SQLite3
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite struct AccountUsageTests {
    @Test func subscriptionQueriesAreIndependentOfTokenReporting() {
        #expect(CodexDriver.capabilities.accountUsage)
        #expect(ClaudeDriver.capabilities.accountUsage)
        #expect(ACPProfile.antigravity.capabilities.accountUsage)
        #expect(ACPProfile.grok.capabilities.accountUsage)
        #expect(ACPProfile.grok.capabilities.usageReporting)
        #expect(ACPProfile.kimi.capabilities.accountUsage)
        #expect(!ACPProfile.kimi.capabilities.usageReporting)
        #expect(ACPProfile.kiro.capabilities.accountUsage)
        #expect(!ACPProfile.kiro.capabilities.usageReporting)
        #expect(ACPProfile.devin.capabilities.accountUsage)
        #expect(!ACPProfile.devin.capabilities.usageReporting)
        #expect(ZCodeDriver.capabilities.accountUsage)
        #expect(!PiDriver.capabilities.accountUsage)
    }

    @Test func accountIdentityFollowsStrictEmailUsernameIDPriority() {
        let byEmail = AccountIdentity.resolve(email: " a@example.com ", username: "user", id: "id-1")
        #expect(byEmail?.name == "a@example.com")
        #expect(byEmail?.kind == .email)

        let byUser = AccountIdentity.resolve(email: "  ", username: " 示例用户 ", id: "id-1")
        #expect(byUser?.name == "示例用户")
        #expect(byUser?.kind == .username)

        let byID = AccountIdentity.resolve(email: nil, username: "", id: " usr_99 ")
        #expect(byID?.name == "usr_99")
        #expect(byID?.kind == .id)

        #expect(AccountIdentity.resolve(email: nil, username: nil, id: " ") == nil)
    }

    @Test func codexKeepsEachPoolOnceAndExtractsResetCreditsAndIdentity() throws {
        let read: JSONValue = [
            "account": ["type": "chatgpt", "planType": "plus", "email": "owner@example.com", "workspaceName": "示例团队"],
            "userId": "user-123",
        ]
        let base: JSONValue = ["limitId": "codex", "primary": ["windowDurationMins": 300, "usedPercent": 86],
                               "secondary": ["windowDurationMins": 10080, "usedPercent": 44, "resetsAt": 0],
                               "credits": ["hasCredits": true, "unlimited": false, "balance": "12.350"]]
        let limits: JSONValue = [
            "rateLimits": base, "accountId": "acct-omit",
            "rateLimitResetCredits": [
                "availableCount": 2,
                "credits": [
                    ["title": "Full reset (Weekly + 5 hr)", "status": "available", "expiresAt": 1_797_116_338],
                    ["title": "Used reset", "status": "used", "expiresAt": 1_790_000_000],
                    ["title": "Full reset (Weekly + 5 hr)", "status": "available", "expiresAt": 1_798_267_358],
                ],
            ],
            "rateLimitsByLimitId": [
                "codex": base,
                "other": ["limitName": "Other model", "primary": ["usedPercent": 0, "resetsAt": .int(.max)],
                          "individualLimit": ["limit": "unlimited", "remainingPercent": 100]],
                "third": ["individualLimit": ["limit": "20", "remainingPercent": 35, "resetsAt": 1_800_000_000]],
            ],
        ]
        let value = try #require(CodexMapping.account(read, limits: limits))
        #expect(value.credits == .init(amount: "12.350", unlimited: false, hasCredits: true))
        #expect(value.accountName == "owner@example.com")
        #expect(value.accountNameKind == .email)
        #expect(value.workspaceName == "示例团队")
        #expect(value.layout == .cadenceArcs)
        #expect(value.accent == .emerald)
        #expect(value.resetCredits?.availableCount == 2)
        #expect(value.resetCredits?.items.count == 2)
        #expect(value.resetCredits?.items.first?.title == "Full reset (Weekly + 5 hr)")
        #expect(value.resetCredits?.items.first?.expiresAt == Date(timeIntervalSince1970: 1_797_116_338))
        #expect(value.usage == [.init(usedPercent: 86, windowMinutes: 300), .init(usedPercent: 44, windowMinutes: 10080),
                                .init(usedPercent: 0, windowMinutes: 300, scope: "Other model"),
                                .init(usedPercent: 65, resetsAt: Date(timeIntervalSince1970: 1_800_000_000), scope: "third", kind: .spending)])
        let redacted = value.redactedForStorage()
        #expect(redacted.accountName == nil)
        #expect(redacted.workspaceName == nil)
        #expect(redacted.resetCredits == nil)
        let encodedRedacted = String(decoding: try JSONEncoder().encode(redacted), as: UTF8.self)
        #expect(!encodedRedacted.contains("owner@example.com"))
        #expect(!encodedRedacted.contains("acct-omit"))
        #expect(CodexMapping.account(read, limits: ["rateLimitResetCredits": ["availableCount": 1]])?.credits == nil)
        let unavailable: JSONValue = ["rateLimits": ["credits": ["hasCredits": true, "unlimited": true, "balance": "not a number"]]]
        #expect(CodexMapping.account(read, limits: unavailable)?.credits == .init(amount: nil, unlimited: true, hasCredits: true))
    }

    @Test func antigravityConvertsRemainingFractionsAndEnrichesTierAndEmail() async throws {
        let json: JSONValue = ["command": ["name": "usage", "data": ["groups": [
            ["name": "Gemini", "description": "Gemini 4 Neon, Carbon", "buckets": [
                ["window": "5h", "remaining_fraction": 1, "reset_time": "1970-01-01T00:00:00Z"],
                ["window": "weekly", "remaining_fraction": .double(0.434), "reset_time": "2026-12-14T18:30:00.123Z"],
                ["window": "weekly"], ["remaining_fraction": -1], ["remaining_fraction": 0, "disabled": true],
            ]],
            ["name": "Other", "buckets": [["window": "5h", "remaining_fraction": 0]]],
        ]]]]
        let mapped = try #require(try UsageMapping.antigravity(json))
        let usage = mapped.usage
        #expect(mapped.layout == .poolMatrix)
        #expect(mapped.accent == .indigo)
        #expect(usage.map(\.usedPercent) == [0, 56.6, 100])
        #expect(usage.map(\.scope) == ["Gemini", "Gemini", "Other"])
        #expect(usage.first?.subtitle == "Gemini 4 Neon, Carbon")
        #expect(usage.map(\.windowMinutes) == [300, 10080, 300])
        #expect(usage[0].resetsAt == nil)
        #expect(usage[1].resetsAt != nil)
        #expect(throws: UsageMapping.Failure.self) { try UsageMapping.antigravity(["status": "ERROR"]) }

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = InstanceID.make()
        let home = root.appendingPathComponent("agents/\(id.rawValue)/home", isDirectory: true)
        let geminiDir = home.appendingPathComponent(".gemini", isDirectory: true)
        let cliDir = geminiDir.appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)
        let agyBin = root.appendingPathComponent("agy")
        let script = "#!/bin/sh\necho '\(String(decoding: try json.serialized(), as: UTF8.self))'\n"
        try Data(script.utf8).write(to: agyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agyBin.path)
        let oauthJSON: JSONValue = [
            "token": ["access_token": "agy-secret-token"],
            "id_token_email": "tester@example.com",
        ]
        try oauthJSON.serialized().write(to: cliDir.appendingPathComponent("antigravity-oauth-token"))
        let context = ProbeContext(
            instanceID: id,
            environment: [
                "HOME": home.path,
                "ANTIGRAVITY_GEMINI_DIR": geminiDir.path,
                "VEIL_AGENT_INSTANCE": id.rawValue,
            ],
            executablePath: agyBin.path
        )
        let enriched = try #require(try await AntigravityAccountUsage.fetch(
            context,
            cliFallback: .init(arguments: ["usage", "--json"], map: UsageMapping.antigravity)
        ) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer agy-secret-token")
            let body: JSONValue = [
                "currentTier": ["id": "free-tier", "name": "Antigravity"],
                "paidTier": ["id": "g1-ultra-tier", "name": "Google AI Ultra"],
            ]
            return (200, try body.serialized())
        })
        #expect(enriched.plan == "Google AI Ultra")
        #expect(enriched.accountName == "tester@example.com")
        #expect(enriched.accountNameKind == .email)
        #expect(enriched.layout == .poolMatrix)
        #expect(enriched.usage.count == 3)
    }

    @Test func claudeReadsPlanWindowsOAuthFallbackAndOnlyOneEnabledSpendCap() throws {
        let response: JSONValue = [
            "subscription_type": "pro", "rate_limits_available": true,
            "session": ["total_cost_usd": 42],
            "rate_limits": [
                "five_hour": ["utilization": 25, "resets_at": "2026-12-09T14:00:00Z"],
                "seven_day": ["utilization": 0],
                "model_scoped": [["display_name": "Sonnet", "utilization": 95], ["display_name": "Opus", "utilization": .null]],
                "spend": ["enabled": true, "used": ["amount_minor": 200, "currency": "USD", "exponent": 2],
                          "limit": ["amount_minor": 1000, "currency": "USD", "exponent": 2]],
                "extra_usage": ["is_enabled": true, "used_credits": 4, "monthly_limit": 10],
            ],
        ]
        let oauth: JSONValue = [
            "emailAddress": "member@example.com",
            "displayName": "Ly",
            "accountUuid": "acc-990c",
            "organizationType": "claude_pro",
        ]
        let account = try #require(try UsageMapping.claude(response, oauthAccount: oauth))
        #expect(account.plan == "pro")
        #expect(account.accountName == "member@example.com")
        #expect(account.accountNameKind == .email)
        #expect(account.layout == .structuredStack)
        #expect(account.accent == .terracotta)
        #expect(account.usage.map(\.usedPercent) == [25, 0, 95, 20])
        #expect(account.usage[0].resetsAt != nil)
        #expect(account.usage[2].scope == "Sonnet")
        #expect(account.usage.last?.kind == .spending)
        #expect(account.credits == nil)
        let noLimits = try UsageMapping.claude(["rate_limits_available": false, "rate_limits": .null], oauthAccount: ["organizationType": "claude_pro", "displayName": "Ly"])
        #expect(noLimits?.usage.isEmpty == true)
        #expect(noLimits?.plan == "pro")
        #expect(noLimits?.accountName == "Ly")
        #expect(noLimits?.accountNameKind == .username)
        #expect(throws: UsageMapping.Failure.self) { try UsageMapping.claude(["rate_limits_available": true, "rate_limits": .null]) }
    }

    @Test func grokDoesNotTreatPayAsYouGoAsPrepaidCredits() throws {
        let account = try #require(try UsageMapping.grok(["status": "ok", "period": "monthly", "plan": "Team",
            "usedPercent": .double(99.96), "resetsAt": "2026-12-19T14:30:00Z",
            "payAsYouGo": ["mode": "limit", "usedCents": 750, "limitCents": 1000]]))
        #expect(account.usage.map(\.kind) == [.monthly, .spending])
        #expect(account.usage.map(\.usedPercent) == [99.96, 75])
        #expect(account.usage[0].resetsAt != nil)
        #expect(account.credits == nil)
        #expect(throws: UsageMapping.Failure.self) { try UsageMapping.grok(["status": "error"]) }
    }

    @Test func grokBillingMapsUnifiedWeeklyPeriodAndAdditionalCap() throws {
        let live: JSONValue = [
            "config": [
                "currentPeriod": [
                    "type": "USAGE_PERIOD_TYPE_WEEKLY",
                    "start": "2026-12-05T07:10:24.447+00:00",
                    "end": "2026-12-12T07:10:24.447+00:00",
                ],
                "creditUsagePercent": .double(70.0),
                "isUnifiedBillingUser": true,
                "prepaidBalance": ["val": 0],
                "additionalUsageLimit": [
                    "state": "STATE_ACTIVE",
                    "spent": ["val": 25],
                    "limit": ["val": 100],
                    "resetsAt": "2027-01-01T00:00:00+00:00",
                ],
                "subscriptionTier": "SuperGrok",
            ],
        ]
        let account = try #require(try UsageMapping.grokBilling(live))
        #expect(account.plan == "SuperGrok")
        #expect(account.credits == nil)
        #expect(account.usage.count == 2)
        #expect(account.usage[0].usedPercent == 70)
        #expect(account.usage[0].windowMinutes == 10080)
        #expect(account.usage[0].resetsAt != nil)
        #expect(account.usage[1].usedPercent == 25)
        #expect(account.usage[1].kind == .spending)
        #expect(throws: UsageMapping.Failure.self) { try UsageMapping.grokBilling(["status": "error"]) }
    }

    @Test func grokLocalUsageReadsOIDCAuthAndFallsBackWhenMissing() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = InstanceID.make()
        let home = root.appendingPathComponent("agents/\(id.rawValue)/home", isDirectory: true)
        let grokDir = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokDir, withIntermediateDirectories: true)
        let authURL = grokDir.appendingPathComponent("auth.json")
        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let jwtPayload = base64URL(try JSONValue.object(["sub": "u-123", "tier": 1]).serialized())
        let jwtToken = "eyJhbGciOiJSUzI1NiJ9.\(jwtPayload).sig"
        let auth: JSONValue = [
            "https://auth.x.ai::user-secret": [
                "key": .string(jwtToken),
                "auth_mode": "oidc",
                "email": "tester@example.com",
                "first_name": "Test User",
                "user_id": "u-123",
                "expires_at": .string(future),
            ],
        ]
        try auth.serialized().write(to: authURL)

        let context = ProbeContext(
            instanceID: id,
            environment: [
                "HOME": home.path,
                "GROK_HOME": grokDir.path,
                "GROK_AUTH_PATH": authURL.path,
                "VEIL_AGENT_INSTANCE": id.rawValue,
            ]
        )
        let account = try #require(try await GrokAccountUsage.fetch(context) { request in
            #expect(request.url?.absoluteString == "https://cli-chat-proxy.grok.com/v1/billing?format=credits")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(jwtToken)")
            let body: JSONValue = ["config": ["creditUsagePercent": 15, "currentPeriod": ["type": "USAGE_PERIOD_TYPE_DAILY"]]]
            return (200, try body.serialized())
        })
        #expect(account.plan == "supergrok")
        #expect(account.accountName == "tester@example.com")
        #expect(account.accountNameKind == .email)
        #expect(account.layout == .burnPace)
        #expect(account.accent == .amber)
        #expect(account.usage.first?.usedPercent == 15)
        #expect(account.usage.first?.windowMinutes == 1440)

        try FileManager.default.removeItem(at: authURL)
        await #expect(throws: ProviderFailure.self) {
            _ = try await GrokAccountUsage.fetch(context, cliFallback: nil) { _ in
                Issue.record("Should not query billing without OIDC auth")
                return (500, Data())
            }
        }
    }

    @Test func kimiMapsRatiosAndBoosterWalletAndRefreshesExpiredTokens() async throws {
        let payload: JSONValue = [
            "usages": [
                "limit_5h": ["used_ratio": .double(0.25), "reset_time": "2026-12-10T10:00:00Z"],
                "limit_7d": ["used_ratio": "0.5", "reset_time": "2026-12-17T00:00:00Z"],
                "limit_month_total": ["used_ratio": .double(0.125)],
                "limit_month_code": ["used_ratio": .double(0.1)],
            ],
            "boosterWallet": [
                "balance": ["type": "BOOSTER", "amount": 500_000_000, "amountLeft": 125_000_000],
                "monthlyChargeLimitEnabled": true,
                "monthlyChargeLimit": ["priceInCents": 1000, "currency": "USD"],
                "monthlyUsed": ["priceInCents": 250, "currency": "USD"],
            ],
        ]
        let mapped = try #require(try UsageMapping.kimi(payload))
        #expect(mapped.usage.count == 4)
        #expect(mapped.usage[0].usedPercent == 25)
        #expect(mapped.usage[0].windowMinutes == 300)
        #expect(mapped.usage[1].usedPercent == 50)
        #expect(mapped.usage[1].windowMinutes == 10080)
        #expect(mapped.usage[2].kind == .monthly)
        #expect(mapped.usage[2].usedPercent == 12.5)
        #expect(mapped.usage[3].kind == .spending)
        #expect(mapped.usage[3].usedPercent == 25)
        #expect(mapped.credits == .init(amount: "1.25", unlimited: false, hasCredits: true))
        #expect(throws: UsageMapping.Failure.self) { try UsageMapping.kimi(["ok": true]) }

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = InstanceID.make()
        let home = root.appendingPathComponent("agents/\(id.rawValue)/home", isDirectory: true)
        let kimiHome = home.appendingPathComponent(".kimi-code", isDirectory: true)
        let credsDir = kimiHome.appendingPathComponent("credentials", isDirectory: true)
        try FileManager.default.createDirectory(at: credsDir, withIntermediateDirectories: true)
        try """
        [providers."managed:kimi-code"]
        base_url = "https://api.kimi.ai/coding/v1"

        [providers."managed:kimi-code".oauth]
        storage = "file"
        key = "oauth/kimi-code"
        """.write(to: kimiHome.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try Data("dev-123".utf8).write(to: kimiHome.appendingPathComponent("device_id"))
        let credURL = credsDir.appendingPathComponent("kimi-code.json")
        let expired: JSONValue = [
            "access_token": "old-token",
            "refresh_token": "old-refresh",
            "expires_at": 100,
            "scope": "kimi-code",
            "token_type": "Bearer",
            "expires_in": 3600,
        ]
        try expired.serialized().write(to: credURL)

        let context = ProbeContext(
            instanceID: id,
            environment: [
                "HOME": home.path,
                "KIMI_CODE_HOME": kimiHome.path,
                "VEIL_AGENT_INSTANCE": id.rawValue,
            ]
        )
        let account = try #require(try await KimiAccountUsage.fetch(context) { request in
            if request.url?.absoluteString == "https://auth.kimi.com/api/oauth/token" {
                #expect(request.httpMethod == "POST")
                let body: JSONValue = [
                    "access_token": "new-token",
                    "refresh_token": "new-refresh",
                    "expires_in": 7200,
                    "token_type": "Bearer",
                ]
                return (200, try body.serialized())
            }
            if request.url?.absoluteString == "https://api.kimi.ai/coding/v1/me" {
                let profile: JSONValue = [
                    "user_id": "demo-user-123",
                    "nickname": "示例用户",
                    "user_level_name": "Allegretto",
                ]
                return (200, try profile.serialized())
            }
            #expect(request.url?.absoluteString == "https://api.kimi.ai/coding/v1/usages")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer new-token")
            #expect(request.value(forHTTPHeaderField: "X-Msh-Device-Id") == "dev-123")
            let body: JSONValue = [
                "usages": ["limit_5h": ["used_ratio": .double(0.4)]],
                "booster_wallet": [
                    "balance": ["type": "BOOSTER", "amount": 500_000_000, "amountLeft": 250_000_000],
                ],
            ]
            return (200, try body.serialized())
        })
        #expect(account.plan == "Allegretto")
        #expect(account.accountName == "示例用户")
        #expect(account.accountNameKind == .username)
        #expect(account.layout == .horizonTracks)
        #expect(account.accent == .cyan)
        #expect(account.credits == .init(amount: "2.50", unlimited: false, hasCredits: true))
        #expect(account.usage.first?.usedPercent == 40)
        let persisted = try JSONValue.parse(Data(contentsOf: credURL))
        #expect(persisted["access_token"]?.string == "new-token")
        #expect(persisted["refresh_token"]?.string == "new-refresh")
    }

    @Test func kiroMapsLiveUsageResponseAndReadsSQLiteReadOnly() async throws {
        let live: JSONValue = [
            "nextDateReset": .double(1.7987616E9),
            "overageConfiguration": ["overageStatus": "DISABLED"],
            "subscriptionInfo": [
                "subscriptionTitle": "KIRO FREE",
                "type": "Q_DEVELOPER_STANDALONE_FREE",
            ],
            "usageBreakdownList": [[
                "bonuses": [[
                    "currentUsage": .double(881.43),
                    "displayName": "kiroween-2026",
                    "expiresAt": .double(1.7987904E9),
                    "status": "ACTIVE",
                    "usageLimit": .double(4000.0),
                ]],
                "currentUsage": 0,
                "currentUsageWithPrecision": .double(0.0),
                "displayName": "Credit",
                "freeTrialInfo": [
                    "currentUsage": 110,
                    "currentUsageWithPrecision": .double(110.65),
                    "freeTrialExpiry": .double(1.776872939463E9),
                    "freeTrialStatus": "EXPIRED",
                    "usageLimit": 500,
                    "usageLimitWithPrecision": .double(500.0),
                ],
                "nextDateReset": .double(1.7987616E9),
                "usageLimit": 50,
                "usageLimitWithPrecision": .double(50.0),
            ]],
            "userInfo": ["email": "tester@example.com", "userId": "omit-user-id"],
        ]
        let mapped = try #require(try UsageMapping.kiro(live))
        #expect(mapped.plan == "free")
        #expect(mapped.accountName == "tester@example.com")
        #expect(mapped.accountNameKind == .email)
        #expect(mapped.layout == .creditVault)
        #expect(mapped.accent == .violet)
        #expect(mapped.usage.count == 2)
        #expect(mapped.usage[0].kind == .monthly)
        #expect(mapped.usage[0].usedPercent == 0)
        #expect(mapped.usage[0].remainingAmount == "50")
        #expect(mapped.usage[0].limitAmount == "50")
        #expect(mapped.usage[0].resetsAt == Date(timeIntervalSince1970: 1_798_761_600))
        #expect(mapped.usage[1].scope == "kiroween-2026")
        #expect(mapped.usage[1].isBonus == true)
        #expect(mapped.usage[1].remainingAmount == "3118.57")
        #expect(abs(mapped.usage[1].usedPercent - (881.43 / 4000.0 * 100.0)) < 0.001)
        #expect(mapped.credits == .init(amount: "3168.57", unlimited: false, hasCredits: true))
        #expect(!String(decoding: try JSONEncoder().encode(mapped.redactedForStorage()), as: UTF8.self).contains("omit"))

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = InstanceID.make()
        let home = root.appendingPathComponent("agents/\(id.rawValue)/home", isDirectory: true)
        let dbDir = home.appendingPathComponent("Library/Application Support/kiro-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbURL = dbDir.appendingPathComponent("data.sqlite3")
        try writeKiroSQLite(
            at: dbURL,
            token: [
                "access_token": "kiro-secret",
                "expires_at": .string(ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))),
                "profile_arn": "arn:aws:codewhisperer:eu-central-1:123456789012:profile/ABC",
            ],
            profileARN: "arn:aws:codewhisperer:eu-central-1:123456789012:profile/ABC"
        )
        let context = ProbeContext(
            instanceID: id,
            environment: ["HOME": home.path, "VEIL_AGENT_INSTANCE": id.rawValue]
        )
        let fetched = try #require(try await KiroAccountUsage.fetch(context) { request in
            #expect(request.url?.absoluteString == "https://q.eu-central-1.amazonaws.com/")
            #expect(request.value(forHTTPHeaderField: "x-amz-target") == "AmazonCodeWhispererService.GetUsageLimits")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer kiro-secret")
            return (200, try live.serialized())
        })
        #expect(fetched.plan == "free")
    }

    @Test func zcodeDecryptsEncV2EnvCredentialsAndMapsQuotaAndBooster() async throws {
        let quotaPayload: JSONValue = [
            "code": 200,
            "data": [
                "limits": [
                    ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 12],
                    ["type": "TOKENS_LIMIT", "unit": 6, "number": 1, "percentage": 34, "nextResetTime": 1_797_237_661_952],
                    ["type": "TIME_LIMIT", "unit": 5, "number": 1, "usage": 4000, "currentValue": 44, "remaining": 3956, "percentage": 1, "nextResetTime": 1_798_422_870_983,
                     "usageDetails": [["modelCode": "search-prime", "usage": 44], ["modelCode": "web-reader", "usage": 0]]],
                ],
                "level": "max",
            ],
            "success": true,
        ]
        let boosterPayload: JSONValue = [
            "code": 200,
            "data": [
                "remainingPercent": 80,
                "totalBalance": .double(12.5),
                "nearestExpireTime": "2026-12-31T23:59:59Z",
            ],
        ]
        let userInfoPayload: JSONValue = [
            "displayName": "Test User",
            "rawProfile": ["email": "12****34@example.com", "user_id": "123456"],
        ]
        let mapped = try #require(try UsageMapping.zcode(quotaPayload, booster: boosterPayload, userInfo: userInfoPayload, family: "bigmodel"))
        #expect(mapped.kind == "bigmodel")
        #expect(mapped.plan == "max")
        #expect(mapped.accountName == "12****34@example.com")
        #expect(mapped.accountNameKind == .email)
        #expect(mapped.layout == .tieredRail)
        #expect(mapped.accent == .cobalt)
        #expect(mapped.usage.count == 4)
        #expect(mapped.usage[0].windowMinutes == 300)
        #expect(mapped.usage[0].usedPercent == 12)
        #expect(mapped.usage[1].windowMinutes == 10080)
        #expect(mapped.usage[1].resetsAt == Date(timeIntervalSince1970: 1_797_237_661.952))
        #expect(mapped.usage[2].kind == .monthly)
        #expect(mapped.usage[2].scope == "MCP")
        #expect(mapped.usage[2].remainingAmount == "3956")
        #expect(mapped.usage[2].limitAmount == "4000")
        #expect(mapped.usage[2].details == [.init(label: "search-prime", value: "44"), .init(label: "web-reader", value: "0")])
        #expect(mapped.usage[3].scope == "Booster")
        #expect(mapped.usage[3].isBonus == true)
        #expect(mapped.usage[3].usedPercent == 20)
        #expect(mapped.credits == .init(amount: "12.5", unlimited: false, hasCredits: true))

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = InstanceID.make()
        let instanceRoot = root.appendingPathComponent("agents/\(id.rawValue)", isDirectory: true)
        let home = instanceRoot.appendingPathComponent("home", isDirectory: true)
        let config = instanceRoot.appendingPathComponent("config", isDirectory: true)
        let v2Dir = home.appendingPathComponent(".zcode/v2", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)

        let secret = Data(repeating: 0x41, count: 44)
        let keyURL = config.appendingPathComponent("zcode-store.key")
        try secret.write(to: keyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        try Data("zai".utf8).write(to: config.appendingPathComponent("zcode-login-target"))

        let (key, keyID) = ZCodeAccountUsage.deriveKeyMaterial(from: secret)
        func enc(_ text: String) throws -> String {
            let sealed = try AES.GCM.seal(Data(text.utf8), using: key)
            let body = [base64URL(Data(sealed.nonce)), base64URL(sealed.tag), base64URL(sealed.ciphertext)].joined(separator: ".")
            return "enc:v2:env:\(keyID):\(body)"
        }
        let tokenEnc = try enc("zai-raw-token")
        let userEnc = try enc(String(decoding: try userInfoPayload.serialized(), as: UTF8.self))
        let credsJSON: JSONValue = [
            "oauth:zai:access_token": .string(tokenEnc),
            "oauth:zai:user_info": .string(userEnc),
        ]
        try credsJSON.serialized().write(to: v2Dir.appendingPathComponent("credentials.json"))

        #expect(throws: ProviderFailure.self) {
            _ = try ZCodeAccountUsage.decrypt(tokenEnc.replacingOccurrences(of: keyID, with: "000000000000000000000000"), key: key, keyID: keyID)
        }

        let env = [
            "HOME": home.path,
            "XDG_CONFIG_HOME": config.path,
            "ZCODE_DATA_BASE_DIR": home.path,
            "ZCODE_STORAGE_DIR": home.appendingPathComponent(".zcode").path,
            "ZCODE_CREDENTIALS_FILE": "",
            "ZCODE_PERSONAL_PROVIDER_CONFIG_FILE": v2Dir.appendingPathComponent("provider_config.json").path,
            "VEIL_AGENT_INSTANCE": id.rawValue,
        ]
        let context = ProbeContext(instanceID: id, environment: env)
        let fetched = try #require(try await ZCodeAccountUsage.fetch(context) { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "zai-raw-token")
            if request.url?.absoluteString == "https://api.z.ai/api/monitor/usage/quota/limit" {
                return (200, try quotaPayload.serialized())
            }
            return (200, try boosterPayload.serialized())
        })
        #expect(fetched.kind == "zai")
        #expect(fetched.plan == "max")
        #expect(fetched.accountName == "12****34@example.com")
        #expect(fetched.accountNameKind == .email)

        let mcpAndRemainingPayload: JSONValue = [
            "success": true,
            "data": [
                "level": "pro",
                "limits": [
                    ["type": "TOKENS_LIMIT", "number": 5, "currentValue": 25, "remaining": 75],
                    ["type": "MCP_LIMIT", "unit": 5, "number": 1, "currentValue": 10, "usage": 100, "remaining": 90],
                ],
            ],
        ]
        let mappedFallback = try #require(try UsageMapping.zcode(mcpAndRemainingPayload, family: "bigmodel"))
        #expect(mappedFallback.usage.count == 2)
        #expect(mappedFallback.usage[0].windowMinutes == 300)
        #expect(mappedFallback.usage[0].usedPercent == 25)
        #expect(mappedFallback.usage[1].scope == "MCP")
        #expect(mappedFallback.usage[1].usedPercent == 10)
        #expect(mappedFallback.usage[1].remainingAmount == "90")
    }

    @Test func liveIsolatedAccountUsageSmoke() async throws {
        guard ProcessInfo.processInfo.environment["VEIL_USAGE_LIVE"] == "1" else { return }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let agentsDir = appSupport.appendingPathComponent("Veil/agents", isDirectory: true)
        let targets: [(driver: any ProviderDriver, instanceID: String)] = [
            (ACPDriver(.grok), "pin_01m9debweme9wvej63x8pxys6c"),
            (ACPDriver(.kimi), "pin_01m9debweme9xbzx8ejw1239mq"),
            (ACPDriver(.kiro), "pin_01m9debweme9xv4d2q2p2cvz4q"),
            (ZCodeDriver(), "pin_01m9debwenecv87djfhrddta1j"),
            (ACPDriver(.antigravity), "pin_01m9debweme9var6kcdvw02mgv"),
            (CodexDriver(), "pin_01m9debweme9wb9p03fpe2b9xr"),
        ]
        let realHome = NSHomeDirectory()
        let pathEntries = [
            "\(realHome)/.local/bin",
            "\(realHome)/.kimi-code/bin",
            "\(realHome)/.hermes/node/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
        ]
        let basePath = pathEntries.joined(separator: ":")

        for (driver, rawID) in targets {
            let id = InstanceID(rawID)
            let instanceRoot = agentsDir.appendingPathComponent(rawID, isDirectory: true)
            let home = instanceRoot.appendingPathComponent("home", isDirectory: true)
            let config = instanceRoot.appendingPathComponent("config", isDirectory: true)
            let cache = instanceRoot.appendingPathComponent("cache", isDirectory: true)
            let runtime = instanceRoot.appendingPathComponent("runtime", isDirectory: true)
            let share = instanceRoot.appendingPathComponent("data", isDirectory: true)
            var env: [String: String] = [
                "PATH": basePath,
                "HOME": home.path,
                "XDG_CONFIG_HOME": config.path,
                "XDG_DATA_HOME": share.path,
                "XDG_STATE_HOME": share.appendingPathComponent("state").path,
                "XDG_CACHE_HOME": cache.path,
                "XDG_RUNTIME_DIR": runtime.path,
                "TMPDIR": runtime.path + "/",
                "VEIL_AGENT_INSTANCE": rawID,
            ]
            if let isolation = driver.descriptor.isolation {
                for (k, sub) in isolation.homePathVariables {
                    env[k] = sub.isEmpty ? home.path : home.appendingPathComponent(sub).path
                }
                for (k, sub) in isolation.cachePathVariables {
                    env[k] = cache.appendingPathComponent(sub).path
                }
                for (k, v) in isolation.staticVariables {
                    env[k] = v
                }
            }
            let execPath: String? = if driver.kind == "zcode" {
                "/Applications/ZCode.app"
            } else if let exe = driver.descriptor.executable {
                pathEntries
                    .map { ($0 as NSString).appendingPathComponent(exe) }
                    .first { FileManager.default.isExecutableFile(atPath: $0) }
            } else {
                nil
            }
            let context = ProbeContext(instanceID: id, environment: env, executablePath: execPath)
            let account = try #require(try await driver.accountUsage(context), "Expected AccountInfo for \(driver.kind)")
            #expect(!account.usage.isEmpty || account.credits != nil, "Expected non-empty quota for \(driver.kind)")
            let summary = account.usage.map { w in
                "used=\(w.usedPercent)%,mins=\(w.windowMinutes.map(String.init) ?? "nil"),kind=\(w.kind?.rawValue ?? "regular"),scope=\(w.scope ?? "-")"
            }.joined(separator: "; ")
            print("LIVE \(driver.kind): kind=\(account.kind) plan=\(account.plan ?? "-") identity=\(account.accountName ?? "-")(\(account.accountNameKind?.rawValue ?? "-")) resets=\(account.resetCredits?.availableCount ?? 0) layout=\(account.layout?.rawValue ?? "-") windows=[\(summary)] credits=\(account.credits?.amount ?? "-")")

            if driver.kind == "kimi" {
                let credURL = home.appendingPathComponent(".kimi-code/credentials/kimi-code.json")
                let attrs = try FileManager.default.attributesOfItem(atPath: credURL.path)
                #expect((attrs[.posixPermissions] as? Int ?? 0) & 0o077 == 0)
                let second = try #require(try await driver.accountUsage(context))
                #expect(!second.usage.isEmpty)
            }
        }
    }

    @Test func kimiRejectsUntrustedBaseAndOAuthHosts() throws {
        let kimiHome = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: kimiHome) }

        #expect(throws: UsageMapping.Failure.unavailable) {
            try KimiAccountUsage.resolveBaseURL(
                environment: ["KIMI_CODE_BASE_URL": "https://evil.example/coding"],
                config: .init(),
                kimiHome: kimiHome
            )
        }
        #expect(throws: UsageMapping.Failure.unavailable) {
            try KimiAccountUsage.resolveBaseURL(
                environment: ["KIMI_CODE_BASE_URL": "http://api.kimi.com/coding"],
                config: .init(),
                kimiHome: kimiHome
            )
        }
        let officialBase = try KimiAccountUsage.resolveBaseURL(
            environment: ["KIMI_CODE_BASE_URL": "https://api.kimi.ai/coding/"],
            config: .init(),
            kimiHome: kimiHome
        )
        #expect(officialBase.absoluteString == "https://api.kimi.ai/coding")

        #expect(throws: UsageMapping.Failure.unavailable) {
            try KimiAccountUsage.resolveOAuthHost(
                environment: ["KIMI_CODE_OAUTH_HOST": "https://evil.auth.example"],
                config: .init()
            )
        }
        let officialOAuth = try KimiAccountUsage.resolveOAuthHost(
            environment: ["KIMI_CODE_OAUTH_HOST": "https://auth.kimi.com/"],
            config: .init()
        )
        #expect(officialOAuth.absoluteString == "https://auth.kimi.com")
    }

    private func makeTempRoot() throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("veil-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func writeKiroSQLite(at url: URL, token: JSONValue, profileARN: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TABLE auth_kv (key TEXT PRIMARY KEY, value TEXT); CREATE TABLE state (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil) == SQLITE_OK)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO auth_kv (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK)
        sqlite3_bind_text(stmt, 1, "kirocli:social:token", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let tokStr = try String(decoding: token.serialized(), as: UTF8.self)
        sqlite3_bind_text(stmt, 2, tokStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)

        var stateStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO state (key, value) VALUES (?, ?)", -1, &stateStmt, nil) == SQLITE_OK)
        sqlite3_bind_text(stateStmt, 1, "api.codewhisperer.profile", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let stateStr = try String(decoding: JSONValue.object(["arn": .string(profileARN)]).serialized(), as: UTF8.self)
        sqlite3_bind_text(stateStmt, 2, stateStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        #expect(sqlite3_step(stateStmt) == SQLITE_DONE)
        sqlite3_finalize(stateStmt)
    }

    @Test func sharedUsageAndContextAuditRegressions() async throws {
        // 1. ContextUsage.response uses last advisor iteration and ignores 0-input placeholders / 0 window.
        let ctx = ContextUsage.response([
            "input_tokens": 0,
            "iterations": [
                ["type": "compaction", "input_tokens": 50, "output_tokens": 10],
                ["type": "message", "input_tokens": 400, "cache_read_input_tokens": 100, "output_tokens": 25],
            ],
        ], window: .int(0))
        #expect(ctx == ContextUsage(usedTokens: 525, windowTokens: nil))
        #expect(ContextUsage.response(["input_tokens": 0, "output_tokens": 0], window: .int(200_000)) == nil)

        // 2. Antigravity non-SUCCESS status or empty windows throw .unavailable.
        #expect(throws: UsageMapping.Failure.unavailable) {
            try UsageMapping.antigravity(["status": "ERROR", "command": ["name": "usage"], "buckets": []])
        }
        #expect(throws: UsageMapping.Failure.unavailable) {
            try UsageMapping.antigravity(["status": "SUCCESS", "command": ["name": "usage"], "buckets": []])
        }

        // 3. Grok "5h" window mapping & Kimi snake_case booster_wallet decoupled from monthly spending cap.
        let grok = try #require(try UsageMapping.grok(["status": "ok", "period": "5h", "usedPercent": 42]))
        #expect(grok.usage.first?.usedPercent == 42 && grok.usage.first?.windowMinutes == 300)

        let kimi = try #require(try UsageMapping.kimi([
            "usages": ["limit_7d": ["used_ratio": .double(0.1)]],
            "booster_wallet": [
                "monthly_charge_limit_enabled": true,
                "monthly_charge_limit": ["price_in_cents": 1000, "currency": "USD"],
                "monthly_used": ["price_in_cents": 250, "currency": "USD"],
            ],
        ]))
        #expect(kimi.usage.contains { $0.windowMinutes == 10080 && $0.usedPercent == 10 })
        #expect(kimi.usage.contains { $0.kind == .spending && $0.usedPercent == 25 })

        // 4. Kiro KIRO_API_KEY authenticates cleanly without OAuth SQLite.
        let kiroHome = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: kiroHome) }
        let kiroCtx = ProbeContext(instanceID: InstanceID("pin_kiro"), environment: ["HOME": kiroHome.path, "KIRO_API_KEY": "k-api-test"])
        let kiroAccount = try #require(try await KiroAccountUsage.fetch(kiroCtx))
        #expect(kiroAccount.kind == "api_key")
    }

    @Test func devinMappingSupportsQuotaACUAndCreditsStrategies() throws {
        // 1. Quota strategy with hideDailyQuota and proto3-omitted 0% weeklyQuotaRemainingPercent.
        let quotaPayload: JSONValue = [
            "userStatus": [
                "email": "dev@example.com",
                "name": "Dev User",
                "userId": "user-123",
                "planStatus": [
                    "planInfo": [
                        "planName": "Max",
                        "isDevin": true,
                        "teamsTier": "TEAMS_TIER_DEVIN_MAX",
                        "billingStrategy": "BILLING_STRATEGY_QUOTA",
                        "hideDailyQuota": true,
                    ],
                    "dailyQuotaRemainingPercent": 100,
                    "dailyQuotaResetAtUnix": "1797062400",
                    "weeklyQuotaResetAtUnix": "1797148800",
                    "overageBalanceMicros": "12500000",
                ],
            ],
        ]
        let quota = try #require(try UsageMapping.devin(quotaPayload))
        #expect(quota.plan == "Devin Max")
        #expect(quota.accountName == "dev@example.com")
        #expect(quota.accountNameKind == .email)
        #expect(quota.layout == .horizonTracks)
        #expect(quota.accent == .emerald)
        #expect(quota.usage.count == 1)
        #expect(quota.usage[0].windowMinutes == 10080)
        #expect(quota.usage[0].usedPercent == 100)
        #expect(quota.usage[0].resetsAt == Date(timeIntervalSince1970: 1_797_148_800))
        #expect(quota.credits?.amount == "12.5")
        #expect(quota.credits?.hasCredits == true)

        // 2. Non-hidden daily + weekly quota windows.
        let bothQuotaPayload: JSONValue = [
            "userStatus": [
                "name": "Alice",
                "planStatus": [
                    "planInfo": [
                        "planName": "Pro",
                        "isDevin": false,
                        "billingStrategy": "BILLING_STRATEGY_QUOTA",
                    ],
                    "dailyQuotaRemainingPercent": 75,
                    "weeklyQuotaRemainingPercent": 40,
                    "dailyQuotaResetAtUnix": 1_797_062_400,
                    "weeklyQuotaResetAtUnix": 1_797_148_800,
                ],
            ],
        ]
        let bothQuota = try #require(try UsageMapping.devin(bothQuotaPayload))
        #expect(bothQuota.plan == "Pro")
        #expect(bothQuota.accountName == "Alice")
        #expect(bothQuota.accountNameKind == .username)
        #expect(bothQuota.usage.count == 2)
        #expect(bothQuota.usage[0].windowMinutes == 1440 && bothQuota.usage[0].usedPercent == 25)
        #expect(bothQuota.usage[1].windowMinutes == 10080 && bothQuota.usage[1].usedPercent == 60)

        // 3. ACU strategy.
        let acuPayload: JSONValue = [
            "userStatus": [
                "userId": "user-acu",
                "planStatus": [
                    "planInfo": [
                        "teamsTier": "TEAMS_TIER_DEVIN_TEAM",
                        "billingStrategy": "BILLING_STRATEGY_ACU",
                    ],
                    "planEnd": "2026-12-31T00:00:00Z",
                    "acuConsumed": .double(25.5),
                    "acuLimit": .double(100.0),
                ],
            ],
        ]
        let acu = try #require(try UsageMapping.devin(acuPayload))
        #expect(acu.plan == "Devin Team")
        #expect(acu.accountName == "user-acu")
        #expect(acu.accountNameKind == .id)
        #expect(acu.usage.count == 1)
        #expect(acu.usage[0].kind == .monthly)
        #expect(acu.usage[0].usedPercent == 25.5)
        #expect(acu.usage[0].usedAmount == "25.5 ACU")
        #expect(acu.usage[0].limitAmount == "100 ACU")
        #expect(acu.usage[0].remainingAmount == "74.5 ACU")

        // 4. Credits strategy.
        let creditsPayload: JSONValue = [
            "userStatus": [
                "planStatus": [
                    "planInfo": [
                        "planName": "Devin Pro",
                        "isDevin": true,
                        "billingStrategy": "BILLING_STRATEGY_CREDITS",
                    ],
                    "planEnd": "2026-12-31T00:00:00Z",
                    "availablePromptCredits": 50_000,
                    "usedPromptCredits": 12_500,
                    "availableFlexCredits": 10_000,
                    "usedFlexCredits": 2_500,
                ],
            ],
        ]
        let credits = try #require(try UsageMapping.devin(creditsPayload))
        #expect(credits.plan == "Devin Pro")
        #expect(credits.usage.count == 1)
        #expect(credits.usage[0].kind == .monthly)
        #expect(credits.usage[0].usedPercent == 25)
        #expect(credits.usage[0].usedAmount == "125")
        #expect(credits.usage[0].limitAmount == "500")
        #expect(credits.usage[0].remainingAmount == "375")
        #expect(credits.credits?.amount == "75")
        #expect(credits.credits?.hasCredits == true)
    }

    @Test func devinFetchReadsIsolatedCredentialsEnforcesSecurityAndHandlesAuthErrors() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        let devinDir = data.appendingPathComponent("devin", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: devinDir, withIntermediateDirectories: true)

        let credsURL = devinDir.appendingPathComponent("credentials.toml")
        try """
        windsurf_api_key = "sk-ws-secret-token"
        api_server_url = "https://server.codeium.com"
        """.write(to: credsURL, atomically: true, encoding: .utf8)

        let env: [String: String] = [
            "HOME": home.path,
            "XDG_DATA_HOME": data.path,
            "VEIL_AGENT_INSTANCE": "pin_devin_test",
        ]
        let ctx = ProbeContext(instanceID: InstanceID("pin_devin_test"), environment: env)

        let seenRequests = OSAllocatedUnfairLock(initialState: [(url: String, body: Data)]())
        let responseBody = try JSONValue.object([
            "userStatus": [
                "email": "alice@example.com",
                "planStatus": [
                    "planInfo": [
                        "planName": "Max",
                        "isDevin": true,
                        "billingStrategy": "BILLING_STRATEGY_QUOTA",
                        "hideDailyQuota": true,
                    ],
                    "weeklyQuotaRemainingPercent": 80,
                    "weeklyQuotaResetAtUnix": "1797148800",
                ],
            ],
        ]).serialized()

        let fetched = try #require(try await DevinAccountUsage.fetch(ctx) { request in
            seenRequests.withLock { $0.append((request.url?.absoluteString ?? "", request.httpBody ?? Data())) }
            return (200, responseBody)
        })
        #expect(fetched.plan == "Devin Max")
        #expect(fetched.accountName == "alice@example.com")
        #expect(fetched.usage.first?.usedPercent == 20)
        let firstRequest = seenRequests.withLock { $0.first }
        let sent = try #require(firstRequest)
        #expect(sent.url == "https://server.codeium.com/exa.seat_management_pb.SeatManagementService/GetUserStatus")
        let sentJSON = try JSONValue.parse(sent.body)
        #expect(sentJSON["metadata"]?["apiKey"]?.string == "sk-ws-secret-token")

        // WINDSURF_API_KEY authenticates even without credentials.toml.
        try FileManager.default.removeItem(at: credsURL)
        let envKeyCtx = ProbeContext(
            instanceID: InstanceID("pin_devin_test"),
            environment: env.merging(["WINDSURF_API_KEY": "sk-ws-env-token"]) { _, new in new }
        )
        let envFetched = try #require(try await DevinAccountUsage.fetch(envKeyCtx) { request in
            let bodyJSON = try JSONValue.parse(request.httpBody ?? Data())
            #expect(bodyJSON["metadata"]?["apiKey"]?.string == "sk-ws-env-token")
            return (200, responseBody)
        })
        #expect(envFetched.plan == "Devin Max")

        // HTTP 401 maps to provider.not_logged_in.
        await #expect(throws: ProviderFailure(VPErrorCode.providerNotLoggedIn)) {
            _ = try await DevinAccountUsage.fetch(envKeyCtx) { _ in (401, Data()) }
        }

        // Untrusted api_server_url is rejected.
        try """
        windsurf_api_key = "sk-ws-secret-token"
        api_server_url = "https://evil.example"
        """.write(to: credsURL, atomically: true, encoding: .utf8)
        await #expect(throws: UsageMapping.Failure.unavailable) {
            _ = try await DevinAccountUsage.fetch(ctx) { _ in (200, responseBody) }
        }

        // Symlinked XDG_DATA_HOME escaping the isolated boundary is rejected.
        let outside = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        let symlinkData = root.appendingPathComponent("data-link")
        try FileManager.default.createSymbolicLink(at: symlinkData, withDestinationURL: outside)
        let escapeCtx = ProbeContext(
            instanceID: InstanceID("pin_devin_test"),
            environment: ["HOME": home.path, "XDG_DATA_HOME": symlinkData.path, "VEIL_AGENT_INSTANCE": "pin_devin_test"]
        )
        await #expect(throws: ProviderFailure(VPErrorCode.isolationFailed)) {
            _ = try await DevinAccountUsage.fetch(escapeCtx) { _ in (200, responseBody) }
        }
    }
}
