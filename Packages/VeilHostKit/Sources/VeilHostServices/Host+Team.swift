import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

/// The VP calls of one feature, with exactly the host services they use.
struct TeamRoutes: Sendable {
    let blobs: Blobs
    let dataDirectory: String
    let eventRules: EventRuleWatcher
    let processor: CommandProcessor
    let proposalGate: KeyedLock<ItemID>
    let scheduledTasks: ScheduledTaskService
    let store: EngineStore
    let team: TeamService

    init(_ host: HostContext) {
        blobs = host.blobs
        dataDirectory = host.dataDirectory
        eventRules = host.eventRules
        processor = host.processor
        proposalGate = host.proposalGate
        scheduledTasks = host.scheduledTasks
        store = host.store
        team = host.team
    }

    /// Routes for chatCreate, chatDelete, chatReset, chatUpdate, memberDelete, memberPut, memoryGet, memoryPut, memoryRevert, proposalAnswer, ruleDelete, rulePut, ruleRun, teamCreatePresets.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.teamCreatePresets) { host, request, call in try await Self(host).handleTeamCreatePresets(request, call) }
        routes.on(.memberPut) { host, request, call in try await Self(host).handleMemberPut(request, call) }
        routes.on(.memberDelete) { host, request, call in try await Self(host).handleMemberDelete(request, call) }
        routes.on(.chatCreate) { host, request, call in try await Self(host).handleChatCreate(request, call) }
        routes.on(.chatUpdate) { host, request, call in try await Self(host).handleChatUpdate(request, call) }
        routes.on(.chatReset) { host, request, call in try await Self(host).handleChatReset(request, call) }
        routes.on(.chatDelete) { host, request, call in try await Self(host).handleChatDelete(request, call) }
        routes.on(.memoryGet) { host, request, call in try await Self(host).handleMemoryGet(request, call) }
        routes.on(.memoryPut) { host, request, call in try await Self(host).handleMemoryPut(request, call) }
        routes.on(.memoryRevert) { host, request, call in try await Self(host).handleMemoryRevert(request, call) }
        routes.on(.proposalAnswer) { host, request, call in try await Self(host).handleProposalAnswer(request, call) }
        routes.on(.rulePut) { host, request, call in try await Self(host).handleRulePut(request, call) }
        routes.on(.ruleDelete) { host, request, call in try await Self(host).handleRuleDelete(request, call) }
        routes.on(.ruleRun) { host, request, call in try await Self(host).handleRuleRun(request, call) }
    }

    func handleTeamCreatePresets(_ request: VPTeamPresetMembers, _ call: CallContext) async throws -> VPTeamPresetMembers {
        let receipt = AtomicHostReceipt<[VPTeamMember]>(op: .teamCreatePresets, commandID: call.commandID) { members in
            try VPTeamPresetMembers.with { $0.members = members }.serializedBytes()
        }
        let members = try await team.createPresets(request.members, receipt: receipt)
        return VPTeamPresetMembers.with { $0.members = members }
    }

    func handleMemberPut(_ request: VPMemberPutRequest, _ call: CallContext) async throws -> VPMemberResponse {
        let receipt = AtomicHostReceipt<VPTeamMember>(op: .memberPut, commandID: call.commandID) { member in
            try VPMemberResponse.with { $0.member = member }.serializedBytes()
        }
        let member = try await team.put(request, receipt: receipt)
        return VPMemberResponse.with { $0.member = member }
    }

    func handleMemberDelete(_ request: VPMemberDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let receipt = AtomicHostReceipt<Void>(op: .memberDelete, commandID: call.commandID) { _ in
            try VPEmpty().serializedBytes()
        }
        // The member's rules go with it: a rule is always someone's turn.
        let removedTasks = try await team.delete(request, receipt: receipt)
        await scheduledTasks.notifyRemoved(removedTasks)
        // MA-68: todo tasks assigned to a deleted member become unassigned.
        _ = try? await processor.submit(.task(.clearDeletedMember(memberID: request.memberID)), origin: .system)
        return VPEmpty()
    }

    func handleChatCreate(_ request: VPChatCreateRequest, _ call: CallContext) async throws -> VPChatResponse {
        let opening = request.initialMessage
        let initial = request.hasInitialMessage && (!opening.text.isEmpty || !opening.attachments.isEmpty)
            ? VPMap.message(opening, attachments: try blobs.resolve(opening.attachments, allowHostPaths: true,
                                                                     dataDirectory: DataDirectory(dataDirectory)))
            : nil
        let receipt = AtomicHostReceipt<VPChatResponse>(op: .chatCreate, commandID: call.commandID) { try $0.serializedBytes() }
        return try await team.create(request, initial: initial, receipt: receipt)
    }

    func handleChatUpdate(_ request: VPChatUpdateRequest, _ call: CallContext) async throws -> VPChatResponse {
        let (chat, removedTasks) = try await team.update(request)
        // A rule is always someone's turn: a member that left the chat takes its rules there along.
        await scheduledTasks.notifyRemoved(removedTasks)
        return VPChatResponse.with { $0.chat = chat; $0.threadID = chat.id }
    }

    func handleChatReset(_ request: VPChatResetRequest, _ call: CallContext) async throws -> VPEmpty {
        // A turn that just ended is still settling for a moment. The user
        // asked to start over right after it, so wait for that to finish
        // rather than call the chat busy.
        for attempt in 0..<30 {
            do {
                try await team.reset(request)
                return VPEmpty()
            } catch let error as DomainError where error.code == VPErrorCode.threadBusy && attempt < 29 {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw DomainError(VPErrorCode.threadBusy)
    }

    func handleChatDelete(_ request: VPChatDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let receipt = AtomicHostReceipt<Void>(op: .chatDelete, commandID: call.commandID) { _ in
            try VPEmpty().serializedBytes()
        }
        let removedTasks = try await team.delete(request, receipt: receipt)
        await scheduledTasks.notifyRemoved(removedTasks)
        return VPEmpty()
    }

    func handleMemoryGet(_ request: VPMemoryGetRequest, _ call: CallContext) async throws -> VPMemoryResponse {
        let memory = try await team.memory(memberID: request.memberID, projectID: request.projectID,
                                           compact: request.compact, before: request.beforeRevisionID)
        return VPMemoryResponse.with { $0.memory = memory }
    }

    func handleMemoryPut(_ request: VPMemoryPutRequest, _ call: CallContext) async throws -> VPMemoryResponse {
        let memory = try await team.put(request, byMember: false).memory
        return VPMemoryResponse.with { $0.memory = memory }
    }

    func handleMemoryRevert(_ request: VPMemoryRevertRequest, _ call: CallContext) async throws -> VPMemoryResponse {
        let memory = try await team.revert(request)
        return VPMemoryResponse.with { $0.memory = memory }
    }

    func handleProposalAnswer(_ request: VPProposalAnswerRequest, _ call: CallContext) async throws -> VPProposalAnswerResponse {
        let answer = try await answerProposal(request)
        return VPProposalAnswerResponse.with {
            if let task = answer.task { $0.task = task }
            if let rule = answer.eventRule { $0.eventRule = rule }
        }
    }

    func handleRulePut(_ request: VPRulePutRequest, _ call: CallContext) async throws -> VPRuleResponse {
        let receipt = AtomicHostReceipt<VPEventRule>(op: .rulePut, commandID: call.commandID) { rule in
            try VPRuleResponse.with { $0.rule = rule }.serializedBytes()
        }
        let rule = try await team.put(request, receipt: receipt)
        if rule.pauseReason == .unspecified {
            await eventRules.wake()
            await scheduledTasks.wakeScheduler()
        }
        return VPRuleResponse.with { $0.rule = rule }
    }

    func handleRuleDelete(_ request: VPRuleDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let receipt = AtomicHostReceipt<Void>(op: .ruleDelete, commandID: call.commandID) { _ in
            try VPEmpty().serializedBytes()
        }
        try await team.deleteEventRule(id: request.ruleID, receipt: receipt)
        return VPEmpty()
    }

    func handleRuleRun(_ request: VPRuleRunRequest, _ call: CallContext) async throws -> VPRuleResponse {
        let rule = try await eventRules.runNow(ruleID: request.ruleID)
        return VPRuleResponse.with { $0.rule = rule }
    }

    /// A proposed rule that was confirmed: a timed one, or one for events.
    struct AnsweredProposal: Sendable {
        var task: VPScheduledTask?
        var eventRule: VPEventRule?
    }

    private func existingProposalOutcome(status: String, made: String) async throws -> AnsweredProposal {
        guard status == "confirmed" else { return AnsweredProposal() }
        if made.hasPrefix(EventRuleWatcher.prefix) {
            return AnsweredProposal(eventRule: try await team.eventRule(id: String(made.dropFirst(EventRuleWatcher.prefix.count))))
        }
        return AnsweredProposal(task: try await scheduledTasks.get(id: made))
    }

    /// MA-56. A rule a member proposed starts here or never: confirming the
    /// card makes it from what the member wrote, dismissing it only closes
    /// the card. The host builds the rule, so the card and the rule agree.
    private func answerProposal(_ request: VPProposalAnswerRequest) async throws -> AnsweredProposal {
        guard let chatID = ThreadID(validating: request.chatID), let itemID = ItemID(validating: request.itemID) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "item_id"])
        }
        return try await proposalGate.withLock(key: itemID) {
            guard let item = try store.item(itemID)?.item else {
                throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
            }
            guard item.threadID == chatID, let card = item.notice, card.code == "rule.proposed" else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "item_id"])
            }
            // Answered before: say what became of it, and leave the card alone.
            if let status = card.args["status"] {
                return try await existingProposalOutcome(status: status, made: card.args["rule"] ?? "")
            }
            guard let thread = await processor.read({ $0.threads[chatID] }) else {
                throw DomainError(VPErrorCode.threadNotFound, ["thread": request.chatID])
            }
            guard thread.lifecycle != .archived else {
                throw DomainError(VPErrorCode.threadArchived, ["thread": request.chatID])
            }
            guard request.accept else {
                do {
                    _ = try await processor.submit(.chat(.proposalAnswer(chat: chatID, item: itemID, status: "dismissed", rule: "")), origin: .system)
                    return AnsweredProposal()
                } catch let error as DomainError where error.code == VPErrorCode.requestAlreadyResolved {
                    if let latest = try store.item(itemID)?.item, let status = latest.notice?.args["status"] {
                        return try await existingProposalOutcome(status: status, made: latest.notice?.args["rule"] ?? "")
                    }
                    throw error
                }
            }
            let memberID = card.args["member"] ?? ""
            guard let chat = try await team.chat(threadID: chatID), chat.memberIds.contains(memberID) else {
                throw DomainError(VPErrorCode.teamMemberNotFound, ["member": memberID])
            }
            let name = card.args["name"] ?? ""
            let instructions = card.args["instructions"] ?? ""
            let every = card.args["every"] ?? ""
            if let kind = VPEventKind(proposal: every) {
                // A rule for what happens in the repository (MA-57).
                let rule = try await team.put(.with {
                    $0.rule = .with {
                        $0.chatID = request.chatID
                        $0.memberID = memberID
                        $0.name = name
                        $0.instruction = instructions
                        $0.kind = kind
                        $0.branch = card.args["branch"] ?? ""
                    }
                })
                do {
                    _ = try await processor.submit(.chat(.proposalAnswer(chat: chatID, item: itemID, status: "confirmed", rule: EventRuleWatcher.source(rule.id))),
                                                   origin: .system)
                } catch let error as DomainError where error.code == VPErrorCode.requestAlreadyResolved {
                    try? await team.deleteEventRule(id: rule.id)
                    if let latest = try store.item(itemID)?.item, let status = latest.notice?.args["status"] {
                        return try await existingProposalOutcome(status: status, made: latest.notice?.args["rule"] ?? "")
                    }
                    throw error
                } catch {
                    try? await team.deleteEventRule(id: rule.id)
                    throw error
                }
                await eventRules.wake()
                await scheduledTasks.wakeScheduler()
                return AnsweredProposal(eventRule: rule)
            }
            guard let clock = HostToolDispatcher.clock(card.args["at"] ?? "") else {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": "card"])
            }
            var rule = VPScheduleRule()
            if every == "day" {
                rule.frequency = .daily
            } else {
                rule.frequency = .weekly
                rule.weekdays = (card.args["weekdays"] ?? "").split(separator: ",").compactMap { UInt32($0) }
            }
            guard rule.frequency == .daily || !rule.weekdays.isEmpty else {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["reason": "weekdays"])
            }
            rule.hour = UInt32(clock.hour)
            rule.minute = UInt32(clock.minute)
            let task = try await scheduledTasks.create(.with {
                $0.threadID = request.chatID
                $0.memberID = memberID
                $0.name = name
                $0.instructions = instructions
                $0.rule = rule
            })
            do {
                _ = try await processor.submit(.chat(.proposalAnswer(chat: chatID, item: itemID, status: "confirmed", rule: task.id)), origin: .system)
            } catch let error as DomainError where error.code == VPErrorCode.requestAlreadyResolved {
                try? await scheduledTasks.delete(id: task.id)
                if let latest = try store.item(itemID)?.item, let status = latest.notice?.args["status"] {
                    return try await existingProposalOutcome(status: status, made: latest.notice?.args["rule"] ?? "")
                }
                throw error
            } catch {
                try? await scheduledTasks.delete(id: task.id)
                throw error
            }
            return AnsweredProposal(task: task)
        }
    }
}

extension VPEventKind {
    /// The `every` a member writes to propose an event rule; nil for a timed one.
    init?(proposal every: String) {
        switch every {
        case "pr_merged": self = .prMerged
        case "ci_failed": self = .ciFailed
        default: return nil
        }
    }
}
