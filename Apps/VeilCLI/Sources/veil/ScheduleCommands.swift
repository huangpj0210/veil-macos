import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

struct ScheduleCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "schedule",
            abstract: L("cli.schedule.abstract"),
            subcommands: [List.self, Create.self, Pause.self, Resume.self, RunNow.self, Delete.self],
            defaultSubcommand: List.self
        )
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.schedule.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.thread"))) var thread: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.project"))) var project: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.schedule.active_only"))) var activeOnly = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPScheduleListResponse = try await client.call(.scheduleList, VPScheduleListRequest.with {
                    $0.threadID = thread ?? ""
                    $0.projectID = projectID
                    $0.includeCompleted = !activeOnly
                })
                try emit(response, options) {
                    if response.tasks.isEmpty {
                        print(L("cli.schedule.empty"))
                    } else {
                        for task in response.tasks {
                            let status = Self.statusLabel(task.status)
                            let next = task.nextRunAtMs > 0
                                ? Date(timeIntervalSince1970: Double(task.nextRunAtMs) / 1000).formatted(date: .abbreviated, time: .shortened)
                                : "-"
                            let ruleDesc = task.rule.rrule.isEmpty ? Self.frequencyLabel(task.rule.frequency) : task.rule.rrule
                            print(L("cli.schedule.row \(task.id) \(status) \(task.name) \(ruleDesc) \(next)"))
                        }
                    }
                }
                client.close()
            }
        }

        private static func statusLabel(_ status: VPScheduledTaskStatus) -> String {
            switch status {
            case .active: L("cli.schedule.status.active")
            case .paused: L("cli.schedule.status.paused")
            case .completed: L("cli.schedule.status.completed")
            default: L("cli.schedule.status.active")
            }
        }

        private static func frequencyLabel(_ freq: VPScheduleFrequency) -> String {
            switch freq {
            case .once: L("cli.schedule.freq.once")
            case .daily: L("cli.schedule.freq.daily")
            case .weekly: L("cli.schedule.freq.weekly")
            case .monthly: L("cli.schedule.freq.monthly")
            case .annually: L("cli.schedule.freq.annually")
            case .custom: L("cli.schedule.freq.custom")
            default: L("cli.schedule.freq.daily")
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.schedule.create.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.name"))) var name: String
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.instructions"))) var instructions: String
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.frequency"))) var frequency: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.time"))) var time = "09:00"
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.rrule"))) var rrule: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.at"))) var at: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.thread"))) var thread: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.schedule.agent"))) var agent: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.schedule.paused"))) var paused = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let (hour, minute) = try Self.parseHourMinute(time)
                var rule = VPScheduleRule()
                rule.hour = hour
                rule.minute = minute
                rule.timezone = TimeZone.current.identifier
                // `--at` is a specific timestamp, so it is inherently one-shot: infer
                // the once frequency rather than silently ignoring it in a recurring
                // rule. Combining it with an explicit recurring frequency is contradictory.
                let wantsOnce = at != nil
                let frequencyName = frequency?.lowercased() ?? (wantsOnce ? "once" : "daily")
                if wantsOnce, frequency != nil, frequencyName != "once" {
                    throw CLIFailure(description: L("cli.schedule.at_conflicts_frequency \(frequency ?? "")"))
                }
                if let rrule, !rrule.isEmpty {
                    if wantsOnce { throw CLIFailure(description: L("cli.schedule.invalid_at")) }
                    rule.rrule = rrule
                } else {
                    switch frequencyName {
                    case "once":
                        rule.frequency = .once
                        guard let at, let date = ISO8601DateFormatter().date(from: at) else {
                            throw CLIFailure(description: L("cli.schedule.invalid_at"))
                        }
                        rule.startAtMs = Int64((date.timeIntervalSince1970 * 1000).rounded())
                    case "daily": rule.frequency = .daily
                    case "weekly": rule.frequency = .weekly
                    case "monthly": rule.frequency = .monthly
                    case "annually", "yearly": rule.frequency = .annually
                    default: throw CLIFailure(description: L("cli.schedule.invalid_frequency \(frequency ?? frequencyName)"))
                    }
                }

                var selection = VPModelSelection()
                if let agent, !agent.isEmpty {
                    let list: VPProviderListResponse = try await client.call(.providerList)
                    let instance = try pickInstance(list.providers, driver: agent)
                    selection.instanceID = instance.id
                }

                let projectID = try await resolveProjectTarget(client, project)
                let response: VPScheduledTaskResponse = try await client.call(.scheduleCreate, VPScheduleCreateRequest.with {
                    $0.name = name
                    $0.instructions = instructions
                    $0.rule = rule
                    $0.threadID = thread ?? ""
                    $0.projectID = projectID
                    if !selection.instanceID.isEmpty { $0.selection = selection }
                    $0.paused = paused
                })
                try emit(response, options) {
                    print(L("cli.schedule.created \(response.task.id) \(response.task.name)"))
                }
                client.close()
            }
        }

        private static func parseHourMinute(_ raw: String) throws -> (UInt32, UInt32) {
            let parts = raw.split(separator: ":")
            guard parts.count == 2,
                  let h = UInt32(parts[0]), h <= 23,
                  let m = UInt32(parts[1]), m <= 59 else {
                throw CLIFailure(description: L("cli.schedule.invalid_time \(raw)"))
            }
            return (h, m)
        }
    }

    struct Pause: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.schedule.pause.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.schedule.task_id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPScheduledTaskResponse = try await client.call(.scheduleUpdate, VPScheduleUpdateRequest.with {
                    $0.taskID = taskID
                    $0.status = .paused
                })
                try emit(response, options) {
                    print(L("cli.schedule.paused_done \(response.task.id)"))
                }
                client.close()
            }
        }
    }

    struct Resume: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.schedule.resume.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.schedule.task_id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPScheduledTaskResponse = try await client.call(.scheduleUpdate, VPScheduleUpdateRequest.with {
                    $0.taskID = taskID
                    $0.status = .active
                })
                try emit(response, options) {
                    print(L("cli.schedule.resumed_done \(response.task.id)"))
                }
                client.close()
            }
        }
    }

    struct RunNow: AsyncParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(commandName: "run", abstract: L("cli.schedule.run.abstract"))
        }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.schedule.task_id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPScheduleRunResponse = try await client.call(.scheduleRun, VPScheduleRunRequest.with {
                    $0.taskID = taskID
                })
                try emit(response, options) {
                    print(L("cli.schedule.ran \(response.task.id) \(response.threadID) \(response.turnID)"))
                }
                client.close()
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.schedule.delete.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.schedule.task_id"))) var taskID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let reply: VPEmpty = try await client.call(.scheduleDelete, VPScheduleDeleteRequest.with {
                    $0.taskID = taskID
                })
                try emit(reply, options) {
                    print(L("cli.schedule.deleted \(taskID)"))
                }
                client.close()
            }
        }
    }
}
