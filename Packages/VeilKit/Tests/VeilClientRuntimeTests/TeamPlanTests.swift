import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func member(_ id: String, _ name: String, sort: Int32 = 0) -> VPTeamMember {
    .with {
        $0.id = id
        $0.name = name
        $0.sort = sort
    }
}

private func chat(_ id: String, _ kind: VPTeamChatKind, members: [String] = [], lead: String = "", direct: String = "") -> VPTeamChat {
    .with {
        $0.id = id
        $0.kind = kind
        $0.memberIds = members
        $0.leadMemberID = lead
        $0.memberID = direct
    }
}

private func thread(_ id: String, _ status: VPThreadStatus, kind: VPTeamChatKind = .unspecified, speaker: String = "",
                    updated: Int64 = 0, completed: Int64 = 0, requests: UInt32 = 0, pinned: Bool = false) -> VPThreadSummary {
    .with {
        $0.id = id
        $0.status = status
        $0.chatKind = kind
        $0.memberID = speaker
        $0.updatedAtMs = updated
        $0.turnCompletedAtMs = completed
        $0.pendingRequests = requests
        $0.pinned = pinned
    }
}

/// MA-50. Chat and member rules, which every client shares: where a chat shows
/// up, what it is doing, who answers, and what counts as news.
@Suite struct TeamPlanTests {
    private let fox = member("fox", "Fox", sort: 1)
    private let tester = member("tester", "Tester", sort: 2)

    private var model: TeamModel {
        var model = TeamModel()
        model.apply(.with {
            $0.snapshot = .with {
                $0.members = [tester, fox]
                $0.chats = [chat("grp", .group, members: ["fox", "tester"], lead: "fox"), chat("dm", .direct, members: ["fox"], direct: "fox")]
            }
        })
        return model
    }

    @Test func chatsStayOnTheChatsPageAndOutOfThreadLists() {
        let threads = [thread("a", .idle), thread("grp", .running, kind: .group, speaker: "fox"), thread("dm", .idle, kind: .direct, speaker: "fox")]
        #expect(TeamPlan.ordinary(threads).map(\.id) == ["a"])
        #expect(threads.map(TeamPlan.isChat) == [false, true, true])
    }

    @Test func chatsStayOutOfTheSidebarAndTheBoardEvenWhenTheyNeedTheUser() {
        let project = VPProject.with { $0.id = "p"; $0.name = "p" }
        let chat = thread("grp", .waitingApproval, kind: .group, speaker: "fox", updated: 9, requests: 1)
        let ordinary = thread("t", .running, updated: 1)
        let plan = SidebarPlan(threads: [chat, ordinary], projects: [project], query: "", filter: .all, expandedProjects: ["p"])
        #expect(plan.visible.map(\.id) == ["t"])
        #expect(plan.waiting.isEmpty)
        #expect(plan.recent.map(\.id) == ["t"])
        // Searching by name does not reach into the team page either.
        let searched = SidebarPlan(threads: [chat, ordinary], projects: [], query: "grp", filter: .all, expandedProjects: [])
        #expect(searched.visible.isEmpty)
        #expect(BoardColumn.of(chat) == nil)
        #expect(BoardColumn.of(ordinary) == .inProgress)
        #expect(Set(BoardColumn.arrange([chat, ordinary]).keys) == [.inProgress])
    }

    @Test func theStoreKeepsMembersInOrderAndFindsConversations() {
        #expect(model.members.map(\.name) == ["Fox", "Tester"])
        #expect(model.groups.map(\.id) == ["grp"])
        #expect(model.directChat(memberID: "fox")?.id == "dm")
        #expect(model.directChat(memberID: "tester") == nil)
        #expect(model.name(ofMember: "fox") == "Fox")
        #expect(model.name(ofMember: "gone") == "")

        // Deltas add, replace and remove; a new snapshot replaces everything.
        var changed = model
        changed.apply(.with {
            $0.delta = .with {
                $0.members = [member("owl", "Owl", sort: 3)]
                $0.chats = [chat("grp", .group, members: ["owl"], lead: "owl")]
                $0.removedChatIds = ["dm"]
            }
        })
        #expect(changed.members.map(\.name) == ["Fox", "Tester", "Owl"])
        #expect(changed.chat(id: "grp")?.leadMemberID == "owl")
        #expect(changed.chat(id: "dm") == nil)
        changed.apply(.with { $0.delta = .with { $0.removedMemberIds = ["fox", "tester"] } })
        #expect(changed.members.map(\.name) == ["Owl"])
        changed.reset()
        #expect(!changed.hasSnapshot && changed.members.isEmpty)
    }

    @Test func aChatIsWorkingNeedsTheUserOrIdle() {
        #expect(TeamPlan.presence(of: thread("a", .running)) == .working)
        #expect(TeamPlan.presence(of: thread("a", .queued)) == .working)
        #expect(TeamPlan.presence(of: thread("a", .running, requests: 1)) == .needsYou)
        #expect(TeamPlan.presence(of: thread("a", .waitingApproval)) == .needsYou)
        #expect(TeamPlan.presence(of: thread("a", .waitingAnswer)) == .needsYou)
        #expect(TeamPlan.presence(of: thread("a", .idle, requests: 1)) == .needsYou)
        #expect(TeamPlan.presence(of: thread("a", .idle)) == .idle)
        #expect(TeamPlan.presence(of: thread("a", .failed)) == .idle)
    }

    @Test func aMembersStateIsItsOwnTurnsNotTheConversations() {
        let threads = [thread("grp", .running, kind: .group, speaker: "tester"), thread("dm", .idle, kind: .direct, speaker: "fox")]
        #expect(TeamPlan.presence(ofMember: "fox", threads: threads) == .idle)
        #expect(TeamPlan.presence(ofMember: "tester", threads: threads) == .working)
        #expect(TeamPlan.presence(ofMember: "owl", threads: threads) == .idle)
        let waiting = [thread("grp", .running, kind: .group, speaker: "fox"), thread("dm", .waitingAnswer, kind: .direct, speaker: "fox")]
        // What waits for the user outranks what is merely running.
        #expect(TeamPlan.presence(ofMember: "fox", threads: waiting) == .needsYou)
        let mixed = waiting + [thread("task", .running, speaker: "tester"),
                               thread("finished", .idle, speaker: "owl"), thread("unassigned", .waitingAnswer)]
        #expect(TeamPlan.activeMemberPresence(in: mixed) == ["fox": .needsYou, "tester": .working])
        #expect(TeamPlan.activeMemberPresence(in: mixed.reversed()) == ["fox": .needsYou, "tester": .working])
    }

    @Test func theLeadAnswersWhatNamesNobodyAndOnlyAGroupCanBeAddressed() {
        let group = model.chat(id: "grp")!
        #expect(TeamPlan.addressee(of: group) == "fox")
        #expect(TeamPlan.addressee(of: model.chat(id: "dm")!) == "fox")
        #expect(TeamPlan.addressee(of: chat("empty", .group)) == nil)
        #expect(TeamPlan.mentionable(in: group, model: model).map(\.name) == ["Fox", "Tester"])
        #expect(TeamPlan.mentionable(in: model.chat(id: "dm")!, model: model).isEmpty)
        // A member that left is not offered, whatever an old roster says.
        var stale = model
        stale.apply(.with { $0.delta = .with { $0.removedMemberIds = ["tester"] } })
        #expect(TeamPlan.mentionable(in: group, model: stale).map(\.name) == ["Fox"])
    }

    @Test func aNameIsAWholeWordAfterASpaceAndTheFirstOneWins() {
        let foxy = member("foxy", "Foxy", sort: 3)
        let members = [foxy, fox, tester]
        #expect(TeamPlan.mentioned(in: "@Fox plan the release", among: members)?.id == "fox")
        #expect(TeamPlan.mentioned(in: "Please @Foxy look", among: members)?.id == "foxy")
        #expect(TeamPlan.mentioned(in: "@Tester, then @Fox", among: members)?.id == "tester")
        #expect(TeamPlan.mentioned(in: "mail me at @Fox", among: members)?.id == "fox")
        #expect(TeamPlan.mentioned(in: "x@Fox", among: members) == nil)
        #expect(TeamPlan.mentioned(in: "@Fox_2", among: members) == nil)
        #expect(TeamPlan.mentioned(in: "fox@Fox", among: members) == nil)
        #expect(TeamPlan.mentioned(in: "@fox", among: members) == nil)
        #expect(TeamPlan.mentioned(in: "no name here", among: members) == nil)
    }

    @Test func mentionsAfterPunctuationStillAddressTheMember() {
        let developer = member("developer", "开发者", sort: 3)
        let members = [fox, tester, developer]
        #expect(TeamPlan.mentioned(in: "先确认。@开发者 请检查", among: members)?.id == "developer")
        #expect(TeamPlan.mentioned(in: "麻烦看看，@开发者 帮忙", among: members)?.id == "developer")
        #expect(TeamPlan.mentioned(in: "Check (@Fox) next", among: members)?.id == "fox")
        #expect(TeamPlan.mentioned(in: "先处理。@Tester，再给 @Fox", among: members)?.id == "tester")
        #expect(TeamPlan.mentioned(in: "user-@Fox.example", among: members) == nil)
        #expect(TeamPlan.mentioned(in: "。@Fox_2", among: members) == nil)
    }

    @Test func anAnswerIsNewsUntilTheUserSeesIt() {
        #expect(TeamPlan.hasUnread(thread("a", .idle, completed: 50), lastSeenAtMs: 40))
        #expect(!TeamPlan.hasUnread(thread("a", .idle, completed: 40), lastSeenAtMs: 40))
        // A turn still running has said nothing yet.
        #expect(!TeamPlan.hasUnread(thread("a", .running, completed: 0), lastSeenAtMs: 40))
    }

    @Test func chatsArePinnedFirstAndOtherwiseMostRecent() {
        let threads: [String: VPThreadSummary] = [
            "old": thread("old", .idle, kind: .group, completed: 5),
            "new": thread("new", .idle, kind: .group, updated: 30, completed: 30),
            "pin": thread("pin", .running, kind: .group, updated: 10),
            "far": thread("far", .idle, kind: .group, updated: 99, completed: 99),
        ]
        let chats = [chat("old", .group), chat("new", .group), chat("pin", .group), chat("far", .group), chat("missing", .group)]
        var pinned = threads["pin"]!
        pinned.pinned = true
        var seen = threads
        seen["pin"] = pinned
        let rows = TeamPlan.chatRows(chats, threads: seen) { $0 == "far" ? 100 : 20 }
        #expect(rows.map(\.id) == ["pin", "far", "new", "old", "missing"])
        #expect(rows.map(\.presence) == [.working, .idle, .idle, .idle, .idle])
        #expect(rows.map(\.unread) == [false, false, true, false, false])
        // Unpinned, the conversation with the latest activity leads.
        #expect(TeamPlan.chatRows(chats, threads: threads) { _ in 0 }.map(\.id) == ["far", "new", "pin", "old", "missing"])
    }

    @Test func selectionSkipsMembersWithoutAConversation() {
        var state = model
        #expect(state.selectedChat(id: "dm")?.id == "dm")
        #expect(state.selectedChat(id: nil)?.id == "grp")
        state.apply(.with { $0.delta = .with { $0.removedChatIds = ["grp", "dm"] } })
        #expect(state.selectedChat(id: nil) == nil)
        let rows = TeamPlan.memberRows(state.members, model: state, threads: [:]) { _ in 0 }
        #expect(rows.allSatisfy { !$0.isSelected(chatID: nil) })
        state.apply(.with { $0.delta = .with { $0.chats = [chat("later", .direct, members: ["tester"], direct: "tester")] } })
        #expect(state.selectedChat(id: nil)?.id == "later")
        #expect(state.selectedChat(id: "deleted")?.id == "later")
    }

    @Test func membersKeepTheirOrderAndShowTheirOwnState() {
        let threads: [String: VPThreadSummary] = [
            "grp": thread("grp", .running, kind: .group, speaker: "fox"),
            "dm": thread("dm", .idle, kind: .direct, speaker: "fox", completed: 60),
        ]
        let rows = TeamPlan.memberRows(model.members, model: model, threads: threads) { _ in 50 }
        #expect(rows.map(\.member.name) == ["Fox", "Tester"])
        #expect(rows.map(\.presence) == [.working, .idle])
        #expect(rows.map(\.unread) == [true, false])
        #expect(rows.map(\.directChatID) == ["dm", nil])
        #expect(rows.filter { $0.isSelected(chatID: "dm") }.map(\.id) == ["fox"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["VEIL_PERF_BASELINE"] == "1"))
    func largeMemberDirectoryProjection() {
        let members = (0..<200).map { member("member-\($0)", "Member \($0)") }
        let chats = members.map { chat("dm-\($0.id)", .direct, direct: $0.id) }
        var team = TeamModel()
        team.apply(.with { $0.snapshot = .with { $0.members = members; $0.chats = chats } })
        var threads = Dictionary(uniqueKeysWithValues: (0..<5_000).map { index in
            let record = thread("task-\(index)", .running, speaker: members[index % members.count].id)
            return (record.id, record)
        })
        let waiting = thread("waiting", .waitingAnswer, speaker: members[0].id)
        threads[waiting.id] = waiting
        var elapsed: [Duration] = []
        for _ in 0..<7 {
            let start = ContinuousClock.now
            let rows = TeamPlan.memberRows(members, model: team, threads: threads) { _ in 0 }
            elapsed.append(start.duration(to: .now))
            #expect(rows.map(\.directChatID) == chats.map(\.id))
            #expect(rows.first?.presence == .needsYou)
            #expect(rows.dropFirst().allSatisfy { $0.presence == .working })
        }
        print("TeamPlan.memberRows (200 members, 5,001 threads, 200 chats) median \(elapsed.sorted()[3])")
    }

    @Test func aForwardedApprovalNamesTheWorkerOnItsOwnTask() {
        let chat = thread("grp", .waitingApproval, kind: .group, speaker: fox.id, requests: 2)
        var task = thread("task", .waitingApproval, speaker: tester.id)
        task.parentThreadID = chat.id
        let threads = [chat.id: chat, task.id: task]
        var request = VPRuntimeRequest.with { $0.threadID = task.id; $0.presentThreadID = chat.id }
        #expect(TeamPlan.requestingTaskMember(request, in: chat.id, threads: threads) == tester.id)
        #expect(TeamPlan.requestingTaskMember(request, in: "other", threads: threads) == nil)
        #expect(TeamPlan.requestingTaskMember(request, in: chat.id, threads: [:]) == nil)
        request.threadID = chat.id
        #expect(TeamPlan.requestingTaskMember(request, in: chat.id, threads: threads) == nil)
    }

    @MainActor @Test func aLostReceiptRetriesExactlyTheAddressedMessage() throws {
        let draft = ThreadDraftModel()
        draft.text = "@Tester, please review"
        let recipient = try #require(TeamPlan.mentioned(in: draft.text, among: model.members))
        let sent = try #require(draft.beginSend(threadID: "grp", delivery: .queue, memberID: recipient.id))
        #expect(sent.request.memberID == tester.id)
        #expect(draft.pending == sent)
        draft.finish(sent.id, accepted: false)
        draft.text = "@Fox, another task"
        let retry = try #require(draft.retry())
        #expect(retry.id == sent.id)
        #expect(retry.request == sent.request)
        #expect(draft.text == "@Fox, another task")
    }

    @MainActor @Test func aMentionQueuesForItsMemberAndOnlyAnUnaddressedMessageCanSteer() throws {
        let draft = ThreadDraftModel()
        draft.text = "One more thing"
        let original = ComposerContents(text: "@Tester check", attachments: [], threadRefs: [])
        let retry = try #require(draft.beginSend(threadID: "grp", delivery: .steer, resending: original, memberID: tester.id))
        #expect(retry.request.memberID == tester.id)
        #expect(retry.request.delivery == .queue)
        #expect(retry.request.message.text == original.text)
        draft.finish(retry.id, accepted: true)
        let remark = try #require(draft.beginSend(threadID: "grp", delivery: .steer))
        #expect(remark.request.memberID.isEmpty)
        #expect(remark.request.delivery == .steer)
        #expect(remark.request.message.text == "One more thing")
    }

    @Test func replyRoutesUsingOnlyTheNewText() {
        let source = "@Fox check\n\n@Fox again"
        let draft = TeamPlan.quote(source, draft: "@Tester, please review")
        #expect(TeamPlan.replyParts(draft).quote == source)
        #expect(TeamPlan.replyParts(draft).body == "@Tester, please review")
        #expect(TeamPlan.mentioned(in: draft, among: [fox, tester]) == tester)
        let twice = TeamPlan.quote("@Fox", draft: draft)
        #expect(TeamPlan.mentioned(in: twice, among: [fox, tester]) == tester)
        #expect(TeamPlan.mentioned(in: TeamPlan.quote(source, draft: "Thanks"), among: [fox, tester]) == nil)
        #expect(TeamPlan.replyParts("> a\nb\n\nbody").quote == nil)
        #expect(TeamPlan.replyParts("a > b").body == "a > b")
    }

    @Test func theConversationListShowsTheMessageTheHostKeeps() {
        var chat = VPTeamChat.with { $0.id = "thr_room"; $0.kind = .group }
        #expect(TeamPlan.preview(of: chat) == nil)
        chat.lastMessage = .with { $0.text = "First second line"; $0.memberID = fox.id; $0.atMs = 200; $0.ordinal = 2 }
        #expect(TeamPlan.preview(of: chat) == TeamPlan.Preview(text: "First second line", memberID: fox.id, atMs: 200))
        // The user's own message names nobody.
        chat.lastMessage.memberID = ""
        #expect(TeamPlan.preview(of: chat)?.memberID == nil)
        chat.lastMessage.text = ""
        #expect(TeamPlan.preview(of: chat) == nil)
    }
}

/// MA-53. The tasks of a chat, as the panel lists them.
@Suite struct TeamTaskPlanTests {
    private func task(_ id: String, _ parent: String, _ status: VPThreadStatus, lifecycle: VPThreadLifecycle = .active,
                      updated: Int64 = 0, question: Bool = false) -> VPThreadSummary {
        var summary = thread(id, status, updated: updated)
        summary.parentThreadID = parent
        summary.lifecycle = lifecycle
        summary.isQuestion = question
        return summary
    }

    @Test func tasksWithChangesAreDoneAndRunningTasksSortNewestFirst() {
        let chatID = "chat"
        var finished = task("finished", chatID, .idle)
        finished.changeStats.files = 2
        let threads = [
            task("old", chatID, .running, updated: 10),
            task("new", chatID, .running, updated: 30),
            task("stuck", chatID, .waitingApproval),
            finished,
            task("other", "elsewhere", .running),
            thread("chat", .idle, kind: .group),
            task("later", chatID, .idle, lifecycle: .later),
        ]
        let groups = TeamPlan.tasks(in: chatID, threads: threads)
        #expect(groups[.needsYou]?.map(\.id) == ["stuck"])
        #expect(groups[.inProgress]?.map(\.id) == ["new", "old"])
        #expect(groups[.done]?.map(\.id) == ["finished"])
    }

    @Test func openRequestsTakePriorityOverWork() {
        for status: VPThreadStatus in [.running, .idle] {
            var pending = task("pending", "chat", status)
            pending.pendingRequests = 1
            #expect(TeamPlan.taskColumn(of: pending) == .needsYou)
            pending.lifecycle = .archived
            #expect(TeamPlan.taskColumn(of: pending) == nil)
        }
    }

    @Test func backgroundTasksDoNotMakeTheLeadTheSpeaker() throws {
        let items = [
            thread("chat", .idle, kind: .group),
            task("a", "chat", .running), task("b", "chat", .queued),
            task("d", "chat", .waitingAnswer),
            task("e", "chat", .idle), task("f", "chat", .running, question: true),
            task("g", "chat", .running, lifecycle: .archived), task("h", "other", .running)
        ]
        let rows = TeamPlan.chatRows([chat("chat", .group, members: [])],
                                     threads: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }),
                                     lastSeenAtMs: { _ in 0 })
        let row = try #require(rows.first)
        #expect(row.presence == .idle)
        #expect(row.taskActivity.active == 2)
        #expect(row.taskActivity.attention == 1)
    }

    @Test func aChatWithoutTasksHasNoColumns() {
        #expect(TeamPlan.tasks(in: "chat", threads: [task("t", "other", .running)]).isEmpty)
    }

    @Test func anAnswerToAQuestionIsNotATask() {
        let threads = [task("answer", "chat", .idle, question: true), task("work", "chat", .running)]
        let groups = TeamPlan.tasks(in: "chat", threads: threads)
        #expect(groups[.inProgress]?.map(\.id) == ["work"])
        #expect(groups[.done]?.isEmpty ?? true)
    }
}

/// MA-56. The schedule a member's proposed rule stands for, read from the
/// card the same way on both ends.
@Suite struct TeamRulePlanTests {
    @Test func aDailyProposalIsACadenceWithALocalTime() {
        let rule = TeamPlan.rule(fromProposal: ["name": "Morning status", "every": "day", "at": "9:05"])
        #expect(rule?.frequency == .daily)
        #expect(rule?.hour == 9)
        #expect(rule?.minute == 5)
    }

    @Test func aWeeklyProposalKeepsItsDaysSorted() {
        let rule = TeamPlan.rule(fromProposal: ["every": "week", "at": "18:00", "weekdays": "5,1,5,7"])
        #expect(rule?.frequency == .weekly)
        #expect(rule?.weekdays == [1, 5, 7])
        #expect(rule?.hour == 18)
    }

    @Test func whatDoesNotMakeAScheduleMakesNothing() {
        #expect(TeamPlan.rule(fromProposal: ["every": "day", "at": "9:00 in the morning"]) == nil)
        #expect(TeamPlan.rule(fromProposal: ["every": "day", "at": "24:00"]) == nil)
        #expect(TeamPlan.rule(fromProposal: ["every": "day", "at": "09:60"]) == nil)
        #expect(TeamPlan.rule(fromProposal: ["every": "hour", "at": "09:00"]) == nil)
        #expect(TeamPlan.rule(fromProposal: ["every": "week", "at": "09:00", "weekdays": "8,0"]) == nil)
        #expect(TeamPlan.rule(fromProposal: ["every": "week", "at": "09:00"]) == nil)
    }

    @Test func anEventProposalNamesTheEventItWaitsFor() {
        #expect(TeamPlan.eventKind(fromProposal: "pr_merged") == .prMerged)
        #expect(TeamPlan.eventKind(fromProposal: "ci_failed") == .ciFailed)
        #expect(TeamPlan.eventKind(fromProposal: "day") == nil)
        #expect(TeamPlan.eventKind(fromProposal: "") == nil)
        // A timed proposal has no event, and an event one has no schedule.
        #expect(TeamPlan.rule(fromProposal: ["every": "ci_failed", "branch": "main"]) == nil)
    }

    @Test func aClockAcceptsTheWaysItIsWritten() {
        #expect(TeamPlan.clock("00:00")?.hour == 0)
        #expect(TeamPlan.clock("7:30")?.minute == 30)
        #expect(TeamPlan.clock("09:0") == nil)
        #expect(TeamPlan.clock("noon") == nil)
        #expect(TeamPlan.clock("") == nil)
    }
}

/// MA-50. The rest of what every client shares about a team: which agents a
/// team can be built on, how a chat is named in a notification, and when the
/// passing of time is shown.
@Suite struct TeamWrapPlanTests {
    private func provider(_ id: String, ready: Bool = true, tools: VPMcpSupport = .http) -> VPProviderInstance {
        .with {
            $0.id = id
            $0.driver = "driver-" + id
            $0.displayName = id
            $0.state = ready ? .ready : .notLoggedIn
            $0.capabilities.mcp = tools
            $0.capabilities.permissionModes = [.autoAcceptEdits]
        }
    }

    @Test func aTeamIsBuiltOnAgentsThatCanUseItsTools() {
        let usable = provider("b"), alsoUsable = provider("a"), withoutTools = provider("c", tools: .none), away = provider("d", ready: false)
        #expect(TeamPlan.teamAgents([withoutTools, away, usable, alsoUsable]).map(\.id) == ["a", "b"])
        #expect(TeamPlan.teamAgents([withoutTools, away]).isEmpty)
    }

    @Test func presetMembersCanRunWithoutRaisingTheirCeiling() {
        var fullOnly = provider("full")
        fullOnly.capabilities.permissionModes = [.fullAccess]
        var cautious = provider("cautious", tools: .stdio)
        cautious.capabilities.permissionModes = [.fullAccess, .supervised]
        var synthetic = provider("replay")
        synthetic.capabilities.isSynthetic = true
        #expect(TeamPlan.teamAgents([fullOnly, synthetic, cautious]).map(\.id) == ["cautious"])
        #expect(TeamPlan.teamAgents([fullOnly]).isEmpty)
    }

    @Test func newMembersPreferNativeReviewWithoutUpgradingExistingCeilings() {
        var reviewer = provider("z")
        reviewer.capabilities.permissionModes = [.fullAccess, .auto, .autoAcceptEdits]
        var autoOnly = provider("y", tools: .stdio)
        autoOnly.capabilities.permissionModes = [.auto]
        let edits = provider("b")
        var supervised = provider("a")
        supervised.capabilities.permissionModes = [.supervised, .fullAccess]

        #expect(TeamPlan.presetCeiling == .auto)
        #expect(TeamPlan.teamAgents([reviewer, edits, supervised, autoOnly]).map(\.id) == ["y", "z"])
        #expect(TeamPlan.teamAgents([edits, supervised]).map(\.id) == ["b"])
        #expect(TeamPlan.teamAgents([supervised]).map(\.id) == ["a"])
        #expect(TeamPlan.effectiveCeiling(TeamPlan.presetCeiling, for: reviewer) == .auto)
        #expect(TeamPlan.effectiveCeiling(TeamPlan.presetCeiling, for: edits) == .autoAcceptEdits)
        #expect(TeamPlan.effectiveCeiling(TeamPlan.presetCeiling, for: supervised) == .supervised)
        #expect(TeamPlan.effectiveCeiling(.autoAcceptEdits, for: reviewer) == .autoAcceptEdits)
        #expect(TeamPlan.effectiveCeiling(.supervised, for: reviewer) == nil)
    }

    @Test func aHiddenModelIsNeverPutInANewMembersSelection() {
        var agent = provider("one")
        agent.preferences.defaultModel = "internal"
        agent.models = [.with { $0.id = "internal"; $0.hidden = true }, .with { $0.id = "public"; $0.isDefault = true }]
        #expect(AgentsDirectory.defaultSelection(for: agent).model == "public")
        agent.models[1].hidden = true
        #expect(AgentsDirectory.defaultSelection(for: agent).model.isEmpty)
    }

    @Test func aNotificationNamesTheMemberAndTheGroup() {
        let group = thread("g", .idle, kind: .group, speaker: "fox")
        #expect(TeamPlan.chatTitle(group, member: "Fox", group: "Veil") == .init(member: "Fox", group: "Veil"))
        let direct = thread("d", .idle, kind: .direct, speaker: "fox")
        #expect(TeamPlan.chatTitle(direct, member: "Fox", group: "not shown") == .init(member: "Fox", group: nil))
        #expect(TeamPlan.chatTitle(thread("t", .idle), member: "Fox", group: "Veil") == nil)
    }

    @Test func timeIsShownAfterHalfAnHourOfSilence() {
        let minute: Int64 = 60_000
        let gaps = TeamPlan.timeGaps(
            leadRows: ["first": "r0", "soon": "r1", "later": "r2", "overlap": "r3"],
            startedAt: ["first": 0, "soon": 20 * minute, "later": 60 * minute, "overlap": 90 * minute, "unshown": 200 * minute],
            endedAt: ["first": 10 * minute, "soon": 25 * minute, "later": 65 * minute, "overlap": 70 * minute, "unshown": 0])
        // "soon" began ten minutes after "first" ended; "later" began 35 minutes after "soon" ended;
        // "overlap" began while "later" was still running; "unshown" has no row to carry the time.
        #expect(gaps == ["r2": 35 * minute])
    }
}

extension TeamPlanTests {
    @Test @MainActor func noteUndoAndDeletionWinOverLateResponses() {
        let store = TeamStore()
        store.receive(.with { $0.snapshot = .with { $0.members = [fox, tester] } })
        func note(_ id: Int64, latest: Int64, owner: String = "fox", project: String = "p") -> VPMemory {
            .with {
                $0.memberID = owner
                $0.projectID = project
                $0.revisionID = id
                $0.latestWriteID = latest
                $0.text = id == 0 ? "" : "v\(id)"
            }
        }
        let first = note(5, latest: 5)
        let second = note(8, latest: 8)
        let undo = note(5, latest: 8)
        store.apply(second)
        store.receive(.with { $0.delta = .with { $0.memories = [undo] } })
        let revision = store.revision
        for late in [second, first, undo] { store.apply(late) }
        #expect(store.revision == revision)
        #expect(store.memory(memberID: "fox", projectID: "p") == undo)
        let empty = note(0, latest: 8)
        store.apply(empty)
        store.apply(undo)
        #expect(store.memory(memberID: "fox", projectID: "p") == empty)
        store.apply(note(10, latest: 10))
        store.apply(empty)
        #expect(store.memory(memberID: "fox", projectID: "p")?.text == "v10")
        store.apply(note(4, latest: 4, project: ""))
        store.apply(note(7, latest: 7, owner: "tester"))
        store.receive(.with { $0.delta = .with { $0.removedMemberIds = [fox.id] } })
        store.apply(second)
        #expect(store.memory(memberID: "fox", projectID: "p") == nil)
        #expect(store.memory(memberID: "fox", projectID: "") == nil)
        #expect(store.memory(memberID: "tester", projectID: "p")?.text == "v7")
        store.detach()
        store.apply(second)
        #expect(store.memories.isEmpty)
    }

    @Test func aNewWriteDoesNotResurrectARevertedNote() {
        var note = VPMemory()
        note.revisionID = 2
        note.latestWriteID = 2
        note.earlier = [.with { $0.id = 1 }]
        #expect(TeamPlan.noteState(2, in: note) == .current)
        note.revisionID = 1
        note.earlier = []
        #expect(TeamPlan.noteState(2, in: note) == .undone)
        note.revisionID = 3
        note.latestWriteID = 3
        note.earlier = [.with { $0.id = 1 }]
        #expect(TeamPlan.noteState(2, in: note) == .undone)
        #expect(TeamPlan.noteState(1, in: note) == .earlier)
        #expect(TeamPlan.noteState(3, in: note) == .current)
        note.revisionID = 4
        note.latestWriteID = 4
        note.earlier = [.with { $0.id = 3 }]
        note.moreEarlier = true
        #expect(TeamPlan.noteState(2, in: note) == .unknown)
        #expect(TeamPlan.noteState(1, in: note) == .unknown)
    }

    @Test func memoryDraftKeepsIntentionalClearsAndEditsDuringSaveAndUndo() {
        func note(_ text: String, _ revision: Int64) -> VPMemory {
            .with { $0.text = text; $0.revisionID = revision }
        }
        var draft = TeamMemoryDraft()
        draft.receive(note("Original", 1))
        draft.edit("")
        draft.receive(note("Written by another chat", 2))
        #expect(draft.text.isEmpty)
        #expect(draft.isDirty && draft.baseRevision == 1)
        draft.receive(note("Written by another chat", 2))
        #expect(draft.text.isEmpty && draft.baseRevision == 1)
        let save = draft.editCount
        draft.edit("New input")
        draft.receive(note("", 3), acknowledging: save)
        #expect(draft.text == "New input" && draft.baseRevision == 3)
        draft.receive(note("New input", 4), acknowledging: draft.editCount)
        let undo = draft.editCount
        draft.edit("Typing during undo")
        draft.receive(note("", 3), acknowledging: undo)
        #expect(draft.text == "Typing during undo")
        draft.receive(note("Normalized", 5), acknowledging: draft.editCount)
        #expect(draft.text == "Normalized")
        draft.receive(note("Next update", 6))
        #expect(draft.text == "Next update")
    }
}

extension TeamPlanTests {
    @Test @MainActor func aVisibleNoteAndItsEditorShareOneReadAndIgnoreExpiredConnections() async throws {
        let store = TeamStore()
        store.apply(fox)
        let note = VPMemory.with { $0.memberID = fox.id; $0.text = "Shared"; $0.revisionID = 4; $0.latestWriteID = 4 }
        var reads = 0
        let callers = (1...8).map { _ in
            Task { @MainActor in
                try await store.readMemory(memberID: fox.id, projectID: "") {
                    reads += 1
                    await Task.yield()
                    return note
                }
            }
        }
        for caller in callers { #expect(try await caller.value == note) }
        #expect(reads == 1)
        do {
            _ = try await store.readMemory(memberID: fox.id, projectID: "") {
                store.detach()
                store.apply(fox)
                return note
            }
            Issue.record("A detached host populated the new session")
        } catch is CancellationError {}
        #expect(store.memories.isEmpty)
    }
}

extension TeamPlanTests {
    @MainActor @Test func roleDisplayResolvesMembersFallbacksOrdinaryRolesAndPipelines() {
        // 1. Known team member: resolves member name without leaking `member:` and keeps internal roleID intact.
        let populatedTask = VPThreadSummary.with {
            $0.id = "task-1"
            $0.parentThreadID = "grp"
            $0.roleID = "member:fox"
            $0.memberID = "fox"
        }
        #expect(TeamPlan.roleDisplay(for: populatedTask, in: model) == .member("Fox"))
        #expect(populatedTask.roleID == "member:fox")

        // Queued / follow-up task where `memberID` is empty still resolves from `roleID` prefix.
        let unstartedTask = VPThreadSummary.with {
            $0.id = "task-2"
            $0.parentThreadID = "grp"
            $0.roleID = "member:fox"
        }
        #expect(TeamPlan.roleDisplay(for: unstartedTask, in: model) == .member("Fox"))
        #expect(TeamPlan.roleDisplay(for: "member:fox", in: model) == .member("Fox"))

        // Extra whitespace in member name is normalized; bare `member:` falls back to `memberID`.
        var customModel = TeamModel()
        customModel.apply(.with {
            $0.snapshot = .with {
                $0.members = [
                    member("mem_spaced", "  Lead   Dev  "),
                    member("mem_blank", "   \n\t "),
                ]
            }
        })
        #expect(TeamPlan.roleDisplay(for: "member:mem_spaced", in: customModel) == .member("Lead Dev"))
        #expect(TeamPlan.roleDisplay(for: "member:", memberID: "mem_spaced", in: customModel) == .member("Lead Dev"))

        // Optimistically applied member before snapshot loads still resolves.
        let optimisticStore = TeamStore()
        optimisticStore.apply(fox)
        #expect(!optimisticStore.hasSnapshot)
        #expect(TeamPlan.roleDisplay(for: unstartedTask, in: optimisticStore.model) == .member("Fox"))

        // 2. Unloaded, deleted, or unavailable-name team member: never leaks `member:`.
        let emptyModel = TeamModel()
        #expect(!emptyModel.hasSnapshot)
        #expect(TeamPlan.roleDisplay(for: unstartedTask, in: emptyModel) == .fallbackMember)
        #expect(TeamPlan.roleDisplay(for: "member:", in: emptyModel) == .fallbackMember)

        #expect(TeamPlan.roleDisplay(for: "member:mem_deleted", in: model) == .formerMember)
        var afterDeletion = model
        afterDeletion.apply(.with { $0.delta = .with { $0.removedMemberIds = ["fox"] } })
        #expect(TeamPlan.roleDisplay(for: populatedTask, in: afterDeletion) == .formerMember)

        #expect(TeamPlan.roleDisplay(for: "member:mem_blank", in: customModel) == .fallbackMember)
        #expect(TeamPlan.roleDisplay(for: "member:", in: customModel) == .fallbackMember)
        #expect(TeamPlan.roleDisplay(for: "member:   ", in: customModel) == .fallbackMember)

        // 3. Ordinary orchestration roles remain unchanged.
        for ordinaryRole in ["code", "plan", "review", "explore", "verify", "docs", "utility", "role1", "member", "member_lead"] {
            let roleThread = VPThreadSummary.with {
                $0.id = "ord-\(ordinaryRole)"
                $0.roleID = ordinaryRole
            }
            #expect(TeamPlan.roleDisplay(for: roleThread, in: model) == .role(ordinaryRole))
            #expect(TeamPlan.roleDisplay(for: ordinaryRole, in: model) == .role(ordinaryRole))
            #expect(roleThread.roleID == ordinaryRole)
        }
        let plainThread = VPThreadSummary.with {
            $0.id = "plain"
            $0.memberID = "fox"
        }
        #expect(TeamPlan.roleDisplay(for: plainThread, in: model) == nil)

        // 4. Pipeline parent & stage child preserve pipeline/role display semantics.
        let pipelineThread = VPThreadSummary.with {
            $0.id = "pipe"
            $0.pipelineTemplate = "bug-fix"
        }
        #expect(TeamPlan.roleDisplay(for: pipelineThread, in: model) == nil)
        let pipelineChild = VPThreadSummary.with {
            $0.id = "pipe-child"
            $0.parentThreadID = "pipe"
            $0.roleID = "review"
        }
        #expect(TeamPlan.roleDisplay(for: pipelineChild, in: model) == .role("review"))
    }
}

/// RT-09 / MA-88 / MA-92 / MA-94 / MA-98: Task-integrated chat and member rules.
@Suite struct TeamTaskWorkflowTests {
    private func makeProvider(_ id: String, ready: Bool = true, modes: [VPRuntimeMode] = [.auto, .autoAcceptEdits]) -> VPProviderInstance {
        .with {
            $0.id = id
            $0.driver = "driver-" + id
            $0.state = ready ? .ready : .notLoggedIn
            $0.capabilities.permissionModes = modes
        }
    }

    private func makeMember(_ id: String, _ name: String, instance: String = "p1", fallbacks: [String] = [],
                            ceiling: VPRuntimeMode = .auto) -> VPTeamMember {
        .with {
            $0.id = id
            $0.name = name
            $0.selection = .with { $0.instanceID = instance }
            $0.fallbacks = fallbacks.map { f in .with { $0.instanceID = f } }
            $0.ceiling = ceiling
        }
    }

    private func makeTask(_ id: String, stage: VPTaskStage, chatID: String = "", delegatedFrom: String = "",
                          memberID: String = "", updated: Int64 = 10, blocked: Int64 = 0, delivered: Int64 = 0,
                          threadID: String = "", archived: Bool = false) -> VPTaskSummary {
        .with {
            $0.id = id
            $0.title = "Task \(id)"
            $0.stage = stage
            $0.updatedAtMs = updated
            $0.blockedSinceMs = blocked
            $0.deliveredAtMs = delivered
            $0.threadID = threadID
            $0.archived = archived
            if !chatID.isEmpty {
                $0.source = .with { $0.kind = .chatMessage; $0.chatID = chatID }
            } else if !delegatedFrom.isEmpty {
                $0.source = .with { $0.kind = .delegation; $0.threadID = delegatedFrom }
            }
            if !memberID.isEmpty {
                $0.assignee = .with { $0.kind = .member; $0.memberID = memberID }
            }
        }
    }

    @Test func chatTaskAssigneePrefillFollowsMentionAuthorThenLeadOrPartner() {
        let fox = makeMember("fox", "Fox")
        let dev = makeMember("dev", "Dev")
        let rev = makeMember("rev", "Rev")
        let members = [fox, dev, rev]
        let group = chat("grp", .group, members: ["fox", "dev", "rev"], lead: "fox")
        let direct = chat("dm", .direct, members: ["dev"], direct: "dev")

        // 1. @mentioned member wins over author and lead.
        #expect(TeamPlan.defaultChatTaskAssignee(messageText: "Please ask @Rev to audit", authorMemberID: "dev", chat: group, members: members) == "rev")
        // 2. Author member wins over group lead when nobody is mentioned.
        #expect(TeamPlan.defaultChatTaskAssignee(messageText: "I found a race condition", authorMemberID: "dev", chat: group, members: members) == "dev")
        // 3. Group lead is used for user messages without mentions.
        #expect(TeamPlan.defaultChatTaskAssignee(messageText: "Ship the fix", authorMemberID: nil, chat: group, members: members) == "fox")
        // 4. Direct chat falls back to the direct chat partner.
        #expect(TeamPlan.defaultChatTaskAssignee(messageText: "Fix tests", authorMemberID: nil, chat: direct, members: [dev]) == "dev")
    }

    @Test func chatTasksGroupByStageIncludeDelegatedSubtasksAndSkipArchivedOrCancelled() {
        var shell = ShellModel()
        shell.apply(.with {
            $0.snapshot = .with {
                $0.tasks = [
                    makeTask("t-need-late", stage: .needsYou, chatID: "grp", blocked: 50),
                    makeTask("t-need-early", stage: .needsYou, delegatedFrom: "grp", blocked: 10),
                    makeTask("t-run", stage: .inProgress, chatID: "grp", updated: 40),
                    makeTask("t-review-late", stage: .awaitingReview, chatID: "grp", delivered: 90),
                    makeTask("t-review-early", stage: .awaitingReview, delegatedFrom: "grp", delivered: 20),
                    makeTask("t-other", stage: .inProgress, chatID: "other", updated: 99),
                    makeTask("t-cancelled", stage: .cancelled, chatID: "grp", updated: 100),
                ]
            }
        }, seq: 1)
        let terminal = [
            makeTask("t-done", stage: .done, chatID: "grp", updated: 30),
            makeTask("t-archived", stage: .done, chatID: "grp", updated: 80, archived: true),
        ]
        let groups = TeamPlan.chatTasks(for: "grp", shell: shell, terminal: terminal)
        #expect(groups[.needsYou]?.map(\.id) == ["t-need-early", "t-need-late"])
        #expect(groups[.inProgress]?.map(\.id) == ["t-run"])
        #expect(groups[.awaitingReview]?.map(\.id) == ["t-review-early", "t-review-late"])
        #expect(groups[.done]?.map(\.id) == ["t-done"])

        // Chat-sourced task thread is recognized by visibleTask even when parentThreadID is empty.
        var thr = thread("thr-run", .running)
        thr.taskID = "t-run"
        #expect(TeamPlan.visibleTask("thr-run", chatID: "grp", threads: ["thr-run": thr], tasks: shell.tasks) == "thr-run")
        #expect(TeamPlan.visibleTask("thr-run", chatID: "other", threads: ["thr-run": thr], tasks: shell.tasks) == nil)
    }

    @Test func memberStatusTracksFourStatesAndActiveTaskCount() {
        let mNeeds = makeMember("m1", "Needs", instance: "p-ready")
        let mWork = makeMember("m2", "Work", instance: "p-ready")
        let mIdle = makeMember("m3", "Idle", instance: "p-ready")
        let mDown = makeMember("m4", "Down", instance: "p-down", fallbacks: ["p-full-only"], ceiling: .auto)
        let mFallback = makeMember("m5", "FallbackOK", instance: "p-down", fallbacks: ["p-ready"], ceiling: .auto)

        var shell = ShellModel()
        shell.apply(.with {
            $0.snapshot = .with {
                $0.providers = [
                    makeProvider("p-ready", ready: true, modes: [.auto, .autoAcceptEdits]),
                    makeProvider("p-down", ready: false, modes: [.auto]),
                    makeProvider("p-full-only", ready: true, modes: [.fullAccess]),
                ]
                $0.tasks = [
                    makeTask("a", stage: .needsYou, memberID: "m1"),
                    makeTask("b", stage: .inProgress, memberID: "m1"),
                    makeTask("c", stage: .inProgress, memberID: "m2"),
                    makeTask("d", stage: .awaitingReview, memberID: "m2"),
                ]
            }
        }, seq: 1)

        #expect(TeamPlan.memberStatus(mNeeds, shell: shell) == .needsYou)
        #expect(TeamPlan.memberStatus(mWork, shell: shell) == .working)
        #expect(TeamPlan.memberStatus(mIdle, shell: shell) == .idle)
        #expect(TeamPlan.memberStatus(mDown, shell: shell) == .unavailable)
        #expect(TeamPlan.memberStatus(mFallback, shell: shell) == .idle)
        #expect(TeamPlan.activeTaskCount(forMember: "m1", in: shell) == 2)
        #expect(TeamPlan.activeTaskCount(forMember: "m2", in: shell) == 1)
        #expect(TeamPlan.activeTaskCount(forMember: "m3", in: shell) == 0)
    }

    @Test func memberNameValidationReportsFourDistinctProblems() {
        let existing = [makeMember("m1", "Alice")]
        #expect(TeamPlan.validateMemberName("   ", editing: "", members: existing, submitting: false) == .empty)
        #expect(TeamPlan.validateMemberName(String(repeating: "a", count: 33), editing: "", members: existing, submitting: false) == .tooLong)
        #expect(TeamPlan.validateMemberName("Bob@Team", editing: "", members: existing, submitting: false) == .containsAt)
        #expect(TeamPlan.validateMemberName("alice", editing: "", members: existing, submitting: false) == .taken)
        #expect(TeamPlan.validateMemberName("Alice", editing: "m1", members: existing, submitting: false) == nil)
        #expect(TeamPlan.validateMemberName("Bob", editing: "", members: existing, submitting: false) == nil)
    }
}
