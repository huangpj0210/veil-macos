import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

/// The VP calls of one feature, with exactly the host services they use.
struct CollaborationRoutes {
    let executionWindows: ExecutionWindowCoordinator
    let secretService: OneShotSecretService
    let shareInbox: ShareInbox
    let workBoard: WorkBoard
    let waitManager: WaitManager

    init(_ host: HostContext) {
        executionWindows = host.executionWindows
        secretService = host.secretService
        shareInbox = host.shareInbox
        workBoard = host.workBoard
        waitManager = host.waitManager
    }

    /// Routes for secretDelete, secretList, secretPut, shareAnswer, shareList, workCreate, workList, workSlots, workUpdate, waitCancel, waitList, windowStatus.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.waitList) { host, request, call in try await Self(host).handleWaitList(request, call) }
        routes.on(.waitCancel) { host, request, call in try await Self(host).handleWaitCancel(request, call) }
        routes.on(.windowStatus) { host, request, call in try await Self(host).handleWindowStatus(request, call) }
        routes.on(.shareList) { host, request, call in try await Self(host).handleShareList(request, call) }
        routes.on(.shareAnswer) { host, request, call in try await Self(host).handleShareAnswer(request, call) }
        routes.on(.workList) { host, request, call in try await Self(host).handleWorkList(request, call) }
        routes.on(.workCreate) { host, request, call in try await Self(host).handleWorkCreate(request, call) }
        routes.on(.workUpdate) { host, request, call in try await Self(host).handleWorkUpdate(request, call) }
        routes.on(.workSlots) { host, request, call in try await Self(host).handleWorkSlots(request, call) }
        routes.on(.secretList) { host, request, call in try await Self(host).handleSecretList(request, call) }
        routes.on(.secretPut) { host, request, call in try await Self(host).handleSecretPut(request, call) }
        routes.on(.secretDelete) { host, request, call in try await Self(host).handleSecretDelete(request, call) }
    }

    func handleWaitList(_ request: VPWaitListRequest, _ call: CallContext) async throws -> VPWaitListResponse {
        let jobs = await waitManager.list(threadID: request.threadID.isEmpty ? nil : request.threadID, all: request.all)
        return VPWaitListResponse.with {
            $0.jobs = jobs.map(Self.vpWaitJob)
        }
    }

    func handleWaitCancel(_ request: VPWaitCancelRequest, _ call: CallContext) async throws -> VPWaitCancelResponse {
        let cancelled = await waitManager.cancel(jobID: request.jobID)
        return VPWaitCancelResponse.with { $0.cancelled = cancelled }
    }

    func handleWindowStatus(_ _: VPEmpty, _ call: CallContext) async throws -> VPWindowStatusResponse {
        let snapshot = await executionWindows.status()
        return VPWindowStatusResponse.with {
            $0.maxHeavySlots = UInt32(snapshot.maxHeavySlots)
            $0.activeHeavy = snapshot.activeHeavy.map(Self.vpWindowJob)
            if let quiet = snapshot.activeQuiet { $0.activeQuiet = Self.vpWindowJob(quiet) }
            $0.queuedCount = UInt32(snapshot.queuedCount)
            $0.resources = .with {
                $0.activeCores = UInt32(snapshot.resources.activeCores)
                $0.loadAverage1M = snapshot.resources.loadAverage1m
                $0.memoryFreeBytes = snapshot.resources.memoryFreeBytes
                $0.memoryTotalBytes = snapshot.resources.memoryTotalBytes
                $0.diskFreeBytes = snapshot.resources.diskFreeBytes
                $0.thermalState = snapshot.resources.thermalState
                $0.pressure = snapshot.resources.pressure.rawValue
            }
        }
    }

    func handleShareList(_ request: VPShareListRequest, _ call: CallContext) async throws -> VPShareListResponse {
        let shares = try await shareInbox.list(threadID: request.threadID.isEmpty ? nil : request.threadID,
                                               unreadOnly: request.unreadOnly)
        return VPShareListResponse.with { $0.shares = shares.map(Self.vpShareCard) }
    }

    func handleShareAnswer(_ request: VPShareAnswerRequest, _ call: CallContext) async throws -> VPShareAnswerResponse {
        var parsedData: [String: [String]] = [:]
        if !request.answerDataJson.isEmpty, let raw = request.answerDataJson.data(using: .utf8) {
            parsedData = (try? JSONDecoder().decode([String: [String]].self, from: raw)) ?? [:]
        }
        let updated = try await shareInbox.answer(
            id: request.shareID,
            text: request.text.isEmpty ? nil : request.text,
            data: parsedData,
            dismiss: request.dismiss
        )
        return VPShareAnswerResponse.with { $0.share = Self.vpShareCard(updated) }
    }

    func handleWorkList(_ request: VPWorkListRequest, _ call: CallContext) async throws -> VPWorkListResponse {
        let items = try await workBoard.list(
            parentID: request.parentID.isEmpty ? nil : request.parentID,
            projectID: request.projectID.isEmpty ? nil : request.projectID,
            readyOnly: request.readyOnly,
            includeFinished: request.includeFinished
        )
        return VPWorkListResponse.with { $0.items = items.map(Self.vpWorkItem) }
    }

    func handleWorkCreate(_ request: VPWorkCreateRequest, _ call: CallContext) async throws -> VPWorkItemResponse {
        let priority: WorkItemPriority
        if !request.priority.isEmpty {
            guard let parsed = WorkItemPriority(rawValue: request.priority) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "priority"])
            }
            priority = parsed
        } else {
            priority = .normal
        }
        let record = try await workBoard.create(
            title: request.title,
            body: request.body,
            parentID: request.parentID.isEmpty ? nil : request.parentID,
            projectID: request.projectID.isEmpty ? nil : request.projectID,
            priority: priority,
            blockedBy: request.blockedBy,
            labels: request.labels
        )
        return VPWorkItemResponse.with { $0.item = Self.vpWorkItem(record) }
    }

    func handleWorkUpdate(_ request: VPWorkUpdateRequest, _ call: CallContext) async throws -> VPWorkItemResponse {
        let actor = request.actor.isEmpty ? "user" : request.actor
        let status: WorkItemStatus?
        if request.status.isEmpty {
            status = nil
        } else {
            guard let parsed = WorkItemStatus(rawValue: request.status) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "status"])
            }
            status = parsed
        }
        let priority: WorkItemPriority?
        if request.priority.isEmpty {
            priority = nil
        } else {
            guard let parsed = WorkItemPriority(rawValue: request.priority) else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "priority"])
            }
            priority = parsed
        }
        let record = try await workBoard.update(
            id: request.workID,
            actor: actor,
            status: status,
            claim: request.hasClaim ? request.claim : nil,
            forceTakeover: request.forceTakeover,
            releaseClaim: request.releaseClaim,
            note: request.note.isEmpty ? nil : request.note,
            ownerStatus: request.ownerStatus.isEmpty ? nil : request.ownerStatus,
            blockedBy: request.setBlockedBy ? request.blockedBy : nil,
            body: request.body.isEmpty ? nil : request.body,
            priority: priority,
            linkThread: request.linkThread.isEmpty ? nil : request.linkThread,
            linkCommit: request.linkCommit.isEmpty ? nil : request.linkCommit
        )
        return VPWorkItemResponse.with { $0.item = Self.vpWorkItem(record) }
    }

    func handleWorkSlots(_ request: VPWorkSlotsRequest, _ call: CallContext) async throws -> VPWorkSlotsResponse {
        let res = try await workBoard.configureSlots(
            laneID: request.laneID,
            limit: Int(request.limit),
            driver: request.driver.isEmpty ? nil : request.driver,
            model: request.model.isEmpty ? nil : request.model,
            effort: request.effort.isEmpty ? nil : request.effort,
            preview: request.preview
        )
        return VPWorkSlotsResponse.with {
            $0.laneID = res.config.laneID
            $0.limit = UInt32(res.config.limit)
            $0.activeCount = UInt32(res.activeCount)
            $0.readyToStart = res.readyToStart.map(Self.vpWorkItem)
        }
    }

    func handleSecretList(_ _: VPEmpty, _ call: CallContext) async throws -> VPSecretListResponse {
        let names = try await secretService.listNames()
        return VPSecretListResponse.with { $0.names = names }
    }

    func handleSecretPut(_ request: VPSecretPutRequest, _ call: CallContext) async throws -> VPEmpty {
        try await secretService.set(request.name, value: request.value)
        return VPEmpty()
    }

    func handleSecretDelete(_ request: VPSecretDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        try await secretService.delete(request.name)
        return VPEmpty()
    }

    static func vpWaitJob(_ job: WaitJobRecord) -> VPWaitJob {
        .with {
            $0.id = job.id
            $0.kind = job.kind.rawValue
            $0.ownerThreadID = job.ownerThreadID
            $0.label = job.label
            $0.state = job.state.rawValue
            $0.command = job.command ?? ""
            $0.taskID = job.taskID ?? ""
            $0.laneID = job.laneID ?? ""
            if let code = job.exitCode {
                $0.exitCode = code
                $0.hasExitCode_p = true
            }
            $0.summary = job.summary ?? ""
            $0.createdAtMs = VPMap.millis(job.createdAt)
            $0.deadlineAtMs = VPMap.millis(job.deadlineAt)
        }
    }

    static func vpWindowJob(_ job: WindowJobInfo) -> VPWindowJob {
        .with {
            $0.id = job.id
            $0.kind = job.kind.rawValue
            $0.label = job.label
            $0.threadID = job.threadID ?? ""
            $0.startedAtMs = VPMap.millis(job.startedAt)
        }
    }

    static func vpShareCard(_ share: ShareRecord) -> VPShareCard {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let blocksJSON = (try? encoder.encode(share.blocks)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let answerDataJSON = (try? encoder.encode(share.answerData)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return .with {
            $0.id = share.id
            $0.threadID = share.threadID
            $0.key = share.key ?? ""
            $0.title = share.title
            $0.blocksJson = blocksJSON
            $0.contentDigest = share.contentDigest
            $0.status = share.status.rawValue
            $0.answerText = share.answerText ?? ""
            $0.answerDataJson = answerDataJSON
            $0.answeredDigest = share.answeredDigest ?? ""
            $0.createdAtMs = VPMap.millis(share.createdAt)
            $0.updatedAtMs = VPMap.millis(share.updatedAt)
        }
    }

    static func vpWorkItem(_ item: WorkItem) -> VPWorkItem {
        .with {
            $0.id = item.id
            $0.projectID = item.projectID ?? ""
            $0.parentID = item.parentID ?? ""
            $0.title = item.title
            $0.body = item.body
            $0.status = item.status.rawValue
            $0.priority = item.priority.rawValue
            $0.blockedBy = item.blockedBy
            $0.labels = item.labels
            $0.ownerStatus = item.ownerStatus ?? ""
            $0.claimHolder = item.claimHolder ?? ""
            $0.claimEpoch = UInt32(max(0, item.claimEpoch))
            $0.linkedThreads = item.linkedThreads
            $0.linkedCommits = item.linkedCommits
            $0.createdAtMs = VPMap.millis(item.createdAt)
            $0.updatedAtMs = VPMap.millis(item.updatedAt)
        }
    }
}
