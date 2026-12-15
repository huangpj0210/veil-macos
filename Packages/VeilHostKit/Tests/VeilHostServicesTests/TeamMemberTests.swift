import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

/// MA-50. Member profiles are global, while sessions and notes belong to
/// individual conversations and projects respectively.
extension TeamEndToEndTests {
    private func save(_ member: VPTeamMember, on client: VPClient) async throws -> VPTeamMember {
        let reply: VPMemberResponse = try await client.call(.memberPut, VPMemberPutRequest.with { $0.member = member })
        return reply.member
    }

    @Test func presetsCommitAsOneOrderedTeamOrNothing() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let rig = try await start(fixture, (TeamRecordingDriver(kind: "replay"), TeamRecordingDriver(kind: "other")))
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        let names = ["Lead", "Developer", "Tester", "Reviewer"]
        let request = VPTeamPresetMembers.with {
            $0.members = names.enumerated().map { index, name in
                .with {
                    $0.name = name
                    $0.duty = "Duty for " + name
                    $0.handbook = "Handbook for " + name
                    $0.avatar = ["hare", "cat", "tortoise", "bird"][index]
                    $0.selection.instanceID = rig.instances[index % 2]
                    $0.ceiling = TeamPlan.presetCeiling
                    $0.canDelegate = true
                }
            }
        }
        let stream = client.subscribe(.teamSubscribe)
        var updates = stream.items.makeAsyncIterator()
        let initial = try #require(try await updates.next())
        #expect(try VPTeamUpdate(serializedBytes: initial.payload).kind == .snapshot(VPTeamSnapshot()))
        var invalid = request
        invalid.members[3].name = " léad "
        await #expect(throws: VPRemoteError(code: VPErrorCode.invalidArgument, args: ["field": "name", "reason": "taken"])) {
            let _: VPTeamPresetMembers = try await client.call(.teamCreatePresets, invalid)
        }
        #expect(try await snapshot(client).members.isEmpty)
        let id = TypeID.make("cmd")
        let result: VPTeamPresetMembers = try await client.call(.teamCreatePresets, request, commandID: id)
        #expect(result.members.map(\.name) == names)
        #expect(result.members.map(\.sort) == [1, 2, 3, 4])
        #expect(Set(result.members.map(\.id)).count == 4)
        #expect(result.members.allSatisfy { $0.revision == 1 && $0.effectiveCeiling == TeamPlan.presetCeiling })
        let event = try #require(try await updates.next())
        #expect(try VPTeamUpdate(serializedBytes: event.payload).delta.members == result.members)
        let again: VPTeamPresetMembers = try await client.call(.teamCreatePresets, request, commandID: id)
        #expect(again == result)
        #expect(await failure {
            let _: VPTeamPresetMembers = try await client.call(.teamCreatePresets, request)
        } == VPErrorCode.invalidArgument)
        #expect(try await snapshot(client).members == result.members)
    }

    @Test func changingModelKeepsTheMemberAndProjectNotesInEachGroup() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [[.message(id: "m", text: "Ready.")]], models: [
            ModelInfo(id: "first", isDefault: true), ModelInfo(id: "second", efforts: ["low", "high"]),
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: script), TeamRecordingDriver(kind: "other"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        var lead = try await member(client, name: "Fox", duty: "plans", handbook: "Always plan first.", instance: rig.instances[0])
        let tester = try await member(client, name: "Bee", duty: "tests", handbook: "", instance: rig.instances[1])
        var groups: [VPChatResponse] = []
        for label in ["North", "South"] {
            let path = fixture.directory + "/" + label
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
            let opening = try await group(client, project: project.projectID, fox: lead, tester: tester, opening: "Plan for " + label)
            _ = try await settle(client, opening.threadID, opening.turnID)
            groups.append(opening)
            let _: VPMemoryResponse = try await client.call(.memoryPut, VPMemoryPutRequest.with {
                $0.memberID = lead.id
                $0.projectID = project.projectID
                $0.text = "Note for " + label
                $0.expectedRevisionID = 0
            })
        }

        lead.selection.model = "second"
        lead.avatar = "cat"
        lead.color = "#2B6CD9"
        let edited = try await save(lead, on: client)
        #expect(edited.id == lead.id)
        #expect(edited.revision == lead.revision + 1)
        #expect(edited.createdAtMs == lead.createdAtMs)
        let team = try await snapshot(client)
        #expect(team.members.first == edited)
        #expect(team.chats.count == 2)
        for (i, group) in groups.enumerated() {
            let message = try await say(client, group.threadID, "Continue")
            let model = try await settle(client, group.threadID, message.turnID)
            #expect(model.turns[message.turnID]?.memberID == lead.id)
            #expect(model.turns[message.turnID]?.selection.model == "second")
            let session = try #require(agents.fox.opened.last)
            #expect(!session.resumed)
            let brief = try #require(session.instructions)
            #expect(brief.contains(lead.handbook))
            #expect(brief.contains("Note for " + group.chat.title))
            #expect(!brief.contains("Note for " + groups[1 - i].chat.title))
            #expect(agents.fox.spoken.last?.background.first?.contains("Plan for " + group.chat.title) == true)
        }
        #expect(agents.fox.opened.count == 4)
        // An effort adjustment and a spare agent leave the current model in place.
        var tuned = edited
        tuned.selection.options[VPSelectionOption.effort] = "low"
        tuned.fallbacks = [tester.selection]
        let saved = try await save(tuned, on: client)
        #expect(saved.revision == edited.revision)
        let next = try await say(client, groups[0].threadID, "One more thing")
        _ = try await settle(client, groups[0].threadID, next.turnID)
        #expect(agents.fox.opened.count == 4)
        #expect(agents.fox.spoken.last?.background.isEmpty == true)
    }

    @Test func aReturningTaskUsesItsOwnersNewPermissionLimit() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let delegating = ReplayScript(turns: [
            [.tool(id: "work", name: "veil_delegate_task", arguments: #"{"task":"Check the plan","member":"Bee"}"#)],
            [.message(id: "done", text: "Reviewed.")],
        ])
        let worker = ReplayScript(turns: [[.command(id: "wait", command: "ls", approval: true, exitCode: 0, output: "")]])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: delegating), TeamRecordingDriver(kind: "other", script: worker))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        var lead = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0], ceiling: .fullAccess)
        _ = try await member(client, name: "Bee", duty: "tests", handbook: "", instance: rig.instances[1], ceiling: .supervised)
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = lead.id
            $0.initialMessage.text = "Check the plan"
        })
        _ = try await settle(client, chat.threadID, chat.turnID)
        let tasks: VPDelegationList = try await client.call(.delegationList, VPDelegationListRequest.with { $0.threadID = chat.threadID })
        let child = try #require(tasks.children.first)
        let apply: @Sendable (inout ThreadModel, VPClient.StreamItem) throws -> Void = { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = child.id })
        let waiting = try await follow(stream.items, into: ThreadModel(), apply: apply, until: { !$0.openRequests.isEmpty })
        let approval = try #require(waiting.openRequests.first)
        lead.ceiling = .supervised
        lead.canDelegate = false
        let edited = try await save(lead, on: client)
        #expect(edited.revision == lead.revision)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = approval.id
            $0.decision = .with { $0.kind = .accept; $0.optionID = "accept" }
        })
        let parent = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        _ = try await follow(parent.items, into: ThreadModel(), apply: apply, until: {
            $0.turns.values.contains { $0.cause.kind == .delegationReturn && $0.status == .completed }
        })
        #expect(agents.fox.spoken.map(\.mode) == [.fullAccess, .supervised])
        let opened = agents.fox.opened
        try #require(opened.count == 2)
        #expect(opened[0].tools.isSuperset(of: ["veil_delegate_task", "veil_member_ask"]))
        #expect(opened[1].resumed)
        #expect(opened[1].tools.isDisjoint(with: ["veil_delegate_task", "veil_member_ask"]))
        #expect(opened[1].tools.contains("veil_memory_write"))
    }

    @Test func loweringPermissionsAlsoCapsMessagesAlreadyInTheQueue() async throws {
        let fixture = Fixture()
        defer { cleanup(fixture) }
        let script = ReplayScript(turns: [
            [.question(id: "q", text: "Continue?", options: ["Yes"])],
            [.message(id: "m", text: "Ready.")],
        ])
        let agents: Agents = (TeamRecordingDriver(kind: "replay", script: script), TeamRecordingDriver(kind: "other"))
        let rig = try await start(fixture, agents)
        defer { Task { await rig.host.shutdown() } }
        let client = rig.client
        defer { client.close() }
        var member = try await member(client, name: "Fox", duty: "plans", handbook: "", instance: rig.instances[0], ceiling: .fullAccess)
        let chat: VPChatResponse = try await client.call(.chatCreate, VPChatCreateRequest.with {
            $0.kind = .direct
            $0.memberID = member.id
            $0.initialMessage.text = "Plan"
        })
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = chat.threadID })
        let waiting = try await follow(stream.items, into: ThreadModel(), apply: { model, item in
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
        }, until: { !$0.openRequests.isEmpty })
        let question = try #require(waiting.openRequests.first)
        let next = try await say(client, chat.threadID, "One more thing")
        member.ceiling = .supervised
        member.canDelegate = false
        _ = try await save(member, on: client)
        let _: VPEmpty = try await client.call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = question.id
            $0.decision.kind = .answer
            $0.decision.answers = [.with { $0.questionID = "q"; $0.values = ["Yes"] }]
        })
        _ = try await settle(client, chat.threadID, next.turnID)
        #expect(agents.fox.spoken.map(\.mode) == [.fullAccess, .supervised])
        let id = try #require(TurnID(validating: next.turnID))
        let role = try #require(await rig.host.context.processor.read { $0.turns[id]?.role })
        #expect(role.ceiling == .supervised)
        #expect(role.member?.canDelegate == false)
        #expect(agents.fox.opened.last?.tools.isDisjoint(with: ["veil_delegate_task", "veil_member_ask"]) == true)
    }
}

@Suite struct TeamMemberTests {
    @Test func aMemberNeedsAnAgentWithinItsCeilingAndTasksHonorBothLimits() throws {
        let primary = InstanceRecord(id: .make(), driver: "full", authMode: .vendorCLI, state: .ready,
                                     capabilities: .init(permissionModes: [.fullAccess]), models: [])
        let spare = InstanceRecord(id: .make(), driver: "limited", authMode: .vendorCLI, state: .ready,
                                   capabilities: .init(permissionModes: [.supervised]), models: [])
        let instances = [primary.id: primary, spare.id: spare]
        var member = VPTeamMember.with {
            $0.name = "Fox"
            $0.selection.instanceID = primary.id.rawValue
            $0.ceiling = .autoAcceptEdits
        }
        #expect(throws: DomainError(VPErrorCode.providerUnsupportedMode, ["driver": primary.driver, "mode": "autoAcceptEdits"])) {
            try TeamService.validate(member, among: [], instances: instances)
        }
        member.fallbacks = [.with { $0.instanceID = spare.id.rawValue }]
        try TeamService.validate(member, among: [], instances: instances)
        let fallback = try TeamService.assign(member, instances: instances, now: Date())
        #expect(fallback.fallback && fallback.ceiling == .supervised)
        #expect(TeamService.decorate([member], instances: instances, now: Date()).first?.effectiveCeiling == .supervised)

        member.ceiling = .fullAccess
        let task = try TeamService.task(for: member, below: .autoAcceptEdits, instances: instances, now: Date(), isolated: true)
        #expect(task.selection.instance == spare.id)
        #expect(task.fallback && task.isolated && task.ceiling == .supervised)
    }
}
