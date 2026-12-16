import Foundation
import VeilClientRuntime
import VeilProtocol

/// What the member editor sheet is for.
enum MemberEditorTarget: Identifiable, Equatable {
    case create
    case duplicate(VPTeamMember)
    case edit(VPTeamMember)

    var id: String {
        switch self {
        case .create: "create"
        case let .duplicate(member): "duplicate:\(member.id)"
        case let .edit(member): member.id
        }
    }
}

/// A rule of a chat (MA-56, MA-57): one that runs on a schedule, or one that
/// runs when something happens in the project's repository. `newEvent` makes
/// one of those.
enum RuleTarget: Equatable {
    case timed(VPScheduledTask)
    case event(VPEventRule)
    case newEvent(VPEventKind)

    var id: String {
        switch self {
        case let .timed(rule): "timed:\(rule.id)"
        case let .event(rule): "event:\(rule.id)"
        case .newEvent: "event:new"
        }
    }
}

/// What confirming a proposed rule made.
enum AnsweredProposal: Equatable {
    case timed(VPScheduledTask)
    case event(VPEventRule)
    /// Nothing: the card was dismissed, or had been dismissed before.
    case nothing
}

/// Group and rule sheets presented from Chats.
enum TeamSheet: Identifiable, Equatable {
    case newGroup
    case groupSettings(VPTeamChat)
    /// A rule of a chat; nil makes a timed one (MA-56, MA-57).
    case rule(chat: VPTeamChat, target: RuleTarget?)

    var id: String {
        switch self {
        case .newGroup: "new-group"
        case let .groupSettings(chat): "settings:\(chat.id)"
        case let .rule(chat, target): "rule:\(chat.id):" + (target?.id ?? "new")
        }
    }
}

extension HostStore {
    /// Saves a member, making it when it has no id. The failure is the
    /// caller's to show.
    @discardableResult
    func save(member: VPTeamMember, commandID: String? = nil) async throws -> VPTeamMember {
        let response: VPMemberResponse = try await request(.memberPut, VPMemberPutRequest.with { $0.member = member }, commandID: commandID)
        team.apply(response.member)
        return response.member
    }

    /// Makes the four members a team starts from, each on the best agent
    /// there is (MA-50). The failure is the caller's to show.
    @discardableResult
    func createPresetTeam() async throws -> [VPTeamMember] {
        let agents = TeamPlan.teamAgents(Array(shell.providers.values))
        guard !agents.isEmpty else { throw VPRemoteError(code: VPErrorCode.providerNotFound, args: [:]) }
        let drafts = TeamPresets.all.enumerated().map { index, preset in
            VPTeamMember.with {
                $0.name = String(localized: preset.name)
                $0.duty = String(localized: preset.duty)
                $0.handbook = String(localized: preset.handbook)
                $0.avatar = preset.glyph
                $0.color = preset.color
                $0.selection = AgentsDirectory.defaultSelection(for: agents[index % agents.count])
                $0.ceiling = TeamPlan.presetCeiling
                $0.canDelegate = true
            }
        }
        let response: VPTeamPresetMembers = try await request(.teamCreatePresets, VPTeamPresetMembers.with { $0.members = drafts })
        team.apply(response.members)
        return response.members
    }

    func delete(memberID: String) async -> Bool {
        let result: VPEmpty? = await call(.memberDelete, VPMemberDeleteRequest.with { $0.memberID = memberID })
        if result != nil { team.applyDeleted(memberID: memberID) }
        return result != nil
    }

    /// Makes a chat. The failure is the caller's to show.
    @discardableResult
    func createChat(_ request: VPChatCreateRequest, commandID: String? = nil) async throws -> VPChatResponse {
        let response: VPChatResponse = try await self.request(.chatCreate, request, commandID: commandID)
        if response.hasChat { team.apply(response.chat) }
        return response
    }

    /// Opens a member's conversation with the user, making it the first time (MA-50).
    @discardableResult
    func openDirectChat(memberID: String) async -> VPChatResponse? {
        do {
            return try await createChat(.with {
                $0.kind = .direct
                $0.memberID = memberID
            })
        } catch let error as VPRemoteError {
            presentedError = error.error
            return nil
        } catch {
            presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            return nil
        }
    }

    /// Replaces what can change in a chat. The failure is the caller's to show.
    @discardableResult
    func save(chat: VPTeamChat) async throws -> VPTeamChat {
        let response: VPChatResponse = try await request(.chatUpdate, VPChatUpdateRequest.with {
            $0.chatID = chat.id
            $0.title = chat.title
            $0.memberIds = chat.memberIds
            $0.leadMemberID = chat.leadMemberID
            $0.muted = chat.muted
        })
        if response.hasChat { team.apply(response.chat) }
        return response.chat
    }

    @discardableResult
    func update(chat: VPTeamChat) async -> VPTeamChat? {
        do {
            return try await save(chat: chat)
        } catch let error as VPRemoteError {
            presentedError = error.error
            return nil
        } catch {
            presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            return nil
        }
    }

    /// "Start fresh" (MA-51): every member starts a new conversation.
    func reset(chatID: String) async -> Bool {
        let result: VPEmpty? = await call(.chatReset, VPChatResetRequest.with { $0.chatID = chatID })
        return result != nil
    }

    func delete(chatID: String) async -> Bool {
        let result: VPEmpty? = await call(.chatDelete, VPChatDeleteRequest.with { $0.chatID = chatID })
        if result != nil { team.applyDeleted(chatID: chatID) }
        return result != nil
    }

    /// Reads a member's note for a project; an empty project is the general note.
    @discardableResult
    func loadMemory(memberID: String, projectID: String) async throws -> VPMemory {
        try await team.readMemory(memberID: memberID, projectID: projectID) {
            let response: VPMemoryResponse = try await self.request(.memoryGet, VPMemoryGetRequest.with {
                $0.memberID = memberID
                $0.projectID = projectID
                $0.compact = true
            })
            return response.memory
        }
    }

    /// For a visible historical notice outside the compact window, fetch
    /// only the first surviving version at or below its ID. This page is
    /// not the undo target of the editor, so never put it in the live cache.
    func memoryWasUndone(memberID: String, projectID: String, revision: Int64) async throws -> Bool {
        let response: VPMemoryResponse = try await request(.memoryGet, VPMemoryGetRequest.with {
            $0.memberID = memberID
            $0.projectID = projectID
            $0.beforeRevisionID = revision + 1
            $0.compact = true
        })
        return TeamPlan.noteState(revision, in: response.memory) == .undone
    }

    @discardableResult
    func saveMemory(memberID: String, projectID: String, text: String, revision: Int64) async throws -> VPMemory {
        let response: VPMemoryResponse = try await request(.memoryPut, VPMemoryPutRequest.with {
            $0.memberID = memberID
            $0.projectID = projectID
            $0.text = text
            $0.expectedRevisionID = revision
        })
        guard !Task.isCancelled else { throw CancellationError() }
        team.apply(response.memory)
        return response.memory
    }

    /// Confirms or dismisses a rule a member proposed in a chat (MA-56).
    /// Confirming makes the rule. The failure is the caller's to show.
    @discardableResult
    func answerProposal(chatID: String, itemID: String, accept: Bool) async throws -> AnsweredProposal {
        let response: VPProposalAnswerResponse = try await request(.proposalAnswer, VPProposalAnswerRequest.with {
            $0.chatID = chatID
            $0.itemID = itemID
            $0.accept = accept
        })
        if response.hasTask {
            schedules.apply(response.task)
            return .timed(response.task)
        }
        if response.hasEventRule {
            team.apply(response.eventRule)
            return .event(response.eventRule)
        }
        return .nothing
    }

    /// Makes an event rule, or replaces what can change in one (MA-57).
    @discardableResult
    func saveEventRule(_ rule: VPEventRule) async throws -> VPEventRule {
        let saved: VPRuleResponse = try await request(.rulePut, VPRulePutRequest.with { $0.rule = rule })
        team.apply(saved.rule)
        return saved.rule
    }

    @discardableResult
    func deleteEventRule(id: String) async -> Bool {
        let result: VPEmpty? = await call(.ruleDelete, VPRuleDeleteRequest.with { $0.ruleID = id })
        if result != nil { team.applyDeleted(ruleID: id) }
        return result != nil
    }

    /// The member does what an event rule says once, without waiting for an event (MA-57).
    @discardableResult
    func runEventRule(id: String) async -> VPEventRule? {
        let response: VPRuleResponse? = await call(.ruleRun, VPRuleRunRequest.with { $0.ruleID = id })
        if let rule = response?.rule { team.apply(rule) }
        return response?.rule
    }

    /// Makes a rule of a chat: on each run, the member does this in the chat (MA-56).
    @discardableResult
    func createRule(chatID: String, memberID: String, name: String, instructions: String, cadence: VPScheduleRule) async throws -> VPScheduledTask {
        let response: VPScheduledTaskResponse = try await request(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.threadID = chatID
            $0.memberID = memberID
            $0.name = name
            $0.instructions = instructions
            $0.rule = cadence
        })
        schedules.apply(response.task)
        return response.task
    }

    /// Changes what a rule says or when it runs. The failure is the caller's to show.
    @discardableResult
    func updateRule(_ rule: VPScheduledTask) async throws -> VPScheduledTask {
        let response: VPScheduledTaskResponse = try await request(.scheduleUpdate, VPScheduleUpdateRequest.with {
            $0.taskID = rule.id
            $0.name = rule.name
            $0.instructions = rule.instructions
            $0.rule = rule.rule
        })
        schedules.apply(response.task)
        return response.task
    }

    /// Turns back on the rules of a chat that were paused because nobody was
    /// reading (MA-56). False when one of them could not be turned on.
    @discardableResult
    func resumeRules(in chatID: String) async -> Bool {
        let paused = schedules.tasks(forThread: chatID).filter { $0.status == .paused && $0.pauseReason == .unattended }
        var done = true
        for task in paused where await toggleScheduledTaskPause(task) == nil { done = false }
        for var rule in team.eventRules(in: chatID) where rule.pauseReason == .unattended {
            rule.pauseReason = .unspecified
            do {
                _ = try await saveEventRule(rule)
            } catch {
                done = false
            }
        }
        return done
    }

    /// Undoes the newest change to a note.
    @discardableResult
    func undoMemory(memberID: String, projectID: String, revision: Int64) async throws -> VPMemory {
        let response: VPMemoryResponse = try await request(.memoryRevert, VPMemoryRevertRequest.with {
            $0.memberID = memberID
            $0.projectID = projectID
            $0.expectedRevisionID = revision
        })
        guard !Task.isCancelled else { throw CancellationError() }
        team.apply(response.memory)
        return response.memory
    }
}

