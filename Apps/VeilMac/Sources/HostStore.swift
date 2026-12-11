import AppKit
import Foundation
import Observation
import UserNotifications
import SwiftProtobuf
import VeilClientRuntime
import VeilProtocol
import VeilTransport
import VeilUI

/// The app's single connection to the local host (§13.3: one reconnect owner,
/// backoff with a cap, subscriptions resumed from their cursors). Views read
/// state from here; user intents become VP calls. Nothing else touches the host.
@MainActor @Observable
final class HostStore {
    enum Connection: Equatable { case connecting, connected, unreachable }

    private(set) var connection: Connection = .connecting
    private(set) var shell = ShellModel()
    let agentLibrary = AgentLibraryModel()
    let usage = UsageStore()
    let schedules = ScheduledTasksStore()
    private(set) var hostName = ""
    private(set) var hostVersion = ""
    private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    var presentedError: VPVeilError?
    /// Opens a main window when none is open; registered by an always-present view.
    @ObservationIgnored var openMainWindow: (() -> Void)?
    @ObservationIgnored let notifier = AttentionNotifier()
    @ObservationIgnored private var visibleThreads: [String: Int] = [:]
    @ObservationIgnored private var stoppedAt: [String: Date] = [:]

    @ObservationIgnored private var client: VPClient?
    @ObservationIgnored private var hostStartedAtMs: Int64 = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// The live connection for surfaces (browser viewer); nil while disconnected.
    var surfaceClient: VPClient? { connection == .connected ? client : nil }
    @ObservationIgnored private var threads: [String: ThreadStore] = [:]
    @ObservationIgnored private var accessCounter: UInt64 = 0
    @ObservationIgnored private var lastAccessed: [String: UInt64] = [:]
    @ObservationIgnored private let drafts = ThreadDraftRegistry()
    let requestDrafts = RequestDraftStore()
    @ObservationIgnored private var setups: [String: SetupStore] = [:]
    @ObservationIgnored private var wakeUp: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var backoffTask: Task<Void, Never>?
    @ObservationIgnored let socketPath = LocalEndpoint.resolvedSocketPath
    @ObservationIgnored private let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    func start() {
        guard loop == nil else { return }
        HostLauncher.prepareOnLaunch()
        notifier.host = self
        notifier.refreshAuthorization()
        schedules.onRunFinished = { [weak self] task in
            self?.notifier.scheduledTaskFinished(task)
        }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        backoffTask?.cancel()
        backoffTask = nil
        wakeUp?.resume()
        wakeUp = nil
        agentLibrary.detach()
        usage.detach()
        schedules.detach()
        for store in threads.values { store.detach() }
        for store in setups.values { store.detach() }
        client?.close()
        client = nil
    }

    func notificationsChanged() { notificationStatus = notifier.authorization }

    @ObservationIgnored private var onboardingClaimed = false

    /// Only one window shows the first-run guide on its own.
    func claimOnboarding() -> Bool {
        defer { onboardingClaimed = true }
        return !onboardingClaimed
    }

    // MARK: Attention (requirements §5.1)

    func threadAppeared(_ id: String) { visibleThreads[id, default: 0] += 1 }

    func threadDisappeared(_ id: String) {
        visibleThreads[id, default: 1] -= 1
        if visibleThreads[id] ?? 0 <= 0 {
            visibleThreads[id] = nil
            if shell.threads[id] == nil, let store = threads.removeValue(forKey: id) {
                lastAccessed[id] = nil
                store.detach()
            }
            drafts.pruneEmpty(except: Set(visibleThreads.keys))
        }
    }

    func draft(for threadID: String) -> ThreadDraftModel {
        drafts.draft(for: threadID)
    }

    /// The thread is on screen in a window of the frontmost app.
    func isShowing(_ id: String) -> Bool { NSApp.isActive && (visibleThreads[id] ?? 0) > 0 }

    /// The user pressed stop here; the resulting "finished" is not news.
    func wasStoppedRecently(_ id: String) -> Bool { stoppedAt[id].map { Date().timeIntervalSince($0) < 60 } ?? false }

    /// Brings the app forward on a thread (notification clicks).
    func show(thread: String) {
        NSApp.activate(ignoringOtherApps: true)
        let hasWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        if !hasWindow { openMainWindow?() }
        guard !thread.isEmpty else { return }
            Task {
                // A window opened just now needs a moment before it can navigate.
                if !hasWindow { try? await Task.sleep(for: .milliseconds(400)) }
                NotificationCenter.default.post(name: .veilOpenThread, object: thread)
            }
        }

        /// Brings the app forward on the Scheduled Tasks page (e.g. from Settings > Notifications).
        func showScheduledTasks() {
            NSApp.activate(ignoringOtherApps: true)
            let hasWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
            if !hasWindow { openMainWindow?() }
            Task {
                if !hasWindow { try? await Task.sleep(for: .milliseconds(400)) }
                NotificationCenter.default.post(name: .veilShowScheduled, object: nil)
            }
        }

    /// Skips the current backoff wait (user pressed Retry, app became active).
    func retryNow() {
        backoffTask?.cancel()
        backoffTask = nil
        wakeUp?.resume()
        wakeUp = nil
    }

    private func run() async {
        var delay = Duration.milliseconds(250)
        while !Task.isCancelled {
            if let client = try? await connect() {
                delay = .milliseconds(250)
                await follow(client)
            }
            guard !Task.isCancelled else { break }
            connection = .unreachable
            agentLibrary.detach()
            usage.detach()
            schedules.detach()
            for store in threads.values { store.detach() }
            for store in setups.values { store.detach() }
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                wakeUp = continuation
                backoffTask = Task { [delay] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    self.retryNow()
                }
            }
            delay = min(delay * 2, .seconds(5))
        }
    }

    private func connect() async throws -> VPClient {
        if connection != .connected { connection = .connecting }
        let client = VPClient(transport: try UnixSocketConnector.connect(path: socketPath))
        do {
            _ = try await client.handshake(kind: .macApp, appVersion: appVersion)
            let info: VPHostInfo = try await client.call(.hostInfo)
            hostName = info.hostName
            hostVersion = info.appVersion
            hostStartedAtMs = info.startedAtMs
            self.client = client
            return client
        } catch {
            client.close()
            throw error
        }
    }

    private func follow(_ client: VPClient) async {
        let stream = client.subscribe(.shellSubscribe, resume: shell.cursor)
        do {
            for try await item in stream.items {
                let update = try VPShellUpdate(serializedBytes: item.payload)
                let before = shell
                shell.apply(update, seq: item.seq)
                let providersChanged: Bool
                if case let .delta(delta) = update.kind {
                    let deactivated = ThreadDismissal.deactivatedThreads(from: before, applying: update, to: shell)
                    if !delta.removedProjectIds.isEmpty {
                        var closedByProjects: Set<String> = []
                        for projectID in delta.removedProjectIds {
                            let projectThreads = projectThreadIDs(for: projectID, shell: before)
                            closedByProjects.formUnion(projectThreads)
                            WindowRegistry.closeProject(projectID, threadIDs: projectThreads)
                        }
                        let remaining = deactivated.subtracting(closedByProjects)
                        if !remaining.isEmpty {
                            WindowRegistry.closeThreads(remaining)
                        }
                    } else if !deactivated.isEmpty {
                        WindowRegistry.closeThreads(deactivated)
                    }
                    providersChanged = !delta.providers.isEmpty || !delta.removedProviderIds.isEmpty
                    for id in delta.removedProviderIds {
                        setups.removeValue(forKey: id)?.detach()
                    }
                    notifier.shellChanged(from: before, to: shell, live: before.hasSnapshot)
                } else {
                    providersChanged = true
                    notifier.shellChanged(from: shell, to: shell, live: false)
                }
                for id in Array(threads.keys) where shell.threads[id] == nil && (visibleThreads[id] ?? 0) <= 0 {
                    threads.removeValue(forKey: id)?.detach()
                }
                let justConnected = connection != .connected
                if justConnected {
                    connection = .connected
                    notifier.hostConnected()
                    schedules.attach(client)
                    for store in threads.values { store.attach(client, hostStartedAtMs: hostStartedAtMs) }
                    for store in setups.values { store.attach(client) }
                }
                if justConnected || providersChanged {
                    syncUsage(with: client)
                    Task { await agentLibrary.load(self) }
                }
            }
        } catch {}
        client.close()
        self.client = nil
    }

    func threadStore(for id: String) -> ThreadStore {
        accessCounter &+= 1
        lastAccessed[id] = accessCounter
        if let existing = threads[id] { return existing }
        let store = ThreadStore(threadID: id, thread: shell.threads[id])
        store.onChange = { [weak self] model in self?.notifier.threadChanged(model) }
        store.onDeactivate = { id in WindowRegistry.closeThreads([id]) }
        threads[id] = store
        if let client, connection == .connected { store.attach(client, hostStartedAtMs: hostStartedAtMs) }
        evictIdleThreadStores(preserving: id)
        return store
    }

    private func evictIdleThreadStores(preserving currentID: String) {
        while threads.count > 16 {
            let victim = threads.compactMap { key, store -> (String, UInt64)? in
                guard key != currentID,
                      visibleThreads[key] == nil,
                      store.model.requests.isEmpty,
                      store.model.activeTurn == nil else {
                    return nil
                }
                return (key, lastAccessed[key] ?? 0)
            }.min(by: { $0.1 < $1.1 })?.0
            guard let victim else { break }
            lastAccessed[victim] = nil
            threads.removeValue(forKey: victim)?.detach()
        }
    }

    func setupStore(for instance: String) -> SetupStore {
        if let existing = setups[instance] { return existing }
        let store = SetupStore(instanceID: instance)
        setups[instance] = store
        if let client, connection == .connected { store.attach(client) }
        return store
    }

    private func syncUsage(with client: VPClient) {
        usage.sync(providers: Array(shell.providers.values)) { instanceID in
            try await client.call(.providerUsage, VPProviderUsageRequest.with { $0.instanceID = instanceID })
        }
    }

    // MARK: Intents

    @discardableResult
    func call<Response: Message>(_ op: VPOperation, _ request: some Message, as _: Response.Type = Response.self) async -> Response? {
        guard let client else {
            presentedError = VPVeilError(code: VPErrorCode.connectionHostUnreachable)
            return nil
        }
        do {
            return try await client.call(op, request)
        } catch let error as VPRemoteError {
            presentedError = error.error
        } catch VPClient.Failure.frameTooLarge {
            presentedError = VPVeilError(code: VPErrorCode.protocolFrameTooLarge)
        } catch {
            presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
        }
        return nil
    }

    /// A call whose failure the caller shows in place instead of as an alert.
    func request<Response: Message>(_ op: VPOperation, _ request: some Message, as _: Response.Type = Response.self) async throws -> Response {
        guard let client else { throw VPRemoteError(code: VPErrorCode.connectionHostUnreachable) }
        do {
            return try await client.call(op, request)
        } catch let error as VPRemoteError {
            throw error
        } catch VPClient.Failure.frameTooLarge {
            throw VPRemoteError(code: VPErrorCode.protocolFrameTooLarge)
        } catch {
            throw VPRemoteError(code: VPErrorCode.connectionClosed)
        }
    }

    func readDiff(_ request: VPDiffReadRequest) async throws -> VPDiffReadResponse { try await self.request(.diffRead, request) }

    /// A scratch thread's folder becomes a project in place (HOST-03).
    @discardableResult
    func promote(thread: String) async -> String? {
        let response: VPProjectAddResponse? = await call(.threadPromote, VPThreadPromoteRequest.with { $0.threadID = thread })
        return response?.projectID
    }

    /// The user has seen the latest turn's changes (§5.11).
    func markReviewed(thread: String) async {
        let _: VPEmpty? = await call(.threadMarkReviewed, VPThreadMarkReviewedRequest.with { $0.threadID = thread })
    }

    func addProject(path: String) async -> String? {
        let response: VPProjectAddResponse? = await call(.projectAdd, VPProjectAddRequest.with { $0.path = path })
        return response?.projectID
    }

    @discardableResult
    func renameProject(id: String, name: String) async throws -> VPProject {
        let response: VPProjectUpdateResponse = try await request(.projectUpdate, VPProjectUpdateRequest.with {
            $0.projectID = id
            $0.name = name
        })
        return response.project
    }

    private func projectThreadIDs(for projectID: String, shell: ShellModel) -> Set<String> {
        var ids = Set(shell.threads.values.filter { $0.projectID == projectID }.map(\.id))
        for store in threads.values where store.thread?.projectID == projectID {
            ids.insert(store.threadID)
        }
        return ids
    }

    @discardableResult
    func deleteProject(id: String) async -> Bool {
        let projectThreads = projectThreadIDs(for: id, shell: shell)
        let result: VPEmpty? = await call(.projectDelete, VPProjectDeleteRequest.with { $0.projectID = id })
        if result != nil {
            WindowRegistry.closeProject(id, threadIDs: projectThreads)
            return true
        }
        return false
    }

    func createThread(_ request: VPThreadCreateRequest) async -> String? {
        let response: VPThreadCreateResponse? = await call(.threadCreate, request)
        return response?.threadID
    }

    @discardableResult
    func send(thread: String, text: String, delivery: VPDelivery = .queue, attachments: [VPAttachment] = [],
              threadRefs: [String] = [], route: VPModelSelection? = nil) async -> Bool {
        let response: VPTurnSendResponse? = await call(.turnSend, VPTurnSendRequest.with {
            $0.threadID = thread
            $0.delivery = delivery
            $0.message = .with {
                $0.text = text
                $0.clientMessageID = UUID().uuidString
                $0.attachments = attachments
                $0.threadRefs = threadRefs
            }
            if let route { $0.route = route }
        })
        return response != nil
    }

    /// Workspace paths matching a query, for `@file` completion (THR-04).
    func findFiles(thread: String, query: String) async -> VPFileFindResponse? {
        try? await request(.fileFind, VPFileFindRequest.with { $0.threadID = thread; $0.query = query; $0.limit = 8 })
    }

    /// Stores a file on the host for a message (THR-04).
    func uploadBlob(name: String, mediaType: String, data: Data) async -> VPAttachment? {
        let maxBlobBytes = 6 * 1024 * 1024
        guard data.count <= maxBlobBytes else {
            presentAttachmentTooLarge()
            return nil
        }
        return await call(.blobPut, VPBlobPutRequest.with {
            $0.fileName = name
            $0.mediaType = mediaType
            $0.data = data
        })
    }

    func presentAttachmentTooLarge() {
        presentedError = VPVeilError(code: VPErrorCode.attachmentTooLarge, args: ["limit_mb": "6"])
    }

    func interrupt(thread: String) async {
        stoppedAt[thread] = Date()
        let _: VPEmpty? = await call(.turnInterrupt, VPTurnInterruptRequest.with { $0.threadID = thread })
    }

    @discardableResult
    func cancelQueuedTurn(thread: String, turnID: String, steer: Bool = false) async -> Bool {
        let reply: VPEmpty? = await call(.turnCancelQueued, VPTurnCancelQueuedRequest.with {
            $0.threadID = thread
            $0.turnID = turnID
            $0.steer = steer
        })
        return reply != nil
    }

    @discardableResult
    func respond(request: String, decision: VPDecision) async -> Bool {
        let reply: VPEmpty? = await call(.requestRespond, VPRequestRespondRequest.with {
            $0.requestID = request
            $0.decision = decision
        })
        return reply != nil
    }

    /// Model, effort and permission mode for the thread's next turn (MA-20, APR-01).
    func setSelection(thread: String, selection: VPModelSelection? = nil, runtimeMode: VPRuntimeMode? = nil) async {
        let _: VPEmpty? = await call(.threadSetSelection, VPThreadSetSelectionRequest.with {
            $0.threadID = thread
            if let selection { $0.selection = selection }
            if let runtimeMode { $0.runtimeMode = runtimeMode }
        })
    }

    /// Host settings (OPS-01): read from and written to the host only.
    func loadSettings() async -> VPHostSettings? { try? await request(.settingsGet, VPEmpty()) }

    func saveSettings(_ settings: VPHostSettings) async -> VPHostSettings? {
        await call(.settingsPut, VPSettingsPutRequest.with { $0.settings = settings })
    }

    func revokeSurfaceGrant(kind: String, scope: String) async -> VPHostSettings? {
        await call(.settingsPut, VPSettingsPutRequest.with {
            $0.revokeGrants = [.with {
                $0.kind = kind
                $0.scope = scope
            }]
        })
    }

    func loadBrowserData(query: String = "", limit: UInt32 = 200) async -> VPSurfaceDataListResponse? {
        try? await request(.surfaceDataList, VPSurfaceDataListRequest.with {
            $0.query = query
            $0.limit = limit
        })
    }

    func clearBrowserData(
        clearHistory: Bool = false,
        clearDownloads: Bool = false,
        clearSiteData: Bool = false,
        deleteHistoryIDs: [String] = [],
        deleteDownloadIDs: [String] = []
    ) async -> VPSurfaceDataClearResponse? {
        await call(.surfaceDataClear, VPSurfaceDataClearRequest.with {
            $0.clearHistory_p = clearHistory
            $0.clearDownloads_p = clearDownloads
            $0.clearSiteData_p = clearSiteData
            $0.deleteHistoryIds = deleteHistoryIDs
            $0.deleteDownloadIds = deleteDownloadIDs
        })
    }

    /// The single next setup step for an agent (ONB-02), to show before it runs.
    func setupPlan(instance: String, loginTarget: String = "") async -> VPSetupPlan? {
        let response: VPProviderSetupPlanResponse? = await call(.providerSetupPlan, VPProviderSetupPlanRequest.with {
            $0.instanceID = instance
            $0.loginTarget = loginTarget
        })
        return response?.hasPlan == true ? response?.plan : nil
    }

    func startSetup(instance: String, action: VPSetupAction, loginTarget: String = "") async {
        _ = setupStore(for: instance)
        let _: VPEmpty? = await call(.providerSetupStart, VPProviderSetupStartRequest.with {
            $0.loginTarget = loginTarget
            $0.instanceID = instance
            $0.action = action
        })
    }

    func cancelSetup(instance: String) async {
        let _: VPEmpty? = await call(.providerSetupCancel, VPProviderSetupCancelRequest.with { $0.instanceID = instance })
    }

    func sendSetupInput(instance: String, text: String) async {
        let _: VPEmpty? = await call(.providerSetupInput, VPProviderSetupInputRequest.with {
            $0.instanceID = instance
            $0.data = Data(text.utf8)
        })
    }

    /// Re-runs the passive agent probe; empty means every agent (PRV-06).
    func refreshProviders(instance: String = "") async {
        let _: VPProviderListResponse? = await call(.providerRefresh, VPProviderRefreshRequest.with { $0.instanceID = instance })
    }

    /// Only the picker's explicit refresh may request a scratch session.
    func refreshModelCatalog(instance: String) async {
        let _: VPProviderListResponse? = await call(.providerRefresh, VPProviderRefreshRequest.with {
            $0.instanceID = instance
            $0.refreshModelCatalog = true
        })
    }

    func createProvider(driver: String, displayName: String) async throws -> VPProviderInstance {
        let response: VPProviderCreateResponse = try await request(.providerCreate, VPProviderCreateRequest.with {
            $0.driver = driver
            $0.displayName = displayName
        })
        return response.provider
    }

    func updateProvider(instance: String, displayName: String? = nil, isDefault: Bool? = nil,
                        preferences: VPProviderPreferences? = nil) async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            if let displayName { $0.displayName = displayName }
            if let isDefault { $0.isDefault = isDefault }
            if let preferences { $0.preferences = preferences }
        })
        return response.provider
    }

    @discardableResult
    func saveProviderPreferences(instance: String, _ preferences: VPProviderPreferences) async -> VPProviderInstance? {
        let response: VPProviderUpdateResponse? = await call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            $0.preferences = preferences
        })
        return response?.provider
    }

    func setDefaultProvider(instance: String) async {
        let _: VPProviderUpdateResponse? = await call(.providerUpdate, VPProviderUpdateRequest.with {
            $0.instanceID = instance
            $0.isDefault = true
        })
    }

    @discardableResult
    func deleteProvider(instance: String) async -> Bool {
        let result: VPEmpty? = await call(.providerDelete, VPProviderDeleteRequest.with { $0.instanceID = instance })
        return result != nil
    }

    func setProviderAPIKey(instance: String, apiKey: String, modelProvider: String = "") async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerAPIKeyPut, VPProviderAPIKeyPutRequest.with {
            $0.instanceID = instance
            $0.apiKey = apiKey
            $0.modelProvider = modelProvider
        })
        return response.provider
    }

    func removeProviderAPIKey(instance: String, modelProvider: String = "") async throws -> VPProviderInstance {
        let response: VPProviderUpdateResponse = try await request(.providerAPIKeyDelete, VPProviderAPIKeyDeleteRequest.with {
            $0.instanceID = instance
            $0.modelProvider = modelProvider
        })
        return response.provider
    }

    @discardableResult
    func setLifecycle(thread: String, lifecycle: VPThreadLifecycle? = nil, pinned: Bool? = nil) async -> Bool {
        let result: VPEmpty? = await call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
            $0.threadID = thread
            if let lifecycle { $0.lifecycle = lifecycle }
            if let pinned { $0.pinned = pinned }
        })
        guard result != nil else { return false }
        if let lifecycle, lifecycle.dismissesDisplayedThread {
            WindowRegistry.closeThreads([thread])
        }
        return true
    }

    // MARK: Source Control (WS-05)

    func gitStatus(thread: String, includePR: Bool = true) async -> VPGitStatusResponse? {
        try? await request(.gitStatus, VPGitStatusRequest.with {
            $0.threadID = thread
            $0.includePr = includePR
        })
    }

    func gitCommit(thread: String, message: String, stageAll: Bool, allowHooks: Bool = false) async -> VPGitCommitResponse? {
        await call(.gitCommit, VPGitCommitRequest.with {
            $0.threadID = thread
            $0.message = message
            $0.stageAll = stageAll
            $0.allowHooks = allowHooks
        })
    }

    func gitPush(thread: String, setUpstream: Bool, allowHooks: Bool = false) async -> VPGitPushResponse? {
        await call(.gitPush, VPGitPushRequest.with {
            $0.threadID = thread
            $0.setUpstream = setUpstream
            $0.allowHooks = allowHooks
        })
    }

    func gitCreatePR(thread: String, title: String, body: String, base: String, draft: Bool, allowHooks: Bool = false) async -> VPGitPRCreateResponse? {
        await call(.gitPRCreate, VPGitPRCreateRequest.with {
            $0.threadID = thread
            $0.title = title
            $0.body = body
            $0.base = base
            $0.draft = draft
            $0.allowHooks = allowHooks
        })
    }

    // MARK: Fork & Rollback (THR-07)

    func forkThread(sourceThreadID: String, upToOrdinal: UInt64 = 0, title: String = "",
                    workspaceMode: VPWorkspaceMode = .unspecified) async -> String? {
        let response: VPThreadCreateResponse? = await call(.threadFork, VPThreadForkRequest.with {
            $0.sourceThreadID = sourceThreadID
            $0.upToOrdinal = upToOrdinal
            $0.title = title
            $0.workspaceMode = workspaceMode
        })
        return response?.threadID
    }

    func rollbackThread(threadID: String, targetTurnID: String, restoreFiles: Bool) async -> VPThreadRollbackResponse? {
        await call(.threadRollback, VPThreadRollbackRequest.with {
            $0.threadID = threadID
            $0.targetTurnID = targetTurnID
            $0.restoreFiles = restoreFiles
        })
    }
}

/// One open thread: its subscription and timeline model.
@MainActor @Observable
final class ThreadStore {
    enum TimelineChange {
        case patched([TimelinePresentation.Row])
        case rebuilt(TimelinePresentation)
    }

    let threadID: String
    @ObservationIgnored private(set) var model: ThreadModel
    private(set) var thread: VPThreadSummary?
    private(set) var activeTurn: VPTurn?
    private(set) var turns: [String: VPTurn] = [:]
    private(set) var openRequests: [VPRuntimeRequest] = []
    private(set) var resolvedQuestions: [VPRuntimeRequest] = []
    private(set) var nativeSubagents: [VPItem] = []
    private(set) var hasQueuedTurns = false
    private(set) var queuedTurns: [QueuedTurnEntry] = []
    private(set) var hasMoreBefore = false
    private(set) var timeline = TimelinePresentation()
    private var loadingEarlier = false
    private(set) var timelineRevision: UInt64 = 0
    private(set) var failed: VPVeilError?
    @ObservationIgnored var onChange: ((ThreadModel) -> Void)?
    @ObservationIgnored var onDeactivate: ((String) -> Void)?
    @ObservationIgnored private var snapshotHostStart: Int64?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var client: VPClient?
    @ObservationIgnored private var loadingItemBodies: Set<String> = []
    @ObservationIgnored private static let streamCoalesceInterval: Duration = .milliseconds(16)
    @ObservationIgnored private var pendingStreamItemIDs: Set<String> = []
    @ObservationIgnored private var streamFlushTask: Task<Void, Never>?
    @ObservationIgnored private var lastStreamFlush = ContinuousClock.now - .seconds(1)
    @ObservationIgnored private var timelineObservers: [UUID: (TimelineChange) -> Void] = [:]

    init(threadID: String, thread: VPThreadSummary? = nil) {
        self.threadID = threadID
        self.thread = thread
        model = ThreadModel()
        model.thread = thread
    }

    private func publishMetadata(for update: VPThreadUpdate? = nil) {
        if case let .delta(delta) = update?.kind {
            if delta.hasThread, thread != model.thread { thread = model.thread }
            if !delta.turns.isEmpty || !delta.items.isEmpty {
                let activeTurn = model.activeTurn
                if self.activeTurn != activeTurn { self.activeTurn = activeTurn }
                if !delta.turns.isEmpty, turns != model.turns { turns = model.turns }
                let hasQueuedTurns = model.hasQueuedTurns
                if self.hasQueuedTurns != hasQueuedTurns { self.hasQueuedTurns = hasQueuedTurns }
                let queuedTurns = model.queuedTurns
                if self.queuedTurns != queuedTurns { self.queuedTurns = queuedTurns }
            }
            if !delta.requests.isEmpty {
                let openRequests = model.openRequests
                if self.openRequests != openRequests { self.openRequests = openRequests }
                let resolvedQuestions = model.resolvedQuestions
                if self.resolvedQuestions != resolvedQuestions { self.resolvedQuestions = resolvedQuestions }
            }
            if !delta.items.isEmpty {
                let nativeSubagents = model.nativeSubagents
                if self.nativeSubagents != nativeSubagents { self.nativeSubagents = nativeSubagents }
            }
            return
        }
        if thread != model.thread { thread = model.thread }
        let activeTurn = model.activeTurn
        if self.activeTurn != activeTurn { self.activeTurn = activeTurn }
        if turns != model.turns { turns = model.turns }
        let openRequests = model.openRequests
        if self.openRequests != openRequests { self.openRequests = openRequests }
        let resolvedQuestions = model.resolvedQuestions
        if self.resolvedQuestions != resolvedQuestions { self.resolvedQuestions = resolvedQuestions }
        let nativeSubagents = model.nativeSubagents
        if self.nativeSubagents != nativeSubagents { self.nativeSubagents = nativeSubagents }
        let hasQueuedTurns = model.hasQueuedTurns
        if self.hasQueuedTurns != hasQueuedTurns { self.hasQueuedTurns = hasQueuedTurns }
        let queuedTurns = model.queuedTurns
        if self.queuedTurns != queuedTurns { self.queuedTurns = queuedTurns }
        if hasMoreBefore != model.hasMoreBefore { hasMoreBefore = model.hasMoreBefore }
    }

    private func cancelPendingStreamFlush() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingStreamItemIDs.removeAll()
    }

    @discardableResult
    func addTimelineObserver(_ observer: @escaping (TimelineChange) -> Void) -> UUID {
        let id = UUID()
        timelineObservers[id] = observer
        return id
    }

    func removeTimelineObserver(_ id: UUID) {
        timelineObservers.removeValue(forKey: id)
    }

    private func notifyTimelineObservers(_ change: TimelineChange) {
        for observer in timelineObservers.values {
            observer(change)
        }
    }

    private func flushPendingStreamUpdates() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        guard !pendingStreamItemIDs.isEmpty else { return }
        let ids = pendingStreamItemIDs
        pendingStreamItemIDs.removeAll()
        lastStreamFlush = .now
        let synthetic = VPThreadDelta.with {
            $0.appends = ids.map { id in .with { $0.itemID = id } }
        }
        if let changedRows = timeline.patchRows(synthetic, items: model.items) {
            if !changedRows.isEmpty {
                notifyTimelineObservers(.patched(changedRows))
            }
        } else {
            let rebuilt = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: model.activeTurn?.id, reusing: timeline)
            timeline = rebuilt
            timelineRevision &+= 1
            notifyTimelineObservers(.rebuilt(rebuilt))
        }
    }

    private func scheduleStreamFlush(for appends: [VPTextAppend]) {
        for append in appends {
            pendingStreamItemIDs.insert(append.itemID)
        }
        guard !pendingStreamItemIDs.isEmpty else { return }
        let elapsed = ContinuousClock.now - lastStreamFlush
        if elapsed >= Self.streamCoalesceInterval {
            flushPendingStreamUpdates()
            return
        }
        guard streamFlushTask == nil else { return }
        let remaining = Self.streamCoalesceInterval - elapsed
        streamFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: remaining)
            guard let self, !Task.isCancelled else { return }
            self.streamFlushTask = nil
            self.flushPendingStreamUpdates()
        }
    }

    func loadFullText(itemID: String) async {
        guard let client, loadingItemBodies.insert(itemID).inserted else { return }
        defer { loadingItemBodies.remove(itemID) }
        guard let response: VPItemBodyResponse = try? await client.call(.itemBody, VPItemBodyRequest.with { $0.itemID = itemID }) else { return }
        guard model.items[itemID]?.textTruncated == true else { return }
        pendingStreamItemIDs.remove(itemID)
        model.setFullText(response.text, for: itemID)
        let rebuilt = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: model.activeTurn?.id, reusing: timeline)
        timeline = rebuilt
        notifyTimelineObservers(.rebuilt(rebuilt))
    }

    func ensureFullText(itemID: String) async -> String? {
        if model.items[itemID]?.textTruncated == true {
            await loadFullText(itemID: itemID)
        }
        return model.items[itemID]?.text
    }

    /// Streams live or stored full output while a command row is expanded (THR-02, §6.4).
    func watchCommandOutput(itemID: String) -> AsyncStream<CommandOutputChunk> {
        let client = client
        return AsyncStream<CommandOutputChunk> { continuation in
            guard let client else {
                continuation.finish()
                return
            }
            let stream = client.subscribe(.itemOutputSubscribe, VPItemOutputSubscribeRequest.with { $0.itemID = itemID })
            let forward = Task {
                do {
                    for try await frame in stream.items {
                        let update = try VPItemOutputUpdate(serializedBytes: frame.payload)
                        continuation.yield(CommandOutputChunk(data: update.chunk, reset: update.reset, done: update.done, truncated: update.truncated))
                        if update.done { break }
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in
                forward.cancel()
                client.cancel(stream: stream.sid)
            }
        }
    }

    /// Pages in older items (`thread.page`) ahead of the current window.
    func loadEarlier() async {
        guard !loadingEarlier, let client, let id = model.order.first, let first = model.items[id] else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        let page: VPThreadPageResponse? = try? await client.call(.threadPage, VPThreadPageRequest.with {
            $0.threadID = threadID
            $0.beforeOrdinal = first.ordinal
            $0.limit = 100
        })
        if let page, model.order.first == id {
            model.prepend(page)
            publishMetadata()
            let rebuilt = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: model.activeTurn?.id, reusing: timeline)
            timeline = rebuilt
            notifyTimelineObservers(.rebuilt(rebuilt))
        }
    }

    func attach(_ client: VPClient, hostStartedAtMs: Int64) {
        self.client = client
        task?.cancel()
        cancelPendingStreamFlush()
        task = Task { [threadID] in
            // A restarted host begins from a fresh snapshot without advancing the event cursor.
            let resume = snapshotHostStart == hostStartedAtMs ? model.cursor : 0
            let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
                $0.threadID = threadID
                $0.window = UInt32(min(500, max(200, model.order.count)))
            }, resume: resume)
            do {
                for try await item in stream.items {
                    guard !Task.isCancelled else { break }
                    let update = try VPThreadUpdate(serializedBytes: item.payload)
                    if case let .delta(delta) = update.kind,
                       !delta.hasThread,
                       delta.turns.isEmpty,
                       delta.items.isEmpty,
                       delta.requests.isEmpty {
                        model.apply(update, seq: item.seq)
                        if !delta.appends.isEmpty {
                            scheduleStreamFlush(for: delta.appends)
                        }
                        if failed != nil { failed = nil }
                        continue
                    }

                    let drainedStreamIDs = pendingStreamItemIDs
                    cancelPendingStreamFlush()
                    if case .snapshot = update.kind { snapshotHostStart = hostStartedAtMs }
                    let changesRows: Bool
                    let notifiesAttention: Bool
                    if case let .delta(delta) = update.kind {
                        changesRows = !drainedStreamIDs.isEmpty || !delta.turns.isEmpty || !delta.appends.isEmpty || delta.items.contains {
                            !$0.toolCall.hasSubagent || model.items[$0.id]?.toolCall.hasSubagent == false
                        }
                        notifiesAttention = !delta.requests.isEmpty || delta.hasThread
                    } else {
                        changesRows = true
                        notifiesAttention = true
                    }
                    let previousLifecycle = model.thread?.lifecycle
                    model.apply(update, seq: item.seq)
                    publishMetadata(for: update)
                    if ThreadDismissal.didDeactivate(previousLifecycle: previousLifecycle,
                                                      update: update,
                                                      currentLifecycle: model.thread?.lifecycle) {
                        onDeactivate?(threadID)
                    }
                    if changesRows {
                        let patchedRows: [TimelinePresentation.Row]?
                        if case var .delta(delta) = update.kind {
                            for pendingID in drainedStreamIDs {
                                delta.appends.append(.with { $0.itemID = pendingID })
                            }
                            patchedRows = timeline.patchRows(delta, items: model.items)
                        } else {
                            patchedRows = nil
                        }
                        lastStreamFlush = .now
                        if let patchedRows {
                            if !patchedRows.isEmpty {
                                notifyTimelineObservers(.patched(patchedRows))
                            }
                        } else {
                            let rebuilt = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: model.activeTurn?.id, reusing: timeline)
                            timeline = rebuilt
                            timelineRevision &+= 1
                            notifyTimelineObservers(.rebuilt(rebuilt))
                        }
                    }
                    if failed != nil { failed = nil }
                    if notifiesAttention {
                        onChange?(model)
                    }
                }
            } catch let error as VPRemoteError {
                failed = error.error
            } catch {}
        }
    }

    func detach() {
        cancelPendingStreamFlush()
        task?.cancel()
        task = nil
        client = nil
    }
}
