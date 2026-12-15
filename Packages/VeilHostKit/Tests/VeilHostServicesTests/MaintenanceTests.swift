import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilWorkspace
@testable import VeilHostServices

@Suite(.serialized) struct MaintenanceTests {
    @Test func powerPolicyAndNativeWindowAreExplicit() async throws {
        #expect(!HostPower.shouldPrevent(.active, busy: false, external: true))
        #expect(HostPower.shouldPrevent(.active, busy: true, external: false))
        #expect(!HostPower.shouldPrevent(.pluggedIn, busy: true, external: nil))
        #expect(!HostPower.shouldPrevent(.pluggedIn, busy: true, external: false))
        #expect(HostPower.shouldPrevent(.pluggedIn, busy: true, external: true))
        #expect(!HostPower.shouldPrevent(.never, busy: true, external: true))
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        let client = try await fixture.client()
        let initial: VPHostSettings = try await client.call(.settingsGet)
        #expect(initial.sleepPolicy == .active && !initial.cleanupMergedWorktrees)
        let next: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with {
            $0.settings.sleepPolicy = .pluggedIn
        })
        #expect(next.sleepPolicy == .pluggedIn && next.globalConcurrency == initial.globalConcurrency)
        let info: VPHostInfo = try await client.call(.hostInfo)
        #expect(info.hasPower && info.power.policy == .pluggedIn && !info.power.preventingIdleSleep)
        #expect(info.power.batteryPercent <= 100)
        let prefs = VPProviderPreferences.with { $0.compactWindow = 200000 }
        #expect(VPMap.preferences(VPMap.preferences(prefs)).compactWindow == 200000)
        client.close()
        await host.shutdown()
    }

    @Test(arguments: ["success", "conflict", "failure"])
    func orderedIntegrationPinsAndProtectsTheParent(_ scenario: String) async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        let host = try await fixture.start()
        let client = try await fixture.client()
        let repo = try await fixture.repository()
        let git = GitClient(environment: ProcessInfo.processInfo.environment)
        try await git.run(["config", "user.email", "test@example.com"], in: repo)
        try await git.run(["config", "user.name", "Test"], in: repo)
        try FileManager.default.createDirectory(atPath: repo + "/.veil", withIntermediateDirectories: true)
        let command = scenario == "failure" ? "exit 7" : "test -f a.txt"
        try "{\"verify\":\"\(command)\"}".write(toFile: repo + "/.veil/project.json", atomically: true, encoding: .utf8)
        try "ignored.log\n".write(toFile: repo + "/.gitignore", atomically: true, encoding: .utf8)
        try await git.run(["add", "."], in: repo)
        try await git.run(["commit", "-m", "base"], in: repo)
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with { $0.path = repo })
        let providers: VPProviderListResponse = try await client.call(.providerList)
        let provider = try #require(providers.providers.first)
        var rows: [ThreadRecord] = []
        for name in ["a", "b"] {
            let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
                $0.projectID = project.projectID
                $0.title = name
                $0.workspaceMode = .worktree
                $0.selection.instanceID = provider.id
            })
            let id = try #require(ThreadID(validating: created.threadID))
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            while clock.now < deadline {
                if try host.context.store.thread(id)?.workspace.path != nil { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            let row = try #require(try host.context.store.thread(id))
            let path = try #require(row.workspace.path)
            let file = scenario == "conflict" ? "a" : name
            try name.write(toFile: path + "/\(file).txt", atomically: true, encoding: .utf8)
            try await git.run(["add", "."], in: path)
            try await git.run(["commit", "-m", name], in: path)
            rows.append(row)
        }
        let list: VPWorkspaceWorktreesResponse = try await client.call(.workspaceWorktrees, VPWorkspaceWorktreesRequest.with {
            $0.projectID = project.projectID
            $0.includeMaintenance = true
        })
        #expect(list.worktrees.filter { $0.canIntegrate && $0.hasAllocatedBytes }.count == 2)
        let action: VPProjectAutomation = try await client.call(.projectAutomation, VPProjectAutomationRequest.with { $0.projectID = project.projectID })
        var request = VPWorkspaceIntegrateRequest.with {
            $0.projectID = project.projectID
            $0.baseline = list.baseline
            $0.baselineHead = list.baselineHead
            $0.targets = rows.map { row in
                .with {
                    $0.threadID = row.id.rawValue
                    $0.head = list.worktrees.first(where: { $0.threadID == row.id.rawValue })?.head ?? ""
                }
            }
            $0.verifyDigest = "stale"
        }
        await #expect(throws: VPRemoteError.self) {
            let _: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, request)
        }
        request.verifyDigest = try #require(action.actions.first?.digest)
        let result: VPWorkspaceIntegrateResponse = try await client.call(.workspaceIntegrate, request)
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: repo + "/a.txt") == (scenario != "failure"))
        #expect(fm.fileExists(atPath: repo + "/b.txt") == (scenario == "success"))
        if scenario == "success" {
            #expect(result.results.map(\.step) == ["done", "done"])
            let _: VPHostSettings = try await client.call(.settingsPut, VPSettingsPutRequest.with { $0.settings.cleanupMergedWorktrees = true })
            let retained = try #require(rows[1].workspace.path)
            try "keep".write(toFile: retained + "/ignored.log", atomically: true, encoding: .utf8)
            for row in rows {
                let _: VPEmpty = try await client.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
                    $0.threadID = row.id.rawValue
                    $0.lifecycle = .archived
                })
            }
            let removed = try #require(rows[0].workspace.path)
            #expect(!fm.fileExists(atPath: removed))
            #expect(try host.context.store.thread(rows[0].id)?.workspace == .released)
            let _: VPEmpty = try await client.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
                $0.threadID = rows[0].id.rawValue
                $0.lifecycle = .active
            })
            for _ in 0..<200 {
                if try host.context.store.thread(rows[0].id)?.workspace.isReady == true { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let restored = try #require(try host.context.store.thread(rows[0].id))
            #expect(restored.workspace == rows[0].workspace)
            #expect(restored.releasedWorktree == nil)
            #expect(try String(contentsOfFile: removed + "/a.txt", encoding: .utf8) == "a")
            #expect(!fm.fileExists(atPath: removed + "/b.txt"))

            // A new message reopens a completed thread even without an explicit Undo.
            let _: VPEmpty = try await client.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
                $0.threadID = rows[0].id.rawValue
                $0.lifecycle = .done
            })
            #expect(!fm.fileExists(atPath: removed))
            let _: VPTurnSendResponse = try await client.call(.turnSend, VPTurnSendRequest.with {
                $0.threadID = rows[0].id.rawValue
                $0.message.text = "Continue"
            })
            for _ in 0..<200 {
                if try host.context.store.turns(in: rows[0].id).first?.startedAt != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(try host.context.store.thread(rows[0].id)?.workspace == rows[0].workspace)
            #expect(try host.context.store.turns(in: rows[0].id).first?.startedAt != nil)
            #expect(fm.fileExists(atPath: removed + "/a.txt"))
            #expect(try String(contentsOfFile: retained + "/ignored.log", encoding: .utf8) == "keep")
        } else if scenario == "conflict" {
            #expect(result.results.map(\.step) == ["done", "rebase"])
            #expect(result.results.last?.conflicts == ["a.txt"])
        } else {
            #expect(result.results.map(\.step) == ["verify"])
            #expect(result.results.first?.exitCode == 7)
        }
        client.close()
        await host.shutdown()
    }
}
