import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("PrivacyPropertyTests")
struct PrivacyPropertyTests {
    private struct PageStep {
        var incognito: Bool
        var secretToken: String
        var closeAfterOpen: Bool
    }

    // MARK: - BUG-25: AccountInfo identity/voucher redaction before storage (C2 / PRV-09)

    @Test("BUG-25: AccountInfo.redactedForStorage always clears accountName, kind, workspaceName, resetCredits")
    func accountRedactionNeverPersistsDisplayIdentity() throws {
        try PropCheck.forAll("BUG-25.accountRedaction", iterations: 100) { rng -> AccountInfo in
            let kinds: [AccountInfo.AccountNameKind] = [.email, .username, .id]
            return AccountInfo(
                kind: rng.pick(["chatgpt", "claude_oauth", "api_key", "kiro_sso"]),
                plan: rng.nextBool() ? rng.pick(["plus", "pro", "team", "free"]) : nil,
                usage: [AccountInfo.UsageWindow(usedPercent: Double(rng.nextInt(in: 0...100)), windowMinutes: 10080)],
                credits: AccountInfo.CreditBalance(amount: "$12.50", unlimited: false, hasCredits: true),
                accountName: "secret-user-\(rng.nextString(lengthRange: 3...10, alphabet: Array("abcdef0123456789")))@example.com",
                accountNameKind: rng.pick(kinds),
                workspaceName: "SecretWorkspace-\(rng.nextInt(in: 1...999))",
                resetCredits: AccountInfo.ResetCredits(availableCount: 3, items: [AccountInfo.ResetCredit(title: "Bonus")])
            )
        } check: { account in
            let redacted = account.redactedForStorage()
            if redacted.accountName != nil { return "accountName leaked after redactedForStorage()" }
            if redacted.accountNameKind != nil { return "accountNameKind leaked after redactedForStorage()" }
            if redacted.workspaceName != nil { return "workspaceName leaked after redactedForStorage()" }
            if redacted.resetCredits != nil { return "resetCredits leaked after redactedForStorage()" }
            if redacted.kind != account.kind || redacted.plan != account.plan || redacted.usage != account.usage {
                return "redactedForStorage altered non-PII plan/usage metadata"
            }
            let record = InstanceRecord(
                id: InstanceID.make(),
                driver: "codex",
                authMode: .vendorCLI,
                state: .ready,
                capabilities: Capabilities(),
                models: [],
                account: redacted
            )
            let data = try JSONEncoder().encode(record)
            let json = String(decoding: data, as: UTF8.self)
            if let name = account.accountName, !name.isEmpty, json.contains(name) {
                return "Encoded InstanceRecord still contained accountName"
            }
            if let ws = account.workspaceName, !ws.isEmpty, json.contains(ws) {
                return "Encoded InstanceRecord still contained workspaceName"
            }
            return nil
        }
    }

    // MARK: - BUG-33 / INV-12: Incognito browser page amnesia in SQLite

    @Test("BUG-33 / INV-12: Incognito browser pages never persist url, title, or open status into EngineStore")
    func incognitoBrowserPagesAreRedactedInStore() throws {
        try PropCheck.forAll("BUG-33.incognitoAmnesia", iterations: 30) { rng -> [PageStep] in
            let count = rng.nextInt(in: 1...6)
            return (0..<count).map { _ in
                PageStep(
                    incognito: rng.nextBool(),
                    secretToken: "secretTok\(rng.nextInt(in: 1000...999999))",
                    closeAfterOpen: rng.nextBool()
                )
            }
        } check: { steps in
            let dir = NSTemporaryDirectory() + "veil-prop-incognito-\(UUID().uuidString)"
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let dbPath = dir + "/host.sqlite"
            let cfg = EngineConfig(worktreesRoot: dir + "/wt", scratchRoot: dir + "/scratch")
            let store = try EngineStore(path: dbPath)
            var state = try store.load(config: cfg, bootID: "boot-prop").state

            let instID = InstanceID.make()
            let seedInst = CommandEnvelope(
                id: CommandID.make(),
                origin: .local,
                issuedAt: Date(timeIntervalSince1970: 1_760_000_000),
                command: .upsertInstances([InstanceRecord(
                    id: instID, driver: "replay", authMode: .vendorCLI, state: .ready,
                    capabilities: Capabilities(permissionModes: [.supervised, .auto]), models: []
                )])
            )
            var d = try Decider.decide(seedInst, state: state)
            _ = try store.commit(envelope: seedInst, decision: d)
            state = d.state

            let mkThread = CommandEnvelope(
                id: CommandID.make(),
                origin: .local,
                issuedAt: Date(timeIntervalSince1970: 1_760_000_001),
                command: .createThread(NewThread(
                    projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: instID), runtimeMode: .auto
                ))
            )
            d = try Decider.decide(mkThread, state: state)
            _ = try store.commit(envelope: mkThread, decision: d)
            state = d.state
            guard let threadID = state.threads.keys.first else {
                return "Thread creation failed"
            }

            var incognitoSecrets: [String] = []
            var stepTime = 1_760_000_010.0
            for (idx, step) in steps.enumerated() {
                stepTime += 1
                let pageID = SurfaceID.make()
                let url = "https://private.invalid/path/\(step.secretToken)"
                let title = "Title-\(step.secretToken)"
                if step.incognito { incognitoSecrets.append(step.secretToken) }

                let openEnv = CommandEnvelope(
                    id: CommandID.make(),
                    origin: .local,
                    issuedAt: Date(timeIntervalSince1970: stepTime),
                    command: .browser(.pageOpened(BrowserPageSeed(
                        id: pageID,
                        threadID: threadID,
                        origin: .user,
                        url: url,
                        title: title,
                        incognito: step.incognito
                    )))
                )
                d = try Decider.decide(openEnv, state: state)
                _ = try store.commit(envelope: openEnv, decision: d)
                state = d.state

                stepTime += 1
                let updEnv = CommandEnvelope(
                    id: CommandID.make(),
                    origin: .local,
                    issuedAt: Date(timeIntervalSince1970: stepTime),
                    command: .browser(.pageUpdated(page: pageID, url: url + "/step\(idx)", title: title + "-u"))
                )
                d = try Decider.decide(updEnv, state: state)
                _ = try store.commit(envelope: updEnv, decision: d)
                state = d.state

                if step.closeAfterOpen {
                    stepTime += 1
                    let closeEnv = CommandEnvelope(
                        id: CommandID.make(),
                        origin: .local,
                        issuedAt: Date(timeIntervalSince1970: stepTime),
                        command: .browser(.pageClosed(page: pageID))
                    )
                    d = try Decider.decide(closeEnv, state: state)
                    _ = try store.commit(envelope: closeEnv, decision: d)
                    state = d.state
                }
            }

            let reloadedStore = try EngineStore(path: dbPath)
            let reloadedState = try reloadedStore.load(config: cfg, bootID: "boot-reload").state
            for page in reloadedState.browserPages.values where page.incognito {
                if page.status == .open || !page.url.isEmpty || !page.title.isEmpty {
                    return "Reloaded incognito page leaked non-empty fields or open status: \(page)"
                }
            }

            if let eventPage = try reloadedStore.events(after: 0, limit: 1000) {
                for stored in eventPage.events {
                    if case let .browserPage(page) = stored.payload, page.incognito {
                        if page.status == .open || !page.url.isEmpty || !page.title.isEmpty {
                            return "Event log persisted unredacted incognito browserPage: \(page)"
                        }
                    }
                    let encoded = try JSONEncoder().encode(stored.payload)
                    let text = String(decoding: encoded, as: UTF8.self)
                    for secret in incognitoSecrets where text.contains(secret) {
                        return "Event log contained incognito secret '\(secret)'"
                    }
                }
            }
            return nil
        }
    }
}
