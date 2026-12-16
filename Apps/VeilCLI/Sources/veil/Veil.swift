import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

@main
struct Veil: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "veil", abstract: L("cli.abstract"), version: appVersion,
                             subcommands: [Status.self, Agents.self, ProjectCommand.self, ThreadCommand.self,
                                           Approve.self, Deny.self, Doctor.self, GitCommand.self,
                                           WorkspaceCommand.self, WaitCommand.self, WindowCommand.self,
                                           ShareCommand.self, WorkCommand.self, TaskCommand.self, ScheduleCommand.self,
                                           TriggerCommand.self, PipelineCommand.self, SecretCommand.self,
                                           SetupPrompt.self])
    }
}

struct Status: AsyncParsableCommand {
    static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.status.abstract")) }
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try await VeilCLI.run {
            let client = try await connect(options)
            let info: VPHostInfo = try await client.call(.hostInfo)
            let shell = try await ShellSnapshotReader.read(client)
            if options.json {
                let payload: [String: Any] = [
                    "hostName": info.hostName,
                    "appVersion": info.appVersion,
                    "hostId": info.hostID,
                    "running": Int(shell.counts.running),
                    "needsYou": Int(shell.counts.needsYou),
                    "providers": sortedProviders(shell.providers.values).map {
                        [
                            "id": $0.id,
                            "driver": $0.driver,
                            "displayName": $0.displayName,
                            "isDefault": $0.isDefault,
                            "state": String(describing: $0.state),
                            "version": $0.version,
                        ]
                    },
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                Swift.print(String(decoding: data, as: UTF8.self))
            } else {
                print(L("cli.status.host \(info.hostName) \(info.appVersion)"))
                print(L("cli.status.counts \(Int(shell.counts.running)) \(Int(shell.counts.needsYou))"))
                let all = sortedProviders(shell.providers.values)
                let counts = Dictionary(grouping: all, by: \.driver).mapValues(\.count)
                for provider in all {
                    print("  " + L("cli.status.provider \(instanceBadge(provider, counts: counts)) \(Labels.provider(provider.state)) \(provider.version)"))
                }
            }
            client.close()
        }
    }
}

struct Agents: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "agents", abstract: L("cli.agents.abstract"),
                             subcommands: [List.self, Add.self, Rename.self, SetDefault.self, Delete.self],
                             defaultSubcommand: List.self)
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.agents.list.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Flag(name: .long, help: ArgumentHelp(L("cli.agents.refresh"))) var refresh = false

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProviderListResponse = refresh
                    ? try await client.call(.providerRefresh, VPProviderRefreshRequest.with { $0.checkUpdates = true })
                    : try await client.call(.providerList)
                try emit(list, options) {
                    for driver in list.updateCheckFailures { print(L("cli.agents.check_failed \(driver)")) }
                    let all = sortedProviders(list.providers)
                    let counts = Dictionary(grouping: all, by: \.driver).mapValues(\.count)
                    for provider in all {
                        let models = provider.models.filter { !$0.hidden }.map(\.id).joined(separator: ", ")
                        print(L("cli.agents.row \(instanceBadge(provider, counts: counts)) \(Labels.provider(provider.state)) \(provider.updateFromVersion)"))
                        print("    \(provider.id)")
                        if !provider.executablePath.isEmpty { print("    \(provider.executablePath)") }
                        if !provider.availableVersion.isEmpty { print("    " + L("cli.agents.update \(provider.availableVersion)")) }
                        if !models.isEmpty { print("    " + L("cli.agents.models \(models)")) }
                        if provider.hasError { print("    " + VPRemoteError(provider.error).localized) }
                    }
                }
                client.close()
            }
        }
    }

    struct Add: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.agents.add.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.agents.add.driver"))) var driver: String
        @Option(name: .long, help: ArgumentHelp(L("cli.agents.add.name"))) var name: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response: VPProviderCreateResponse = try await client.call(.providerCreate, VPProviderCreateRequest.with {
                    $0.driver = driver
                    $0.displayName = name
                })
                try emit(response, options) {
                    print(L("cli.agents.added \(response.provider.id) \(Labels.instance(response.provider))"))
                }
                client.close()
            }
        }
    }

    struct Rename: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.agents.rename.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.agents.instance"))) var instance: String
        @Argument(help: ArgumentHelp(L("cli.agents.add.name"))) var name: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProviderListResponse = try await client.call(.providerList)
                let target = try resolveInstance(list.providers, target: instance)
                let response: VPProviderUpdateResponse = try await client.call(.providerUpdate, VPProviderUpdateRequest.with {
                    $0.instanceID = target.id
                    $0.displayName = name
                })
                try emit(response, options) {
                    print(L("cli.agents.renamed \(response.provider.id) \(Labels.instance(response.provider))"))
                }
                client.close()
            }
        }
    }

    struct SetDefault: AsyncParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(commandName: "set-default", abstract: L("cli.agents.set_default.abstract"))
        }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.agents.instance"))) var instance: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProviderListResponse = try await client.call(.providerList)
                let target = try resolveInstance(list.providers, target: instance)
                let response: VPProviderUpdateResponse = try await client.call(.providerUpdate, VPProviderUpdateRequest.with {
                    $0.instanceID = target.id
                    $0.isDefault = true
                })
                try emit(response, options) {
                    print(L("cli.agents.set_default.done \(response.provider.id) \(Labels.instance(response.provider))"))
                }
                client.close()
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.agents.delete.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.agents.instance"))) var instance: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProviderListResponse = try await client.call(.providerList)
                let target = try resolveInstance(list.providers, target: instance)
                let reply: VPEmpty = try await client.call(.providerDelete, VPProviderDeleteRequest.with {
                    $0.instanceID = target.id
                })
                try emit(reply, options) {
                    print(L("cli.agents.deleted \(target.id)"))
                }
                client.close()
            }
        }
    }
}

enum RuntimeModeOption: String, ExpressibleByArgument, CaseIterable {
    case supervised, autoAcceptEdits = "auto-accept-edits", auto, fullAccess = "full-access"

    init?(argument: String) {
        self.init(rawValue: argument.lowercased().replacingOccurrences(of: "_", with: "-"))
    }

    var wire: VPRuntimeMode {
        switch self {
        case .supervised: .supervised
        case .autoAcceptEdits: .autoAcceptEdits
        case .auto: .auto
        case .fullAccess: .fullAccess
        }
    }
}

struct Approve: AsyncParsableCommand {
    static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.approve.abstract")) }
    @OptionGroup var options: GlobalOptions
    @Flag(name: .long, help: ArgumentHelp(L("cli.approve.session"))) var session = false
    @Argument(help: ArgumentHelp(L("cli.request.id"))) var request: String

    func run() async throws {
        try await VeilCLI.run {
            let client = try await connect(options)
            try await client.respond(to: request, decision: .with { $0.kind = session ? .acceptForSession : .accept })
            try emit(VPEmpty(), options) { print(L("cli.approved")) }
            client.close()
        }
    }
}

struct Deny: AsyncParsableCommand {
    static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.deny.abstract")) }
    @OptionGroup var options: GlobalOptions
    @Option(name: .long, help: ArgumentHelp(L("cli.deny.feedback"))) var feedback: String?
    @Argument(help: ArgumentHelp(L("cli.request.id"))) var request: String

    func run() async throws {
        try await VeilCLI.run {
            let client = try await connect(options)
            let kinds: [VPDecisionKind] = [.decline, .declineForSession, .cancel]
            var reply: VPEmpty?
            for (idx, kind) in kinds.enumerated() {
                do {
                    try await client.respond(to: request, decision: .with {
                        $0.kind = kind
                        $0.feedback = feedback ?? ""
                    })
                    reply = VPEmpty()
                    break
                } catch let error as VPRemoteError
                    where idx < kinds.count - 1
                        && error.error.code == VPErrorCode.invalidArgument
                        && error.error.args["field"] == "decision.kind" {
                    continue
                }
            }
            if let reply {
                try emit(reply, options) { print(L("cli.denied")) }
            }
            client.close()
        }
    }
}

struct Doctor: AsyncParsableCommand {
    static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.doctor.abstract")) }
    @OptionGroup var options: GlobalOptions

    func run() async throws {
        try await VeilCLI.run {
            let client = try await connect(options)
            let report: VPDoctorRunResponse = try await client.call(.doctorRun)
            try emit(report, options) {
                for check in report.checks {
                    let name: String
                    if check.id.hasPrefix("provider.") {
                        let driverName = Labels.driver(check.details["driver"] ?? String(check.id.dropFirst("provider.".count)))
                        if let custom = check.details["name"], !custom.isEmpty {
                            name = L("check.provider.named \(custom) \(driverName)")
                        } else {
                            name = L("check.provider \(driverName)")
                        }
                    } else {
                        name = L(dynamic: "check.\(check.id)", fallback: check.id)
                    }
                    let details = check.details.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                    print("\(Labels.check(check.status))  \(name)  \(details)")
                    if check.hasProblem { print("      " + VPRemoteError(check.problem).localized) }
                }
            }
            client.close()
        }
    }
}

enum VeilCLI {
    static func run(_ body: () async throws -> Void) async throws {
        do {
            try await veil.run(body)
        } catch let failure as CLIFailure {
            printError(failure.description)
            throw ExitCode.failure
        }
    }
}

enum TypeIDShape {
    static func looksLikeID(_ value: String, prefix: String) -> Bool {
        TypeID.isValid(value, prefix: prefix)
    }
}

func sortedProviders(_ providers: some Sequence<VPProviderInstance>) -> [VPProviderInstance] {
    providers.sorted {
        ($0.driver, $0.isDefault ? 0 : 1, Labels.instance($0), $0.id)
            < ($1.driver, $1.isDefault ? 0 : 1, Labels.instance($1), $1.id)
    }
}

func instanceBadge(_ provider: VPProviderInstance, counts: [String: Int]) -> String {
    guard (counts[provider.driver] ?? 1) > 1 else { return Labels.instance(provider) }
    let driverName = Labels.driver(provider.driver)
    let base = provider.displayName.isEmpty ? driverName : "\(provider.displayName) (\(driverName))"
    return provider.isDefault ? base + L("cli.agents.default_badge") : base
}

func resolveInstance(_ providers: [VPProviderInstance], target: String) throws -> VPProviderInstance {
    if let byID = providers.first(where: { $0.id == target }) { return byID }
    let nameMatches = providers.filter { !$0.displayName.isEmpty && $0.displayName.localizedLowercase == target.localizedLowercase }
    if nameMatches.count == 1 { return nameMatches[0] }
    if nameMatches.count > 1 { throw CLIFailure(description: L("cli.agents.ambiguous \(target)")) }
    let driverMatches = sortedProviders(providers.filter { $0.driver == target })
    if driverMatches.count == 1 { return driverMatches[0] }
    if driverMatches.count > 1 { throw CLIFailure(description: L("cli.agents.ambiguous \(target)")) }
    throw CLIFailure(description: L("cli.agent_unknown \(target)"))
}

func pickInstance(_ providers: [VPProviderInstance], driver: String?) throws -> VPProviderInstance {
    let isReady: (VPProviderInstance) -> Bool = { $0.state == .ready || $0.state == .updateAvailable || $0.state == .cannotAutoUpdate }
    let usable = sortedProviders(providers.filter(isReady))
    if let driver {
        if let byID = providers.first(where: { $0.id == driver }) { return byID }
        let byName = providers.filter { !$0.displayName.isEmpty && $0.displayName.localizedLowercase == driver.localizedLowercase }
        if byName.count == 1 { return byName[0] }
        if byName.count > 1 { throw CLIFailure(description: L("cli.agents.ambiguous \(driver)")) }
        let byDriver = sortedProviders(providers.filter { $0.driver == driver })
        if let match = byDriver.first(where: { $0.isDefault && isReady($0) })
            ?? byDriver.first(where: isReady)
            ?? byDriver.first(where: \.isDefault)
            ?? byDriver.first {
            return match
        }
        throw CLIFailure(description: L("cli.agent_unknown \(driver)"))
    }
    // Prefer a default real agent; a synthetic agent is only the fallback.
    let nonReplay = usable.filter { !$0.isSynthetic }
    guard let choice = nonReplay.first(where: \.isDefault) ?? nonReplay.first ?? usable.first else {
        throw CLIFailure(description: L("cli.no_agent_ready"))
    }
    return choice
}

enum ShellSnapshotReader {
    static func read(_ client: VPClient) async throws -> ShellModel {
        let stream = client.subscribe(.shellSubscribe)
        var model = ShellModel()
        for try await item in stream.items {
            model.apply(try VPShellUpdate(serializedBytes: item.payload), seq: item.seq)
            if model.hasSnapshot { break }
        }
        client.cancel(stream: stream.sid)
        return model
    }
}

struct SetupPrompt: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "setup-prompt", abstract: L("cli.setup_prompt.abstract"))
    }

    func run() async throws {
        print(VeilSetupPrompt.markdown)
    }
}
