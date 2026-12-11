import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilTransport
@testable import VeilHostServices

/// End-to-end against the real installed ZCode.app, gated on ZCODE_LIVE=1 so
/// CI and machines without the app skip it. Verifies the adapter's mapping
/// assumptions against the shipping CLI rather than a script.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["ZCODE_LIVE"] == "1"))
struct ZCodeLiveTests {
    /// Exercise only an explicitly chosen Veil instance, with the same
    /// environment as production. Never use the personal desktop registry.
    private func isolated() throws -> (InstanceID, [String: String]) {
        let id = try #require(InstanceID(validating: ProcessInfo.processInfo.environment["VEIL_ZCODE_INSTANCE"] ?? ""))
        let data = URL(fileURLWithPath: LocalEndpoint.dataDirectory).resolvingSymlinksInPath()
        let paths = AgentEnvironment(data: data, base: { ProcessInfo.processInfo.environment })
        let record = InstanceRecord(id: id, driver: "zcode", authMode: .vendorCLI, state: .ready, capabilities: .init(), models: [])
        return (id, try paths.make(record, isolation: ZCodeDriver.isolation))
    }

    @Test func probeFindsTheInstalledApp() async throws {
        let (instance, environment) = try isolated()
        let result = await ZCodeDriver().probe(ProbeContext(instanceID: instance, environment: environment))
        #expect(result.state == .ready)
        #expect(result.executablePath?.contains("ZCode.app") == true)
    }

    @Test func realTurnStreamsTextAndCompletes() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-live-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let driver = ZCodeDriver()
        let (instance, environment) = try isolated()
        let catalog = await driver.harvestCatalog(HarvestContext(instanceID: instance, environment: environment, workspacePath: workspace))
        let model = try #require(catalog.models.first { $0.promptLoginTarget == nil && $0.defaultEffort != nil })
        // Reproduce picking the model without touching the effort menu.
        let selection = ModelSelection(instance: instance, model: model.id)
        let request = SessionRequest(threadID: ThreadID("thr_live"), sessionID: SessionID("ses_live"), instanceID: instance,
                                     workspacePath: workspace, selection: selection, runtimeMode: .supervised, environment: environment)
        let session = try await driver.openSession(request)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case .sessionReady = ready.event else {
            Issue.record("no sessionReady"); return
        }
        let input = TurnInput(itemID: ItemID("itm_1"), text: "Reply with exactly: PONG")
        try await session.startTurn(TurnStart(turnID: TurnID("tun_1"), input: [input], selection: selection, runtimeMode: .supervised))
        var answer = "", sawCompletion = false
        let deadline = Date().addingTimeInterval(90)
        while Date() < deadline {
            guard let event = await iterator.next() else { break }
            switch event.event {
            case .turnStarted: break
            case let .textDelta(_, .assistantMessage, text): answer += text
            case .turnCompleted(let outcome):
                sawCompletion = true
                if case .completed = outcome {} else { Issue.record("turn outcome: \(outcome)") }
            default: break
            }
            if sawCompletion { break }
        }
        #expect(answer.trimmingCharacters(in: .whitespacesAndNewlines) == "PONG")
        #expect(sawCompletion)
        await session.close()
    }

    @Test func permissionFlowToolsAndResume() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("zcode-live-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let (instance, environment) = try isolated()
        let driver = ZCodeDriver()
        let catalog = await driver.harvestCatalog(HarvestContext(instanceID: instance, environment: environment, workspacePath: workspace))
        let model = try #require(catalog.models.first { $0.promptLoginTarget == nil })
        let selection = ModelSelection(instance: instance, model: model.id)
        let sessionID = SessionID("ses_live2")
        let request = SessionRequest(threadID: ThreadID("thr_live2"), sessionID: sessionID, instanceID: instance,
                                     workspacePath: workspace, selection: selection,
                                     runtimeMode: .supervised, systemInstructions: nil, environment: environment)
        let session = try await driver.openSession(request)
        var iterator = session.events.makeAsyncIterator()
        guard let ready = await iterator.next(), case let .sessionReady(nativeID) = ready.event else { Issue.record("no sessionReady"); return }

        // A write in supervised mode must surface a native permission request.
        let input = TurnInput(itemID: ItemID("itm_w"), text: "Create the file hello.txt in the current directory with the exact content hi, using the Write tool. Then stop.")
        try await session.startTurn(TurnStart(turnID: TurnID("tun_w"), input: [input], selection: selection, runtimeMode: .supervised))
        var sawPermission = false, sawToolItem = false, completed = false
        let deadline = Date().addingTimeInterval(120)
        while !completed, Date() < deadline {
            guard let event = await iterator.next() else { break }
            switch event.event {
            case .requestOpened(let request):
                if request.kind == .fileChangeApproval || request.kind == .permissionApproval {
                    sawPermission = true
                    #expect(!request.options.isEmpty)
                    let accept = request.options.first { $0.kind == .accept } ?? request.options.first!
                    try await session.respond(nativeRequestID: request.nativeID, kind: request.kind,
                                              decision: RequestDecision(kind: accept.kind, optionID: accept.id))
                }
            case .itemStarted(let item) where item.kind == .fileChange: sawToolItem = true
            case .itemCompleted(let item) where item.kind == .fileChange: sawToolItem = true
            case .turnCompleted: completed = true
            default: break
            }
        }
        #expect(sawPermission)
        #expect(sawToolItem)
        #expect(completed)
        #expect(FileManager.default.fileExists(atPath: workspace + "/hello.txt"))
        await session.close()

        // Resume in a new session object against the same native id.
        let resumed = try await driver.openSession(SessionRequest(threadID: ThreadID("thr_live2"), sessionID: SessionID("ses_live3"), instanceID: instance,
                                                                  workspacePath: workspace, selection: selection,
                                                                  runtimeMode: .supervised, resumeNativeSessionID: nativeID, systemInstructions: nil, environment: environment))
        var iterator2 = resumed.events.makeAsyncIterator()
        guard let ready2 = await iterator2.next(), case let .sessionReady(id2) = ready2.event else { Issue.record("no resume ready"); return }
        #expect(id2 == nativeID)
        _ = id2
        await resumed.close()
    }
}
