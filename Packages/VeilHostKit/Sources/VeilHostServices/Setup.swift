import Foundation
import os
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilToolchain

/// Agent setup flows on the host (§7.8): install → login → verify, one flow
/// per agent instance. Commands come only from the manifest; they run in a
/// visible terminal. Only installation and updates use the login shell.
/// Login completion is detected only by passive probes, never by reading the
/// terminal (requirements §7.3 C2, C3). Only local clients can subscribe.
actor SetupFlows {
    struct Hooks: Sendable {
        var instance: @Sendable (InstanceID) async -> InstanceRecord?
        var manifest: @Sendable (String) -> ManifestEntry?
        var environment: @Sendable () async -> [String: String]
        var isolated: @Sendable (InstanceRecord, Bool) async throws -> [String: String]
        var isolation: @Sendable (String) -> AgentIsolation? = { _ in nil }
        var supportsPassiveLoginCheck: @Sendable (String) -> Bool = { _ in true }
        var additiveLogin: @Sendable (String) -> Bool = { _ in false }
        var prepareLaunch: @Sendable (InstanceRecord, SetupStep, String?, [String: String], [String], Bool) throws -> PreparedSetupLaunch = { _, step, executable, environment, versionArguments, _ in
            guard let executable else {
                throw DomainError(VPErrorCode.setupExecutableMissing, ["command": step.display])
            }
            return PreparedSetupLaunch(executable: executable, arguments: step.arguments,
                                       environment: environment, versionArguments: versionArguments)
        }
        var refreshEnvironment: @Sendable () async -> Void
        var nativeSettingsChanged: @Sendable (InstanceID) async throws -> Void = { _ in }
        /// Runs the passive probe; `commit` records the result on the instance.
        var probe: @Sendable (InstanceID, _ commit: Bool, _ loginTarget: String?) async -> ProviderSetupState?
        /// Shows a transitional state (installing, logging in) on the instance.
        var mark: @Sendable (InstanceID, ProviderSetupState) async -> Void
        var observer: any ProcessObserver
        var loginTimeout: Duration = .seconds(600)
        var loginPollInterval: Duration = .seconds(3)
    }

    private struct Flow {
        var state: VPSetupFlow
        var transcript = Transcript()
        var interaction = SetupInteractionEngine()
        var settle: Task<Void, Never>?
        var process: PseudoTerminalProcess?
        var cancelled = false
        var loggedIn = false
        var login: LoginInteraction?
        var deadline: Task<Void, Never>?
        var task: Task<Void, Never>?
    }

    private let hooks: Hooks
    private var flows: [InstanceID: Flow] = [:]
    private var starting: Set<InstanceID> = []
    private var watchers: [InstanceID: [UUID: AsyncStream<VPProviderSetupUpdate>.Continuation]] = [:]
    private var stopping = false
    private let log = Logger(subsystem: "com.veildawn.veil.veild", category: "setup")

    init(hooks: Hooks) { self.hooks = hooks }

    // MARK: Planning

    static func need(_ state: ProviderSetupState) -> SetupNeed {
        switch state {
        case .notInstalled: .notInstalled
        case .notLoggedIn: .notLoggedIn
        case .versionTooLow, .updateAvailable, .cannotAutoUpdate: .outdated
        default: .nothing
        }
    }

    private func planned(_ entry: ManifestEntry, record: InstanceRecord, target: String, forUpdate: Bool) throws -> SetupPlan? {
        if forUpdate, target.isEmpty, record.state == .notLoggedIn, record.availableVersion != nil {
            return SetupPlanner.plan(entry: entry, need: .outdated, executablePath: record.executablePath)
        }
        if !target.isEmpty {
            guard record.capabilities.accountLoginTargets[target] != nil,
                  record.state.isRunnable || record.state == .notLoggedIn || record.state == .notInstalled,
                  let plan = SetupPlanner.login(entry, target: target, installFirst: record.state == .notInstalled) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "login_target"])
            }
            return plan
        }
        return SetupPlanner.plan(entry: entry, need: Self.need(record.state), executablePath: record.executablePath)
    }

    func plan(_ id: InstanceID, loginTarget: String = "", forUpdate: Bool = false) async throws -> SetupPlan? {
        guard let record = await hooks.instance(id) else { throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue]) }
        guard let entry = hooks.manifest(record.driver) else { return nil }
        return try planned(entry, record: record, target: loginTarget, forUpdate: forUpdate)
    }

    // MARK: Control

    func start(_ id: InstanceID, action: SetupAction, loginTarget: String = "") async throws {
        guard loginTarget.isEmpty || action == .login || action == .install else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "login_target"])
        }
        if starting.contains(id) || (flows[id].map { [.running, .verifying].contains($0.state.phase) } ?? false) {
            throw DomainError(VPErrorCode.setupAlreadyRunning, ["instance": id.rawValue])
        }
        starting.insert(id)
        defer { starting.remove(id) }
        guard let record = await hooks.instance(id), let entry = hooks.manifest(record.driver),
              let plan = action == .configure ? SetupPlanner.configure(entry) :
                try planned(entry, record: record, target: loginTarget, forUpdate: action == .update),
              plan.action == action
        else { throw DomainError(VPErrorCode.setupNothingToDo, ["instance": id.rawValue]) }
        if action == .configure {
            guard let profile = hooks.isolation(record.driver), profile.supports(record.version), record.executablePath != nil else {
                throw DomainError(VPErrorCode.isolationUnsupported)
            }
        }
        guard !plan.manual else { throw DomainError(VPErrorCode.setupManualOnly, ["driver": record.driver]) }

        flows[id] = Flow(state: .with {
            $0.instanceID = id.rawValue
            $0.action = VPMap.action(action)
            $0.phase = .running
            $0.steps = UInt32(plan.steps.count)
            $0.driver = entry.driver
            $0.loginTarget = loginTarget
            $0.startedAtMs = VPMap.millis(Date())
        })
        broadcast(id, output: Data(), reset: true)
        flows[id]?.task = Task { await self.run(id, plan: plan, entry: entry) }
    }

    func cancel(_ id: InstanceID) async {
        guard var flow = flows[id], [.running, .verifying].contains(flow.state.phase) else { return }
        flow.cancelled = true
        flow.login = nil
        flow.state.acceptsInput = false
        flow.state.promptID = ""
        flow.deadline?.cancel()
        flow.task?.cancel()
        flows[id] = flow
        broadcast(id, output: Data())
        await flow.process?.terminate(grace: .seconds(1))
    }

    private func expire(_ id: InstanceID, started: Int64) async {
        guard !Task.isCancelled, let flow = flows[id], flow.state.startedAtMs == started,
              !flow.cancelled, [.running, .verifying].contains(flow.state.phase) else { return }
        flows[id]?.state.loginTimedOut = true
        await cancel(id)
    }

    func input(_ id: InstanceID, _ data: Data, promptID: String = "") {
        guard let flow = flows[id], !flow.cancelled, flow.state.acceptsInput, flow.process != nil,
              promptID.isEmpty || flow.state.promptID == promptID else { return }
        if flow.state.stepAction == .login {
            guard !promptID.isEmpty, let login = flow.login,
                  Self.validLoginInput(data, kind: login.challenge.kind) else { return }
            if LoginDestination.interaction(for: flow.state.driver) == .synchronizedMenu, login.challenge.kind == .choice,
               !login.challenge.choices.contains(login.challenge.selection), data != Data([27]) { return }
            if data.count > 1 && data.first != 27 { flow.process?.suppressEcho() }
            flows[id]?.login?.answered(data)
            change(id) { $0.promptID = UUID().uuidString }
            flow.process?.write(data)
            return
        }
        flow.settle?.cancel()
        flows[id]?.interaction.manual = true
        change(id) { $0.promptID = ""; $0.interaction = .none }
        flows[id]?.process?.write(data)
    }

    static func validLoginInput(_ data: Data, kind: VPLoginChallenge.Kind) -> Bool {
        guard data.count <= 8192, let value = String(data: data, encoding: .utf8) else { return false }
        if ["\u{1b}[A", "\u{1b}[B", "\u{1b}", "\r"].contains(value) { return true }
        guard value.hasSuffix("\r"), value.count > 1,
              !value.dropLast().unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        if kind == .confirm { return value == "y\r" || value == "n\r" }
        return kind != .choice && kind != .enter
    }

    #if DEBUG
    var hasActiveFlow: Bool { !starting.isEmpty || flows.values.contains { [.running, .verifying].contains($0.state.phase) } }
    #endif

    func isRunning(_ id: InstanceID) -> Bool {
        starting.contains(id) || (flows[id].map { [.running, .verifying].contains($0.state.phase) } ?? false)
    }

    func forget(_ id: InstanceID) async {
        if let flow = flows.removeValue(forKey: id) {
            flow.task?.cancel()
            flow.deadline?.cancel()
            if let process = flow.process {
                await process.terminate()
            }
        }
        if let group = watchers.removeValue(forKey: id) {
            for continuation in group.values { continuation.finish() }
        }
    }

    func cancelAll() async {
        stopping = true
        let tasks = flows.values.compactMap(\.task)
        for id in flows.keys { await cancel(id) }
        for task in tasks { await task.value }
    }

    // MARK: Watching

    func watch(_ id: InstanceID) -> AsyncStream<VPProviderSetupUpdate> {
        let (stream, continuation) = AsyncStream<VPProviderSetupUpdate>.makeStream(bufferingPolicy: .bufferingNewest(1024))
        let key = UUID()
        watchers[id, default: [:]][key] = continuation
        continuation.onTermination = { _ in Task { await self.unwatch(id, key) } }
        continuation.yield(snapshot(id))
        return stream
    }

    private func unwatch(_ id: InstanceID, _ key: UUID) { watchers[id]?[key] = nil }

    private func snapshot(_ id: InstanceID) -> VPProviderSetupUpdate {
        guard let flow = flows[id] else {
            return .with {
                $0.flow = .with { $0.instanceID = id.rawValue; $0.phase = .idle }
                $0.reset = true
            }
        }
        return .with {
            $0.flow = flow.state
            if let login = flow.login { $0.login = login.challenge }
            $0.output = flow.transcript.data
            $0.reset = true
        }
    }

    private func broadcast(_ id: InstanceID, output: Data, reset: Bool = false) {
        guard let flow = flows[id] else { return }
        let update = VPProviderSetupUpdate.with {
            $0.flow = flow.state
            if let login = flow.login { $0.login = login.challenge }
            $0.output = reset ? flow.transcript.data : output
            $0.reset = reset
        }
        for continuation in watchers[id]?.values ?? [:].values { continuation.yield(update) }
    }

    private func change(_ id: InstanceID, _ body: (inout VPSetupFlow) -> Void) {
        guard flows[id] != nil else { return }
        body(&flows[id]!.state)
        broadcast(id, output: Data())
    }

    private func append(_ id: InstanceID, _ chunk: Data, process: PseudoTerminalProcess) {
        guard flows[id]?.process === process else { return }
        if let state = flows[id]?.state, state.stepAction == .login {
            guard !state.loginTimedOut, flows[id]?.cancelled == false else { return }
            let previous = flows[id]?.login?.challenge
            flows[id]?.login?.feed(chunk, driver: state.driver, acceptsInput: state.acceptsInput)
            if previous != flows[id]?.login?.challenge {
                if state.acceptsInput { flows[id]?.state.promptID = UUID().uuidString }
                broadcast(id, output: Data())
            }
            return
        }
        if let state = flows[id]?.state, state.acceptsInput, state.stepAction != .configure {
            flows[id]?.settle?.cancel()
            let previous = flows[id]?.interaction.visibleLine
            flows[id]?.interaction.feed(chunk)
            let current = flows[id]?.interaction.visibleLine
            // Cosmetic redraws must not revoke an outstanding prompt or mint a new ID.
            if current == nil || current != previous || state.promptID.isEmpty {
                flows[id]?.state.interaction = .none
                flows[id]?.state.promptID = ""
                if current != nil {
                    flows[id]?.settle = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                        await self?.settled(id, process: process)
                    }
                }
            }
        }
        flows[id]?.transcript.append(chunk)
        broadcast(id, output: chunk)
    }

    private func settled(_ id: InstanceID, process: PseudoTerminalProcess) {
        guard !Task.isCancelled, flows[id]?.process === process, process.exitStatus == nil,
              flows[id]?.cancelled == false, let state = flows[id]?.state else { return }
        switch flows[id]?.interaction.decide(update: state.stepAction == .update) {
        case .reply(let text): process.write(Data(text.utf8))
        case .show(let kind) where kind != .none:
            change(id) { $0.interaction = kind; $0.promptID = UUID().uuidString }
        default: break
        }
    }

    // MARK: Running

    private func run(_ id: InstanceID, plan: SetupPlan, entry: ManifestEntry) async {
        for (index, step) in plan.steps.enumerated() {
            guard flows[id]?.cancelled == false else { return await finish(id, phase: .cancelled) }
            if step.action == .login, index > 0, flows[id]?.state.loginTarget.isEmpty == true {
                // The installer may leave the agent logged in already.
                await hooks.refreshEnvironment()
                if await hooks.probe(id, false, nil)?.isRunnable == true { break }
            }
            if step.action == .login, let started = flows[id]?.state.startedAtMs {
                flows[id]?.login = LoginInteraction()
                flows[id]?.deadline = Task { [weak self, timeout = hooks.loginTimeout] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.expire(id, started: started)
                }
            }
            change(id) {
                $0.stepAction = VPMap.action(step.action)
                $0.command = step.display
                $0.step = UInt32(index + 1)
                $0.acceptsInput = step.acceptsTerminalInput
            }
            guard let record = await hooks.instance(id) else { return await finish(id, phase: .failed, error: DomainError(VPErrorCode.providerNotFound)) }
            // An update leaves the CLI in place the whole time (ONB-06): the
            // card keeps its runnable state while the flow's own progress shows.
            // Additive logins (e.g. Pi connecting another provider) also keep
            // the instance runnable while the flow runs.
            if step.action == .install {
                await hooks.mark(id, .installing)
            } else if step.action == .login, !(hooks.additiveLogin(record.driver) && record.state.isRunnable) {
                await hooks.mark(id, .loggingIn)
            }

            let isolated = step.action == .login || step.action == .configure
            let process: PseudoTerminalProcess
            let prepared: PreparedSetupLaunch
            do {
                var environment = try await isolated ? hooks.isolated(record, step.action == .configure) : hooks.environment()
                environment["TERM"] = "xterm-256color"
                let executable = step.viaShell ? step.executable : SetupPlanner.resolve(step, entry: entry, path: environment["PATH"])
                prepared = try hooks.prepareLaunch(record, step, executable, environment, entry.versionArguments, isolated)
                if isolated, let profile = hooks.isolation(record.driver) {
                    let version = try await CommandRunner.run(prepared.executable, prepared.versionArguments,
                                                              environment: prepared.environment, timeout: .seconds(15))
                    guard version.succeeded, let parsed = SemanticVersion(version.stdout), profile.supports(parsed) else {
                        return await finish(id, phase: .failed, error: DomainError(VPErrorCode.isolationUnsupported))
                    }
                }
                guard let home = isolated ? prepared.environment["HOME"] : NSHomeDirectory() else {
                    return await finish(id, phase: .failed, error: DomainError(VPErrorCode.isolationFailed))
                }
                guard flows[id]?.cancelled == false, !Task.isCancelled else {
                    return await finish(id, phase: .cancelled)
                }
                process = try PseudoTerminalProcess(executable: prepared.executable, arguments: prepared.arguments,
                                                    environment: prepared.environment, directory: home)
            } catch let failure as ProviderFailure {
                return await finish(id, phase: .failed, error: failure.error)
            } catch let error as DomainError {
                return await finish(id, phase: .failed, error: error)
            } catch {
                return await finish(id, phase: .failed, error: DomainError(VPErrorCode.setupStepFailed, ["command": step.display, "code": "spawn"]))
            }
            hooks.observer.started(process.stamp, kind: "setup", owner: id.rawValue)
            if let state = flows[id]?.state { flows[id]?.interaction = SetupInteractionEngine(flow: state) }
            flows[id]?.process = process

            if step.action == .login && step.acceptsTerminalInput {
                change(id) { $0.promptID = UUID().uuidString }
            }

            // During login only passive probes tell whether it worked.
            let poller = step.action == .login && !record.state.isRunnable && hooks.supportsPassiveLoginCheck(entry.driver)
                ? Task { await self.pollLogin(id, process: process) } : nil
            let drainTask = Task { [weak self] in
                for await chunk in process.output {
                    if Task.isCancelled { break }
                    await self?.append(id, chunk, process: process)
                }
            }
            let code = await process.wait()
            let drainDeadline = Task {
                try? await Task.sleep(for: .seconds(2))
                drainTask.cancel()
            }
            await drainTask.value
            drainDeadline.cancel()
            poller?.cancel()
            hooks.observer.exited(process.stamp)
            flows[id]?.process = nil
            flows[id]?.login = nil
            flows[id]?.settle?.cancel()
            change(id) {
                $0.interaction = .none
                $0.promptID = ""
                $0.acceptsInput = false
                if step.action == .login && (code == 0 || $0.phase == .verifying) { $0.phase = .verifying }
            }

            if code == 0, flows[id]?.cancelled == false {
                do { try prepared.complete(exitCode: code) }
                catch { return await finish(id, phase: .failed, error: (error as? DomainError) ?? DomainError(VPErrorCode.isolationFailed)) }
            }
            // Even an interrupted interactive CLI may have saved a preference.
            if isolated {
                do { try await hooks.nativeSettingsChanged(id) }
                catch { return await finish(id, phase: .failed, error: DomainError(VPErrorCode.isolationFailed)) }
            }
            if flows[id]?.cancelled == true { return await finish(id, phase: .cancelled) }
            if code != 0, flows[id]?.loggedIn != true {
                return await finish(id, phase: .failed, error: DomainError(VPErrorCode.setupStepFailed, ["command": step.display, "code": String(code)]))
            }
        }
        change(id) { $0.phase = .verifying }
        await hooks.refreshEnvironment()
        let target = flows[id]?.state.stepAction == .login ? flows[id]?.state.loginTarget : nil
        let state = await hooks.probe(id, true, target)
        // An install-only plan (Pi/OpenCode) ends at a detected CLI. A plan
        // that actually requested login still requires authenticated readiness.
        let installOnly = plan.action == .install && plan.steps.map(\.action) == [.install]
        let allowsSignedOut = installOnly || plan.action == .configure || plan.action == .update
        if state?.isRunnable == true || (allowsSignedOut && state == .notLoggedIn) {
            await finish(id, phase: .succeeded, probed: true)
        } else {
            await finish(id, phase: .failed, error: DomainError(VPErrorCode.setupNotReady, ["state": state?.rawValue ?? "unknown"]), probed: true)
        }
    }

    private func pollLogin(_ id: InstanceID, process: PseudoTerminalProcess) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: hooks.loginPollInterval)
            guard !Task.isCancelled, process.exitStatus == nil else { return }
            if await hooks.probe(id, false, nil)?.isRunnable == true {
                guard !Task.isCancelled, flows[id]?.process === process, flows[id]?.cancelled == false else { return }
                flows[id]?.loggedIn = true
                flows[id]?.login = nil
                change(id) { $0.phase = .verifying; $0.acceptsInput = false; $0.promptID = "" }
                // Some login commands linger after success; they are no longer needed.
                await process.terminate(grace: .seconds(2))
                return
            }
        }
    }

    private func finish(_ id: InstanceID, phase: VPSetupPhase, error: DomainError? = nil, probed: Bool = false) async {
        flows[id]?.login = nil
        let loginTarget = flows[id]?.state.stepAction == .login ? flows[id]?.state.loginTarget : nil
        if !probed && !stopping && flows[id] != nil {
            let hooks = self.hooks
            await Task {
                await hooks.refreshEnvironment()
                _ = await hooks.probe(id, true, loginTarget)
            }.value
        }
        flows[id]?.deadline?.cancel()
        let cancelled = flows[id]?.cancelled == true
        change(id) {
            $0.phase = $0.loginTimedOut ? .failed : cancelled ? .cancelled : phase
            if $0.phase == .succeeded, probed, let loginTarget {
                $0.verifiedLoginTarget = loginTarget
            }
            $0.acceptsInput = false
            $0.promptID = ""
            if !cancelled, let error {
                // A vendor failure can carry stderr or a callback in its arguments.
                $0.error = loginTarget == nil ? VPMap.error(error) : VPVeilError(code: error.code)
            }
        }
        flows[id]?.task = nil
        if let error, loginTarget == nil { log.info("setup \(id.rawValue, privacy: .public) ended: \(error.code, privacy: .public)") }
    }
}

extension VPMap {
    static func action(_ action: SetupAction) -> VPSetupAction {
        switch action {
        case .install: .install
        case .login: .login
        case .update: .update
        case .configure: .configure
        }
    }

    static func action(_ action: VPSetupAction) -> SetupAction? {
        switch action {
        case .install: .install
        case .login: .login
        case .update: .update
        case .configure: .configure
        default: nil
        }
    }

    static func plan(_ plan: SetupPlan) -> VPSetupPlan {
        .with {
            $0.action = action(plan.action)
            $0.commands = plan.commands
            $0.domains = plan.domains
            $0.documentID = plan.documentID
            $0.manual = plan.manual
        }
    }
}
