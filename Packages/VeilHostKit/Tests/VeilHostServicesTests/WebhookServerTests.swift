import CryptoKit
import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite("Loopback HTTP Webhook Receiver (MA-46)")
struct WebhookServerTests {
    @Test func parsesGitHubAndGenericPayloads() throws {
        let pushJSON = Data(#"""
        {
          "ref": "refs/heads/main",
          "compare": "https://github.com/acme/veil/compare/aaa...bbb",
          "repository": { "full_name": "acme/veil" },
          "head_commit": { "message": "Fix crash\n\nDetails" },
          "commits": [
            { "id": "1234567890abcdef", "message": "Fix crash\n\nDetails" }
          ]
        }
        """#.utf8)
        let push = try WebhookPayloadParser.parse(pushJSON, eventHeader: "push")
        #expect(push.kind == "webhook")
        #expect(push.title == "acme/veil · Push to main · Fix crash")
        #expect(push.body == "- 1234567 Fix crash")
        #expect(push.sourceRef == "https://github.com/acme/veil/compare/aaa...bbb")

        let prJSON = Data(#"""
        {
          "repository": { "full_name": "acme/veil" },
          "pull_request": { "number": 7, "title": "Add DevTools window", "html_url": "https://github.com/acme/veil/pull/7", "body": "Details" }
        }
        """#.utf8)
        let pr = try WebhookPayloadParser.parse(prJSON)
        #expect(pr.kind == "pr")
        #expect(pr.title == "[acme/veil] Add DevTools window")
        #expect(pr.sourceRef == "https://github.com/acme/veil/pull/7")
        #expect(pr.body == "Details")

        let genericJSON = Data(#"""
        { "summary": "Nightly job failed", "message": "Check logs", "url": "https://ci.example/1" }
        """#.utf8)
        let ci = try WebhookPayloadParser.parse(genericJSON, eventHeader: "workflow_run")
        #expect(ci.kind == "ci")
        #expect(ci.title == "Nightly job failed")
        #expect(ci.body == "Check logs")
        #expect(ci.sourceRef == "https://ci.example/1")
    }

    @Test func loopbackHTTPAuthenticatesFiresAndRotatesTokens() async throws {
        let dir = NSTemporaryDirectory() + "veil-webhook-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: (dir as NSString).appendingPathComponent("engine.sqlite"))
        let recordedBox = OSAllocatedUnfairLock<[VPTriggerEventRequest]>(initialState: [])
        let manager = WebhookServerManager(dataDirectory: dir, store: store) { req in
            recordedBox.withLock { $0.append(req) }
            return .with { $0.threadID = "thr_test_1" }
        }

        let initial = try await manager.configure(VPTriggerWebhookConfigureRequest.with {
            $0.enabled = true
            $0.port = 0
        })
        #expect(initial.enabled)
        #expect(initial.running)
        #expect(initial.port > 0)
        #expect(initial.url == "http://127.0.0.1:\(initial.port)/webhook")
        #expect(initial.token.count >= 64)

        let secretPath = (dir as NSString).appendingPathComponent("webhook-secret")
        let attrs = try FileManager.default.attributesOfItem(atPath: secretPath)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)

        let endpoint = URL(string: initial.url)!

        // 1. Missing auth -> 401
        var unauthReq = URLRequest(url: endpoint)
        unauthReq.httpMethod = "POST"
        unauthReq.httpBody = Data(#"{"title":"No Auth"}"#.utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        #expect((unauthResp as? HTTPURLResponse)?.statusCode == 401)

        // 2. Bearer token -> 200
        var bearerReq = URLRequest(url: URL(string: "\(initial.url)?kind=custom")!)
        bearerReq.httpMethod = "POST"
        bearerReq.setValue("Bearer \(initial.token)", forHTTPHeaderField: "Authorization")
        bearerReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        bearerReq.httpBody = Data(#"{"title":"Deploy alert","body":"Latency spike"}"#.utf8)
        let (bearerData, bearerResp) = try await URLSession.shared.data(for: bearerReq)
        #expect((bearerResp as? HTTPURLResponse)?.statusCode == 200)
        let bearerObj = try JSONSerialization.jsonObject(with: bearerData) as? [String: Any]
        #expect(bearerObj?["ok"] as? Bool == true)
        #expect(bearerObj?["thread_id"] as? String == "thr_test_1")

        // 3. GitHub X-Hub-Signature-256 HMAC -> 200
        let prBody = Data(#"{"pull_request":{"number":9,"title":"Harden webhook HMAC","body":"Use constant time check"}}"#.utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: prBody, using: SymmetricKey(data: Data(initial.token.utf8)))
        let sig = "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
        var hmacReq = URLRequest(url: endpoint)
        hmacReq.httpMethod = "POST"
        hmacReq.setValue(sig, forHTTPHeaderField: "X-Hub-Signature-256")
        hmacReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        hmacReq.httpBody = prBody
        let (_, hmacResp) = try await URLSession.shared.data(for: hmacReq)
        #expect((hmacResp as? HTTPURLResponse)?.statusCode == 200)

        let captured = recordedBox.withLock { $0 }
        #expect(captured.count == 2)
        #expect(captured[0].kind == "custom")
        #expect(captured[0].title == "Deploy alert")
        #expect(captured[1].kind == "pr")
        #expect(captured[1].title == "Harden webhook HMAC")

        // 4. Token rotation invalidates old token immediately and accepts new token
        let rotated = try await manager.configure(VPTriggerWebhookConfigureRequest.with {
            $0.rotateToken = true
        })
        #expect(rotated.token != initial.token)
        #expect(rotated.port == initial.port)

        let (_, oldTokenResp) = try await URLSession.shared.data(for: bearerReq)
        #expect((oldTokenResp as? HTTPURLResponse)?.statusCode == 401)

        var newTokenReq = bearerReq
        newTokenReq.setValue("Bearer \(rotated.token)", forHTTPHeaderField: "Authorization")
        let (_, newTokenResp) = try await URLSession.shared.data(for: newTokenReq)
        #expect((newTokenResp as? HTTPURLResponse)?.statusCode == 200)

        // 5. Disabling stops listener
        let stopped = try await manager.configure(VPTriggerWebhookConfigureRequest.with {
            $0.enabled = false
        })
        #expect(!stopped.enabled)
        #expect(!stopped.running)
        await manager.stop()
    }

    @Test func hostRPCConfiguresWebhookAndCreatesThread() async throws {
        let fixture = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }

        let repoPath = try await fixture.repository()
        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m1", text: "Webhook processed.")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let projectResp: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repoPath
        })

        let configured: VPTriggerWebhookStatusResponse = try await client.call(.triggerWebhookConfigure, VPTriggerWebhookConfigureRequest.with {
            $0.enabled = true
            $0.defaultProjectID = projectResp.projectID
        })
        #expect(configured.running)
        #expect(!configured.url.isEmpty)

        var req = URLRequest(url: URL(string: configured.url)!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(configured.token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"kind":"ci","title":"Host integration webhook"}"#.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let threadID = try #require(json?["thread_id"] as? String)
        #expect(threadID.hasPrefix("thr_"))

        let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
            $0.threadID = threadID
        })
        #expect(page.items.contains { $0.text.contains("[Trigger: ci] Host integration webhook") })
    }
}
