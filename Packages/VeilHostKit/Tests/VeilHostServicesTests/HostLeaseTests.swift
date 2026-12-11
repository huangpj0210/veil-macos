import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
@testable import VeilHostServices

@Suite struct HostLeaseTests {
    @Test func anotherSocketCannotRecoverTheLiveDatabase() async throws {
        let fixture = Fixture()
        let original = try await fixture.start()
        var configuration = fixture.configuration()
        configuration.socketPath = fixture.socket + ".other"
        do {
            let duplicate = try await VeilHost.start(configuration)
            await duplicate.shutdown()
            Issue.record("another writer took over a live database")
        } catch let error as POSIXError {
            #expect(error.code == .EAGAIN)
        }
        let client = try await fixture.client()
        client.close()
        await original.shutdown()
        let replacement = try await fixture.start()
        #expect(replacement.hostID == original.hostID)
        await original.shutdown()
        let reconnected = try await fixture.client()
        reconnected.close()
        await replacement.shutdown()
    }

    #if DEBUG
    @Test func onlyANewerDifferentHostAtTheSameEndpointCanRequestRetirement() throws {
        let stamp = try #require(ProcessStamp.current(pid: ProcessInfo.processInfo.processIdentifier))
        func build(_ id: String, _ time: Double, socket: String = "one") -> DevelopmentHost.Build {
            .init(fingerprint: id, date: Date(timeIntervalSince1970: time), socket: socket, process: stamp)
        }
        let current = build("a", 2)
        #expect(!build("a", 3).supersedes(current))
        #expect(!build("b", 1).supersedes(current))
        #expect(!build("b", 3, socket: "two").supersedes(current))
        #expect(build("b", 3).supersedes(current))
    }

    @Test func noRetirementDuringAnInFlightCallOrOpenApproval() async throws {
        let fixture = Fixture()
        let host = try await fixture.start()
        defer { Task { await host.shutdown() } }
        #expect(host.context.developmentCalls.enter())
        #expect(await !host.prepareDevelopmentRetirement())
        host.context.developmentCalls.leave()
        let client = try await fixture.client()
        defer { client.close() }
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(providers.providers.first { $0.driver == "replay" }).id
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection.instanceID = instance
            $0.runtimeMode = .supervised
            $0.initialMessage.text = "Wait for approval"
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = created.threadID })
        let model = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { !$0.openRequests.isEmpty })
        #expect(await !host.prepareDevelopmentRetirement())
        let request = try #require(model.openRequests.first)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        _ = try await follow(stream.items, into: model, apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { $0.turns[created.turnID]?.status == .completed })
        for _ in 0..<100 {
            if await host.prepareDevelopmentRetirement() {
                #expect(!host.context.developmentCalls.enter())
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("idle host did not yield")
    }
    #endif
}
