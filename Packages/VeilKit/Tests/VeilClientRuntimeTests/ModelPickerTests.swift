import Testing
import VeilProtocol
@testable import VeilClientRuntime

private func model(_ id: String, isDefault: Bool = false, efforts: [String] = [], defaultEffort: String = "", hidden: Bool = false,
                   tiers: [String] = [], defaultTier: String = "") -> VPModelInfo {
    .with {
        $0.id = id
        $0.displayName = id.uppercased()
        $0.isDefault = isDefault
        $0.efforts = efforts
        $0.defaultEffort = defaultEffort
        $0.hidden = hidden
        $0.serviceTiers = tiers.map { tier in .with { $0.id = tier; $0.displayName = tier.capitalized } }
        $0.defaultServiceTier = defaultTier
    }
}

private func provider(_ id: String, driver: String = "codex", displayName: String = "", isDefault: Bool = false,
                      state: VPProviderSetupState = .ready, isSynthetic: Bool = false, models: [VPModelInfo]) -> VPProviderInstance {
    .with {
        $0.id = id
        $0.driver = driver
        $0.displayName = displayName
        $0.isDefault = isDefault
        $0.state = state
        $0.models = models
        $0.capabilities.isSynthetic = isSynthetic
    }
}

private let luna = model("luna", isDefault: true, efforts: ["low", "medium", "high"], defaultEffort: "medium", tiers: ["priority"])
private let nova = model("nova", efforts: ["low", "high"], defaultEffort: "high")
private let sol = model("sol", efforts: ["low", "ultra"], defaultEffort: "low", hidden: true)
private let codex = provider("pin_codex", models: [luna, nova, sol])
private let replay = provider("pin_replay", driver: "replay", isSynthetic: true, models: [])
private let effort = VPSelectionOption.effort
private let tier = VPSelectionOption.serviceTier

@Suite struct ModelCatalogTests {
    @Test func anEmptySelectionRunsTheDefaultModelWithItsDefaults() {
        let selection = VPModelSelection.with { $0.instanceID = codex.id }
        #expect(ModelCatalog.model(of: selection, in: codex)?.id == "luna")
        #expect(ModelCatalog.effort(of: selection, model: luna) == "medium")
        #expect(ModelCatalog.serviceTier(of: selection, model: luna) == "")
        #expect(ModelCatalog.serviceTier(of: selection, model: model("x", defaultTier: "priority")) == "priority")
        #expect(ModelPickerRow(provider: codex, model: luna).isSelected(selection))
        #expect(!ModelPickerRow(provider: codex, model: sol).isSelected(selection))
        #expect(ModelCatalog.model(of: .with { $0.instanceID = codex.id; $0.model = "gone" }, in: codex) == nil)
    }

    @Test func switchingModelsKeepsOnlyWhatTheNewModelOffers() {
        let chosen = ModelCatalog.setting(tier, to: "priority", in: ModelCatalog.setting(effort, to: "high", in: .with { $0.instanceID = codex.id }))
        let onSol = ModelCatalog.choose(sol, of: codex, from: chosen)
        #expect(onSol.model == "sol")
        // Sol offers neither: its default effort and the standard tier, never a
        // missing key that would leave the earlier override running.
        #expect(onSol.options == [effort: "low", tier: ""])
        let back = ModelCatalog.choose(luna, of: codex, from: onSol)
        #expect(back.options == [effort: "low", tier: ""])
        #expect(ModelCatalog.choose(luna, of: codex, from: chosen).options == [effort: "high", tier: "priority"])
        // Untouched defaults stay the agent's defaults.
        #expect(ModelCatalog.choose(sol, of: codex, from: .with { $0.instanceID = codex.id }).options.isEmpty)
        // Picking the current model changes nothing.
        #expect(ModelCatalog.choose(sol, of: codex, from: onSol) == onSol)
    }

    @Test func fastIsAToggleOnlyWhenTheModelOffersExactlyOneTier() throws {
        #expect(ModelCatalog.fastTier(of: luna)?.id == "priority")
        #expect(ModelCatalog.fastTier(of: sol) == nil)
        #expect(ModelCatalog.fastTier(of: model("duo", tiers: ["priority", "flex"])) == nil)
        #expect(ModelCatalog.fastTier(of: nil) == nil)

        var selection = VPModelSelection.with { $0.instanceID = codex.id; $0.model = "luna" }
        // Untouched: the standard tier, so the toggle rests off.
        #expect(ModelCatalog.serviceTier(of: selection, model: luna) == "")
        let fast = try #require(ModelCatalog.fastTier(of: luna))
        selection = ModelCatalog.settingFast(true, tier: fast, in: selection)
        #expect(selection.options[tier] == "priority")
        #expect(ModelCatalog.serviceTier(of: selection, model: luna) == "priority")
        selection = ModelCatalog.settingFast(false, tier: fast, in: selection)
        // Off is the standard tier written explicitly: an absent key would keep
        // the thread's earlier tier running instead of returning to standard.
        #expect(selection.options[tier] == "")
        #expect(ModelCatalog.serviceTier(of: selection, model: luna) == "")
    }

    @Test func anotherAgentStartsFromItsOwnCatalog() {
        let current = VPModelSelection.with {
            $0.instanceID = codex.id
            $0.model = "luna"
            $0.options = [effort: "high", "personality": "friendly"]
        }
        let next = ModelCatalog.choose(nil, of: replay, from: current)
        #expect(next.instanceID == replay.id)
        #expect(next.model.isEmpty)
        #expect(next.options.isEmpty)
        #expect(ModelPickerRow(provider: replay, model: nil).isSelected(next))
    }

    @Test func pickerOnlyListsRunnableAgentsWithTheExampleLast() {
        let states: [VPProviderSetupState] = [.unsupported, .versionTooLow, .notInstalled, .notLoggedIn,
                                             .checking, .installing, .loggingIn, .error, .unspecified]
        let unavailable = states.enumerated().map { provider("pin_\($0.offset)", state: $0.element, models: [luna]) }
        let kiro = provider("pin_kiro", driver: "kiro", state: .cannotAutoUpdate, models: [])
        let claude = provider("pin_claude", driver: "claude", state: .updateAvailable, models: [])
        #expect(ModelCatalog.ordered(unavailable).isEmpty)
        #expect(ModelCatalog.ordered(unavailable + [replay, kiro, codex, claude]) == [claude, codex, kiro, replay])
    }

    @Test func sameDriverAccountsGroupTogetherDefaultFirstThenByName() {
        let extraB = provider("pin_b", driver: "codex", displayName: "Beta", isDefault: false, models: [luna])
        let extraA = provider("pin_a", driver: "codex", displayName: "Alpha", isDefault: false, models: [luna])
        let def = provider("pin_def", driver: "codex", displayName: "Zebra", isDefault: true, models: [luna])
        let ordered = ModelCatalog.ordered([extraB, def, extraA])
        #expect(ordered.map(\.id) == ["pin_def", "pin_a", "pin_b"])
    }
}

@Suite struct ModelPickerRowsTests {
    @Test func providerFilteringKeepsExactRoutesAndFavoritesForIdenticalModelNames() throws {
        var first = model("p/family/shared", isDefault: true, efforts: ["low"])
        first.displayName = "Shared"
        first.providerID = "p"
        first.providerName = "Main"
        var second = model("q/family/shared", efforts: ["high"], defaultEffort: "high")
        second.displayName = "Shared"
        second.providerID = "q"
        second.providerName = "Spare"
        var hidden = model("hidden/other", hidden: true)
        hidden.providerID = "hidden"
        let agent = provider("pin_multi", models: [first, hidden, second])
        let options = ModelPickerRows.modelProviders(of: agent)
        #expect(options.map(\.name) == ["Main", "Spare"])
        #expect(options.map(\.id) == ["p", "q"])
        #expect(ModelPickerRows.modelProviders(of: codex).isEmpty)
        let rows = ModelPickerRows.of(agent, modelProviderID: "q")
        #expect(rows.map(\.model?.id) == ["q/family/shared"])
        #expect(ModelPickerRows.search("spare", in: [agent]) { $0.driver } == rows)
        #expect(ModelPickerRows.search("spare  shared", in: [agent]) { _ in "Agent" } == rows)
        #expect(ModelPickerRows.search("shared agent spare", in: [agent]) { _ in "Agent" } == rows)
        #expect(ModelPickerRows.search("main spare", in: [agent]) { _ in "Agent" }.isEmpty)
        #expect(ModelPickerRows.search("shared", in: [agent], modelProviderID: "q") { $0.driver } == rows)
        let before = VPModelSelection.with { $0.instanceID = agent.id; $0.options[effort] = "low" }
        let row = try #require(rows.first)
        #expect(!row.isSelected(before))
        let selected = ModelCatalog.choose(row.model, of: agent, from: before)
        #expect(selected.instanceID == agent.id && selected.model == second.id)
        #expect(selected.options[effort] == "high")
        #expect(ModelPickerRows.of(agent).filter { $0.isSelected(selected) } == rows)
        var favorites = FavoriteModels(stored: "")
        favorites.toggle(row)
        #expect(favorites.rows(in: [agent]) == rows)
    }

    @Test func preLoginExamplesAreNeverRoutable() {
        var agent = provider("pin_multi", models: [model("one")])
        agent.capabilities.accountLoginTargets = ["one": "Example"]
        agent.capabilities.appAccountModelExamples = ["desktop"]
        #expect(ModelPickerRows.of(agent).map(\.model?.id) == ["one"])
        #expect(ModelPickerRows.search("desktop", in: [agent]) { _ in "Agent" }.isEmpty)
        #expect(FavoriteModels(stored: "pin_multi\tdesktop").rows(in: [agent]).isEmpty)
    }

    @Test func upstreamProvidersAreGroupedByIDAndDisambiguatedByName() {
        var agent = provider("pin_multi", models: [])
        for (id, name) in [("a", "Test"), ("b", "Test"), ("a", "Test"), ("c", "")] {
            var entry = model("\(id)/\(agent.models.count)")
            entry.providerID = id
            entry.providerName = name
            agent.models.append(entry)
        }
        let options = ModelPickerRows.modelProviders(of: agent)
        #expect(options.map(\.id) == ["a", "b", "c"])
        #expect(options.map(\.name) == ["Test (1)", "Test (2)", "c"])
        #expect(ModelPickerRows.of(agent, modelProviderID: "a").count == 2)
    }

    @Test func hiddenModelsNeverAppear() {
        #expect(ModelPickerRows.of(codex).map(\.model?.id) == ["luna", "nova"])
        // An agent without a catalog still offers its default.
        #expect(ModelPickerRows.of(replay).map(\.model) == [nil])
    }

    @Test func searchCoversEveryReadyAgentButNeverHiddenModels() {
        let claude = provider("pin_claude", driver: "claude", state: .notLoggedIn, models: [model("sonnet")])
        let others = provider("pin_kiro", driver: "kiro", models: [model("solar")])
        let all = [codex, claude, others]
        let name = { (provider: VPProviderInstance) in provider.driver == "codex" ? "Codex" : provider.driver }
        #expect(ModelPickerRows.search("nova", in: all, agentName: name).map(\.id) == [FavoriteModels.key(codex.id, "nova")])
        // Sol is hidden: neither a direct hit nor the agent's name brings it up.
        #expect(ModelPickerRows.search("SOL", in: all, agentName: name).map(\.id) == [FavoriteModels.key(others.id, "solar")])
        #expect(ModelPickerRows.search("codex", in: all, agentName: name).map(\.model?.id) == ["luna", "nova"])
        #expect(ModelPickerRows.search("sonnet", in: all, agentName: name).isEmpty)
        #expect(ModelPickerRows.search("  ", in: all, agentName: name).isEmpty)
    }
}

@Suite struct ModelPickerModeChangeTests {
    @Test(arguments: [false, true])
    func fallbackMustBelongToTheTargetWhenSupervisedIsUnavailable(inThread: Bool) {
        var target = provider("pin_limited", models: [nova])
        target.capabilities.permissionModes = [.fullAccess, .autoAcceptEdits]
        let source = provider("pin_source", models: [luna])
        let withoutMapping = ModelPickerSwitchDiff.compare(from: source, to: target, mode: .supervised, inThread: inThread)
        #expect(withoutMapping.fallbackMode == .autoAcceptEdits)
        target.capabilities.modeSupport = [
            .with { $0.mode = .supervised; $0.fallback = .auto },
            .with { $0.mode = .autoAcceptEdits; $0.nativeID = "edit" },
        ]
        let invalidMapping = ModelPickerSwitchDiff.compare(from: source, to: target, mode: .supervised, inThread: inThread)
        #expect(invalidMapping.fallbackMode == .autoAcceptEdits)
        #expect(invalidMapping.nativeModeLabel == "edit")
        target.capabilities.permissionModes = [.fullAccess]
        #expect(ModelPickerSwitchDiff.modeChange(from: source.id, to: target, mode: .supervised, inThread: inThread) == .fullAccess)
    }

    @Test(arguments: [false, true])
    func supervisedKimiToDevinPreviewsTheActualFallback(inThread: Bool) {
        let source = provider("pin_kimi", driver: "kimi", models: [luna])
        var target = provider("pin_devin", driver: "devin", models: [nova])
        target.capabilities.permissionModes = [.autoAcceptEdits, .auto, .fullAccess]
        target.capabilities.modeSupport = [
            .with { $0.mode = .supervised; $0.fallback = .autoAcceptEdits },
            .with { $0.mode = .autoAcceptEdits; $0.nativeID = "accept-edits" },
        ]
        let preview = ModelPickerSwitchDiff.compare(from: source, to: target, mode: .supervised, inThread: inThread)
        #expect(preview.fallbackMode == .autoAcceptEdits)
        #expect(preview.nativeModeLabel == "accept-edits")
        #expect(preview.fallbackMode == ModelPickerSwitchDiff.modeChange(from: source.id, to: target, mode: .supervised, inThread: inThread))
        #expect(ModelPickerSwitchDiff.modeChange(from: source.id, to: target, mode: .auto, inThread: inThread) == nil)
    }

    @Test func onlyDraftsChangingInstancesUseTheSavedMode() {
        var target = provider("pin_work", models: [luna, nova])
        target.capabilities.permissionModes = [.supervised, .fullAccess]
        target.capabilities.modeSupport = [.with { $0.mode = .fullAccess; $0.nativeName = "Bypass"; $0.nativeID = "yolo" }]
        target.preferences.defaultRuntimeMode = .fullAccess
        let draft = ModelPickerSwitchDiff.compare(from: codex, to: target, mode: .supervised, inThread: false)
        #expect(draft.fallbackMode == .fullAccess)
        #expect(draft.nativeModeLabel == "Bypass")
        #expect(ModelPickerSwitchDiff.compare(from: codex, to: target, mode: .supervised, inThread: true).fallbackMode == nil)
        #expect(ModelPickerSwitchDiff.compare(from: target, to: target, mode: .supervised, inThread: false).fallbackMode == nil)
        target.preferences.defaultRuntimeMode = .auto
        #expect(ModelPickerSwitchDiff.compare(from: codex, to: target, mode: .supervised, inThread: false).fallbackMode == nil)
    }

    @Test func searchAndFavoritesResolveModesPerAccountEvenForIdenticalModels() {
        var first = provider("pin_first", models: [luna])
        first.capabilities.permissionModes = [.supervised, .fullAccess]
        var second = first
        second.id = "pin_second"
        second.preferences.defaultRuntimeMode = .fullAccess
        let providers = [first, second]
        let results = ModelPickerRows.search("luna", in: providers, agentName: { $0.id })
        var favorites = FavoriteModels(stored: "")
        for row in results { favorites.toggle(row) }
        for rows in [results, favorites.rows(in: providers)] {
            let changes = rows.map { ModelPickerSwitchDiff.compare(from: codex, to: $0.provider, mode: .supervised, inThread: false).fallbackMode }
            #expect(changes == [nil, .fullAccess])
        }
    }
}

@Suite struct FavoriteModelsTests {
    @Test func starsRoundTripInOrderAndResolve() {
        let novaRow = ModelPickerRow(provider: codex, model: nova)
        let lunaRow = ModelPickerRow(provider: codex, model: luna)
        var favorites = FavoriteModels(stored: "")
        favorites.toggle(novaRow)
        favorites.toggle(lunaRow)
        #expect(FavoriteModels(stored: favorites.stored) == favorites)
        #expect(favorites.rows(in: [codex]).map(\.id) == [novaRow.id, lunaRow.id])
        favorites.toggle(novaRow)
        #expect(!favorites.contains(novaRow))
        #expect(favorites.contains(lunaRow))
        // Garbled lines and duplicates drop at parse; rows whose agent is gone
        // or whose model is now hidden never resolve.
        let hidden = FavoriteModels.key(codex.id, "sol")
        let stored = "garbage\n\(FavoriteModels.key("pin_gone", "x"))\n\(hidden)\n\(favorites.stored)\n\(favorites.stored)"
        #expect(FavoriteModels(stored: stored).keys.count == 3)
        #expect(FavoriteModels(stored: stored).rows(in: [codex]).map(\.id) == [lunaRow.id])
        // Agents that cannot run offer no favorites.
        #expect(favorites.rows(in: [provider(codex.id, state: .notLoggedIn, models: [luna])]).isEmpty)
    }

    @Test func multiAccountSearchAndFavoritesDistinguishIdenticalModelsByAccount() {
        let personal = provider("pin_personal", driver: "codex", displayName: "Personal", isDefault: true, models: [luna, nova])
        let work = provider("pin_work", driver: "codex", displayName: "Work", isDefault: false, models: [luna, nova])
        let all = [personal, work]

        // Searching by custom account name hits only that account; driverName hits both.
        let workHits = ModelPickerRows.search(
            "work luna",
            in: all,
            agentName: { $0.displayName.isEmpty ? $0.driver : $0.displayName },
            driverName: { $0 == "codex" ? "Codex" : $0 }
        )
        #expect(workHits.map(\.provider.id) == ["pin_work"])
        #expect(workHits.map(\.model?.id) == ["luna"])

        let driverHits = ModelPickerRows.search(
            "Codex nova",
            in: all,
            agentName: { $0.displayName },
            driverName: { $0 == "codex" ? "Codex" : $0 }
        )
        #expect(driverHits.map(\.provider.id) == ["pin_personal", "pin_work"])

        // Favorites key identical model IDs separately per account.
        let workLuna = ModelPickerRow(provider: work, model: luna)
        let personalLuna = ModelPickerRow(provider: personal, model: luna)
        var favorites = FavoriteModels(stored: "")
        favorites.toggle(workLuna)
        #expect(favorites.contains(workLuna))
        #expect(!favorites.contains(personalLuna))
        #expect(favorites.rows(in: all).map(\.id) == [workLuna.id])
    }

    @Test func switchDiffReportsModeToolsImagesAndSlashCommands() {
        var source = provider("pin_src", driver: "claude", models: [luna])
        source.capabilities.permissionModes = [.supervised, .autoAcceptEdits, .fullAccess]
        source.capabilities.mcp = .http
        source.capabilities.imageInput = true
        source.capabilities.compaction = true
        source.slashCommands = [.with { $0.name = "review" }]

        var target = provider("pin_dst", driver: "kiro", models: [nova])
        target.capabilities.permissionModes = [.supervised]
        target.capabilities.modeSupport = [
            .with { $0.mode = .supervised; $0.nativeName = "Ask" },
            .with { $0.mode = .autoAcceptEdits; $0.fallback = .supervised },
        ]
        target.capabilities.mcp = .none
        target.capabilities.imageInput = false
        target.capabilities.compaction = false

        let diff = ModelPickerSwitchDiff.compare(from: source, to: target, mode: .autoAcceptEdits)
        #expect(diff.fallbackMode == .supervised)
        #expect(diff.nativeModeLabel == "Ask")
        #expect(diff.losesMCP)
        #expect(diff.losesImageInput)
        #expect(diff.losesSlashCommands)
        #expect(diff.losesCompaction)
    }
}
