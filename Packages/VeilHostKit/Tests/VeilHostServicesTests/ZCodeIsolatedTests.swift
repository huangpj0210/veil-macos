import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilClientRuntime
import VeilTransport
@testable import VeilHostServices

struct ZCodeIsolatedTests {
    @Test func homesIgnoreAllDesktopAndShellOverrides() async throws {
        let data = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: data) }
        let paths = AgentEnvironment(data: data, base: {
            ["HOME": "/other", "ZCODE_DATA_BASE_DIR": "/other", "ZCODE_STORAGE_DIR": "/other",
             "ZCODE_CREDENTIALS_FILE": "/other", "ZCODE_PERSONAL_PROVIDER_CONFIG_FILE": "/other", "NODE_PATH": "/other"]
        })
        var roots = Set<String>()
        for _ in 0..<2 {
            let id = InstanceID.make()
            let record = InstanceRecord(id: id, driver: "zcode", authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [])
            let env = try paths.make(record, isolation: ZCodeDriver.isolation)
            let home = paths.home(id).path
            #expect(roots.insert(home).inserted)
            #expect(env["HOME"] == home && env["ZCODE_DATA_BASE_DIR"] == home)
            #expect(env["ZCODE_STORAGE_DIR"] == home + "/.zcode")
            #expect(env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"] == home + "/.zcode/v2/provider_config.json")
            #expect(env["ZCODE_CREDENTIALS_FILE"] == "")
            #expect(!env.values.contains("/other"))
            #expect(env["VEIL_AGENT_INSTANCE"] == id.rawValue)
            let driver = ZCodeDriver()
            let wrongID = await driver.harvestCatalog(.init(instanceID: .make(), environment: env, workspacePath: data.path))
            #expect(wrongID.error?.code == VPErrorCode.isolationFailed)
            let config = try #require(env["ZCODE_PERSONAL_PROVIDER_CONFIG_FILE"])
            try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: "/other")
            let redirected = await driver.harvestCatalog(.init(instanceID: id, environment: env, workspacePath: data.path))
            #expect(redirected.error?.code == VPErrorCode.isolationFailed)
            if let tmp = env["TMPDIR"] { try? FileManager.default.removeItem(atPath: tmp) }
        }
    }

    @Test func switchingToAnIsolatedCatalogDropsOldModelsBeforeHarvest() {
        let record = InstanceRecord(id: .make(), driver: "zcode", authMode: .vendorCLI, state: .ready,
                                    capabilities: .init(), models: [ModelInfo(id: "external/old")])
        var capabilities = Capabilities()
        capabilities.accountLoginTargets = ["bigmodel": "BigModel"]
        let result = ProbeResult(state: .ready, capabilities: capabilities)
        var updated = HostContext.applying(result, to: record)
        #expect(updated.models.isEmpty)
        updated.models = [ModelInfo(id: "local/one")]
        #expect(HostContext.applying(result, to: updated).models == updated.models)
        updated.state = .loggingIn
        #expect(HostContext.applying(result, to: updated).models.isEmpty)
    }

    /// Only catalog requests, never starts a model turn or a browser login.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_CATALOG_LIVE"] == "1"), .timeLimit(.minutes(3)))
    func loginIsNotInheritedByAnotherInstance() async throws {
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_ZCODE_INSTANCE"] ?? ""))
        let data = URL(fileURLWithPath: LocalEndpoint.dataDirectory).resolvingSymlinksInPath()
        let scratch = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let driver = ZCodeDriver()
        for signedIn in [true, false] {
            let instance = signedIn ? id : .make()
            let paths = AgentEnvironment(data: signedIn ? data : scratch, base: { ProcessInfo.processInfo.environment })
            let record = InstanceRecord(id: instance, driver: driver.kind, authMode: .vendorCLI, state: .ready,
                                        capabilities: .init(), models: [])
            let env = try paths.make(record, isolation: ZCodeDriver.isolation)
            defer { if !signedIn, let tmp = env["TMPDIR"] { try? FileManager.default.removeItem(atPath: tmp) } }
            let catalog = await driver.harvestCatalog(.init(instanceID: instance, environment: env, workspacePath: scratch.path))
            if signedIn {
                let plans = catalog.models.filter { $0.promptLoginTarget == "bigmodel" }
                try #require(!plans.isEmpty)
                #expect(plans.allSatisfy { !$0.efforts.isEmpty && $0.defaultEffort == $0.efforts.last })
                #expect(!catalog.models.contains { $0.promptLoginTarget == "zai" })
            } else {
                #expect(catalog.error?.code == VPErrorCode.providerNotLoggedIn)
                #expect(catalog.models.isEmpty)
            }
        }
    }

    /// With explicit opt-in, use the same local VP flow as the Mac picker.
    /// Never inspect the CLI transcript or the vendor's credential store.
    private func loginOnRunningHost(_ id: InstanceID) async throws {
        let client = VPClient(transport: try UnixSocketConnector.connect(path: LocalEndpoint.socketPath()))
        defer { client.close() }
        _ = try await client.handshake(kind: .cli, appVersion: "test")
        let list: VPProviderListResponse = try await client.call(.providerList)
        let record = try #require(list.providers.first { $0.id == id.rawValue && $0.driver == "zcode" })
        try #require(record.state == .notLoggedIn)
        let plan: VPProviderSetupPlanResponse = try await client.call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.instanceID = record.id
            $0.loginTarget = "bigmodel"
        })
        try #require(plan.plan.action == .login && plan.plan.commands == ["zcode login bigmodel"])
        let _: VPEmpty = try await client.call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.instanceID = record.id
            $0.loginTarget = "bigmodel"
            $0.action = .login
        })
        let stream = client.subscribe(.providerSetupSubscribe, VPProviderSetupSubscribeRequest.with { $0.instanceID = record.id })
        for try await item in stream.items {
            let flow = try VPProviderSetupUpdate(serializedBytes: item.payload).flow
            if flow.phase == .succeeded { break }
            if flow.phase == .failed || flow.phase == .cancelled { throw DomainError(flow.error.code) }
        }
        let fresh: VPProviderListResponse = try await client.call(.providerList)
        let updated = try #require(fresh.providers.first { $0.id == record.id })
        try #require(updated.isReady && updated.models.contains { $0.promptLoginTarget == "bigmodel" })
    }

    /// Two small prompts consume plan usage. Only the additional login flag
    /// permits an official browser flow on a signed-out Veil instance.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_PLAN_LIVE"] == "1"), .timeLimit(.minutes(4)))
    func officialLoginAndColdResume() async throws {
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_ZCODE_INSTANCE"] ?? ""))
        let data = URL(fileURLWithPath: LocalEndpoint.dataDirectory).resolvingSymlinksInPath()
        let paths = AgentEnvironment(data: data, base: { ProcessInfo.processInfo.environment })
        let driver = ZCodeDriver()
        let initial = InstanceRecord(id: id, driver: driver.kind, authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [])
        let env = try paths.make(initial, isolation: ZCodeDriver.isolation)
        let probe = await driver.probe(ProbeContext(instanceID: id, environment: env))
        try #require(probe.state == .ready && probe.capabilities.accountLoginTargets["bigmodel"] != nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-plan-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let context = HarvestContext(instanceID: id, environment: env, workspacePath: dir.path)
        if ProcessInfo.processInfo.environment["ZCODE_PLAN_LOGIN"] == "1" {
            try await loginOnRunningHost(id)
        }
        let catalog = await driver.harvestCatalog(context)
        let model = try #require(catalog.models.first { $0.promptLoginTarget == "bigmodel" && $0.id.hasSuffix("/GLM-5.3") })
        let nonDefault = try #require(model.efforts.first { $0 != model.defaultEffort })
        let selection = ModelSelection(instance: id, model: model.id, options: [VPSelectionOption.effort: nonDefault])
        var native: String?
        for index in 0...1 {
            let request = SessionRequest(threadID: .make(), sessionID: .make(), instanceID: id, workspacePath: dir.path,
                                         selection: selection, runtimeMode: .supervised, resumeNativeSessionID: native, environment: env)
            let session = try await driver.openSession(request)
            let message = index == 0 ? "Reply with exactly VEIL_PLAN_OK. No tools or file access." : "Repeat your previous answer exactly. No tools or file access."
            try await session.startTurn(TurnStart(turnID: .make(), input: [TurnInput(itemID: .make(), text: message)],
                                                  selection: selection, runtimeMode: .supervised))
            var answer = "", ready = false, complete = false
            for await event in session.events {
                switch event.event {
                case .sessionReady(let sid):
                    if let native { #expect(sid == native) }
                    native = sid
                    ready = true
                case .textDelta(_, .assistantMessage, let delta): answer += delta
                case .turnCompleted(let result):
                    if case .failed(let error) = result { Issue.record("Official CLI failed (\(error.code))") }
                    complete = result == .completed
                default: break
                }
                if case .turnCompleted = event.event { break }
            }
            await session.close()
            try #require(ready && complete)
            #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines) == "VEIL_PLAN_OK")
        }
    }
}
