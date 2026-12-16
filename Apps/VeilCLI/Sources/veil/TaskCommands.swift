import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

/// Engineering task lifecycle CLI (`veil task ...`, doc 06 §6.2, VP-07).
struct TaskCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "task",
            abstract: L("cli.engtask.abstract"),
            subcommands: [List.self, Show.self, Create.self, Start.self, Review.self, Deliver.self, Cancel.self, Reopen.self, Archive.self, Verify.self]
        )
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.member"))) var member: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.stage"))) var stage: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.search"))) var search: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.all"))) var all = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.terminal"))) var terminal = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.archived"))) var archived = false
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.limit"))) var limit: UInt32 = 50

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let projectID = try await resolveProjectTarget(client, project)
                let parsedStage = try parseStage(stage)
                let response: VPTaskListResponse = try await client.call(.taskList, VPTaskListRequest.with {
                    $0.projectID = projectID
                    $0.assigneeMemberID = member ?? ""
                    if let parsedStage { $0.stage = parsedStage }
                    $0.includeTerminal = all
                    $0.onlyTerminal = terminal
                    $0.includeArchived = archived
                    $0.search = search ?? ""
                    $0.limit = limit
                })
                try emit(response, options) {
                    if response.tasks.isEmpty {
                        print(L("cli.engtask.list.empty"))
                        return
                    }
                    for task in response.tasks {
                        let owner = taskAssigneeLabel(task)
                        let stageText = taskStageLabel(task.stage)
                        print("\(task.id)  \(stageText)  [\(owner)]  \(task.title)")
                    }
                }
            }
        }
    }

    struct Show: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.show.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskGet, VPTaskGetRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    printTaskDetail(response.task)
                }
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.create.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.requirements"))) var requirements: String = ""
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.title"))) var title: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.criteria"))) var criteria: String = ""
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.member"))) var member: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.agent"))) var agent: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.model"))) var model: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.workspace"))) var workspace: Workspace?
        enum Workspace: String, ExpressibleByArgument, CaseIterable {
            case main, worktree, scratch

            init?(argument: String) {
                self.init(rawValue: argument.lowercased())
            }
        }
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.mode"))) var mode: RuntimeModeOption?
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.start"))) var start = false
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.track"))) var track: String?

        mutating func validate() throws {
            let hasModel = model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasAgent = agent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasMember = member?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false

            if hasModel && !hasAgent {
                throw ValidationError(L("cli.engtask.error.model_requires_agent"))
            }
            if hasMember && hasAgent {
                throw ValidationError(L("cli.engtask.error.assignee_conflict"))
            }
        }

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let projectID = try await resolveProjectTarget(client, project)
                var selection: VPModelSelection?
                if let agent, !agent.isEmpty {
                    let providers: VPProviderListResponse = try await client.call(.providerList)
                    let matched = providers.providers.first { $0.id == agent || $0.driver == agent }
                    guard let matched else {
                        throw CLIFailure(description: L("cli.engtask.error.agent_not_found \(agent)"))
                    }
                    selection = VPModelSelection.with {
                        $0.instanceID = matched.id
                        $0.model = model ?? ""
                    }
                }
                let response: VPTaskResponse = try await client.call(.taskCreate, VPTaskCreateRequest.with {
                    $0.projectID = projectID
                    $0.title = title ?? ""
                    $0.requirements = requirements
                    $0.acceptanceCriteria = criteria
                    $0.assigneeMemberID = member ?? ""
                    if let selection { $0.assigneeSelection = selection }
                    $0.startNow = start
                    $0.trackThreadID = track ?? ""
                    $0.launch = VPTaskLaunchOptions.with {
                        if let workspace {
                            switch workspace {
                            case .main: $0.workspaceMode = .main
                            case .worktree: $0.workspaceMode = .worktree
                            case .scratch: $0.workspaceMode = .scratch
                            }
                        }
                        if let mode { $0.runtimeMode = mode.wire }
                    }
                })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.threadID.isEmpty ? "-" : s.threadID)  \(s.title)")
                }
            }
        }
    }

    struct Start: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.start.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskStart, VPTaskStartRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.threadID)  \(s.title)")
                }
            }
        }
    }

    struct Review: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.review.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.delivery"))) var delivery: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.accept"))) var accept = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.engtask.option.request_changes"))) var requestChanges = false
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.comment"))) var comment: String = ""

        func run() async throws {
            try await VeilCLI.run {
                guard accept != requestChanges else {
                    throw CLIFailure(description: L("cli.engtask.error.review_verdict"))
                }
                let client = try await connect(options)
                defer { client.close() }
                let deliveryID: String
                if let delivery, !delivery.isEmpty {
                    deliveryID = delivery
                } else {
                    let current: VPTaskResponse = try await client.call(.taskGet, VPTaskGetRequest.with { $0.taskID = taskID })
                    deliveryID = current.task.currentDelivery.id
                }
                let response: VPTaskReviewResponse = try await client.call(.taskReview, VPTaskReviewRequest.with {
                    $0.taskID = taskID
                    $0.deliveryID = deliveryID
                    $0.verdict = accept ? .accepted : .changesRequested
                    $0.comment = comment
                })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.title)")
                }
            }
        }
    }

    struct Deliver: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.deliver.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskDeliver, VPTaskDeliverRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(response.task.currentDelivery.id)")
                }
            }
        }
    }

    struct Cancel: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.cancel.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskCancel, VPTaskActionRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.title)")
                }
            }
        }
    }

    struct Reopen: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.reopen.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskReopen, VPTaskActionRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.title)")
                }
            }
        }
    }

    struct Archive: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.archive.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskResponse = try await client.call(.taskArchive, VPTaskActionRequest.with { $0.taskID = taskID })
                try emit(response, options) {
                    let s = response.task.summary
                    print("\(s.id)  \(taskStageLabel(s.stage))  \(s.title)")
                }
            }
        }
    }

    struct Verify: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.engtask.verify.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.engtask.arg.id"))) var taskID: String
        @Option(name: .long, help: ArgumentHelp(L("cli.engtask.option.trust_digest"))) var trustDigest: String = ""

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                defer { client.close() }
                let response: VPTaskVerifyResponse = try await client.call(.taskVerify, VPTaskVerifyRequest.with {
                    $0.taskID = taskID
                    $0.trustDigest = trustDigest
                })
                try emit(response, options) {
                    if response.requiresTrust {
                        print(L("cli.engtask.verify.requires_trust \(response.commandText) \(response.commandDigest)"))
                    } else {
                        let s = response.task.summary
                        print("\(s.id)  \(taskStageLabel(s.stage))  \(response.task.currentDelivery.hostVerification.exitCode)")
                    }
                }
            }
        }
    }
}

private func parseStage(_ raw: String?) throws -> VPTaskStage? {
    guard let raw, !raw.isEmpty else { return nil }
    switch raw.lowercased() {
    case "todo": return .todo
    case "in_progress", "inprogress": return .inProgress
    case "needs_you", "needsyou": return .needsYou
    case "awaiting_review", "awaitingreview", "review": return .awaitingReview
    case "done": return .done
    case "cancelled", "canceled": return .cancelled
    default: throw CLIFailure(description: L("cli.engtask.error.invalid_stage \(raw)"))
    }
}

private func taskStageLabel(_ stage: VPTaskStage) -> String {
    switch stage {
    case .todo: "todo"
    case .inProgress: "in_progress"
    case .needsYou: "needs_you"
    case .awaitingReview: "awaiting_review"
    case .done: "done"
    case .cancelled: "cancelled"
    default: "unknown"
    }
}

private func taskAssigneeLabel(_ task: VPTaskSummary) -> String {
    guard task.hasAssignee else { return "-" }
    if task.assignee.kind == .member { return task.assignee.memberName }
    if !task.assignee.driver.isEmpty { return task.assignee.driver }
    return task.assignee.selection.instanceID
}

private func printTaskDetail(_ detail: VPTaskDetail) {
    let s = detail.summary
    print("\(s.id)  \(s.title)")
    print(L("cli.engtask.show.stage \(taskStageLabel(s.stage)) \(String(s.roundCount))"))
    if !s.threadID.isEmpty { print(L("cli.engtask.show.thread \(s.threadID)")) }
    if !detail.requirements.isEmpty { print(detail.requirements) }
    if !detail.acceptanceCriteria.isEmpty { print(L("cli.engtask.show.criteria \(detail.acceptanceCriteria)")) }
    if detail.hasCurrentDelivery {
        let d = detail.currentDelivery
        print(L("cli.engtask.show.delivery \(d.id) \(String(d.changeStats.files)) \(String(d.changeStats.additions)) \(String(d.changeStats.deletions))"))
    }
}
