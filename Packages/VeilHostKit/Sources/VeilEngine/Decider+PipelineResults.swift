import Foundation
import VeilProtocol

extension DecisionContext {
    /// Join read-only reviewers before any writes. A single change request wins;
    /// failed or incomplete reports require a human decision, never a majority vote.
    mutating func collectPipelineResults(_ root: inout ThreadRecord, _ run: inout PipelineRun) -> Bool {
        var outcomes: [PipelineResult] = []
        var invalid = false
        for id in run.workers {
            guard let child = state.threads[id], child.delegation?.returned == true, child.activeTurnID == nil,
                  child.settlingTurnID == nil, child.queuedTurnIDs.isEmpty else { return false }
            let last = child.lastTurnID.flatMap { state.turns[$0] }
            let main = run.active == id
            let report = main ? run.report : run.peerReports?[id]
            let prompted = main ? run.prompted : run.peerPrompted?.contains(id) == true
            if last?.status == .completed, report == nil, !prompted, child.delegation?.cancelled != true {
                if main { run.prompted = true }
                else { run.peerPrompted = (run.peerPrompted ?? []) + [id] }
                var retry = child
                retry.delegation?.returned = false
                put(retry)
                root.pipeline = run
                put(root)
                var message = MessageInput(text: "Submit the required veil_stage_report now. Do not repeat work.")
                message.notice = NoticeRecord(code: "pipeline.missing_report")
                do {
                    _ = try send(id, message, delivery: .queue, route: nil)
                    return false
                } catch { put(child) }
            }
            outcomes.append(.init(stage: run.stage, threadID: id, round: run.round, report: report))
            if let after = last?.checkpointAfter {
                root.lastCheckpoint = after
                if let stats = last?.changeStats, stats.files > 0 { root.changeStats = stats }
            }
            if last?.status != .completed || last?.checkpointAfter == nil || child.delegation?.cancelled == true || report == nil {
                invalid = true
            }
        }
        run.results += outcomes
        run.active = nil
        run.parallel = nil
        run.peerReports = nil
        run.peerPrompted = nil
        run.prompted = false
        run.report = nil
        let verdicts = Set(outcomes.compactMap { $0.report?.verdict })
        if invalid || verdicts.contains("not_reproduced") {
            openPipelineGate(&root, &run, paused: true)
            return false
        }
        return transition(&root, &run, needsChanges: !verdicts.isDisjoint(with: ["changes", "fail"]))
    }

    private mutating func transition(_ root: inout ThreadRecord, _ run: inout PipelineRun, needsChanges: Bool) -> Bool {
        if needsChanges {
            guard run.round < run.maxRounds, let next = run.stages.firstIndex(of: .code) else {
                openPipelineGate(&root, &run, paused: true)
                return false
            }
            run.round += 1
            run.index = next
        } else { run.index += 1 }
        return true
    }

    /// The command is a check, not an author of changes. The immutable review
    /// target stays at the preceding agent checkpoint, excluding build output.
    mutating func finishPipelineCommand(_ id: ThreadID, attempt: ItemID, code: Int32?) {
        guard var root = state.threads[id], root.lifecycle != .archived && root.lifecycle != .done,
              var run = root.pipeline, run.status == .running,
              run.commandAttempt == attempt, run.usesCommand(run.stage) else { return }
        let report = code.map { PipelineReport(verdict: $0 == 0 ? "pass" : "fail", summary: "exit_code=\($0)") }
        run.results.append(.init(stage: run.stage, threadID: id, round: run.round, report: report,
                                 terminalID: run.terminalID, exitCode: code))
        run.commandAttempt = nil
        run.terminalID = nil
        guard let code else {
            openPipelineGate(&root, &run, paused: true)
            return
        }
        if transition(&root, &run, needsChanges: code != 0) {
            root.pipeline = run
            put(root)
        }
    }
}
