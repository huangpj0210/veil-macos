import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilTransport
import VeilWorkspace

extension HostContext {
    // MARK: Calls

    func call(_ op: VPOperation, payload: Data, commandID: String, origin: Origin) async throws -> [UInt8] {
        #if DEBUG
        guard developmentCalls.enter() else { throw DomainError(VPErrorCode.hostShuttingDown) }
        defer { developmentCalls.leave() }
        #endif
        switch op {
        case .hostInfo:
            return try Self.encode(VPHostInfo.with {
                $0.hostID = hostID
                $0.hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                $0.appVersion = appVersion
                $0.protocolVersion = VPProtocol.current
                $0.startedAtMs = VPMap.millis(startedAt)
            })

        case .projectAdd:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProjectAddRequest(serializedBytes: payload)
            guard let path = PathTools.canonical(request.path) else {
                throw DomainError(VPErrorCode.projectPathNotFound, ["path": request.path])
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw DomainError(VPErrorCode.projectNotDirectory, ["path": path])
            }
            let info = await workspace().inspect(path)
            let name = request.name.isEmpty ? (path as NSString).lastPathComponent : request.name
            let git = GitInfo(isRepository: info.isRepository, defaultBranch: info.defaultBranch, currentBranch: info.currentBranch, remoteURL: info.remoteURL)
            let guardrails = GuardrailLoader.load(fileAt: GuardrailLoader.projectPath(projectRoot: path)).policy
            let defaults = VPMap.projectDefaults(ProjectConfig.load(projectRoot: path)?.defaults)
            let receipt = try await submit(.addProject(rootPath: path, name: name, git: git, guardrails: guardrails, defaults: defaults), commandID: commandID, origin: origin)
            guard case let .project(id, existed) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            return try Self.encode(VPProjectAddResponse.with { $0.projectID = id.rawValue; $0.alreadyExisted = existed })

        case .projectList:
            return try Self.encode(VPProjectListResponse.with { $0.projects = (try? store.projects())?.map(VPMap.project) ?? [] })

        case .projectUpdate:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProjectUpdateRequest(serializedBytes: payload)
            let id: ProjectID = try Self.id(request.projectID, "project_id")
            let name: String? = request.hasName ? request.name : nil
            _ = try await submit(.updateProject(id: id, name: name), commandID: commandID, origin: origin)
            guard let updated = await processor.read({ $0.projects[id] }) else {
                throw DomainError(VPErrorCode.projectNotFound, ["project": id.rawValue])
            }
            return try Self.encode(VPProjectUpdateResponse.with { $0.project = VPMap.project(updated) })

        case .projectDelete:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProjectDeleteRequest(serializedBytes: payload)
            let id: ProjectID = try Self.id(request.projectID, "project_id")
            let projectThreadIDs = await processor.read { $0.threads.values.filter { $0.projectID == id }.map(\.id) }
            let rollingBack = activeRollbacks.withLock { state in
                projectThreadIDs.contains { state.threads.contains($0) }
            }
            guard !rollingBack else { throw DomainError(VPErrorCode.projectInUse, ["project": id.rawValue]) }
            _ = try await submit(.deleteProject(id: id), commandID: commandID, origin: origin)
            browser?.accessStore.revokeScope(SurfaceAccessStore.scope(projectID: id, workspacePath: nil))
            try? await library.removeProject(id)
            let records = Array(await instanceMap().values)
            _ = try? await processor.submit(.environmentRevisions(await library.revisions(records)))
            return try Self.encode(VPEmpty())

        case .threadList:
            let request = try VPThreadListRequest(serializedBytes: payload)
            let limit = Int(request.limit == 0 ? 50 : min(request.limit, 200))
            let offset = Int(request.pageToken) ?? 0
            let projectID: ProjectID? = request.projectID.isEmpty ? nil : try Self.id(request.projectID, "project_id")
            let threads = try store.threads(group: VPMap.group(request.group), projectID: projectID, limit: limit + 1, offset: offset)
            let instances = await instanceMap()
            return try Self.encode(VPThreadListResponse.with {
                $0.threads = threads.prefix(limit).map { VPMap.thread($0, instances: instances) }
                $0.nextPageToken = threads.count > limit ? String(offset + limit) : ""
            })

        case .threadCreate:
            let request = try VPThreadCreateRequest(serializedBytes: payload)
            let projectID: ProjectID? = request.projectID.isEmpty ? nil : try Self.id(request.projectID, "project_id")
            await refreshGuardrails(projectID: projectID)
            let workspace: WorkspaceMode = switch request.workspaceMode {
            case .worktree: .worktree
            case .scratch: .scratch
            default: .main
            }
            let spec = NewThread(projectID: projectID, title: request.title.isEmpty ? nil : request.title,
                                 workMode: request.workMode == .orchestrated ? .orchestrated : .direct, workspaceMode: workspace,
                                 selection: try VPMap.selection(request.selection),
                                 runtimeMode: VPMap.mode(request.runtimeMode) ?? .autoAcceptEdits,
                                 initialMessage: request.hasInitialMessage && (!request.initialMessage.text.isEmpty || !request.initialMessage.attachments.isEmpty)
                                     ? VPMap.message(request.initialMessage, attachments: try blobs.resolve(
                                         request.initialMessage.attachments,
                                         allowHostPaths: origin == .local,
                                         restrictedDataDirectory: dataDirectory
                                     )) : nil)
            let receipt = try await submit(.createThread(spec), commandID: commandID, origin: origin)
            guard case let .thread(thread, turn) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            return try Self.encode(VPThreadCreateResponse.with { $0.threadID = thread.rawValue; $0.turnID = turn?.rawValue ?? "" })

        case .threadPage:
            let request = try VPThreadPageRequest(serializedBytes: payload)
            let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
            let page = try store.items(in: threadID, before: request.beforeOrdinal == 0 ? nil : request.beforeOrdinal,
                                       limit: Int(request.limit == 0 ? 100 : min(request.limit, 500)), maxTextBytes: ThreadSubscription.maxSnapshotTextBytes)
            return try Self.encode(VPThreadPageResponse.with {
                $0.items = page.items.map { VPMap.item($0.item, text: $0.text, truncated: $0.truncated) }
                $0.hasMoreBefore_p = page.hasMore
            })

        case .threadSetLifecycle:
            let request = try VPThreadSetLifecycleRequest(serializedBytes: payload)
            _ = try await submit(.setLifecycle(threadID: try Self.id(request.threadID, "thread_id"), lifecycle: VPMap.lifecycle(request.lifecycle),
                                               pinned: request.hasPinned ? request.pinned : nil), commandID: commandID, origin: origin)
            return try Self.encode(VPEmpty())

        case .threadSetSelection:
            let request = try VPThreadSetSelectionRequest(serializedBytes: payload)
            _ = try await submit(.setSelection(threadID: try Self.id(request.threadID, "thread_id"),
                                               selection: request.hasSelection ? try VPMap.selection(request.selection) : nil,
                                               runtimeMode: VPMap.mode(request.runtimeMode),
                                               workMode: request.workMode == .unspecified ? nil : (request.workMode == .orchestrated ? .orchestrated : .direct)),
                                 commandID: commandID, origin: origin)
            return try Self.encode(VPEmpty())

        case .threadPromote:
            let request = try VPThreadPromoteRequest(serializedBytes: payload)
            let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
            guard let thread = try store.thread(threadID) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue]) }
            guard let path = thread.workspace.path else { throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue]) }
            let info = await workspace().inspect(path)
            let git = GitInfo(isRepository: info.isRepository, defaultBranch: info.defaultBranch, currentBranch: info.currentBranch, remoteURL: info.remoteURL)
            let trimmed = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = trimmed.isEmpty ? (thread.title ?? (path as NSString).lastPathComponent) : trimmed
            let defaults = VPMap.projectDefaults(ProjectConfig.load(projectRoot: path)?.defaults)
            let receipt = try await submit(.promoteScratch(threadID: threadID, name: name, git: git, defaults: defaults), commandID: commandID, origin: origin)
            guard case let .project(id, existed) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            return try Self.encode(VPProjectAddResponse.with { $0.projectID = id.rawValue; $0.alreadyExisted = existed })

        case .threadMarkReviewed:
            let request = try VPThreadMarkReviewedRequest(serializedBytes: payload)
            _ = try await submit(.markReviewed(threadID: try Self.id(request.threadID, "thread_id")), commandID: commandID, origin: origin)
            return try Self.encode(VPEmpty())

        case .threadFork:
            return try Self.encode(try await forkThread(try VPThreadForkRequest(serializedBytes: payload), commandID: commandID, origin: origin))

        case .threadRollback:
            return try Self.encode(try await rollbackThread(try VPThreadRollbackRequest(serializedBytes: payload), commandID: commandID, origin: origin))

        case .blobPut:
            let request = try VPBlobPutRequest(serializedBytes: payload)
            return try Self.encode(VPMap.attachment(try blobs.put(fileName: request.fileName, mediaType: request.mediaType, data: request.data)))

        case .diffRead:
            return try Self.encode(try await readDiff(try VPDiffReadRequest(serializedBytes: payload)))

        case .gitWhy:
            return try Self.encode(try await gitWhy(try VPGitWhyRequest(serializedBytes: payload), origin: origin))

        case .gitStatus:
            return try Self.encode(try await gitStatus(try VPGitStatusRequest(serializedBytes: payload)))

        case .gitCommit:
            return try await idempotent(op, commandID: commandID) {
                try Self.encode(try await gitCommit(try VPGitCommitRequest(serializedBytes: payload)))
            }

        case .gitPush:
            return try await idempotent(op, commandID: commandID) {
                try Self.encode(try await gitPush(try VPGitPushRequest(serializedBytes: payload)))
            }

        case .gitPRCreate:
            return try await idempotent(op, commandID: commandID) {
                try Self.encode(try await gitCreatePR(try VPGitPRCreateRequest(serializedBytes: payload)))
            }

        case .workspaceWorktrees:
            return try Self.encode(try await workspaceWorktrees(try VPWorkspaceWorktreesRequest(serializedBytes: payload), origin: origin))

        case .workspaceCleanup:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            return try await idempotent(op, commandID: commandID) {
                try Self.encode(try await workspaceCleanup(try VPWorkspaceCleanupRequest(serializedBytes: payload),
                                                           commandID: commandID, origin: origin))
            }

        case .turnSend:
            let request = try VPTurnSendRequest(serializedBytes: payload)
            guard !request.message.text.isEmpty || !request.message.attachments.isEmpty else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "message"])
            }
            let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
            let threadRow = try store.thread(threadID)
            let threadWorkspace = threadRow?.workspace.path.map { PathTools.canonical($0) ?? ($0 as NSString).standardizingPath }
            let rollbackActive = activeRollbacks.withLock { state in
                state.threads.contains(threadID) || (threadWorkspace.map { state.workspaces.contains($0) } ?? false)
            }
            guard !rollbackActive else {
                throw DomainError(VPErrorCode.threadBusy, ["thread": threadID.rawValue])
            }
            if let projectID = threadRow?.projectID {
                await refreshGuardrails(projectID: projectID)
            } else {
                await refreshGuardrails(projectID: nil)
            }
            let message = VPMap.message(request.message, attachments: try blobs.resolve(
                request.message.attachments,
                allowHostPaths: origin == .local,
                restrictedDataDirectory: dataDirectory
            ))
            let receipt = try await submit(.sendMessage(threadID: threadID, message: message,
                                                        delivery: request.delivery == .steer ? .steer : .queue,
                                                        route: request.hasRoute ? try VPMap.selection(request.route) : nil),
                                           commandID: commandID, origin: origin)
            guard case let .sent(turn, item, queued) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            return try Self.encode(VPTurnSendResponse.with { $0.turnID = turn.rawValue; $0.itemID = item.rawValue; $0.queued = queued })

        case .turnInterrupt:
            let request = try VPTurnInterruptRequest(serializedBytes: payload)
            _ = try await submit(.interruptTurn(threadID: try Self.id(request.threadID, "thread_id")), commandID: commandID, origin: origin)
            return try Self.encode(VPEmpty())

        case .turnCancelQueued:
            let request = try VPTurnCancelQueuedRequest(serializedBytes: payload)
            _ = try await submit(
                .cancelQueuedTurn(
                    threadID: try Self.id(request.threadID, "thread_id"),
                    turnID: try Self.id(request.turnID, "turn_id"),
                    steer: request.steer
                ),
                commandID: commandID,
                origin: origin
            )
            return try Self.encode(VPEmpty())

        case .requestRespond:
            let request = try VPRequestRespondRequest(serializedBytes: payload)
            // Remote approval signatures (§12.5) are verified once the secure channel lands.
            _ = try await submit(.respondToRequest(requestID: try Self.id(request.requestID, "request_id"), decision: try VPMap.decision(request.decision),
                                                   signatureVerified: false), commandID: commandID, origin: origin)
            return try Self.encode(VPEmpty())

        case .itemBody:
            let request = try VPItemBodyRequest(serializedBytes: payload)
            let id: ItemID = try Self.id(request.itemID, "item_id")
            if request.subagentContext {
                guard let page = try store.subagentContext(id, before: request.beforeStep) else {
                    throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
                }
                return try Self.encode(VPItemBodyResponse.with {
                    $0.task = page.task ?? ""
                    $0.text = page.result ?? ""
                    $0.moreSteps = page.hasMore
                    $0.steps = page.steps.map { step in
                        .with {
                            $0.ordinal = step.ordinal
                            $0.createdAtMs = VPMap.millis(step.date)
                            $0.text = step.text
                            $0.isMessage = step.isMessage
                        }
                    }
                })
            }
            guard let record = try store.item(id) else {
                throw DomainError(VPErrorCode.itemNotFound, ["item": request.itemID])
            }
            if record.item.kind == .command {
                if let blobID = record.item.command?.outputBlobID,
                   let stored = blobs.read(blobID: blobID, fileName: "output.txt", maxBytes: 256 * 1024) {
                    return try Self.encode(VPItemBodyResponse.with {
                        $0.text = String(decoding: stored.data, as: UTF8.self)
                    })
                }
                let fallback = record.item.command?.outputSummary ?? record.text
                return try Self.encode(VPItemBodyResponse.with { $0.text = fallback })
            }
            return try Self.encode(VPItemBodyResponse.with { $0.text = record.text })

        case .fileFind:
            return try Self.encode(try await fileFind(try VPFileFindRequest(serializedBytes: payload)))

        case .fileList:
            return try Self.encode(try await fileList(try VPFileListRequest(serializedBytes: payload)))

        case .fileRead:
            return try Self.encode(try await fileRead(try VPFileReadRequest(serializedBytes: payload)))

        case .fileWrite:
            return try await idempotent(op, commandID: commandID) {
                try Self.encode(try await fileWrite(try VPFileWriteRequest(serializedBytes: payload)))
            }

        case .environmentList, .environmentPut, .skillPut, .skillDelete, .skillPreview, .mcpPut, .mcpDelete, .mcpBuiltinPut, .mcpTest:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized) }
            let request = try VPLibraryRequest(serializedBytes: payload)
            let records = Array(await instanceMap().values)
            switch op {
            case .environmentList: return try Self.encode(withBuiltinMCP(await library.list(records), records: records))
            case .skillPreview: return try Self.encode(await library.preview(request.id))
            case .mcpTest:
                if request.id == McpEndpoint.serverName {
                    guard let mcp else { throw DomainError(VPErrorCode.mcpConnection) }
                    return try Self.encode(await mcp.test(observer: observer))
                }
                return try Self.encode(await library.test(request.id, mcp: mcp, observer: observer))
            default:
                let knownProjects = Set((try? store.projects())?.map(\.id.rawValue) ?? [])
                let response = try await library.change(op, request: request, records: records, knownProjects: knownProjects, command: commandID)
                let revisions = await library.revisions(records)
                try await processor.submit(.environmentRevisions(revisions))
                return try Self.encode(withBuiltinMCP(response, records: records))
            }

        case .skillWorkspaceList:
            return try Self.encode(try workspaceSkillList(try VPWorkspaceSkillListRequest(serializedBytes: payload)))

        case .mcpInboundGet, .mcpInboundPut, .mcpInboundRotate:
            return try await inboundMCPCall(op, payload: payload, commandID: commandID, origin: origin)

        case .providerList:
            return try Self.encode(VPProviderListResponse.with { $0.providers = (try? store.instances())?.map(VPMap.instance) ?? [] })

        case .providerCreate:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProviderCreateRequest(serializedBytes: payload)
            guard let driver = drivers[request.driver], !driver.descriptor.isPlaceholder, !driver.descriptor.isSynthetic else {
                throw DomainError(VPErrorCode.providerUnsupported, ["driver": request.driver])
            }
            let receipt = try await submit(.createInstance(driver: request.driver, displayName: request.displayName),
                                           commandID: commandID, origin: origin)
            guard case let .instance(id) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            if let created = await processor.read({ $0.instances[id] }) {
                try await processor.submit(.environmentRevisions(await library.revisions([created])))
            }
            try? await probe(only: id)
            guard let updated = await processor.read({ $0.instances[id] }) else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
            }
            return try Self.encode(VPProviderCreateResponse.with { $0.provider = VPMap.instance(updated) })

        case .providerUpdate:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProviderUpdateRequest(serializedBytes: payload)
            let id: InstanceID = try Self.id(request.instanceID, "instance_id")
            let displayName: String?? = request.hasDisplayName ? .some(request.displayName) : .none
            let isDefault: Bool? = request.hasIsDefault ? request.isDefault : nil
            let preferences: InstancePreferences? = request.hasPreferences ? VPMap.preferences(request.preferences) : nil
            _ = try await submit(.updateInstance(id: id, displayName: displayName, isDefault: isDefault, preferences: preferences),
                                 commandID: commandID, origin: origin)
            guard let updated = await processor.read({ $0.instances[id] }) else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": id.rawValue])
            }
            if updated.isDefault {
                try? store.setSetting("instance.\(updated.driver)", updated.id.rawValue)
            }
            return try Self.encode(VPProviderUpdateResponse.with { $0.provider = VPMap.instance(updated) })

        case .providerDelete:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPProviderDeleteRequest(serializedBytes: payload)
            let id: InstanceID = try Self.id(request.instanceID, "instance_id")
            guard !(await setup.isRunning(id)) else {
                throw DomainError(VPErrorCode.providerInstanceInUse, ["instance": id.rawValue])
            }
            let existing = await processor.read { $0.instances[id] }
            let receipt = try await submit(.deleteInstance(id: id), commandID: commandID, origin: origin)
            guard case let .instance(fallbackID) = receipt.result else { throw DomainError(VPErrorCode.hostInternal) }
            if let existing, existing.isDefault {
                try? store.setSetting("instance.\(existing.driver)", fallbackID.rawValue)
            }
            if let closer = instanceCloser.withLock({ $0 }) { await closer(id) }
            if let driver = existing?.driver { await drivers[driver]?.closeInstance(id) }
            await harvester.forget(id)
            await setup.forget(id)
            try? await library.removeInstance(id)
            return try Self.encode(VPEmpty())

        case .providerAPIKeyPut:
            return try Self.encode(try await putProviderAPIKey(
                try VPProviderAPIKeyPutRequest(serializedBytes: payload), commandID: commandID, origin: origin
            ))

        case .providerAPIKeyDelete:
            return try Self.encode(try await deleteProviderAPIKey(
                try VPProviderAPIKeyDeleteRequest(serializedBytes: payload), commandID: commandID, origin: origin
            ))

        case .providerUsage:
            let request = try VPProviderUsageRequest(serializedBytes: payload)
            return try Self.encode(await accountUsage(Self.id(request.instanceID, "instance_id")))

        case .providerRefresh:
            let request = try VPProviderRefreshRequest(serializedBytes: payload)
            if request.refreshModelCatalog {
                try await harvester.refresh(Self.id(request.instanceID, "instance_id"))
            } else {
                await environment.refresh()
                try await probe(only: request.instanceID.isEmpty ? nil : try Self.id(request.instanceID, "instance_id"))
            }
            return try Self.encode(VPProviderListResponse.with { $0.providers = (try? store.instances())?.map(VPMap.instance) ?? [] })

        case .settingsGet:
            return try Self.encode(await settings())

        case .settingsPut:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let request = try VPSettingsPutRequest(serializedBytes: payload)
            if request.hasSettings {
                let global = Int(request.settings.globalConcurrency), perProject = Int(request.settings.perProjectConcurrency)
                let updateLimits = global != 0 || perProject != 0
                let language: ReplyLanguagePreference? = request.settings.replyLanguage != .unspecified
                    ? Self.replyLanguagePreference(request.settings.replyLanguage)
                    : nil
                if updateLimits || language != nil {
                    _ = try await submit(
                        .updateHostSettings(
                            globalConcurrency: updateLimits ? global : nil,
                            perProjectConcurrency: updateLimits ? perProject : nil,
                            replyLanguage: language
                        ),
                        commandID: commandID,
                        origin: origin
                    )
                    if updateLimits {
                        try store.setSetting(Self.limitsKey, Limits(global: global, perProject: perProject))
                    }
                    if let language {
                        try store.setSetting(Self.replyLanguageKey, language)
                    }
                }
                if let accessStore = browser?.accessStore {
                    var modes = accessStore.modes()
                    if request.settings.browserAccess != .unspecified { modes.browser = Self.surfaceAccessMode(request.settings.browserAccess) }
                    if request.settings.deviceAccess != .unspecified { modes.device = Self.surfaceAccessMode(request.settings.deviceAccess) }
                    try accessStore.setModes(modes)
                }
                if request.settings.hasBrowserSettings {
                    try await applyBrowserSettings(request.settings.browserSettings)
                }
            }
            if !request.revokeGrants.isEmpty, let accessStore = browser?.accessStore {
                for grant in request.revokeGrants {
                    if let kind = SurfaceAccessKind(rawValue: grant.kind), !grant.scope.isEmpty {
                        accessStore.revoke(kind: kind, scope: grant.scope)
                    } else if !grant.scope.isEmpty {
                        accessStore.revokeScope(grant.scope)
                    }
                }
            }
            return try Self.encode(await settings())

        case .providerSetupPlan:
            let request = try VPProviderSetupPlanRequest(serializedBytes: payload)
            let plan = try await setup.plan(try Self.id(request.instanceID, "instance_id"), loginTarget: request.loginTarget)
            return try Self.encode(VPProviderSetupPlanResponse.with { if let plan { $0.plan = VPMap.plan(plan) } })

        case .providerSetupStart, .providerSetupCancel, .providerSetupInput:
            // Running installers and logins stays with clients on this Mac (§12.4).
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            switch op {
            case .providerSetupStart:
                return try await idempotent(op, commandID: commandID) {
                    let request = try VPProviderSetupStartRequest(serializedBytes: payload)
                    guard let action = VPMap.action(request.action) else { throw DomainError(VPErrorCode.invalidArgument, ["field": "action"]) }
                    try await setup.start(try Self.id(request.instanceID, "instance_id"), action: action, loginTarget: request.loginTarget)
                    return try Self.encode(VPEmpty())
                }
            case .providerSetupCancel:
                return try await idempotent(op, commandID: commandID) {
                    await setup.cancel(try Self.id(VPProviderSetupCancelRequest(serializedBytes: payload).instanceID, "instance_id"))
                    return try Self.encode(VPEmpty())
                }
            default:
                let request = try VPProviderSetupInputRequest(serializedBytes: payload)
                await setup.input(try Self.id(request.instanceID, "instance_id"), request.data)
                return try Self.encode(VPEmpty())
            }

        case .doctorRun:
            return try Self.encode(VPDoctorRunResponse.with { $0.checks = [] }.with(checks: await Doctor(host: self).run()))

        case .surfaceList, .surfacePrewarm, .surfaceOpen, .surfaceClose, .surfaceNavigate, .surfaceControl, .surfaceAdopt, .surfaceDialog, .surfaceConfigure, .surfaceSnapshot, .surfaceCursorAck, .surfaceInspectPoint:
            return try await surfaceCall(op, payload: payload, origin: origin)

        case .surfaceDataList:
            return try await surfaceDataCall(op, payload: payload)

        case .surfaceDataClear:
            return try await idempotent(op, commandID: commandID) {
                try await surfaceDataCall(op, payload: payload)
            }

        case .terminalList, .terminalOpen, .terminalClose, .terminalResize:
            return try await terminalCall(op, payload: payload, origin: origin)

        case .waitList, .waitCancel, .windowStatus, .shareList, .shareAnswer, .taskList, .taskCreate, .taskUpdate, .taskSlots, .secretList, .secretPut, .secretDelete:
            return try await collaborationCall(op, payload: payload, commandID: commandID, origin: origin)

        case .scheduleList, .scheduleCreate, .scheduleUpdate, .scheduleDelete, .scheduleRun:
            return try await scheduleCall(op, payload: payload, commandID: commandID)

        case .shellSubscribe, .threadSubscribe, .providerSetupSubscribe, .surfaceWatch, .surfaceInput, .itemOutputSubscribe, .terminalAttach, .scheduleSubscribe:
            throw DomainError(VPErrorCode.protocolWrongShape, ["op": op.rawValue])
        }
    }

    /// Persisted concurrency limits; read at startup into the engine config.
    struct Limits: Codable, Sendable {
        var global: Int
        var perProject: Int
    }

    static let limitsKey = "engine.limits"
    static let replyLanguageKey = "engine.reply_language"

    func settings() async -> VPHostSettings {
        let (config, projects) = await processor.read { ($0.config, $0.projects) }
        let access = browser?.accessStore.modes() ?? .default
        let grants = (browser?.accessStore.allGrants() ?? []).map { record -> VPSurfaceAccessGrant in
            var projectID = ""
            let label: String
            if record.scope.hasPrefix("project:") {
                projectID = String(record.scope.dropFirst("project:".count))
                label = projects[ProjectID(projectID)]?.name ?? projectID
            } else if record.scope.hasPrefix("workspace:") {
                label = String(record.scope.dropFirst("workspace:".count))
            } else {
                label = record.scope
            }
            return .with {
                $0.kind = record.kind.rawValue
                $0.scope = record.scope
                $0.projectID = projectID
                $0.label = label
                $0.grantedAt = record.grantedAt
            }
        }
        let sortedProjects = projects.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.rawValue < $1.id.rawValue : order == .orderedAscending
        }
        let projectOverviews = sortedProjects.map { project -> VPProjectConfigOverview in
            let configPath = ProjectConfig.filePath(projectRoot: project.rootPath)
            let hasFile = FileManager.default.fileExists(atPath: configPath)
            let loaded = ProjectConfig.load(projectRoot: project.rootPath)
            let defaults = VPMap.projectDefaults(loaded?.defaults)
            let browserMode = SurfaceAccessMode(loaded?.browser?.access)
            return .with {
                $0.projectID = project.id.rawValue
                $0.hasConfigFile_p = hasFile
                if let browserMode { $0.browserOverride = Self.vpSurfaceAccess(browserMode) }
                $0.defaultDriver = defaults?.driver ?? ""
                $0.defaultModel = defaults?.model ?? ""
                if let runtimeMode = defaults?.runtimeMode { $0.defaultRuntimeMode = VPMap.mode(runtimeMode) }
                if let workspaceMode = defaults?.workspaceMode {
                    $0.defaultWorkspaceMode = switch workspaceMode {
                    case .main: .main
                    case .worktree: .worktree
                    case .scratch: .scratch
                    }
                }
                $0.worktreeCopyFiles = loaded?.worktree?.copyFiles ?? []
                $0.worktreeCloneDirs = loaded?.worktree?.cloneDirs ?? []
                $0.actionNames = loaded?.actions?.map(\.name) ?? []
            }
        }
        return .with {
            $0.globalConcurrency = UInt32(config.globalConcurrency)
            $0.perProjectConcurrency = UInt32(config.perProjectConcurrency)
            $0.browserAccess = Self.vpSurfaceAccess(access.browser)
            $0.deviceAccess = Self.vpSurfaceAccess(access.device)
            $0.replyLanguage = Self.vpReplyLanguage(config.replyLanguage)
            $0.surfaceGrants = grants
            $0.projectConfigs = projectOverviews
            $0.browserSettings = vpBrowserSettings()
        }
    }

    static func vpReplyLanguage(_ preference: ReplyLanguagePreference) -> VPReplyLanguage {
        switch preference {
        case .system: .system
        case .zhHans: .zhHans
        case .en: .en
        case .matchUser: .matchUser
        }
    }

    static func replyLanguagePreference(_ language: VPReplyLanguage) -> ReplyLanguagePreference {
        switch language {
        case .zhHans: .zhHans
        case .en: .en
        case .matchUser: .matchUser
        default: .system
        }
    }

    static func vpSurfaceAccess(_ mode: SurfaceAccessMode) -> VPSurfaceAccess {
        switch mode {
        case .ask: .ask
        case .allow: .allow
        case .deny: .deny
        }
    }

    static func surfaceAccessMode(_ mode: VPSurfaceAccess) -> SurfaceAccessMode {
        switch mode {
        case .allow: .allow
        case .deny: .deny
        default: .ask
        }
    }

    /// `diff.read` (§9.4). Resolve checkpoint ranges on the host, never from
    /// agent-reported file events or a client's partial timeline.
    func readDiff(_ request: VPDiffReadRequest) async throws -> VPDiffReadResponse {
        let threadID: ThreadID = try Self.id(request.threadID, "thread_id")
        guard let thread = try store.thread(threadID) else { throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue]) }
        guard case let .ready(path, _, isGit) = thread.workspace else {
            throw DomainError(VPErrorCode.threadWorkspaceNotReady, ["thread": threadID.rawValue])
        }
        guard isGit else { throw DomainError(VPErrorCode.workspaceNotGitRepo, ["path": path]) }
        let baseBranch = try thread.projectID.flatMap { try store.project($0) }?.git?.defaultBranch
        let file = request.path.isEmpty ? nil : request.path

        var turnID: TurnID?
        var allowedPaths: Set<String>?
        let query: DiffQuery
        switch request.source {
        case .thread:
            guard let base = thread.baseCheckpoint else {
                return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
            }
            if thread.workspaceMode == .main, let paths = thread.attributedPaths { allowedPaths = Set(paths) }
            if thread.activeTurnID != nil || thread.settlingTurnID != nil {
                query = .revisions(from: base, to: nil)
            } else if let target = thread.lastCheckpoint {
                if target == base {
                    return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
                }
                query = .revisions(from: base, to: target)
            } else if let latest = try store.turns(in: threadID).last(where: { $0.checkpointAfter != nil })?.checkpointAfter {
                query = .revisions(from: base, to: latest)
            } else {
                return VPMap.diff(DiffResult(files: [], commits: []), source: .thread, turnID: nil)
            }
        case .turn:
            let turns = try store.turns(in: threadID).filter { $0.checkpointBefore != nil }
            let requested: TurnID? = request.turnID.isEmpty ? nil : try Self.id(request.turnID, "turn_id")
            guard let turn = requested.map({ id in turns.first { $0.id == id } }) ?? turns.last else {
                if requested != nil { throw DomainError(VPErrorCode.invalidArgument, ["field": "turn_id"]) }
                return VPMap.diff(DiffResult(files: [], commits: []), source: .turn, turnID: nil)
            }
            turnID = turn.id
            if thread.workspaceMode == .main, let paths = turn.attributedPaths { allowedPaths = Set(paths) }
            query = .revisions(from: turn.checkpointBefore, to: turn.status.isTerminal ? turn.checkpointAfter : nil)
        case .uncommitted:
            query = .uncommitted
        case .base:
            guard let baseBranch else { throw DomainError(VPErrorCode.workspaceGitFailed, ["step": "merge-base"]) }
            query = .base(branch: baseBranch)
        case .commit:
            query = .commit(request.commit.isEmpty ? nil : request.commit, branch: baseBranch)
        default:
            throw DomainError(VPErrorCode.invalidArgument, ["field": "source"])
        }
        do {
            let result = try await workspace().diff(workspace: path, query, path: file, allowedPaths: allowedPaths)
            return VPMap.diff(result, source: request.source, turnID: turnID)
        } catch let error as GitError {
            throw DomainError(VPErrorCode.workspaceGitFailed, ["step": error.step])
        }
    }

    func idempotent(_ op: VPOperation, commandID: String, body: () async throws -> [UInt8]) async throws -> [UInt8] {
        guard let valid = CommandID(validating: commandID) else {
            throw DomainError(VPErrorCode.protocolMissingCommandID)
        }
        if let existing = try store.hostReceipt(op: op.rawValue, commandID: valid.rawValue) {
            return existing
        }
        let encoded = try await body()
        try? store.saveHostReceipt(op: op.rawValue, commandID: valid.rawValue, response: encoded)
        return encoded
    }

    func refreshGuardrails(projectID: ProjectID?) async {
        let globalResult = GuardrailLoader.load(fileAt: GuardrailLoader.globalPath(dataDirectory: dataDirectory))
        let snapshot = await processor.read { state in
            (state.config.globalGuardrails, projectID.flatMap { state.projects[$0] })
        }
        let nextGlobal = globalResult.invalid ? snapshot.0 : globalResult.policy
        var projectUpdates: [ProjectID: GuardrailPolicy?] = [:]
        if let projectID, let project = snapshot.1 {
            let loaded = GuardrailLoader.load(fileAt: GuardrailLoader.projectPath(projectRoot: project.rootPath))
            if !loaded.invalid, loaded.policy != project.guardrails {
                projectUpdates[projectID] = loaded.policy
            }
        }
        guard nextGlobal != snapshot.0 || !projectUpdates.isEmpty else { return }
        _ = try? await processor.submit(.updateGuardrails(global: nextGlobal, projects: projectUpdates))
    }

    /// PRV-09. Reads never change readiness, start a catalog harvest, or write
    /// an old instance record over a concurrent login or model publication.
    private func accountUsage(_ id: InstanceID) async throws -> VPProviderUsageResponse {
        guard let record = await processor.read({ $0.instances[id] }), let driver = drivers[record.driver] else {
            throw DomainError(VPErrorCode.providerNotFound)
        }
        guard record.state.isRunnable, record.capabilities.accountUsage else {
            throw record.error ?? DomainError(VPErrorCode.providerUnsupported, ["driver": record.driver])
        }
        try await library.verifyInstallation(record)
        let context = ProbeContext(instanceID: id, environment: try await library.variables(record), executablePath: record.executablePath,
                                   processObserver: observer)
        let account: AccountInfo?
        do {
            account = try await driver.accountUsage(context)
        } catch let failure as ProviderFailure {
            throw failure.error
        } catch {
            // Neither raw RPC errors nor CLI output may reach logs or clients.
            throw DomainError("provider.probe_failed", ["driver": record.driver, "step": "usage"])
        }
        guard let current = await processor.read({ $0.instances[id] }), current.state.isRunnable,
              current.environmentRevision == record.environmentRevision, current.executablePath == record.executablePath else {
            throw DomainError("provider.probe_failed", ["driver": record.driver, "step": "usage"])
        }
        return .with {
            if let account { $0.account = VPMap.account(account) }
            $0.checkedAtMs = VPMap.millis(Date())
        }
    }

    /// Passive probing of every (or selected) agent instances; results update existing instance records.
    func probe(only: InstanceID? = nil, driver: String? = nil, excluding: InstanceID? = nil) async throws {
        let instances = await processor.read { Array($0.instances.values) }.filter {
            (only == nil || $0.id == only) && (driver == nil || $0.driver == driver) && (excluding == nil || $0.id != excluding)
        }
        let results = await withTaskGroup(of: (InstanceID, ProbeResult)?.self) { group in
            for record in instances {
                guard let driver = drivers[record.driver] else { continue }
                group.addTask {
                    (record.id, await Self.isolatedProbe(driver, record, self.library, observer: self.observer))
                }
            }
            var pairs: [(InstanceID, ProbeResult)] = []
            for await pair in group { if let pair { pairs.append(pair) } }
            return pairs
        }
        guard !results.isEmpty else { return }
        let before = Dictionary(instances.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let freshMap = await processor.read { $0.instances }
        let updated: [InstanceRecord] = results.compactMap { id, probeResult in
            guard let current = freshMap[id] ?? before[id] else { return nil }
            if current.state == .loggingIn || current.state == .installing { return nil }
            var merged = Self.applying(probeResult, to: current, entry: manifest.first { $0.driver == current.driver })
            // Never resurrect a stale catalog if a newer harvest or config changed models while probing.
            if probeResult.models.isEmpty, let latest = freshMap[id], !latest.models.isEmpty, merged.state.isRunnable {
                merged.models = latest.models
            }
            if probeResult.slashCommands.isEmpty, let latest = freshMap[id], !latest.slashCommands.isEmpty, merged.state.isRunnable {
                merged.slashCommands = latest.slashCommands
            }
            return merged
        }.sorted { $0.id < $1.id }
        guard !updated.isEmpty else { return }
        try await processor.submit(.updateInstances(updated))
        for record in updated { harvester.consider(updated: record, previous: freshMap[record.id] ?? before[record.id]) }
    }
}
