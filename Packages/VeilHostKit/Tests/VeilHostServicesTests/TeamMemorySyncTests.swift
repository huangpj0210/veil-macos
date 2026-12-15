import Foundation
import Testing
import VeilClientRuntime
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

extension TeamEndToEndTests {
    @Test @MainActor func memberNoteWritesAndUndoReachAnAlreadyOpenTeamStore() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [
            [.message(id: "m1", text: "Ready.")],
            [.tool(id: "n1", name: "veil_memory_write", arguments: #"{"text":"From the member"}"#),
             .message(id: "m2", text: "Noted.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: script), TeamRecordingDriver(kind: "other"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let store = TeamStore()
        store.attach(client)
        defer { store.detach() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.hasSnapshot && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.hasSnapshot)
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = project.projectID
            $0.memberIds = [fox.id]
            $0.leadMemberID = fox.id
            $0.initialMessage = .with { $0.text = "Start" }
        })
        _ = try await settle(client, chat.threadID, chat.turnID)
        let saved: VPMemoryResponse = try await client.call(.memoryPut, VPMemoryPutRequest.with {
            $0.memberID = fox.id
            $0.projectID = project.projectID
            $0.text = "From the user"
            $0.expectedRevisionID = 0
        })
        store.apply(saved.memory)
        let writing = try await say(client, chat.threadID, "Write a note")
        _ = try await settle(client, chat.threadID, writing.turnID)
        let writeDeadline = ContinuousClock.now + .seconds(5)
        while store.memory(memberID: fox.id, projectID: project.projectID)?.text != "From the user\nFrom the member"
                && ContinuousClock.now < writeDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let updated = try #require(store.memory(memberID: fox.id, projectID: project.projectID))
        #expect(updated.text == "From the user\nFrom the member")
        #expect(updated.earlier.first?.text == "From the user")

        let _: VPMemoryResponse = try await client.call(.memoryRevert, VPMemoryRevertRequest.with {
            $0.memberID = fox.id
            $0.projectID = project.projectID
            $0.expectedRevisionID = updated.revisionID
        })
        let undoDeadline = ContinuousClock.now + .seconds(5)
        while store.memory(memberID: fox.id, projectID: project.projectID)?.text != "From the user"
                && ContinuousClock.now < undoDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.memory(memberID: fox.id, projectID: project.projectID)?.text == "From the user")
    }
}

extension TeamEndToEndTests {
    @Test func longLivedMemberMemory() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other")))
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let team = rig.host.context.team
        let body = String(repeating: "m", count: 16_000)
        try await team.pool.write { db in
            for index in 1...600 {
                try db.execute(sql: "INSERT INTO team_memory (member_id, text, created_at_ms, by_member) VALUES (?, ?, ?, ?)",
                               arguments: [fox.id, "\(index)\(body)", index, true])
            }
        }
        let compact: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with {
            $0.memberID = fox.id
            $0.compact = true
        })
        #expect(compact.memory.revisionID == 600 && compact.memory.latestWriteID == 600)
        #expect(compact.memory.earlier.map(\.id) == [599])
        #expect(compact.memory.moreEarlier)
        #expect(try compact.serializedData().count < 33_000)
        #expect(try await team.memoryText(memberID: fox.id, projectID: "") == "600" + body)

        // Unmodified clients retain full earlier revisions whenever they fit.
        // A history larger than a VP frame can be paged without losing any row.
        var ids: [Int64] = []
        var before: Int64 = 0
        repeat {
            let page: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with {
                $0.memberID = fox.id
                $0.beforeRevisionID = before
            })
            #expect(page.memory.revisionID == 600)
            ids += page.memory.earlier.map(\.id)
            if !page.memory.moreEarlier { break }
            let last = try #require(page.memory.earlier.last)
            try #require(before == 0 || last.id < before)
            before = last.id
        } while true
        #expect(ids == Array((Int64(1)...599).reversed()))
    }

    @Test func concurrentAppendsSerializeAndCompactUpdatesKeepTheUndoTarget() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other")))
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let team = rig.host.context.team
        let first = client.subscribe(.teamSubscribe)
        let second = client.subscribe(.teamSubscribe)
        var a = first.items.makeAsyncIterator()
        var b = second.items.makeAsyncIterator()
        for snapshot in [try await a.next(), try await b.next()] {
            let item = try #require(snapshot)
            #expect(try VPTeamUpdate(serializedBytes: item.payload).snapshot.members.map(\.id) == [fox.id])
        }

        let texts = (1...20).map { "Append \($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for text in texts {
                group.addTask {
                    _ = try await team.put(.with {
                        $0.memberID = fox.id
                        $0.projectID = project.projectID
                        $0.text = text
                    }, byMember: true, append: true)
                }
            }
            try await group.waitForAll()
        }
        for index in 0..<texts.count {
            let firstFrame = try #require(try await a.next())
            let secondFrame = try #require(try await b.next())
            let update = try #require(try VPTeamUpdate(serializedBytes: firstFrame.payload).delta.memories.first)
            let other = try #require(try VPTeamUpdate(serializedBytes: secondFrame.payload).delta.memories.first)
            #expect(update == other)
            #expect(update.revisionID == Int64(index + 1))
            #expect(update.earlier.count == min(1, index))
            #expect(update.moreEarlier == (index > 1))
        }
        let text = try await team.memoryText(memberID: fox.id, projectID: project.projectID)
        #expect(text.split(separator: "\n").map(String.init).sorted() == texts.sorted())
    }

    @Test func olderChatCannotUndoAnotherChatsWriteOrAnUnrelatedEdit() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [[
            .tool(id: "n1", name: "veil_memory_write", arguments: #"{"text":"Same prefix"}"#),
            .message(id: "m1", text: "Noted."),
        ]])
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay", script: script), TeamRecordingDriver(kind: "other")))
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "", handbook: "", instance: rig.instances[1])
        func write(_ text: String) async throws -> Int64 {
            let created = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: text)
            let model = try await settle(client, created.threadID, created.turnID)
            let item = try #require(model.timeline.first { $0.notice.code == "memory.updated" })
            return try #require(Int64(item.notice.args["revision"] ?? ""))
        }
        let first = try await write("One")
        let second = try await write("Two")
        #expect(second > first)
        #expect(await failure {
            let _: VPMemoryResponse = try await client.call(.memoryRevert, VPMemoryRevertRequest.with {
                $0.memberID = fox.id; $0.projectID = project.projectID
            })
        } == VPErrorCode.invalidArgument)
        #expect(await failure {
            let _: VPMemoryResponse = try await client.call(.memoryPut, VPMemoryPutRequest.with {
                $0.memberID = fox.id; $0.projectID = project.projectID; $0.text = "Missing revision"
            })
        } == VPErrorCode.invalidArgument)
        func undo(_ id: Int64) async throws -> VPMemory {
            let result: VPMemoryResponse = try await client.call(.memoryRevert, VPMemoryRevertRequest.with {
                $0.memberID = fox.id
                $0.projectID = project.projectID
                $0.expectedRevisionID = id
            })
            return result.memory
        }
        #expect(await failure { _ = try await undo(first) } == VPErrorCode.commandConflict)
        #expect(await failure {
            let _: VPMemoryResponse = try await client.call(.memoryPut, VPMemoryPutRequest.with {
                $0.memberID = fox.id
                $0.projectID = project.projectID
                $0.expectedRevisionID = first
                $0.text = "Stale save"
            })
        } == VPErrorCode.commandConflict)
        let restored = try await undo(second)
        #expect(restored.revisionID == first && restored.latestWriteID == second)
        #expect(restored.text == "Same prefix")
        #expect(await failure { _ = try await undo(second) } == VPErrorCode.commandConflict)
        let third = try await write("Three")
        let fourth = try await write("Four")
        let historical: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with {
            $0.memberID = fox.id
            $0.projectID = project.projectID
            $0.compact = true
            $0.beforeRevisionID = second + 1
        })
        #expect(historical.memory.revisionID == fourth)
        #expect(TeamPlan.noteState(second, in: historical.memory) == .undone)
        #expect(TeamPlan.noteState(first, in: historical.memory) == .earlier)
        _ = try await undo(fourth)
        _ = try await undo(third)
        let empty = try await undo(first)
        #expect(empty.revisionID == 0 && empty.latestWriteID == fourth && empty.text.isEmpty)
        #expect(await failure { _ = try await undo(first) } == VPErrorCode.commandConflict)
    }
}
