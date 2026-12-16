import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
@testable import VeilHostServices

struct TeamNoopObserver: ProcessObserver {
    func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
    func exited(_ stamp: ProcessStamp) {}
}

/// A replay agent that keeps what it was told: the instructions each of its
/// sessions opened with, and what each turn was given.
final class TeamRecordingDriver: ProviderDriver, @unchecked Sendable {
    struct Opened: Sendable, Equatable {
        var instructions: String?
        var resumed: Bool
        var tools: Set<String>
        var mode: RuntimeMode
    }

    struct Spoken: Sendable, Equatable {
        var message: String
        var mode: RuntimeMode
        /// Background blocks that went ahead of the message, in order (a handoff, a team update).
        var background: [String]
    }

    typealias Log = OSAllocatedUnfairLock<(opened: [Opened], spoken: [Spoken])>

    let kind: String
    private let replay: ReplayDriver
    private let log: Log
    private let turnsBySession = OSAllocatedUnfairLock(initialState: [SessionID: Int]())

    /// `script` replaces the plain reply, so a turn can call a host tool.
    init(kind: String, script: ReplayScript? = nil) {
        self.kind = kind
        // A plain reply, so a turn ends on its own in every permission mode.
        replay = ReplayDriver(script: script ?? ReplayScript(turns: [[.message(id: "m1", text: "Noted.")]]), pace: .milliseconds(1), kind: kind)
        log = OSAllocatedUnfairLock(initialState: ([], []))
    }

    var descriptor: DriverDescriptor { replay.descriptor }
    var opened: [Opened] { log.withLock { $0.opened } }
    var spoken: [Spoken] { log.withLock { $0.spoken } }

    func probe(_ context: ProbeContext) async -> ProbeResult { await replay.probe(context) }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        log.withLock {
            $0.opened.append(Opened(instructions: request.systemInstructions, resumed: request.resumeNativeSessionID != nil,
                                    tools: request.mcp?.builtinTools ?? [], mode: request.runtimeMode))
        }
        // ReplaySession starts at frame zero on each open. Model a real
        // resume when a permission change refreshes a cached tool catalog.
        var driver = replay
        let id = request.sessionID
        if request.resumeNativeSessionID != nil, var script = replay.script, !script.turns.isEmpty {
            let index = turnsBySession.withLock { $0[id, default: 0] } % script.turns.count
            script.turns = Array(script.turns[index...] + script.turns[..<index])
            driver = ReplayDriver(script: script, pace: .milliseconds(1), kind: kind)
        }
        return TeamRecordingSession(base: try await driver.openSession(request), log: log) { [turnsBySession] in
            turnsBySession.withLock { $0[id, default: 0] += 1 }
        }
    }
}

final class TeamRecordingSession: ProviderSession, @unchecked Sendable {
    let capabilities: Capabilities
    let events: AsyncStream<SessionEvent>
    private let base: any ProviderSession
    private let log: TeamRecordingDriver.Log

    private let onTurn: @Sendable () -> Void

    init(base: any ProviderSession, log: TeamRecordingDriver.Log, onTurn: @escaping @Sendable () -> Void) {
        self.onTurn = onTurn
        self.base = base
        self.capabilities = base.capabilities
        self.events = base.events
        self.log = log
    }

    func startTurn(_ turn: TurnStart) async throws {
        log.withLock {
            $0.spoken.append(.init(message: turn.input.filter { $0.handoffFrom == nil }.map(\.text).joined(separator: "\n"),
                                  mode: turn.runtimeMode,
                                  background: turn.input.compactMap { $0.handoffFrom != nil ? $0.text : nil }))
        }
        try await base.startTurn(turn)
        onTurn()
    }

    func setRuntimeMode(_ mode: RuntimeMode) async throws { try await base.setRuntimeMode(mode) }
    func steer(_ input: TurnInput) async throws { try await base.steer(input) }
    func interrupt() async throws { try await base.interrupt() }
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {
        try await base.respond(nativeRequestID: nativeRequestID, kind: kind, decision: decision)
    }
    func close() async { await base.close() }
}

/// MA-50…MA-51 over the socket, with two replay agents as the members' agents:
/// a message reaches the member it names or the lead, each member is told who
/// it is and who else is there, and the team outlives the host.
@Suite(.serialized) struct TeamEndToEndTests {
    typealias Agents = (fox: TeamRecordingDriver, tester: TeamRecordingDriver)

    func configuration(_ fixture: Fixture, _ agents: Agents) -> VeilHost.Configuration {
        VeilHost.Configuration(dataDirectory: fixture.directory, socketPath: fixture.socket, worktreesRoot: "\(fixture.directory)/worktrees",
                               scratchRoot: "\(fixture.directory)/scratch", drivers: [agents.fox, agents.tester], resolveLoginShell: false,
                               appVersion: "test", probeOnStart: false)
    }

    func start(_ fixture: Fixture, _ agents: Agents,
                      tune: (inout VeilHost.Configuration) -> Void = { _ in }) async throws -> (host: VeilHost, client: VPClient, instances: [String]) {
        var config = configuration(fixture, agents)
        tune(&config)
        let host = try await VeilHost.start(config)
        try await host.probeProviders()
        let client = try await fixture.client()
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let instances = try [agents.fox, agents.tester].map { agent in
            try #require(providers.providers.first { $0.driver == agent.kind }?.id)
        }
        return (host, client, instances)
    }

    func member(_ client: VPClient, name: String, duty: String, handbook: String, instance: String,
                        ceiling: VPRuntimeMode = .autoAcceptEdits) async throws -> VPTeamMember {
        let response: VPMemberResponse = try await client.call(.memberPut, VPMemberPutRequest.with {
            $0.member = .with {
                $0.name = name
                $0.duty = duty
                $0.handbook = handbook
                $0.selection = .with { $0.instanceID = instance }
                $0.ceiling = ceiling
                $0.canDelegate = true
            }
        })
        return response.member
    }

    func group(_ client: VPClient, project: String, fox: VPTeamMember, tester: VPTeamMember, opening: String) async throws -> VPChatResponse {
        try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .group
            $0.projectID = project
            $0.memberIds = [fox.id, tester.id]
            $0.leadMemberID = fox.id
            $0.initialMessage = .with { $0.text = opening }
        })
    }

    /// Waits until `turn` of the chat has ended, and returns what the client knows about the chat.
    func settle(_ client: VPClient, _ threadID: String, _ turnID: String) async throws -> ThreadModel {
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        return try await follow(stream.items, into: ThreadModel(), apply: apply, until: { $0.turns[turnID]?.status == .completed })
    }

    func say(_ client: VPClient, _ threadID: String, _ text: String, to member: String = "") async throws -> VPTurnSendResponse {
        try await client.call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = threadID
            $0.message = .with { $0.text = text }
            $0.memberID = member
        })
    }

    /// A fresh `team.subscribe` starts with a snapshot of the team as it is now.
    func snapshot(_ client: VPClient) async throws -> VPTeamSnapshot {
        let stream = client.subscribe(.teamSubscribe)
        var iterator = stream.items.makeAsyncIterator()
        let item = try #require(try await iterator.next())
        let update = try VPTeamUpdate(serializedBytes: item.payload)
        guard case let .snapshot(snapshot) = update.kind else {
            Issue.record("Expected the team snapshot before any deltas")
            throw CancellationError()
        }
        return snapshot
    }

    /// The error code a call fails with, or nil when it succeeds.
    func failure(_ body: () async throws -> Void) async -> String? {
        do { try await body(); return nil } catch let error as VPRemoteError { return error.code } catch { return nil }
    }

    func cleanup(_ fixture: Fixture) {
        try? FileManager.default.removeItem(atPath: fixture.directory)
        try? FileManager.default.removeItem(atPath: fixture.socket)
    }

    @Test func aMessageReachesTheMemberItNamesAndNobodyElseIsToldOtherwise() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        let host = rig.host
        defer { Task { await host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans and decides", handbook: "Always write a plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "breaks things on purpose", handbook: "Never trust a green build.",
                                      instance: rig.instances[1])
        let team = try await snapshot(client)
        #expect(team.members.map(\.name) == ["Fox", "Tester"])
        #expect(team.members.map(\.effectiveCeiling) == [.autoAcceptEdits, .autoAcceptEdits])
        #expect(team.chats.isEmpty)

        // A message that names nobody goes to the lead.
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Plan the release")
        #expect(chat.chat.title == "repo")
        #expect(chat.chat.leadMemberID == fox.id)
        #expect(!chat.turnID.isEmpty)
        var model = try await settle(client, chat.threadID, chat.turnID)
        #expect(model.thread?.chatKind == .group)
        #expect(model.thread?.memberID == fox.id)
        #expect(model.thread?.projectID == project.projectID)
        #expect(model.turns[chat.turnID]?.memberID == fox.id)
        #expect(model.turns[chat.turnID]?.cause.kind == .lead)
        #expect(agents.tester.spoken.isEmpty)
        let lead = try #require(agents.fox.opened.first)
        #expect(lead.resumed == false)
        let brief = try #require(lead.instructions)
        #expect(brief.contains("You are \"Fox\", the team's plans and decides, in the team conversation \"repo\"."))
        #expect(brief.contains("Always write a plan first."))
        #expect(brief.contains("You are the lead of this group."))
        #expect(brief.contains("assign concrete tasks to named teammates"))
        #expect(brief.contains("Tester — breaks things on purpose"))
        #expect(brief.contains("Never edit its files or switch branches here"))
        #expect(!brief.contains("veil_delegate_task"))
        #expect(lead.tools.isSuperset(of: ["veil_delegate_task", "veil_member_ask", "veil_memory_write", "veil_rule_propose"]))
        #expect(!lead.tools.contains { $0.hasPrefix("veil_schedule_") })
        #expect(agents.fox.spoken.map(\.message) == ["Plan the release"])
        #expect(agents.fox.spoken.first?.background.isEmpty == true)

        // One that names a member goes to that member, told what was said before.
        let named = try await say(client, chat.threadID, "@Tester check the plan", to: tester.id)
        model = try await settle(client, chat.threadID, named.turnID)
        #expect(model.turns[named.turnID]?.memberID == tester.id)
        #expect(model.turns[named.turnID]?.cause.kind == .mention)
        #expect(agents.fox.spoken.count == 1)
        #expect(agents.tester.spoken.map(\.message) == ["@Tester check the plan"])
        let caughtUp = try #require(agents.tester.spoken.first?.background.first)
        #expect(caughtUp.contains("User (to Fox): Plan the release"))
        #expect(!caughtUp.contains("## Original request"))
        let answer = try #require(agents.tester.opened.first?.instructions)
        #expect(answer.contains("You are \"Tester\", the team's breaks things on purpose, in the team conversation \"repo\"."))
        #expect(!answer.contains("You are the lead of this group."))
        #expect(answer.contains("Fox (lead) — plans and decides"))
        #expect(answer.contains("Never trust a green build."))

        // The lead comes back on the session it still has, and hears only what it missed, by name.
        let back = try await say(client, chat.threadID, "Go on")
        model = try await settle(client, chat.threadID, back.turnID)
        #expect(model.turns[back.turnID]?.memberID == fox.id)
        #expect(agents.fox.opened.count == 1)
        #expect(agents.fox.spoken.count == 2)
        #expect(agents.fox.spoken.last?.message == "Go on")
        let missed = try #require(agents.fox.spoken.last?.background.first)
        #expect(missed.contains("Agent (Tester):"))
        #expect(!missed.contains("Plan the release"))

        #expect(model.thread?.memberID == fox.id)
        let listed = try await snapshot(client)
        #expect(listed.chats.map(\.id) == [chat.threadID])
    }

    /// MA-52. A member hands a task to another member: it runs as that member
    /// in a worktree, is told who handed it out, and its result wakes the one
    /// who delegated, in the chat, under their own name.
    @Test func aTaskAMemberHandsOutRunsAsTheMemberNamedAndComesBack() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let handing = ReplayScript(turns: [
            [.tool(id: "t1", name: "veil_delegate_task",
                   arguments: #"{"task":"Add a regression test for the login page.","title":"Login regression test","member":"Tester"}"#),
             .message(id: "m1", text: "I asked Tester to add the test.")],
            [.message(id: "m1", text: "The test is in.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: handing), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "Plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "Test twice.", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Add a test for the login page")

        // The task ends and comes back to the lead, who then speaks again in the chat.
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let model = try await follow(stream.items, into: ThreadModel(), timeout: .seconds(60), apply: apply, until: { model in
            model.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed }
        })
        let returned = try #require(model.turns.values.first { $0.cause.kind == .delegationReturn })
        #expect(returned.memberID == fox.id)
        #expect(agents.fox.spoken.map(\.message).first == "Add a test for the login page")
        let woken = try #require(agents.fox.spoken.last?.message)
        #expect(woken.contains("Delegated task"))
        // What the task did reaches the lead as a referenced thread, under the member's name.
        #expect(woken.contains("Agent (Tester):"))
        let notice = try #require(model.order.compactMap { model.items[$0]?.notice }.first { $0.code == "role.returned" })
        #expect(notice.args["member"] == "Fox")

        // The task ran as Tester, in a worktree, told who handed it out and that nobody answers there.
        let childID = try #require(notice.args["thread"])
        var child = ThreadModel()
        for try await item in client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = childID }).items {
            try apply(&child, item)
            if child.hasSnapshot, !child.turns.isEmpty, child.turns.values.allSatisfy({ $0.status == .completed }) { break }
        }
        #expect(child.thread?.parentThreadID == chat.threadID)
        #expect(child.thread?.memberID == tester.id)
        #expect(child.thread?.title == "Login regression test")
        #expect(child.thread?.workspacePath.contains("/worktrees/") == true)
        let brief = try #require(agents.tester.opened.first?.instructions)
        #expect(brief.contains("You are \"Tester\", the team's tests, doing a task for the team."))
        #expect(brief.contains("Test twice."))
        #expect(brief.contains("Fox handed you this task in the team conversation \"repo\"."))
        #expect(brief.contains("made for this task"))
        #expect(brief.contains("Other tasks have separate worktrees."))
        #expect(brief.contains("pending integration checks"))
        let taskTools = try #require(agents.tester.opened.first?.tools)
        #expect(taskTools.contains("veil_thread_read"))
        #expect(taskTools.isDisjoint(with: ["veil_member_ask", "veil_memory_write", "veil_rule_propose"]))
        #expect(!brief.contains("You are the lead of this group"))
    }

    /// MA-53. A member asks another: the answer comes back as the tool's result
    /// from a thread of its own, the chat only shows one line for it, and
    /// nobody is woken up.
    @Test func aMemberAsksAnotherAndGetsOnlyAnAnswer() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let asking = ReplayScript(turns: [[
            .tool(id: "q1", name: "veil_member_ask", arguments: #"{"member":"Tester","question":"Which cases cover the login page?"}"#),
            .message(id: "m1", text: "Tester listed the cases."),
        ]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: asking), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "Plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "Test twice.", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Check the login tests")

        let model = try await settle(client, chat.threadID, chat.turnID)
        // The answer is the tool's result; it is not a task and wakes nobody.
        #expect(model.turns.count == 1)
        let call = try #require(model.items.values.first { $0.toolCall.tool == "veil_member_ask" })
        #expect(call.status == .completed)
        #expect(call.toolCall.resultSummary.contains("<veil_member_answer>"))
        #expect(call.toolCall.resultSummary.contains("Noted."))
        let exchange = try #require(model.order.compactMap { model.items[$0]?.notice }.first { $0.code == "member.exchange" })
        #expect(exchange.args["member"] == "Tester")
        let askedID = try #require(exchange.args["thread"])
        var asked = ThreadModel()
        for try await item in client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = askedID }).items {
            asked.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
            if asked.hasSnapshot, !asked.turns.isEmpty, asked.turns.values.allSatisfy({ $0.status == .completed }) { break }
        }
        #expect(asked.thread?.isQuestion == true)
        #expect(asked.thread?.parentThreadID == chat.threadID)
        #expect(asked.thread?.memberID == tester.id)
        #expect(asked.thread?.title == "Which cases cover the login page?")
        #expect(asked.thread?.workspacePath.contains("/worktrees/") == false)

        // The member asked is told who asked, that this is only an answer, and what was said before.
        let brief = try #require(agents.tester.opened.first?.instructions)
        #expect(brief.contains("answering a teammate's question."))
        #expect(brief.contains("Fox, another member of the team, asked you a question in the team conversation \"repo\"."))
        #expect(brief.contains("one message, then stop"))
        #expect(agents.tester.opened.first?.tools == ["veil_thread_read"])
        #expect(brief.contains("Test twice."))
        let seen = try #require(agents.tester.spoken.first?.message)
        #expect(seen.contains("Which cases cover the login page?"))
        #expect(seen.contains("User (to Fox): Check the login tests"))
        #expect(agents.fox.spoken.count == 1)
    }

    @Test func aMemberAsksAtMostThreeTimesInATurn() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let question = #"{"member":"Tester","question":"Are you sure?"}"#
        let asking = ReplayScript(turns: [[
            .tool(id: "q1", name: "veil_member_ask", arguments: question),
            .tool(id: "q2", name: "veil_member_ask", arguments: question),
            .tool(id: "q3", name: "veil_member_ask", arguments: question),
            .tool(id: "q4", name: "veil_member_ask", arguments: question),
            .message(id: "m1", text: "Done asking."),
        ]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: asking), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Check something")
        let model = try await settle(client, chat.threadID, chat.turnID)
        let calls = model.order.compactMap { model.items[$0] }.filter { $0.toolCall.tool == "veil_member_ask" }
        #expect(calls.map(\.status) == [.completed, .completed, .completed, .failed])
        #expect(calls.last?.toolCall.resultSummary.contains("too_many_questions") == true)
        let notices = model.order.compactMap { model.items[$0]?.notice }
        let exchanges = notices.filter { $0.code == "member.exchange" }
        #expect(exchanges.count == 3)
    }

    /// MA-54. A member writes to its notes: the chat shows the write, the next
    /// conversation it starts is told the note, a note is per project, and the
    /// user can undo the write.
    @Test func aMembersNoteIsShownToldNextTimeAndUndone() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        // The writes come in the second turn: a conversation that starts over
        // replays the first turn, and must not write again.
        let noting = ReplayScript(turns: [
            [.message(id: "m1", text: "Go on.")],
            [.tool(id: "n1", name: "veil_memory_write", arguments: #"{"text":"Login tests live in Tests/LoginTests.swift."}"#),
             .tool(id: "n2", name: "veil_memory_write", arguments: #"{"text":"Ask before deleting fixtures."}"#),
             .message(id: "m1", text: "Noted.")],
            [.message(id: "m1", text: "Still here.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: noting), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "Plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Remember where the login tests are")
        _ = try await settle(client, chat.threadID, chat.turnID)
        let writing = try await say(client, chat.threadID, "Write that down")
        let model = try await settle(client, chat.threadID, writing.turnID)

        // The chat shows each write.
        let writes = model.order.compactMap { model.items[$0]?.notice }.filter { $0.code == "memory.updated" }
        #expect(writes.count == 2)
        #expect(writes.first?.args["member"] == "Fox")
        #expect(writes.first?.args["text"] == "Login tests live in Tests/LoginTests.swift.")

        // The user reads the note: two lines, with the first version to undo back to.
        let read: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with { $0.memberID = fox.id; $0.projectID = project.projectID })
        #expect(read.memory.text == "Login tests live in Tests/LoginTests.swift.\nAsk before deleting fixtures.")
        #expect(read.memory.earlier.map(\.text) == ["Login tests live in Tests/LoginTests.swift."])
        #expect(read.memory.earlier.first?.byMember == true)
        // A direct chat has no project: that member keeps a separate general note.
        let general: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with { $0.memberID = fox.id })
        #expect(general.memory.text.isEmpty)

        // A conversation the member starts from here on is told the note.
        let _: VPEmpty = try await client.call(.chatReset, VPChatResetRequest.with { $0.chatID = chat.threadID })
        _ = try await settle(client, chat.threadID, chat.turnID)
        let fresh = try await say(client, chat.threadID, "Where are the login tests?")
        _ = try await settle(client, chat.threadID, fresh.turnID)
        #expect(agents.fox.opened.count == 2)
        let told = try #require(agents.fox.opened.last?.instructions)
        #expect(told.contains("Notes you keep for this project:\n- Login tests live in Tests/LoginTests.swift.\n- Ask before deleting fixtures."))

        // The user edits, and undoes: the note is what it was, and the next conversation hears that.
        let _: VPMemoryResponse = try await client.call(.memoryRevert, VPMemoryRevertRequest.with {
            $0.memberID = fox.id; $0.projectID = project.projectID; $0.expectedRevisionID = read.memory.revisionID
        })
        let back: VPMemoryResponse = try await client.call(.memoryGet, VPMemoryGetRequest.with { $0.memberID = fox.id; $0.projectID = project.projectID })
        #expect(back.memory.text == "Login tests live in Tests/LoginTests.swift.")
        #expect(back.memory.earlier.isEmpty)
        let _: VPEmpty = try await client.call(.chatReset, VPChatResetRequest.with { $0.chatID = chat.threadID })
        _ = try await settle(client, chat.threadID, fresh.turnID)
        let later = try await say(client, chat.threadID, "And the fixtures?")
        _ = try await settle(client, chat.threadID, later.turnID)
        let retold = try #require(agents.fox.opened.last?.instructions)
        #expect(retold.contains("- Login tests live in Tests/LoginTests.swift."))
        #expect(!retold.contains("Ask before deleting fixtures."))

    }

    @Test func startFreshAndANewHandbookMakeAMemberStartOver() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        var fox = try await member(client, name: "Fox", duty: "plans", handbook: "Plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "Test twice.", instance: rig.instances[1], ceiling: .supervised)
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Old topic")
        _ = try await settle(client, chat.threadID, chat.turnID)
        #expect(agents.fox.opened.first?.mode == .autoAcceptEdits)
        let second = try await say(client, chat.threadID, "More about it", to: tester.id)
        var model = try await settle(client, chat.threadID, second.turnID)
        // A member's ceiling is the mode its own session runs in.
        #expect(agents.tester.opened.first?.mode == .supervised)
        #expect(model.thread?.resetOrdinal == 0)

        // "Start fresh" keeps the timeline and makes every member start a new conversation.
        let _: VPEmpty = try await client.call(.chatReset, VPChatResetRequest.with { $0.chatID = chat.threadID })
        model = try await settle(client, chat.threadID, second.turnID)
        let reset = try #require(model.thread?.resetOrdinal)
        #expect(reset > 0)
        #expect(model.order.count >= 3)
        let fresh = try await say(client, chat.threadID, "New topic")
        _ = try await settle(client, chat.threadID, fresh.turnID)
        #expect(agents.fox.opened.count == 2)
        #expect(agents.fox.opened.last?.resumed == false)
        // Nothing from before the cut is repeated to the member.
        #expect(agents.fox.spoken.last?.background.isEmpty == true)
        #expect(agents.fox.spoken.last?.message == "New topic")

        // A new handbook starts another session and is what the member is told.
        fox.handbook = "Ask before planning."
        let edited: VPMemberResponse = try await client.call(.memberPut, VPMemberPutRequest.with { $0.member = fox })
        #expect(edited.member.revision == fox.revision + 1)
        fox = edited.member
        let told = try await say(client, chat.threadID, "Plan this")
        _ = try await settle(client, chat.threadID, told.turnID)
        #expect(agents.fox.opened.count == 3)
        #expect(agents.fox.opened.last?.instructions?.contains("Ask before planning.") == true)
        #expect(agents.fox.opened.last?.instructions?.contains("Plan first.") == false)

        // A new look does not: the conversation goes on where it was.
        fox.avatar = "owl"
        let restyled: VPMemberResponse = try await client.call(.memberPut, VPMemberPutRequest.with { $0.member = fox })
        #expect(restyled.member.revision == fox.revision)
        let same = try await say(client, chat.threadID, "And this")
        _ = try await settle(client, chat.threadID, same.turnID)
        #expect(agents.fox.opened.count == 3)
    }

    @Test func aDirectChatIsOneMembersConversationAndOutlivesTheHost() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        var rig = try await start(fixture, agents)
        let client = rig.client
        let fox = try await member(client, name: "Fox", duty: "assistant", handbook: "Keep it short.", instance: rig.instances[0])
        let opened: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = fox.id
            $0.initialMessage = .with { $0.text = "What is on my plate?" }
        })
        #expect(opened.chat.kind == .direct)
        #expect(opened.chat.projectID.isEmpty)
        #expect(opened.chat.memberID == fox.id)
        #expect(opened.chat.leadMemberID.isEmpty)
        #expect(opened.chat.title == "Fox")
        let model = try await settle(client, opened.threadID, opened.turnID)
        #expect(model.thread?.chatKind == .direct)
        #expect(model.thread?.projectID.isEmpty == true)
        #expect(model.turns[opened.turnID]?.cause.kind == .user)
        let brief = try #require(agents.fox.opened.first?.instructions)
        #expect(brief.contains("in a direct conversation with the user."))
        #expect(brief.contains("private scratch folder"))
        #expect(!brief.contains("The other members"))

        // Opening the member again continues the conversation it already has.
        let again: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = fox.id
        })
        #expect(again.threadID == opened.threadID)
        #expect(again.turnID.isEmpty)

        // MA-50. Changing the avatar alone keeps this member's native session.
        var profile = fox
        profile.avatar = "v1.cloud.grin.0"
        profile.color = "#59BBA4"
        let changed: VPMemberResponse = try await client.call(.memberPut, VPMemberPutRequest.with { $0.member = profile })
        #expect(changed.member.revision == fox.revision)

        // After a restart the team is still there and the member remembers.
        client.close()
        await rig.host.shutdown()
        rig = try await start(fixture, agents)
        let host = rig.host
        let restarted = rig.client
        defer { restarted.close() }
        defer { Task { await host.shutdown() } }
        let restored = try await snapshot(restarted)
        #expect(restored.members.map(\.id) == [fox.id])
        #expect(restored.members.first?.avatar == profile.avatar)
        #expect(restored.members.first?.color == profile.color)
        #expect(restored.chats.map(\.id) == [opened.threadID])
        let next = try await say(restarted, opened.threadID, "Remind me tomorrow")
        _ = try await settle(restarted, opened.threadID, next.turnID)
        #expect(agents.fox.opened.count == 2)
        #expect(agents.fox.opened.last?.resumed == true)
        #expect(agents.tester.spoken.isEmpty)

        // Deleting the member takes its conversation with it.
        let _: VPEmpty = try await restarted.call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = fox.id })
        let after = try await snapshot(restarted)
        #expect(after.members.isEmpty)
        #expect(after.chats.isEmpty)
        await #expect(throws: VPRemoteError(code: VPErrorCode.teamChatNotFound, args: ["chat": opened.threadID])) {
            let _: VPTurnSendResponse = try await say(restarted, opened.threadID, "Anyone?")
        }
    }

    @Test func aGroupWhoseLeadLeavesFollowsTheNextMember() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        let tester = try await member(client, name: "Tester", duty: "tests", handbook: "", instance: rig.instances[1])
        let chat = try await group(client, project: project.projectID, fox: fox, tester: tester, opening: "Plan it")
        _ = try await settle(client, chat.threadID, chat.turnID)

        let _: VPEmpty = try await client.call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = fox.id })
        let team = try await snapshot(client)
        #expect(team.members.map(\.id) == [tester.id])
        #expect(team.chats.map(\.leadMemberID) == [tester.id])
        #expect(team.chats.first?.memberIds == [tester.id])
        let next = try await say(client, chat.threadID, "Who is left?")
        let model = try await settle(client, chat.threadID, next.turnID)
        #expect(model.turns[next.turnID]?.memberID == tester.id)
        #expect(model.turns[next.turnID]?.cause.kind == .lead)
        #expect(agents.tester.spoken.last?.message == "Who is left?")
        // The removed member keeps its name on what it said before.
        #expect(model.turns[chat.turnID]?.memberID == fox.id)

        // A group cannot lose its last member.
        let _: VPEmpty = try await client.call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = tester.id })
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "member_id"])) {
            let _: VPTurnSendResponse = try await say(client, chat.threadID, "Nobody home?")
        }
    }

    @Test func theHostRefusesWhatCouldNeverRunOrBeAddressed() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let fox = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0])
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "name", "reason": "taken"])) {
            _ = try await member(client, name: " fox ", duty: "", handbook: "", instance: rig.instances[1])
        }
        #expect(await failure {
            _ = try await member(client, name: "Owl", duty: "", handbook: "", instance: "pin_01jf3q6z9ve2s8x4tqk5m7c0ff")
        } == VPErrorCode.providerNotFound)
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "project_id"])) {
            let _: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
                $0.kind = .group
                $0.memberIds = [fox.id]
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.teamMemberNotFound, args: ["member": "mem_missing"])) {
            let _: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
                $0.kind = .direct
                $0.memberID = "mem_missing"
            })
        }

        // An ordinary thread has no members to address.
        let thread: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.selection = .with { $0.instanceID = rig.instances[0] }
        })
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "member_id"])) {
            let _: VPTurnSendResponse = try await say(client, thread.threadID, "Hello", to: fox.id)
        }

        // A chat takes no role and no one-off route: its members bring their own model.
        let direct: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = fox.id
        })
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "role_id"])) {
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = direct.threadID
                $0.message = .with { $0.text = "Hello" }
                $0.route = .with { $0.instanceID = rig.instances[1] }
            })
        }
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "member_id"])) {
            let _: VPTurnSendResponse = try await say(client, direct.threadID, "Hello", to: "mem_missing")
        }
        #expect(agents.fox.spoken.isEmpty)
    }

}

extension TeamEndToEndTests {
    @Test func simultaneousFirstDirectChatsShareOneConversation() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other")))
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let fox = try await member(client, name: "Fox", duty: "", handbook: "", instance: rig.instances[0])
        let team = rig.host.context.team
        let responses = try await withThrowingTaskGroup(of: VPChatResponse.self) { group in
            for index in 0..<12 {
                group.addTask {
                    let request = VPChatCreateRequest.with { $0.kind = .direct; $0.memberID = fox.id }
                    return try await team.create(request, initial: index < 2 ? MessageInput(text: "Opening \(index)") : nil)
                }
            }
            var responses: [VPChatResponse] = []
            for try await response in group { responses.append(response) }
            return responses
        }
        let ids = Set(responses.map(\.threadID))
        #expect(ids.count == 1)
        let chats = try await snapshot(client).chats
        #expect(chats.count == 1)
        #expect(chats.first?.id == ids.first)
        let sent = responses.filter { !$0.turnID.isEmpty }
        #expect(Set(sent.map(\.turnID)).count == 2)
        for message in sent {
            _ = try await settle(client, message.threadID, message.turnID)
        }
        let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with { $0.threadID = chats[0].id })
        #expect(page.items.filter { $0.kind == .userMessage }.map(\.text).sorted() == ["Opening 0", "Opening 1"])
    }
}

extension TeamEndToEndTests {
    @Test func atomicChatAndMemberFailuresLeaveNoOrphans() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        let client = rig.client
        let team = rig.host.context.team
        let processor = rig.host.context.processor
        let member = try await member(client, name: "Fox", duty: "Review", handbook: "", instance: rig.instances[0])
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let group = VPChatCreateRequest.with { $0.kind = .group; $0.memberIds = [member.id]; $0.projectID = project.projectID }
        enum Injected: Error { case receipt }
        let count = await processor.read { $0.threads.count }
        let broken = AtomicHostReceipt<VPChatResponse>(op: .chatCreate, commandID: TypeID.make("cmd")) { _ in throw Injected.receipt }
        await #expect(throws: Injected.self) { try await team.create(group, initial: nil, receipt: broken) }
        #expect(await processor.read { $0.threads.count } == count)
        #expect(try await team.chats().isEmpty)
        let direct: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with { $0.kind = .direct; $0.memberID = member.id })
        let id = try #require(ThreadID(validating: direct.threadID))
        for op in [VPOperation.chatDelete, .memberDelete] {
            let broken = AtomicHostReceipt<Void>(op: op, commandID: TypeID.make("cmd")) { _ in throw Injected.receipt }
            await #expect(throws: Injected.self) {
                if op == .chatDelete {
                    _ = try await team.delete(VPChatDeleteRequest.with { $0.chatID = direct.threadID }, receipt: broken)
                } else {
                    _ = try await team.delete(VPMemberDeleteRequest.with { $0.memberID = member.id }, receipt: broken)
                }
            }
            #expect(try await team.chat(threadID: id) != nil)
            #expect(try await team.member(id: member.id) != nil)
            #expect(await processor.read { $0.threads[id]?.lifecycle } == .active)
        }
        client.close()
        await rig.host.shutdown()
    }

    @Test func teamReferencesAndReceiptsSurviveReconnection() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        let client = rig.client
        let put = VPMemberPutRequest.with {
            $0.member.name = "Reviewer"
            $0.member.selection.instanceID = rig.instances[0]
            $0.member.fallbacks = [.with { $0.instanceID = rig.instances[1] }]
            $0.member.ceiling = .autoAcceptEdits
        }
        let command = TypeID.make("cmd")
        let first: VPMemberResponse = try await client.call(.memberPut, put, commandID: command)
        for id in rig.instances {
            let code = await failure {
                let _: VPEmpty = try await client.call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = id })
            }
            #expect(code == VPErrorCode.providerInstanceInUse)
        }
        let direct: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct; $0.memberID = first.member.id
        })
        for lifecycle in [VPThreadLifecycle.done, .later, .archived] {
            let code = await failure { try await client.setLifecycle(thread: direct.threadID, lifecycle) }
            #expect(code == VPErrorCode.invalidArgument)
        }
        let id = try #require(ThreadID(validating: direct.threadID))
        _ = try await rig.host.context.processor.submit(.setLifecycle(threadID: id, lifecycle: .later, pinned: nil))
        let key = TypeID.make("cmd")
        let request = VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch; $0.selection.instanceID = rig.instances[0]
            $0.initialMessage.text = "Review"; $0.initialMessage.clientMessageID = key
        }
        let made: VPThreadCreateResponse = try await client.call(.threadCreate, request, commandID: key)
        _ = try await settle(client, made.threadID, made.turnID)
        client.close()
        await rig.host.shutdown()
        let next = try await start(fixture, agents)
        let retry: VPMemberResponse = try await next.client.call(.memberPut, put, commandID: command)
        #expect(retry.member.id == first.member.id)
        let replay: VPThreadCreateResponse = try await next.client.call(.threadCreate, request, commandID: key)
        #expect(made == replay)
        #expect(try await snapshot(next.client).chats.contains { $0.id == id.rawValue })
        try await next.client.setLifecycle(thread: id.rawValue, .active)
        #expect(await next.host.context.processor.read { $0.threads[id]?.lifecycle } == .active)
        next.client.close()
        await next.host.shutdown()
    }
}

extension TeamEndToEndTests {
    @Test func projectHistoryPagesBeforeFilteringAndGroupRetriesOnce() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let agents: Agents = (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "second"))
        let rig = try await start(fixture, agents)
        let client = rig.client
        let repo = try await fixture.repository()
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let reviewer = try await member(client, name: "Reviewer", duty: "Review", handbook: "", instance: rig.instances[0])
        let second = repo + "-other"
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        let other: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = second })
        for index in 0..<52 {
            let opened: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                $0.selection.instanceID = rig.instances[0]
                $0.projectID = index < 2 ? project.projectID : other.projectID
                $0.title = "Thread \(index)"
            })
            try await client.setLifecycle(thread: opened.threadID, .done)
        }
        var request = VPThreadListRequest.with { $0.group = .done; $0.projectID = project.projectID; $0.limit = 1 }
        let first: VPThreadListResponse = try await client.call(.threadList, request)
        #expect(first.threads.count == 1 && !first.nextPageToken.isEmpty)
        request.pageToken = first.nextPageToken
        let last: VPThreadListResponse = try await client.call(.threadList, request)
        #expect(last.threads.count == 1 && last.nextPageToken.isEmpty)
        #expect(first.threads.first?.id != last.threads.first?.id)
        #expect((first.threads + last.threads).allSatisfy { $0.projectID == project.projectID })

        let command = TypeID.make("cmd")
        let group = VPChatCreateRequest.with {
            $0.kind = .group; $0.memberIds = [reviewer.id]; $0.projectID = project.projectID
            $0.initialMessage.text = "Review"; $0.initialMessage.clientMessageID = command
        }
        let created: VPChatResponse = try await client.call(.chatCreate, group, commandID: command)
        _ = try await settle(client, created.threadID, created.turnID)
        client.close()
        await rig.host.shutdown()
        let restarted = try await start(fixture, agents)
        let replay: VPChatResponse = try await restarted.client.call(.chatCreate, group, commandID: command)
        #expect(replay == created)
        #expect(try await snapshot(restarted.client).chats.count == 1)
        #expect(agents.fox.spoken.count == 1)
        restarted.client.close()
        await restarted.host.shutdown()
    }
}
