import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func thread(_ id: String, _ status: VPThreadStatus, lifecycle: VPThreadLifecycle = .active, updated: Int64 = 0,
                    completed: Int64 = 0) -> VPThreadSummary {
    .with {
        $0.id = id
        $0.status = status
        $0.lifecycle = lifecycle
        $0.updatedAtMs = updated
        $0.turnCompletedAtMs = completed
    }
}

@Suite struct BoardTests {
    @Test func activityKeepsTaskBindingsOutOfTheExtraAlertAndHonorsProjectScope() {
        var ordinary = thread("ordinary", .waitingAnswer, updated: 50)
        ordinary.projectID = "p"
        ordinary.pendingRequests = 2
        var bound = thread("bound", .waitingApproval, updated: 90)
        bound.projectID = "p"
        bound.taskID = "task"
        var working = thread("working", .running, updated: 100)
        working.projectID = "p"
        var idle = thread("idle", .idle, updated: 120)
        idle.projectID = "p"
        idle.taskID = "delivery"
        var chat = thread("chat", .waitingAnswer, updated: 20)
        chat.chatKind = .group
        var shell = ShellModel()
        shell.apply(.with {
            $0.snapshot = .with {
                $0.threads = [ordinary, bound, working, idle, chat, thread("other", .failed, updated: 40),
                              thread("closed", .failed, lifecycle: .done), thread("later", .failed, lifecycle: .later)]
                $0.tasks = [
                    .with { $0.id = "task"; $0.threadID = "bound"; $0.stage = .needsYou; $0.blockedSinceMs = 10 },
                    .with { $0.id = "delivery"; $0.threadID = "idle"; $0.stage = .awaitingReview }
                ]
            }
        }, seq: 1)

        #expect(BoardActivity.untrackedNeedsYou(in: shell, projectID: "p") == 1)
        #expect(BoardActivity.untrackedNeedsYou(in: shell, projectID: "") == 2)
        #expect(BoardActivity.all.rows(in: shell, projectID: "p").map(\.id) == ["bound", "ordinary", "working", "idle"])
        let pending = BoardActivity.needsYou.rows(in: shell, projectID: "p")
        #expect(pending.map(\.id) == ["bound", "chat", "other", "ordinary"])
        let home = HomePlan.build(shell: shell, team: TeamModel())
        #expect(home.needsYouTotal == pending.count)
        #expect(home.needsYou.map(\.id) == Array(pending.prefix(3).map(\.id)))
        #expect(home.awaitingReview.map(\.id) == ["delivery"])

        ordinary.taskID = "tracked"
        shell.apply(.with {
            $0.delta = .with {
                $0.threads = [ordinary]
                $0.tasks = [.with { $0.id = "tracked"; $0.threadID = ordinary.id; $0.stage = .needsYou }]
            }
        }, seq: 2)
        #expect(BoardActivity.untrackedNeedsYou(in: shell, projectID: "p") == 0)
        #expect(BoardActivity.needsYou.rows(in: shell, projectID: "").count == pending.count)
        #expect(TaskPlan.build(activeTasks: Array(shell.tasks.values), terminalTasks: []).tasks(in: .needsYou).count == 2)
    }

    @Test func aForwardedRequestIsOnlyActionableOnThePresenter() {
        var parent = thread("owner", .waitingApproval)
        parent.pendingRequests = 1
        var child = thread("worker", .waitingApproval)
        child.parentThreadID = parent.id
        child.weakAttention = true
        var shell = ShellModel()
        shell.apply(.with { $0.snapshot = .with { $0.threads = [parent, child] } }, seq: 1)
        #expect(BoardActivity.untrackedNeedsYou(in: shell, projectID: "") == 1)
        #expect(BoardActivity.needsYou.rows(in: shell, projectID: "").map(\.id) == ["owner"])
        #expect(BoardActivity.all.rows(in: shell, projectID: "").map(\.id) == ["owner", "worker"])
        #expect(HomePlan.build(shell: shell, team: TeamModel()).needsYou.map(\.id) == ["owner"])
        #expect(BoardColumn.requestAncestor(child, threads: shell.threads)?.id == "owner")
    }

    @Test func taskCardOnlyOffersItsOwnBlockerEvenWhenAnotherApprovalIsFirst() {
        var task = VPTaskSummary.with { $0.stage = .needsYou; $0.blockingRequestID = "mine" }
        let child = VPRuntimeRequest.with { $0.id = "forwarded"; $0.kind = .commandApproval }
        let own = VPRuntimeRequest.with { $0.id = "mine"; $0.kind = .question }
        #expect(AttentionRules.blocker(for: task, among: [child, own]) == own)
        #expect(AttentionRules.blocker(for: task, among: [child]) == nil)
        task.blockingRequestID = ""
        #expect(AttentionRules.blocker(for: task, among: [child]) == nil)
    }

    @Test func onlyOrdinaryLiveRootsCanBeTracked() {
        var candidate = thread("thread", .running)
        #expect(candidate.canTrackAsTask)
        candidate.pipelineTemplate = "pipeline"
        #expect(!candidate.canTrackAsTask)
        candidate.pipelineTemplate = ""
        candidate.parentThreadID = "parent"
        #expect(!candidate.canTrackAsTask)
        candidate.parentThreadID = ""
        candidate.taskID = "task"
        #expect(!candidate.canTrackAsTask)
        candidate.taskID = ""
        candidate.chatKind = .group
        #expect(!candidate.canTrackAsTask)
        #expect(!thread("done", .idle, lifecycle: .done).canTrackAsTask)
    }

    @Test func columnsFollowTheDerivedStatus() {
        #expect(BoardColumn.of(thread("a", .waitingApproval)) == .needsYou)
        #expect(BoardColumn.of(thread("b", .failed)) == .needsYou)
        #expect(BoardColumn.of(thread("d", .running)) == .inProgress)
        #expect(BoardColumn.of(thread("e", .idle)) == .idle)
        #expect(BoardColumn.of(thread("f", .idle, lifecycle: .done)) == .done)
        #expect(BoardColumn.of(thread("g", .running, lifecycle: .later)) == nil)
        #expect(BoardColumn.of(thread("h", .idle, lifecycle: .archived)) == nil)
    }

    @Test func idleThreadsHaveTheirOwnCount() {
        let columns = BoardColumn.arrange([thread("idle-new", .idle, updated: 30), thread("run-old", .running, updated: 10),
                                           thread("run-new", .queued, updated: 20), thread("run-new", .queued, updated: 20),
                                           thread("done-1", .idle, lifecycle: .done, completed: 5), thread("done-2", .idle, lifecycle: .done, completed: 9)])
        #expect(columns[.inProgress]?.map(\.id) == ["run-new", "run-old"])
        #expect(columns[.idle]?.map(\.id) == ["idle-new"])
        #expect(columns[.done]?.map(\.id) == ["done-2", "done-1"])
    }

    @Test func durationRunsUntilTheTurnEnds() {
        var running = thread("r", .running)
        running.turnStartedAtMs = 1_000
        #expect(running.turnDuration(now: Date(timeIntervalSince1970: 4)) == .milliseconds(3_000))
        running.turnCompletedAtMs = 2_500
        #expect(running.turnDuration(now: Date(timeIntervalSince1970: 99)) == .milliseconds(1_500))
        #expect(thread("x", .idle).turnDuration(now: Date()) == nil)
    }
}

extension BoardTests {
    @Test func scopedPagesIgnoreLateSuccessAndRetryTheFailedPage() {
        var history = BoardHistory()
        let (old, first) = history.begin(project: "a", more: false)
        let (new, second) = history.begin(project: "b", more: false)
        #expect(first.limit == 50 && second.projectID == "b")
        history.finish(new, request: second, response: .with {
            $0.threads = [thread("1", .idle, lifecycle: .done)]
            $0.nextPageToken = "next"
        })
        history.finish(old, request: first, response: .with { $0.threads = (1...50).map { thread("a\($0)", .idle) } })
        let (page, request) = history.begin(project: "b", more: true)
        history.finish(page, request: request, response: nil)
        #expect(history.failed && history.threads.map(\.id) == ["1"])
        let (retry, resumed) = history.begin(project: "b", more: true)
        #expect(resumed.projectID == "b" && resumed.pageToken == "next")
        history.finish(retry, request: resumed, response: .with {
            $0.threads = [thread("1", .idle), thread("2", .idle)]
        })
        #expect(!history.failed && history.threads.map(\.id) == ["1", "2"])
    }

    @Test func delegatedRequestNavigationDoesNotInventARequest() {
        var parent = thread("p", .idle)
        parent.chatKind = .group
        parent.pendingRequests = 1
        var child = thread("c", .waitingApproval)
        child.parentThreadID = parent.id
        let threads = ["p": parent, "c": child]
        #expect(BoardColumn.of(parent) == nil)
        #expect(BoardColumn.activeChats(threads.values, project: "").first?.id == "p")
        #expect(BoardColumn.requestAncestor(child, threads: threads)?.id == "p")
        #expect(BoardColumn.requestAncestor(child, threads: [:]) == nil)
        child.pendingRequests = 1
        #expect(BoardColumn.requestAncestor(child, threads: threads) == nil)
        child.pendingRequests = 0
        parent.pendingRequests = 0
        parent.parentThreadID = "c"
        #expect(BoardColumn.requestAncestor(child, threads: ["c": child, "p": parent]) == nil)
        child.status = .idle
        #expect(BoardColumn.of(child) == .idle)
        #expect(TeamPlan.visibleTask("c", chatID: "other", threads: threads) == nil)
        for state in [VPThreadLifecycle.done, .later, .archived, .active] {
            parent.lifecycle = state
            #expect(TeamPlan.ordinary([parent, child]) == [child])
        }
    }

    @Test func completionRequiresVisibleLiveChat() {
        var chat = thread("p", .idle, completed: 500)
        chat.chatKind = .group
        for visible in [false, true] {
            for live in [false, true] {
                for key in [false, true] {
                    let seen = TeamPlan.seenCompletion(chat, atBottom: visible, focused: key, live: live)
                    #expect(seen == (visible && live && key ? 500 : nil))
                }
            }
        }
        chat.status = .running
        #expect(TeamPlan.seenCompletion(chat, atBottom: true, focused: true, live: true) == nil)
    }

    @Test func memberEchoAndFormRetries() {
        let member = VPTeamMember.with { $0.id = "m"; $0.name = "Fox" }
        #expect(TeamPlan.memberNameTaken("Fox", editing: "", members: [member], submitting: false))
        #expect(!TeamPlan.memberNameTaken("Fox", editing: "", members: [member], submitting: true))
        #expect(!TeamPlan.memberNameTaken("Fox", editing: "m", members: [member], submitting: false))
        var attempt = FormAttempt<VPThreadCreateRequest>()
        var request = VPThreadCreateRequest.with { $0.initialMessage.text = "first" }
        let id = attempt.command(for: request)
        #expect(attempt.command(for: request) == id)
        request.initialMessage.text = "changed"
        let other = attempt.command(for: request)
        #expect(id != other)
        attempt.clear()
        #expect(attempt.command(for: request) != other)
    }

    @Test func recoveryTargetsTheResponderOrFallsBackToManualSelection() {
        var error = VPVeilError()
        #expect(TeamPlan.setupTarget(error) == nil)
        error.recovery = [.with { $0.runSetup.instanceID = "responder" }]
        #expect(TeamPlan.setupTarget(error) == "responder")
        error.recovery.append(.with { $0.runSetup.instanceID = "other" })
        #expect(TeamPlan.setupTarget(error) == nil)
    }

    @MainActor @Test func selectedApprovalFollowsIdentity() {
        let store = RequestDraftStore()
        var requests = (1...5).map { index in VPRuntimeRequest.with { $0.id = "r\(index)"; $0.kind = .commandApproval } }
        store.reconcile(threadID: "t", openRequests: requests, resolvedQuestions: [])
        store.selectRequest("r4", in: "t")
        requests.removeFirst()
        #expect(store.activeRequestID(for: "t", among: requests) == "r4")
        requests.removeAll { $0.id == "r4" }
        store.reconcile(threadID: "t", openRequests: requests, resolvedQuestions: [])
        #expect(store.activeRequestID(for: "t", among: requests) != "r4")
    }
}
