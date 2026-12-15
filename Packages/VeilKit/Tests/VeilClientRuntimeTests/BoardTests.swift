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
