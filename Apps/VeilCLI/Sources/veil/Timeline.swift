import Foundation
import VeilClientRuntime
import VeilProtocol

/// Prints a thread's timeline, incrementally when following.
final class TimelinePrinter {
    private let json: Bool
    private var printedText: [String: String] = [:]
    private var started: Set<String> = []
    private var finished: Set<String> = []
    private var announcedRequests: Set<String> = []
    private var atLineStart = true

    init(json: Bool) { self.json = json }

    func show(_ client: VPClient, thread: String) async throws {
        let model = try await subscribe(client, thread: thread) { $0.hasSnapshot }
        if json {
            Swift.print(try VPThreadSnapshot.with {
                $0.thread = model.thread ?? VPThreadSummary()
                $0.items = model.timeline
                $0.requests = model.openRequests
                $0.turns = model.turns.values.sorted { $0.ordinal < $1.ordinal }
            }.jsonString())
            return
        }
        render(model)
        finishLine()
        if let summary = model.thread { printState(summary) }
    }

    private func printState(_ summary: VPThreadSummary) {
        print(L("cli.thread.state \(Labels.title(summary)) \(Labels.status(summary.status))"))
        if summary.hasStatusError { print("  " + VPRemoteError(summary.statusError).localized) }
    }

    func follow(_ client: VPClient, thread: String, expectTurn: Bool = false, targetTurnID: String? = nil) async throws {
        var sawWork = false
        var initialTurnIDs: Set<String>?
        let target = targetTurnID.flatMap { $0.isEmpty ? nil : $0 }
        let model = try await subscribe(client, thread: thread) { [self] model in
            if !json { render(model) }
            if let target {
                if let targetTurn = model.turns[target] {
                    let activeStatuses: [VPTurnStatus] = [.queued, .starting, .running, .waitingRequest]
                    return !activeStatuses.contains(targetTurn.status) && model.activeTurn == nil && !model.hasQueuedTurns
                }
                return false
            }
            if initialTurnIDs == nil, model.hasSnapshot {
                initialTurnIDs = Set(model.turns.keys)
            }
            if model.activeTurn != nil || model.hasQueuedTurns {
                sawWork = true
            } else if expectTurn, let baseline = initialTurnIDs, !Set(model.turns.keys).subtracting(baseline).isEmpty {
                sawWork = true
            }
            return sawWork && model.activeTurn == nil && !model.hasQueuedTurns
        }
        finishLine()
        guard let summary = model.thread else { return }
        if json {
            Swift.print(try summary.jsonString())
        } else {
            printState(summary)
        }
    }

    private func subscribe(_ client: VPClient, thread: String, until done: (ThreadModel) -> Bool) async throws -> ThreadModel {
        let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with { $0.threadID = thread })
        var model = ThreadModel()
        for try await item in stream.items {
            model.apply(try VPThreadUpdate(serializedBytes: item.payload), seq: item.seq)
            if done(model) { break }
        }
        client.cancel(stream: stream.sid)
        return model
    }

    private func write(_ text: String) {
        let text = terminalSanitized(text)
        print(text, terminator: "")
        fflush(stdout)
        if let last = text.last { atLineStart = last == "\n" }
    }

    private func finishLine() { if !atLineStart { write("\n") } }

    private func render(_ model: ThreadModel) {
        for item in model.timeline { render(item) }
        for request in model.openRequests where announcedRequests.insert(request.id).inserted {
            finishLine()
            let subject = request.command.isEmpty ? request.paths.joined(separator: ", ") : request.command
            write(L("cli.request.open \(request.id) \(Labels.risk(request.risk)) \(subject)") + "\n")
            if !request.reason.isEmpty { write("    \(request.reason)\n") }
            for question in request.questions { write("    \(question.text)\n") }
            write("    " + L("cli.request.hint \(request.id)") + "\n")
        }
    }

    private func render(_ item: VPItem) {
        let done = item.status != .inProgress
        switch item.kind {
        case .reasoning where item.text.isEmpty:
            break
        case .userMessage, .assistantMessage, .reasoning:
            if started.insert(item.id).inserted {
                finishLine()
                switch item.kind {
                case .userMessage: write("› ")
                case .reasoning: write("· ")
                default: break
                }
            }
            let prior = printedText[item.id] ?? ""
            if item.text != prior {
                if item.text.hasPrefix(prior) {
                    write(String(item.text.dropFirst(prior.count)))
                } else {
                    if !prior.isEmpty { finishLine() }
                    write(item.text)
                }
                printedText[item.id] = item.text
            }
            if done, finished.insert(item.id).inserted { finishLine() }
        case .command:
            if started.insert(item.id).inserted {
                finishLine()
                write("$ \(item.command.command)\n")
            }
            if done, finished.insert(item.id).inserted {
                let summary = item.command.outputSummary.split(separator: "\n").prefix(6).map { "    \($0)" }.joined(separator: "\n")
                if !summary.isEmpty { write(summary + "\n") }
                write("    " + itemOutcome(item) + "\n")
            }
        case .fileChange:
            if done, finished.insert(item.id).inserted {
                finishLine()
                for change in item.fileChanges { write("± \(change.path) (+\(change.additions) −\(change.deletions))\n") }
                if item.status == .declined { write("    " + L("item.status.declined") + "\n") }
            }
        case .toolCall:
            if done, finished.insert(item.id).inserted {
                finishLine()
                write("⚙ \(item.toolCall.server.isEmpty ? "" : item.toolCall.server + ".")\(item.toolCall.tool)\n")
            }
        case .plan:
            if done || started.insert(item.id).inserted {
                if done { guard finished.insert(item.id).inserted else { return } }
                finishLine()
                write(L("item.plan") + "\n")
                for step in item.plan.steps {
                    let mark = step.status == .completed ? "✓" : (step.status == .inProgress ? "→" : "·")
                    write("  \(mark) \(step.text)\n")
                }
            }
        case .webSearch:
            if finished.insert(item.id).inserted {
                finishLine()
                write(L("item.web_search \(item.text)") + "\n")
            }
        case .agentSwitch:
            if finished.insert(item.id).inserted {
                finishLine()
                let args = item.notice.args
                func side(_ side: String) -> String {
                    let custom = args["\(side)_name"].flatMap { $0.isEmpty ? nil : $0 }
                    let provider = custom ?? Labels.driver(args[side] ?? "")
                    guard let model = [args["\(side)_model_name"], args["\(side)_model"]]
                        .compactMap({ $0 })
                        .first(where: { !$0.isEmpty }) else { return provider }
                    return "\(provider) · \(model)"
                }
                let from = side("from"), to = side("to")
                let title = item.notice.code == "context.sync" ? L("item.context_sync \(to)") : L("item.agent_switch \(from) \(to)")
                write(title + "\n")
            }
        case .notice:
            let settled = item.status != .inProgress
            if settled ? finished.insert(item.id).inserted : started.insert(item.id).inserted {
                finishLine()
                write(noticeText(item.notice, status: item.status) + "\n")
            }
        case .error:
            if finished.insert(item.id).inserted {
                finishLine()
                if item.hasError {
                    write(VPRemoteError(item.error).localized + "\n")
                } else if !item.text.isEmpty {
                    write(item.text + "\n")
                }
            }
        default:
            break
        }
    }

    private func noticeText(_ notice: VPNotice, status: VPItemStatus) -> String {
        switch notice.code {
        case "compaction":
            switch status {
            case .inProgress: return L("notice.compaction.in_progress")
            case .completed: return L("notice.compaction.completed")
            default: return L("notice.compaction.failed")
            }
        case "workspace.branch_changed":
            let from = notice.args["from"] ?? ""
            let to = notice.args["to"] ?? ""
            return L("notice.workspace.branch_changed \(from) \(to)")
        case "workspace.recovery_saved":
            return L("notice.workspace.recovery_saved \(notice.args["ref"] ?? "")")
        case "guardrail.blocked":
            return L("notice.guardrail.blocked \(notice.args["rule"] ?? "") \(notice.args["command"] ?? "")")
        case "thread.rolled_back":
            let turns = notice.args["turns"] ?? "1"
            return notice.args["restored"] == "1"
                ? L("notice.thread.rolled_back_files \(turns)")
                : L("notice.thread.rolled_back \(turns)")
        case "surface.agent_waiting":
            return L("notice.surface.agent_waiting")
        case "surface.returned":
            return L("notice.surface.returned")
        case "surface.turn_stopped":
            return L("notice.surface.turn_stopped")
        case "task.created":
            let title = notice.args["title"] ?? ""
            let task = notice.args["task"] ?? ""
            return L("notice.task.created \(title) \(task)")
        case "task.delivered":
            let title = notice.args["title"] ?? ""
            let task = notice.args["task"] ?? ""
            return L("notice.task.delivered \(title) \(task)")
        default:
            return L(dynamic: "notice.\(notice.code)", fallback: L("notice.unknown"))
        }
    }

    private func itemOutcome(_ item: VPItem) -> String {
        switch item.status {
        case .declined: L("item.status.declined")
        case .interrupted: L("item.status.interrupted")
        case .failed where item.command.hasExitCode: L("item.command.exit \(Int(item.command.exitCode))")
        case .failed: L("item.status.failed")
        default: item.command.hasExitCode ? L("item.command.exit \(Int(item.command.exitCode))") : L("item.status.completed")
        }
    }
}
