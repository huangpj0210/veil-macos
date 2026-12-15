import Foundation
import VeilProtocol

extension DecisionContext {
    mutating func startPipeline(source: ThreadID, run: PipelineRun) throws {
        guard case .local = envelope.origin else { throw DomainError(VPErrorCode.notAuthorized) }
        try run.validate()
        let parent = try thread(source)
        try requireOrdinaryThread(parent)
        guard parent.delegation == nil, let project = parent.projectID, parent.lifecycle == .active,
              parent.activeTurnID == nil, parent.queuedTurnIDs.isEmpty, parent.settlingTurnID == nil,
              case .ready(_, _, true) = parent.workspace, let code = run.roles["code"] else {
            throw DomainError(VPErrorCode.threadBusy)
        }
        for role in run.roles.values {
            guard let instance = state.instances[role.selection.instance], instance.state.isRunnable,
                  try role.allowedMode(on: instance, parent: parent.runtimeMode) == role.ceiling else {
                throw DomainError(VPErrorCode.threadCannotRun)
            }
        }
        let sourceTurn: TurnID = parent.lastTurnID ?? mint.next()
        var job = Delegation(parent: source, source: sourceTurn, role: code, maxSeconds: run.maxSeconds, maxTokens: run.maxTokens)
        job.managed = true
        var spec = NewThread(projectID: project, title: String(run.task.prefix(80)), workspaceMode: .worktree,
                             selection: code.selection, runtimeMode: parent.runtimeMode)
        spec.delegation = job
        try createThread(spec)
        guard case let .thread(id, _) = result, var root = state.threads[id] else { throw DomainError(VPErrorCode.hostInternal) }
        root.pipeline = run
        put(root)
        var input = newItem(thread: id, turn: nil, kind: .userMessage, status: .completed)
        replaceText(&input, run.task)
        put(input)
    }

    mutating func stageReport(child id: ThreadID, session: SessionID, report: PipelineReport) throws {
        guard case .agent(id) = envelope.origin, let child = state.threads[id], let turn = child.activeTurnID,
              state.turns[turn]?.sessionID == session, child.delegation?.managed == true,
              child.delegation?.cancelled == false, let parent = child.parentThreadID, var root = state.threads[parent],
              var run = root.pipeline, run.status == .running, run.workers.contains(id) else {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        let previous = run.active == id ? run.report : run.peerReports?[id]
        guard report.valid(for: run.stage), previous == nil || previous == report else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "stage_report"])
        }
        if run.active == id { run.report = report }
        else {
            if run.peerReports == nil { run.peerReports = [:] }
            run.peerReports?[id] = report
        }
        root.pipeline = run
        put(root)
    }

    mutating func cancelPipeline(_ id: ThreadID, bump: Bool = true) {
        guard var root = state.threads[id], var run = root.pipeline, run.isRunning else { return }
        if let gate = run.gate, var request = state.requests[gate], request.status == .open {
            request.status = .cancelled
            request.cancelReason = "pipeline_cancelled"
            put(request)
        }
        run.status = .cancelled
        run.gate = nil
        run.active = nil
        run.parallel = nil
        run.commandAttempt = nil
        run.terminalID = nil
        root.pipeline = run
        root.delegation?.returned = true
        root.delegation?.cancelled = true
        put(root, bump: bump)
    }

    /// Acknowledgements from an old CLI cannot complete a replacement stage.
    /// A boot reopens host gates; an interrupted write waits for a human retry.
    mutating func advancePipelines() {
        var ids = Set<ThreadID>()
        for key in order {
            guard case let .thread(id) = key else { continue }
            if state.threads[id]?.pipeline != nil { ids.insert(id) }
            if let parent = state.threads[id]?.parentThreadID, state.threads[parent]?.pipeline != nil { ids.insert(parent) }
        }
        if case .recoverAfterRestart = envelope.command {
            ids.formUnion(state.threads.values.filter { $0.pipeline?.isRunning == true }.map(\.id))
        }
        let original = result
        defer { result = original }
        for id in ids.sorted() {
            guard var root = state.threads[id], var run = root.pipeline, run.isRunning else { continue }
            if root.lifecycle == .archived || root.lifecycle == .done { cancelPipeline(id, bump: false); continue }
            if case .failed = root.workspace { cancelPipeline(id); continue }
            guard root.workspace.isReady else { continue }
            if let gate = run.gate {
                guard state.requests[gate]?.status != .open else { continue }
                run.gate = nil
                openPipelineGate(&root, &run, paused: run.status == .paused)
                continue
            }
            if run.commandAttempt != nil {
                if case .recoverAfterRestart = envelope.command {
                    run.commandAttempt = nil
                    run.terminalID = nil
                    openPipelineGate(&root, &run, paused: true)
                }
                continue
            }
            if !run.workers.isEmpty, !collectPipelineResults(&root, &run) { continue }
            if run.usesCommand(run.stage) {
                let attempt: ItemID = mint.next()
                run.commandAttempt = attempt
                root.pipeline = run
                put(root)
                enqueue(.verifyPipeline(root.id, attempt), lane: root.id)
            } else if run.stage.role == nil {
                openPipelineGate(&root, &run, paused: false)
            } else {
                launchPipelineStage(&root, &run)
            }
        }
    }

    private mutating func launchPipelineStage(_ root: inout ThreadRecord, _ run: inout PipelineRun) {
        guard let key = run.stage.role else { return }
        var next = self
        do {
            let main = try next.makeStage(root, run, key)
            if run.stage == .review, let second = run.parallelReviewRole {
                run.parallel = [try next.makeStage(root, run, second)]
            }
            self = next
            run.active = main
            run.status = .running
            root.pipeline = run
            put(root)
        } catch {
            openPipelineGate(&root, &run, paused: true)
        }
    }

    private mutating func makeStage(_ root: ThreadRecord, _ run: PipelineRun, _ key: String) throws -> ThreadID {
        guard var role = run.roles[key], let source = root.delegation?.source,
              let provider = state.instances[role.selection.instance], provider.state.isRunnable,
              (try? role.allowedMode(on: provider, parent: root.runtimeMode)) == role.ceiling else {
            throw DomainError(VPErrorCode.threadCannotRun)
        }
        // The whole pipeline already owns a private linked worktree. All
        // sequential stages need to see the preceding stage's uncommitted edits.
        role.isolated = false
        var job = Delegation(parent: root.id, source: source, role: role, maxSeconds: run.maxSeconds, maxTokens: run.maxTokens)
        job.managed = true
        var message = MessageInput(text: run.prompt(), threadRefs: run.results.filter { $0.threadID != root.id }.suffix(3).map(\.threadID))
        message.notice = NoticeRecord(code: "pipeline.stage", args: ["stage": run.stage.rawValue])
        var spec = NewThread(projectID: root.projectID, title: String(run.task.prefix(80)), workspaceMode: .main,
                             selection: role.selection, runtimeMode: role.ceiling, initialMessage: message)
        spec.delegation = job
        try createThread(spec)
        guard case let .thread(child, _) = result else { throw DomainError(VPErrorCode.hostInternal) }
        return child
    }

    mutating func openPipelineGate(_ root: inout ThreadRecord, _ run: inout PipelineRun, paused: Bool) {
        let reason = paused ? "pipeline.retry" : run.stage == .approvePlan ? "pipeline.plan" : "pipeline.delivery"
        var options = [DecisionOption(id: "approve", kind: .accept)]
        if !paused && run.round < run.maxRounds { options.append(.init(id: "revise", kind: .decline)) }
        options.append(.init(id: "cancel", kind: .cancel))
        let request = RequestRecord(id: mint.next(), threadID: root.id, presentThreadID: root.id,
                                    turnID: nil, itemID: nil, sessionID: nil, nativeID: "pipeline-" + root.id.rawValue,
                                    kind: .gate, risk: .medium, status: .open, command: nil, cwd: nil, reason: reason,
                                    paths: [], options: options, questions: [], sourceLabel: root.title, createdAt: now)
        run.gate = request.id
        run.status = paused ? .paused : .waiting
        root.pipeline = run
        put(request)
        wake(&root)
        put(root)
    }

    mutating func resolvePipelineGate(_ request: RequestRecord, _ decision: RequestDecision) throws {
        guard var root = state.threads[request.threadID], var run = root.pipeline, request.id == run.gate else { return }
        run.gate = nil
        switch decision.kind {
        case .cancel:
            run.status = .cancelled
            root.delegation?.returned = true
            root.delegation?.cancelled = true
        case .accept where run.status == .paused:
            run.status = .running
        case .accept where run.stage == .delivery:
            run.status = .completed
            root.delegation?.returned = true
        case .accept:
            run.index += 1
            run.status = .running
        case .decline:
            guard run.round < run.maxRounds else { throw DomainError(VPErrorCode.invalidArgument) }
            run.round += 1
            run.feedback = decision.feedback.map { String($0.prefix(2048)) }
            run.index = run.stage == .approvePlan ? 0 : (run.stages.firstIndex(of: .code) ?? 0)
            run.status = .running
        default: throw DomainError(VPErrorCode.invalidArgument)
        }
        root.pipeline = run
        put(root)
    }
}
