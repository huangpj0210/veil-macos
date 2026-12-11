import Foundation
import Testing
import os
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

private final class OverrideTestSecrets: MCPSecretStore, Sendable {
    let entries = OSAllocatedUnfairLock(initialState: [String: [String: String]]())
    func read(_ id: String) throws -> [String: String] {
        guard let entry = entries.withLock({ $0[id] }) else { throw DomainError(VPErrorCode.secretUnavailable) }
        return entry
    }
    func add(_ values: [String: String], id: String) throws { entries.withLock { $0[id] = values } }
    func remove(_ id: String) { entries.withLock { $0[id] = nil } }
}

private struct OverrideTestLibrary {
    let root: URL
    let store: EngineStore
    let library: AgentLibrary
    let secrets = OverrideTestSecrets()
    let environment: AgentEnvironment
    let codex = InstanceRecord(id: .make(), driver: "codex", authMode: .vendorCLI, state: .ready,
                               capabilities: .init(), models: [], version: "0.175.0")
    let drivers = DriverRegistry(DriverRegistry.builtInDrivers())

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("library-overrides-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try EngineStore(path: root.appendingPathComponent("host.sqlite").path)
        environment = AgentEnvironment(data: root, base: { ["HOME": "/external", "PATH": "/bin:/usr/bin"] })
        library = try AgentLibrary(store: store, environment: environment, drivers: drivers, secrets: secrets)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func change(_ op: VPOperation, _ request: VPLibraryRequest, knownProjects: Set<String>? = nil) async throws -> VPAgentLibrary {
        try await library.change(op, request: request, records: [codex], knownProjects: knownProjects, command: UUID().uuidString)
    }

    func writeSkill(name: String = "demo", description: String = "Initial description", body: String = "Hello v1") throws -> URL {
        let dir = root.appendingPathComponent("src-\(name)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let markdown = "---\nname: \(name)\ndescription: \(description)\n---\n\(body)\n"
        try markdown.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        return dir
    }
}

struct AgentLibraryProjectOverridesTests {
    @Test func perProjectOverridesControlLaunchAndRevisions() async throws {
        let t = try OverrideTestLibrary()
        defer { t.clean() }
        let projA = ProjectID.make()
        let projB = ProjectID.make()
        let known: Set<String> = [projA.rawValue, projB.rawValue]

        let skillDir = try t.writeSkill(name: "proj-skill")
        var lib = try await t.change(.skillPut, .with { $0.importPath = skillDir.path }, knownProjects: known)
        var skill = try #require(lib.skills.first)
        // Globally disabled, but force-enabled for projA
        skill.enabled = false
        skill.projectOverrides = [projA.rawValue: true]
        lib = try await t.change(.skillPut, .with {
            $0.revision = lib.revision
            $0.id = skill.id
            $0.skill = skill
        }, knownProjects: known)

        // Add a server globally enabled, force-disabled for projB
        lib = try await t.change(.mcpPut, .with {
            $0.revision = lib.revision
            $0.server = .with {
                $0.name = "ext"
                $0.enabled = true
                $0.command = "/usr/bin/false"
                $0.projectOverrides = [projB.rawValue: false]
            }
        }, knownProjects: known)

        // Add a compat server globally disabled, force-enabled for projB
        lib = try await t.change(.mcpPut, .with {
            $0.revision = lib.revision
            $0.server = .with {
                $0.name = "context7"
                $0.enabled = false
                $0.compatID = MCPCompatCatalog.context7ID
                $0.projectOverrides = [projB.rawValue: true]
            }
        }, knownProjects: known)

        // projA: skill active, ext active, context7 inactive
        let launchA = try await t.library.launch(t.codex, projectID: projA)
        let compatA = try await t.library.compatServers(for: t.codex, projectID: projA)
        let skillFile = t.environment.home(t.codex.id).appendingPathComponent(".agents/skills/proj-skill/SKILL.md")
        #expect(FileManager.default.fileExists(atPath: skillFile.path))
        #expect(launchA.servers.map(\.name) == ["ext"])
        #expect(compatA.isEmpty)

        // projB: skill inactive, ext inactive, context7 active
        let launchB = try await t.library.launch(t.codex, projectID: projB)
        let compatB = try await t.library.compatServers(for: t.codex, projectID: projB)
        #expect(!FileManager.default.fileExists(atPath: skillFile.path))
        #expect(launchB.servers.isEmpty)
        #expect(compatB.map(\.name) == ["context7"])

        // Scratch (projectID == nil): follows global switches -> skill off, ext on, context7 off
        let launchScratch = try await t.library.launch(t.codex, projectID: nil)
        #expect(!FileManager.default.fileExists(atPath: skillFile.path))
        #expect(launchScratch.servers.map(\.name) == ["ext"])

        // Unknown project ID is rejected when knownProjects is provided
        await #expect(throws: DomainError.self) {
            var bad = try #require(lib.servers.first)
            bad.projectOverrides["prj_unknown"] = true
            _ = try await t.change(.mcpPut, .with {
                $0.revision = lib.revision
                $0.id = bad.id
                $0.server = bad
            }, knownProjects: known)
        }

        // removeProject strips overrides and bumps revision
        let revBefore = await t.library.revision(t.codex.id)
        try await t.library.removeProject(projB)
        let revAfter = await t.library.revision(t.codex.id)
        #expect(revAfter > revBefore)
        let afterRemoval = await t.library.list([t.codex])
        #expect(afterRemoval.servers.allSatisfy { $0.projectOverrides[projB.rawValue] == nil })
        #expect(try await t.library.compatServers(for: t.codex, projectID: projB).isEmpty)
    }

    @Test func refreshFromSourceUpdatesCopyPreservingMetadataAndGuardsSymlinks() async throws {
        let t = try OverrideTestLibrary()
        defer { t.clean() }
        let proj = ProjectID.make()
        let dir = try t.writeSkill(name: "live-skill", description: "v1 desc", body: "v1 body")

        var lib = try await t.change(.skillPut, .with { $0.importPath = dir.path })
        var skill = try #require(lib.skills.first)
        #expect(skill.sourcePath == dir.resolvingSymlinksInPath().path)
        #expect(skill.summary == "v1 desc")

        // Customize enabled/overrides/excludedInstances
        skill.enabled = false
        skill.excludedInstances = [t.codex.id.rawValue]
        skill.projectOverrides = [proj.rawValue: true]
        lib = try await t.change(.skillPut, .with {
            $0.revision = lib.revision
            $0.id = skill.id
            $0.skill = skill
        })

        // Edit source SKILL.md on disk and sync
        _ = try t.writeSkill(name: "live-skill", description: "v2 desc", body: "v2 body")
        lib = try await t.change(.skillPut, .with {
            $0.revision = lib.revision
            $0.id = skill.id
            $0.refreshFromSource = true
        })
        let refreshed = try #require(lib.skills.first)
        #expect(refreshed.summary == "v2 desc")
        #expect(!refreshed.enabled)
        #expect(refreshed.excludedInstances == [t.codex.id.rawValue])
        #expect(refreshed.projectOverrides == [proj.rawValue: true])
        #expect(try await t.library.preview(refreshed.id).markdown.contains("v2 body"))

        // If source now contains a symlink, refresh fails and keeps existing copy intact
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("bad"), withDestinationURL: t.root)
        await #expect(throws: DomainError.self) {
            _ = try await t.change(.skillPut, .with {
                $0.revision = lib.revision
                $0.id = refreshed.id
                $0.refreshFromSource = true
            })
        }
        #expect(try await t.library.preview(refreshed.id).markdown.contains("v2 body"))

        // If source is deleted, refresh fails cleanly
        try FileManager.default.removeItem(at: dir)
        await #expect(throws: DomainError.self) {
            _ = try await t.change(.skillPut, .with {
                $0.revision = lib.revision
                $0.id = refreshed.id
                $0.refreshFromSource = true
            })
        }
        #expect(try await t.library.preview(refreshed.id).markdown.contains("v2 body"))
    }
}
