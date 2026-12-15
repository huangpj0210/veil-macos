import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite("Custom pipelines and external triggers (MA-45, MA-46)")
struct TriggerTests {
    @Test func listsCustomPipelinesAndFiresTriggerThread() async throws {
        let fixture = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }

        let repoPath = try await fixture.repository()
        let pipelinesDir = (repoPath as NSString).appendingPathComponent(".veil/pipelines")
        try FileManager.default.createDirectory(atPath: pipelinesDir, withIntermediateDirectories: true)
        try Data("""
        {"id":"sec-review","name":"Security Review","description":"Check auth","stages":["plan","review","verify"],"verifyCommand":"make check"}
        """.utf8).write(to: URL(fileURLWithPath: (pipelinesDir as NSString).appendingPathComponent("sec.json")))

        let host = try await fixture.start(script: ReplayScript(turns: [[.message(id: "m1", text: "Handled webhook trigger.")]]))
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }

        let projectResp: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = repoPath
        })

        let listed: VPCustomPipelineListResponse = try await client.call(.pipelineCustomList, VPCustomPipelineListRequest.with {
            $0.projectID = projectResp.projectID
        })
        #expect(listed.pipelines.count == 1)
        #expect(listed.pipelines[0].id == "sec-review")
        #expect(listed.pipelines[0].verifyCommand == "make check")

        let triggered: VPTriggerEventResponse = try await client.call(.triggerFire, VPTriggerEventRequest.with {
            $0.kind = "pr"
            $0.projectID = projectResp.projectID
            $0.title = "Fix token refresh race"
            $0.sourceRef = "PR #42"
            $0.body = "Please review concurrent refresh paths."
        })
        #expect(triggered.threadID.hasPrefix("thr_"))

        let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
            $0.threadID = triggered.threadID
        })
        let texts = page.items.map(\.text)
        #expect(texts.contains { $0.contains("[Trigger: pr] Fix token refresh race") && $0.contains("Reference: PR #42") })
    }
}
