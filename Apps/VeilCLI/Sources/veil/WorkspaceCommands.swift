import ArgumentParser
import Darwin
import Foundation
import VeilClientRuntime
import VeilProtocol

func resolveCLIPath(_ raw: String) -> String {
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    return URL(fileURLWithPath: raw, relativeTo: base).standardizedFileURL.path
}

struct GitCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "git", abstract: L("cli.git.abstract"), subcommands: [Why.self])
    }

    struct Why: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.git.why.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.git.why.path"))) var path = FileManager.default.currentDirectoryPath
        @Option(name: .long, help: ArgumentHelp(L("cli.git.why.thread"))) var thread: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.git.why.commit"))) var commit: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.git.why.file"))) var file: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.git.why.line"))) var line: UInt32 = 0

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPGitWhyResponse = try await client.call(.gitWhy, VPGitWhyRequest.with {
                    $0.path = resolveCLIPath(path)
                    $0.threadID = thread ?? ""
                    $0.commit = commit ?? ""
                    $0.file = file ?? ""
                    $0.line = line
                })
                try emit(response, options) {
                    for attr in response.attributions {
                        let shortSha = String(attr.sha.prefix(8))
                        if attr.hasProvenance {
                            print(L("cli.git.why.entry \(shortSha) \(attr.provenance.threadID) \(attr.provenance.driver) \(attr.subject)"))
                        } else {
                            print(L("cli.git.why.untracked \(shortSha) \(attr.author) \(attr.subject)"))
                        }
                    }
                }
                client.close()
            }
        }
    }
}

struct WorkspaceCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "workspace", abstract: L("cli.workspace.abstract"), subcommands: [Worktrees.self, Cleanup.self])
    }

    struct Worktrees: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.workspace.worktrees.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.workspace.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.workspace.path"))) var path: String?

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPWorkspaceWorktreesResponse = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
                    $0.projectID = projectID
                    $0.path = path.map(resolveCLIPath) ?? (project == nil ? FileManager.default.currentDirectoryPath : "")
                })
                try emit(response, options) {
                    for wt in response.worktrees {
                        let branch = wt.branch.isEmpty ? "-" : wt.branch
                        let state = wt.dirty ? L("cli.workspace.dirty") : L("cli.workspace.clean")
                        print("\(wt.path)  [\(branch)]  \(state)  +\(wt.unpushedCommits)")
                    }
                }
                client.close()
            }
        }
    }

    struct Cleanup: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.workspace.cleanup.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.workspace.thread"))) var thread: String
        @Flag(name: .long, help: ArgumentHelp(L("cli.workspace.delete_branch"))) var deleteBranch = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWorkspaceCleanupResponse = try await client.call(.workspaceCleanup, VPWorkspaceCleanupRequest.with {
                    $0.threadID = thread
                    $0.deleteBranch = deleteBranch
                })
                try emit(response, options) {
                    if response.recoveryRef.isEmpty {
                        print(L("cli.workspace.cleaned \(response.removedPath)"))
                    } else {
                        print(L("cli.workspace.cleaned_recovery \(response.removedPath) \(response.recoveryRef)"))
                    }
                }
                client.close()
            }
        }
    }
}

struct WaitCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "wait", abstract: L("cli.wait.abstract"), subcommands: [List.self, Cancel.self])
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.wait.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.wait.thread"))) var thread: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.wait.all"))) var all = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWaitListResponse = try await client.call(.waitList, VPWaitListRequest.with {
                    $0.threadID = thread ?? ""
                    $0.all = all
                })
                try emit(response, options) {
                    if response.jobs.isEmpty { print(L("cli.wait.empty")) }
                    for job in response.jobs {
                        print("\(job.id)  \(job.kind)  \(job.state)  \(job.label)")
                    }
                }
                client.close()
            }
        }
    }

    struct Cancel: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.wait.cancel.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.wait.job_id"))) var jobID: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWaitCancelResponse = try await client.call(.waitCancel, VPWaitCancelRequest.with {
                    $0.jobID = jobID
                })
                try emit(response, options) {
                    print(response.cancelled ? L("cli.wait.cancelled \(jobID)") : L("cli.wait.not_found \(jobID)"))
                }
                client.close()
            }
        }
    }
}

struct WindowCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "window", abstract: L("cli.window.abstract"), subcommands: [WindowStatus.self])
    }

    struct WindowStatus: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(commandName: "status", abstract: L("cli.window.status.abstract")) }
        @OptionGroup var options: GlobalOptions

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWindowStatusResponse = try await client.call(.windowStatus)
                try emit(response, options) {
                    let memGB = String(format: "%.1f", Double(response.resources.memoryFreeBytes) / 1_073_741_824.0)
                    print(L("cli.window.summary \(String(response.activeHeavy.count)) \(String(response.maxHeavySlots)) \(String(response.hasActiveQuiet ? 1 : 0)) \(String(response.queuedCount)) \(response.resources.pressure) \(memGB)"))
                }
                client.close()
            }
        }
    }
}

struct ShareCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "share", abstract: L("cli.share.abstract"), subcommands: [List.self, Answer.self])
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.share.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.share.thread"))) var thread: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.share.unread"))) var unread = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPShareListResponse = try await client.call(.shareList, VPShareListRequest.with {
                    $0.threadID = thread ?? ""
                    $0.unreadOnly = unread
                })
                try emit(response, options) {
                    if response.shares.isEmpty { print(L("cli.share.empty")) }
                    for share in response.shares {
                        print("\(share.id)  \(share.status)  \(share.title)")
                    }
                }
                client.close()
            }
        }
    }

    struct Answer: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.share.answer.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.share.id"))) var shareID: String
        @Option(name: .long, help: ArgumentHelp(L("cli.share.text"))) var text: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.share.dismiss"))) var dismiss = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPShareAnswerResponse = try await client.call(.shareAnswer, VPShareAnswerRequest.with {
                    $0.shareID = shareID
                    $0.text = text ?? ""
                    $0.dismiss = dismiss
                })
                try emit(response, options) {
                    print("\(response.share.id)  \(response.share.status)")
                }
                client.close()
            }
        }
    }
}

struct WorkCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "work", abstract: L("cli.task.abstract"), subcommands: [List.self, Create.self, Update.self, Slots.self])
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.task.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.task.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.task.parent"))) var parent: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.task.ready"))) var ready = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.task.all"))) var all = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPWorkListResponse = try await client.call(.workList, VPWorkListRequest.with {
                    $0.projectID = projectID
                    $0.parentID = parent ?? ""
                    $0.readyOnly = ready
                    $0.includeFinished = all
                })
                try emit(response, options) {
                    if response.items.isEmpty { print(L("cli.work.empty")) }
                    for item in response.items {
                        let holder = item.claimHolder.isEmpty ? "-" : item.claimHolder
                        let dependencies = item.blockedBy.isEmpty ? "" :
                            "  [\(L("cli.task.blocked_by")): \(item.blockedBy.joined(separator: ", "))]"
                        print("\(item.id)  \(item.status)  \(item.priority)  [\(holder)]  \(item.title)\(dependencies)")
                    }
                }
                client.close()
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.task.create.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.task.title"))) var title: String
        @Option(name: .long, help: ArgumentHelp(L("cli.task.body"))) var body = ""
        @Option(name: .long, help: ArgumentHelp(L("cli.task.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.task.parent"))) var parent: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.task.priority"))) var priority = "normal"
        @Option(name: .long, help: ArgumentHelp(L("cli.task.blocked_by"))) var blockedBy: [String] = []

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPWorkItemResponse = try await client.call(.workCreate, VPWorkCreateRequest.with {
                    $0.title = title
                    $0.body = body
                    $0.projectID = projectID
                    $0.parentID = parent ?? ""
                    $0.priority = priority
                    $0.blockedBy = blockedBy
                })
                try emit(response, options) {
                    print("\(response.item.id)  \(response.item.status)  \(response.item.title)")
                }
                client.close()
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.task.update.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.task.id"))) var workID: String
        @Option(name: .long, help: ArgumentHelp(L("cli.task.status"))) var status: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.task.claim"))) var claim = false
        @Flag(name: .long, help: ArgumentHelp(L("cli.task.release"))) var release = false
        @Option(name: .long, help: ArgumentHelp(L("cli.task.actor"))) var actor = "user"
        @Option(name: .long, help: ArgumentHelp(L("cli.task.note"))) var note: String?

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWorkItemResponse = try await client.call(.workUpdate, VPWorkUpdateRequest.with {
                    $0.workID = workID
                    $0.actor = actor
                    $0.status = status ?? ""
                    if claim { $0.claim = true }
                    $0.releaseClaim = release
                    $0.note = note ?? ""
                })
                try emit(response, options) {
                    print("\(response.item.id)  \(response.item.status)  \(response.item.title)")
                }
                client.close()
            }
        }
    }

    struct Slots: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.task.slots.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.task.lane_id"))) var laneID: String
        @Option(name: .long, help: ArgumentHelp(L("cli.task.limit"))) var limit: UInt32
        @Option(name: .long, help: ArgumentHelp(L("cli.task.driver"))) var driver: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.task.model"))) var model: String?
        @Flag(name: .long, help: ArgumentHelp(L("cli.task.preview"))) var preview = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPWorkSlotsResponse = try await client.call(.workSlots, VPWorkSlotsRequest.with {
                    $0.laneID = laneID
                    $0.limit = limit
                    $0.driver = driver ?? ""
                    $0.model = model ?? ""
                    $0.preview = preview
                })
                try emit(response, options) {
                    print(L("cli.task.slots.row \(response.laneID) \(String(response.activeCount)) \(String(response.limit)) \(String(response.readyToStart.count))"))
                }
                client.close()
            }
        }
    }
}

struct SecretCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "secret", abstract: L("cli.secret.abstract"), subcommands: [List.self, Set.self, Delete.self])
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.secret.list.abstract")) }
        @OptionGroup var options: GlobalOptions

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPSecretListResponse = try await client.call(.secretList)
                try emit(response, options) {
                    for name in response.names { print(name) }
                }
                client.close()
            }
        }
    }

    struct Set: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.secret.set.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.secret.name"))) var name: String
        @Option(name: .long, help: ArgumentHelp(L("cli.secret.value"))) var value: String?

        func run() async throws {
            try await VeilCLI.run {
                let secretValue: String
                if let value {
                    secretValue = value
                } else if isatty(STDIN_FILENO) != 0 {
                    secretValue = Self.readMaskedSecretLine()
                } else {
                    let data = FileHandle.standardInput.readDataToEndOfFile()
                    secretValue = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
                }
                let client = try await connect(options)
                let reply: VPEmpty = try await client.call(.secretPut, VPSecretPutRequest.with {
                    $0.name = name
                    $0.value = secretValue
                })
                try emit(reply, options) { print(L("cli.secret.saved \(name)")) }
                client.close()
            }
        }

        private static func readMaskedSecretLine() -> String {
            var original = termios()
            if tcgetattr(STDIN_FILENO, &original) == 0 {
                var noEcho = original
                noEcho.c_lflag &= ~tcflag_t(ECHO)
                if tcsetattr(STDIN_FILENO, TCSANOW, &noEcho) == 0 {
                    defer {
                        var restore = original
                        tcsetattr(STDIN_FILENO, TCSANOW, &restore)
                        FileHandle.standardError.write(Data("\n".utf8))
                    }
                    return readLine(strippingNewline: true) ?? ""
                }
            }
            return readLine(strippingNewline: true) ?? ""
        }
    }

    struct Delete: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.secret.delete.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.secret.name"))) var name: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let reply: VPEmpty = try await client.call(.secretDelete, VPSecretDeleteRequest.with {
                    $0.name = name
                })
                try emit(reply, options) { print(L("cli.secret.deleted \(name)")) }
                client.close()
            }
        }
    }
}
