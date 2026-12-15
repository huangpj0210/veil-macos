import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

struct ThreadCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "thread", abstract: L("cli.thread.abstract"),
                             subcommands: [Start.self, Send.self, Show.self, List.self, Stop.self, Archive.self])
    }

    struct Start: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.start.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.start.project"))) var project: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.thread.start.scratch"))) var scratch = false
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.start.agent"))) var agent: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.start.model"))) var model: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.start.effort"))) var effort: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.thread.orchestrated"))) var orchestrated = false
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.role"))) var role: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.thread.start.worktree"))) var worktree = false
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.start.mode"))) var mode: RuntimeModeOption = .autoAcceptEdits
        @Flag(name: .long, help: ArgumentHelp(L("cli.option.follow"))) var follow = false
        @Argument(help: ArgumentHelp(L("cli.thread.message"))) var message: [String]

        func run() async throws {
            let text = message.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ValidationError(L("cli.thread.message_empty")) }
            try await VeilCLI.run {
                let client = try await connect(options)
                let providers: VPProviderListResponse = try await client.call(.providerList)
                if orchestrated && (agent != nil || model != nil || effort != nil) { throw ValidationError(L("cli.thread.orchestrated_conflict")) }
                var projectID = ""
                if !scratch {
                    if let project, TypeIDShape.looksLikeID(project, prefix: "prj") {
                        projectID = project
                    } else {
                        projectID = try await addProject(client, path: project ?? ".").projectID
                    }
                }
                let instance: VPProviderInstance
                if orchestrated {
                    let config: VPOrchestratorState = try await client.call(.orchestratorGet, VPOrchestratorScope.with {
                        $0.projectID = projectID
                    })
                    guard let primary = providers.providers.first(where: { $0.id == config.effective.primary.instanceID }) else {
                        throw ValidationError(L("cli.thread.orchestrated_missing"))
                    }
                    instance = primary
                } else { instance = try pickInstance(providers.providers, driver: agent) }
                let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                    $0.projectID = projectID
                    $0.workspaceMode = scratch ? .scratch : (worktree ? .worktree : .main)
                    $0.workMode = orchestrated ? .orchestrated : .direct
                    $0.roleID = role ?? ""
                    $0.runtimeMode = mode.wire
                    $0.selection = .with {
                        $0.instanceID = instance.id
                        $0.model = model ?? ""
                        if let effort { $0.options = ["effort": effort] }
                    }
                    $0.initialMessage = .with {
                        $0.text = text
                        $0.clientMessageID = UUID().uuidString
                    }
                })
                if !(options.json && follow) {
                    try emit(created, options) { print(L("cli.thread.created \(created.threadID) \(Labels.driver(instance.driver))")) }
                }
                if follow {
                    try await TimelinePrinter(json: options.json).follow(
                        client,
                        thread: created.threadID,
                        expectTurn: true,
                        targetTurnID: created.turnID
                    )
                }
                client.close()
            }
        }
    }

    struct Send: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.send.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.thread.role"))) var role: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.thread.send.steer"))) var steer = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.option.follow"))) var follow = false
        @Argument(help: ArgumentHelp(L("cli.thread.id"))) var thread: String
        @Argument(help: ArgumentHelp(L("cli.thread.message"))) var message: [String]

        func run() async throws {
            let text = message.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw ValidationError(L("cli.thread.message_empty")) }
            try await VeilCLI.run {
                let client = try await connect(options)
                if steer && role != nil { throw ValidationError(L("cli.thread.role_steer_conflict")) }
                let sent: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                    $0.threadID = thread
                    $0.roleID = role ?? ""
                    $0.delivery = steer ? .steer : .queue
                    $0.message = .with {
                        $0.text = text
                        $0.clientMessageID = UUID().uuidString
                    }
                })
                if !(options.json && follow) {
                    try emit(sent, options) { print(sent.queued ? L("cli.thread.queued") : L("cli.thread.sent")) }
                }
                if follow {
                    try await TimelinePrinter(json: options.json).follow(
                        client,
                        thread: thread,
                        expectTurn: true,
                        targetTurnID: sent.turnID
                    )
                }
                client.close()
            }
        }
    }

    struct Show: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.show.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Flag(name: .long, help: ArgumentHelp(L("cli.option.follow"))) var follow = false
        @Argument(help: ArgumentHelp(L("cli.thread.id"))) var thread: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let printer = TimelinePrinter(json: options.json)
                if follow {
                    try await printer.follow(client, thread: thread)
                } else {
                    try await printer.show(client, thread: thread)
                }
                client.close()
            }
        }
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Flag(name: .long, help: ArgumentHelp(L("cli.thread.list.all"))) var all = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let threads: [VPThreadSummary]
                if all {
                    var collected: [VPThreadSummary] = []
                    var token = ""
                    repeat {
                        let listed: VPThreadListResponse = try await client.call(.threadList, VPThreadListRequest.with {
                            $0.limit = 200
                            $0.pageToken = token
                        })
                        collected.append(contentsOf: listed.threads)
                        token = listed.nextPageToken
                    } while !token.isEmpty
                    threads = collected
                } else {
                    let shell = try await ShellSnapshotReader.read(client)
                    threads = Array(shell.threads.values)
                }
                if options.json {
                    Swift.print(try VPThreadListResponse.with { $0.threads = threads }.jsonString())
                    client.close()
                    return
                }
                if threads.isEmpty { print(L("cli.thread.none")) }
                let groups: [(VPThreadGroup, String)] = [(.pinned, L("group.pinned")), (.needsYou, L("group.needs_you")),
                                                         (.inProgress, L("group.in_progress")), (.done, L("group.done")),
                                                         (.later, L("group.later")), (.archived, L("group.archived"))]
                for (group, name) in groups {
                    let members = threads.filter { $0.group == group }.sorted { $0.updatedAtMs > $1.updatedAtMs }
                    guard !members.isEmpty else { continue }
                    print(name)
                    for thread in members {
                        var line = "  \(thread.id)  \(Labels.title(thread))  [\(Labels.driver(thread.driver)) · \(Labels.status(thread.status))]"
                        if thread.pendingRequests > 0 { line += "  " + L("cli.thread.pending \(Int(thread.pendingRequests))") }
                        print(line)
                    }
                }
                client.close()
            }
        }
    }

    struct Stop: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.stop.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.thread.id"))) var thread: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                try await client.interrupt(thread: thread)
                try emit(VPEmpty(), options) { print(L("cli.thread.stopping")) }
                client.close()
            }
        }
    }

    struct Archive: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.thread.archive.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.thread.id"))) var thread: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                try await client.setLifecycle(thread: thread, .archived)
                try emit(VPEmpty(), options) { print(L("cli.thread.archived")) }
                client.close()
            }
        }
    }
}
