import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

struct ParsedTriggerPayload: Equatable {
    var kind: String?
    var title: String?
    var body: String?
    var sourceRef: String?
}

enum TriggerPayloadParser {
    static func parse(_ data: Data) throws -> ParsedTriggerPayload {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLIFailure(description: L("cli.trigger.invalid_payload \("JSON object expected")"))
        }

        if let pr = object["pull_request"] as? [String: Any] {
            let number = (pr["number"] as? Int).map { "PR #\($0)" }
            let url = (pr["html_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let repo = (object["repository"] as? [String: Any])?["full_name"] as? String
            let rawTitle = (pr["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let prTitle = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? number
            return ParsedTriggerPayload(
                kind: "pr",
                title: repo.map { r in prTitle.map { "[\(r)] \($0)" } ?? r } ?? prTitle,
                body: pr["body"] as? String,
                sourceRef: url ?? number
            )
        }

        if let issue = object["issue"] as? [String: Any] {
            let comment = object["comment"] as? [String: Any]
            let number = (issue["number"] as? Int).map { "Issue #\($0)" }
            let url = ((comment?["html_url"] as? String) ?? (issue["html_url"] as? String))
                .flatMap { $0.isEmpty ? nil : $0 }
            let rawTitle = (issue["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = (comment?["body"] as? String) ?? (issue["body"] as? String)
            return ParsedTriggerPayload(
                kind: "issue",
                title: rawTitle?.isEmpty == false ? rawTitle : number,
                body: body,
                sourceRef: url ?? number
            )
        }

        if let run = object["workflow_run"] as? [String: Any] {
            let name = (run["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let conclusion = (run["conclusion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let runTitle: String? = switch (name, conclusion) {
            case let (n?, c?) where !n.isEmpty && !c.isEmpty: "\(n) (\(c))"
            case let (n?, _) where !n.isEmpty: n
            default: nil
            }
            let url = (run["html_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let branch = (run["head_branch"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return ParsedTriggerPayload(
                kind: "ci",
                title: runTitle,
                body: branch.map { "Branch: \($0)" },
                sourceRef: url ?? (run["id"] as? Int).map { "Run #\($0)" }
            )
        }

        let genericTitle = ((object["title"] as? String) ?? (object["summary"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let genericRef = ((object["source_ref"] as? String) ?? (object["ref"] as? String) ?? (object["url"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let genericKind = (object["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let genericBody = (object["body"] as? String) ?? (object["message"] as? String)

        return ParsedTriggerPayload(
            kind: genericKind?.isEmpty == false ? genericKind : nil,
            title: genericTitle?.isEmpty == false ? genericTitle : nil,
            body: genericBody,
            sourceRef: genericRef?.isEmpty == false ? genericRef : nil
        )
    }
}

struct TriggerCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "trigger",
            abstract: L("cli.trigger.abstract"),
            subcommands: [Fire.self],
            defaultSubcommand: Fire.self
        )
    }

    struct Fire: AsyncParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(abstract: L("cli.trigger.fire.abstract"))
        }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.kind"))) var kind: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.project"))) var project: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.title"))) var title: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.body"))) var body: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.ref"))) var ref: String?
        @Option(name: .long, help: ArgumentHelp(L("cli.trigger.payload"))) var payload: String?

        func run() async throws {
            try await VeilCLI.run {
                let parsed: ParsedTriggerPayload?
                if let payload {
                    let data: Data
                    if payload == "-" {
                        data = FileHandle.standardInput.readDataToEndOfFile()
                    } else {
                        do {
                            data = try Data(contentsOf: URL(fileURLWithPath: payload))
                        } catch {
                            throw CLIFailure(description: L("cli.trigger.invalid_payload \(error.localizedDescription)"))
                        }
                    }
                    parsed = try TriggerPayloadParser.parse(data)
                } else {
                    parsed = nil
                }

                let resolvedTitle = (title ?? parsed?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !resolvedTitle.isEmpty else {
                    throw CLIFailure(description: L("cli.trigger.missing_title"))
                }
                let resolvedKind = kind ?? parsed?.kind ?? "webhook"
                let resolvedBody = body ?? parsed?.body ?? ""
                let resolvedRef = ref ?? parsed?.sourceRef ?? ""

                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPTriggerEventResponse = try await client.call(.triggerFire, VPTriggerEventRequest.with {
                    $0.kind = resolvedKind
                    $0.projectID = projectID
                    $0.title = resolvedTitle
                    $0.body = resolvedBody
                    $0.sourceRef = resolvedRef
                })
                try emit(response, options) {
                    print(L("cli.trigger.fired \(response.threadID)"))
                }
                client.close()
            }
        }
    }
}

struct PipelineCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: "pipeline",
            abstract: L("cli.pipeline.abstract"),
            subcommands: [List.self],
            defaultSubcommand: List.self
        )
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration {
            CommandConfiguration(abstract: L("cli.pipeline.list.abstract"))
        }
        @OptionGroup var options: GlobalOptions
        @Option(name: .long, help: ArgumentHelp(L("cli.pipeline.project"))) var project: String?

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let projectID = try await resolveProjectTarget(client, project)
                let response: VPCustomPipelineListResponse = try await client.call(
                    .pipelineCustomList,
                    VPCustomPipelineListRequest.with { $0.projectID = projectID }
                )
                try emit(response, options) {
                    if response.pipelines.isEmpty {
                        print(L("cli.pipeline.empty"))
                    } else {
                        for item in response.pipelines {
                            let stages = item.stages.joined(separator: " -> ")
                            print(L("cli.pipeline.row \(item.id) \(item.name) \(stages)"))
                        }
                    }
                }
                client.close()
            }
        }
    }
}
