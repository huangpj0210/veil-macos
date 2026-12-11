import ArgumentParser
import Foundation
import VeilClientRuntime
import VeilProtocol

struct ProjectCommand: AsyncParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(commandName: "project", abstract: L("cli.project.abstract"), subcommands: [Add.self, List.self, Rename.self, Delete.self])
    }

    struct Add: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.project.add.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.project.add.path"))) var path: String = "."

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let response = try await addProject(client, path: path)
                try emit(response, options) {
                    print(response.alreadyExisted ? L("cli.project.exists \(response.projectID)") : L("cli.project.added \(response.projectID)"))
                }
                client.close()
            }
        }
    }

    struct List: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.project.list.abstract")) }
        @OptionGroup var options: GlobalOptions

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProjectListResponse = try await client.call(.projectList)
                try emit(list, options) {
                    if list.projects.isEmpty { print(L("cli.project.none")) }
                    for project in list.projects {
                        let git = project.isGitRepo ? L("cli.project.git \(project.defaultBranch)") : L("cli.project.not_git")
                        print("\(project.id)  \(project.name)  \(git)\n    \(project.rootPath)")
                    }
                }
                client.close()
            }
        }
    }

    struct Rename: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.project.rename.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.project.rename.target"))) var target: String
        @Argument(help: ArgumentHelp(L("cli.project.rename.name"))) var name: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProjectListResponse = try await client.call(.projectList)
                let targetID = try resolveProjectID(list.projects, target: target)
                let response: VPProjectUpdateResponse = try await client.call(.projectUpdate, VPProjectUpdateRequest.with {
                    $0.projectID = targetID
                    $0.name = name
                })
                try emit(response, options) {
                    print(L("cli.project.renamed \(response.project.id) \(response.project.name)"))
                }
                client.close()
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static var configuration: CommandConfiguration { CommandConfiguration(abstract: L("cli.project.delete.abstract")) }
        @OptionGroup var options: GlobalOptions
        @Argument(help: ArgumentHelp(L("cli.project.delete.target"))) var target: String

        func run() async throws {
            try await VeilCLI.run {
                let client = try await connect(options)
                let list: VPProjectListResponse = try await client.call(.projectList)
                let targetID = try resolveProjectID(list.projects, target: target)
                let reply: VPEmpty = try await client.call(.projectDelete, VPProjectDeleteRequest.with {
                    $0.projectID = targetID
                })
                try emit(reply, options) {
                    print(L("cli.project.deleted \(targetID)"))
                }
                client.close()
            }
        }
    }
}

func addProject(_ client: VPClient, path: String) async throws -> VPProjectAddResponse {
    let absolute = path.hasPrefix("/") ? path : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(path)
    return try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = (absolute as NSString).standardizingPath })
}

func resolveProjectID(_ projects: [VPProject], target: String) throws -> String {
    if let byID = projects.first(where: { $0.id == target }) {
        return byID.id
    }
    let absolute = target.hasPrefix("/") ? target : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(target)
    let standardized = (absolute as NSString).standardizingPath
    let canonical = URL(fileURLWithPath: standardized).resolvingSymlinksInPath().path
    if let byPath = projects.first(where: {
        $0.rootPath == standardized
            || $0.rootPath == canonical
            || URL(fileURLWithPath: $0.rootPath).resolvingSymlinksInPath().path == canonical
    }) {
        return byPath.id
    }
    let nameMatches = projects.filter { $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame }
    if nameMatches.count == 1 {
        return nameMatches[0].id
    }
    if target.hasPrefix("prj_") {
        return target
    }
    throw VPRemoteError(code: VPErrorCode.projectNotFound, args: ["project": target])
}
