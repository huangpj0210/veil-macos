import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func makeModel(_ id: String, isDefault: Bool = false, efforts: [String] = [],
                       tiers: [String] = [], defaultTier: String = "") -> VPModelInfo {
    .with {
        $0.id = id
        $0.displayName = id
        $0.isDefault = isDefault
        $0.efforts = efforts
        $0.serviceTiers = tiers.map { tier in .with { $0.id = tier; $0.displayName = tier } }
        $0.defaultServiceTier = defaultTier
    }
}

private func makeProvider(_ id: String, driver: String, displayName: String = "",
                          isDefault: Bool = false, state: VPProviderSetupState = .ready,
                          isSynthetic: Bool = false,
                          modes: [VPRuntimeMode] = [.supervised, .autoAcceptEdits, .fullAccess],
                          models: [VPModelInfo] = [],
                          preferences: VPProviderPreferences = VPProviderPreferences()) -> VPProviderInstance {
    .with {
        $0.id = id
        $0.driver = driver
        $0.displayName = displayName
        $0.isDefault = isDefault
        $0.state = state
        $0.models = models
        $0.preferences = preferences
        $0.capabilities = .with {
            $0.permissionModes = modes
            $0.isSynthetic = isSynthetic
        }
    }
}

@Suite struct AgentsDirectoryTests {
    @MainActor @Test func sessionRecheckUpdatesListDetailAndAttentionCount() {
        let shell = ShellStore()
        let drivers = ["antigravity", "kimi"]
        let old = drivers.map { makeProvider($0, driver: $0, models: [makeModel("cached")]) }
        let other = (0..<7).map { makeProvider("other-\($0)", driver: "other-\($0)", state: .notLoggedIn) }
        let builtIn = makeProvider("opencode", driver: "opencode", models: [makeModel("free")])
        shell.apply(.with { $0.snapshot.providers = old + other + [builtIn] }, seq: 1)
        func attention() -> Int {
            AgentsDirectory.filtered(AgentsDirectory.groups(from: shell.providers.values), by: .attention).count
        }
        #expect(attention() == 7)
        for (seq, phase) in [(UInt64(2), VPProviderSetupState.checking), (3, .notLoggedIn)] {
            let updates = drivers.map { makeProvider($0, driver: $0, state: phase) }
            shell.apply(.with { $0.delta.providers = updates }, seq: seq)
            let groups = AgentsDirectory.groups(from: shell.providers.values)
            for group in groups where drivers.contains(group.driver) {
                #expect(group.readyCount == 0)
                #expect(group.primary.state == phase && group.primary.models.isEmpty)
            }
        }
        #expect(attention() == 9)
        #expect(shell.providers[builtIn.id] == builtIn)
    }

    @Test func signedOutBundleAppearsInUpdateFilter() {
        var agent = makeProvider("pin_z", driver: "zcode", state: .notLoggedIn)
        agent.version = "0.18.4"
        agent.installedAppVersion = "4.2.0"
        agent.availableVersion = "4.2.1"
        let group = AgentEngineGroup(driver: agent.driver, accounts: [agent])
        #expect(AgentsDirectory.filtered([group], by: .updatable) == [group])
        #expect(group.primary.updateFromVersion == "4.2.0")
        #expect(!group.isAutoUpdatable)
    }

    @Test func groupsOrderRunnableUnsupportedReplayAndDefaultAccountFirst() {
        let replay = makeProvider("pin_replay", driver: "replay", isSynthetic: true)
        let future = makeProvider("pin_future", driver: "future", state: .unsupported)
        let codexWork = makeProvider("pin_cw", driver: "codex", displayName: "Work", isDefault: false, state: .notLoggedIn)
        let codexPersonal = makeProvider("pin_cp", driver: "codex", displayName: "Personal", isDefault: true, state: .updateAvailable)
        let claude = makeProvider("pin_cl", driver: "claude", isDefault: true, state: .ready)

        let groups = AgentsDirectory.groups(from: [replay, future, codexWork, claude, codexPersonal]) { $0.capitalized }
        #expect(groups.map(\.driver) == ["claude", "codex", "future", "replay"])
        #expect(groups[1].accounts.map(\.id) == ["pin_cp", "pin_cw"])
        #expect(groups[1].primary.id == "pin_cp")
        #expect(groups[1].needsAttention)
        #expect(groups[1].hasUpdate)
        #expect(groups[1].isAutoUpdatable)
        #expect(groups[1].unloggedInCount == 1)

        #expect(AgentsDirectory.filtered(groups, by: .all).count == 4)
        #expect(AgentsDirectory.filtered(groups, by: .attention).map(\.driver) == ["codex"])
        #expect(AgentsDirectory.filtered(groups, by: .updatable).map(\.driver) == ["codex"])
    }

    @Test func defaultSelectionResolvesPreferencesAndFallsBackWhenStale() {
        let luna = makeModel("luna", isDefault: true, efforts: ["low", "high"], tiers: ["priority"], defaultTier: "")
        let sol = makeModel("sol", efforts: ["medium"], tiers: ["priority"], defaultTier: "priority")
        let prefs = VPProviderPreferences.with {
            $0.defaultModel = "sol"
            $0.defaultEffort = "medium"
            $0.defaultServiceTier = "standard"
        }
        let codex = makeProvider("pin_codex", driver: "codex", models: [luna, sol], preferences: prefs)
        let selection = AgentsDirectory.defaultSelection(for: codex)
        #expect(selection.instanceID == "pin_codex")
        #expect(selection.model == "sol")
        #expect(selection.options[VPSelectionOption.effort] == "medium")
        #expect(selection.options[VPSelectionOption.serviceTier] == "")

        // Stale model falls back to catalog default; invalid effort/tier are dropped.
        let stalePrefs = VPProviderPreferences.with {
            $0.defaultModel = "removed-model"
            $0.defaultEffort = "xhigh"
            $0.defaultServiceTier = "unknown-tier"
        }
        let staleCodex = makeProvider("pin_codex", driver: "codex", models: [luna], preferences: stalePrefs)
        let fallbackSelection = AgentsDirectory.defaultSelection(for: staleCodex)
        #expect(fallbackSelection.model == "luna")
        #expect(fallbackSelection.options.isEmpty)
    }

    @Test func defaultRuntimeModeHonorsSupportedPreferenceAndFallsBackOtherwise() {
        let kiro = makeProvider(
            "pin_kiro",
            driver: "kiro",
            modes: [.supervised, .fullAccess],
            preferences: .with { $0.defaultRuntimeMode = .fullAccess }
        )
        #expect(AgentsDirectory.defaultRuntimeMode(for: kiro, fallback: .supervised) == .fullAccess)

        let unsupportedPref = makeProvider(
            "pin_kiro2",
            driver: "kiro",
            modes: [.supervised, .fullAccess],
            preferences: .with { $0.defaultRuntimeMode = .autoAcceptEdits }
        )
        #expect(AgentsDirectory.defaultRuntimeMode(for: unsupportedPref, fallback: .autoAcceptEdits) == .supervised)
    }

    @Test func newThreadDefaultsResolverLayersProjectOverridesOverLastChoices() {
        let luna = makeModel("gpt-5.6-luna", isDefault: true)
        let sol = makeModel("gpt-6.2-sol")
        let codex = makeProvider("pin_codex", driver: "codex", isDefault: true,
                                 modes: [.supervised, .autoAcceptEdits, .auto, .fullAccess], models: [luna, sol])
        let sonnet = makeModel("claude-sonnet-4", isDefault: true)
        let opus = makeModel("claude-opus-4")
        let claude = makeProvider("pin_claude", driver: "claude", isDefault: true,
                                  modes: [.supervised, .autoAcceptEdits, .fullAccess], models: [sonnet, opus])
        let kiro = makeProvider("pin_kiro", driver: "kiro", isDefault: true,
                                modes: [.supervised, .fullAccess], models: [makeModel("auto", isDefault: true)])

        // 1. No project defaults -> preserves remembered selection and worktree.
        let plainProject = VPProject.with {
            $0.id = "prj_1"
            $0.isGitRepo = true
        }
        let baseline = NewThreadDefaultsResolver.resolve(
            project: plainProject,
            providers: [codex, claude, kiro],
            lastInstanceID: "pin_codex",
            lastSelection: .with { $0.instanceID = "pin_codex"; $0.model = "gpt-5.6-luna" },
            lastWorktree: true,
            lastMode: .autoAcceptEdits
        )
        #expect(baseline.instanceID == "pin_codex")
        #expect(baseline.selection.model == "gpt-5.6-luna")
        #expect(baseline.worktree == true)
        #expect(baseline.runtimeMode == .autoAcceptEdits)

        // 2. Project defaults override driver, model, workspaceMode, and runtimeMode.
        let configuredProject = VPProject.with {
            $0.id = "prj_2"
            $0.isGitRepo = true
            $0.defaults = .with {
                $0.driver = "claude"
                $0.model = "claude-opus-4"
                $0.workspaceMode = .main
                $0.runtimeMode = .fullAccess
            }
        }
        let overridden = NewThreadDefaultsResolver.resolve(
            project: configuredProject,
            providers: [codex, claude, kiro],
            lastInstanceID: "pin_codex",
            lastSelection: .with { $0.instanceID = "pin_codex"; $0.model = "gpt-5.6-luna" },
            lastWorktree: true,
            lastMode: .autoAcceptEdits
        )
        #expect(overridden.instanceID == "pin_claude")
        #expect(overridden.selection.instanceID == "pin_claude")
        #expect(overridden.selection.model == "claude-opus-4")
        #expect(overridden.worktree == false)
        #expect(overridden.runtimeMode == .fullAccess)

        // 3. Non-git project ignores worktree; unsupported runtimeMode falls back safely.
        let nonGitProject = VPProject.with {
            $0.id = "prj_3"
            $0.isGitRepo = false
            $0.defaults = .with {
                $0.driver = "kiro"
                $0.workspaceMode = .worktree
                $0.runtimeMode = .autoAcceptEdits
            }
        }
        let downgraded = NewThreadDefaultsResolver.resolve(
            project: nonGitProject,
            providers: [codex, claude, kiro],
            lastInstanceID: "pin_codex",
            lastSelection: nil,
            lastWorktree: true,
            lastMode: .autoAcceptEdits
        )
        #expect(downgraded.instanceID == "pin_kiro")
        #expect(downgraded.worktree == false)
        #expect(downgraded.runtimeMode == .supervised)
    }

    @Test func setupAllCandidatesDeduplicatesBinaryInstallsAndSkipsReadyOrRunning() {
        var pi = makeProvider("pin_pi", driver: "pi", state: .notLoggedIn)
        pi.capabilities.loginTargetKind = .modelProvider
        let providers = [
            makeProvider("pin_replay", driver: "replay", state: .notLoggedIn, isSynthetic: true),
            makeProvider("pin_future", driver: "future", state: .notInstalled),
            makeProvider("pin_codex_1", driver: "codex", state: .notInstalled),
            makeProvider("pin_codex_2", driver: "codex", state: .notInstalled),
            makeProvider("pin_claude_1", driver: "claude", state: .notLoggedIn),
            makeProvider("pin_claude_2", driver: "claude", state: .notLoggedIn),
            makeProvider("pin_agy", driver: "antigravity", state: .versionTooLow),
            makeProvider("pin_kiro", driver: "kiro", state: .ready),
            makeProvider("pin_grok", driver: "grok", state: .notLoggedIn),
            pi,
        ]
        var adjusted = providers
        adjusted[1].state = .unsupported

        let candidates = AgentsDirectory.setupAllCandidates(from: adjusted, runningIDs: ["pin_grok"])
        #expect(candidates.map(\.id) == ["pin_codex_1", "pin_claude_1", "pin_claude_2", "pin_agy"])
    }
}
