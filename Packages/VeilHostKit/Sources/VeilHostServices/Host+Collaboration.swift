import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

extension HostContext {
    func collaborationCall(_ op: VPOperation, payload: Data, commandID: String, origin: Origin) async throws -> [UInt8] {
        switch op {
        case .waitList:
            let request = try VPWaitListRequest(serializedBytes: payload)
            let jobs = await waitManager.list(threadID: request.threadID.isEmpty ? nil : request.threadID, all: request.all)
            return try Self.encode(VPWaitListResponse.with {
                $0.jobs = jobs.map(Self.vpWaitJob)
            })

        case .waitCancel:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPWaitCancelRequest(serializedBytes: payload)
                let cancelled = await waitManager.cancel(jobID: request.jobID)
                return try Self.encode(VPWaitCancelResponse.with { $0.cancelled = cancelled })
            }

        case .windowStatus:
            let snapshot = await executionWindows.status()
            return try Self.encode(VPWindowStatusResponse.with {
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
            })

        case .shareList:
            let request = try VPShareListRequest(serializedBytes: payload)
            let shares = try await shareInbox.list(threadID: request.threadID.isEmpty ? nil : request.threadID,
                                                   unreadOnly: request.unreadOnly)
            return try Self.encode(VPShareListResponse.with { $0.shares = shares.map(Self.vpShareCard) })

        case .shareAnswer:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPShareAnswerRequest(serializedBytes: payload)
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
                return try Self.encode(VPShareAnswerResponse.with { $0.share = Self.vpShareCard(updated) })
            }

        case .taskList:
            let request = try VPTaskListRequest(serializedBytes: payload)
            let tasks = try await taskBoard.list(
                parentID: request.parentID.isEmpty ? nil : request.parentID,
                projectID: request.projectID.isEmpty ? nil : request.projectID,
                readyOnly: request.readyOnly,
                includeFinished: request.includeFinished
            )
            return try Self.encode(VPTaskListResponse.with { $0.tasks = tasks.map(Self.vpTaskItem) })

        case .taskCreate:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPTaskCreateRequest(serializedBytes: payload)
                let priority: TaskPriority
                if !request.priority.isEmpty {
                    guard let parsed = TaskPriority(rawValue: request.priority) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "priority"])
                    }
                    priority = parsed
                } else {
                    priority = .normal
                }
                let record = try await taskBoard.create(
                    title: request.title,
                    body: request.body,
                    parentID: request.parentID.isEmpty ? nil : request.parentID,
                    projectID: request.projectID.isEmpty ? nil : request.projectID,
                    priority: priority,
                    blockedBy: request.blockedBy,
                    labels: request.labels
                )
                return try Self.encode(VPTaskItemResponse.with { $0.task = Self.vpTaskItem(record) })
            }

        case .taskUpdate:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPTaskUpdateRequest(serializedBytes: payload)
                let actor = request.actor.isEmpty ? "user" : request.actor
                let status: TaskStatus?
                if request.status.isEmpty {
                    status = nil
                } else {
                    guard let parsed = TaskStatus(rawValue: request.status) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "status"])
                    }
                    status = parsed
                }
                let priority: TaskPriority?
                if request.priority.isEmpty {
                    priority = nil
                } else {
                    guard let parsed = TaskPriority(rawValue: request.priority) else {
                        throw DomainError(VPErrorCode.invalidArgument, ["field": "priority"])
                    }
                    priority = parsed
                }
                let record = try await taskBoard.update(
                    id: request.taskID,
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
                return try Self.encode(VPTaskItemResponse.with { $0.task = Self.vpTaskItem(record) })
            }

        case .taskSlots:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPTaskSlotsRequest(serializedBytes: payload)
                let res = try await taskBoard.configureSlots(
                    laneID: request.laneID,
                    limit: Int(request.limit),
                    driver: request.driver.isEmpty ? nil : request.driver,
                    model: request.model.isEmpty ? nil : request.model,
                    effort: request.effort.isEmpty ? nil : request.effort,
                    preview: request.preview
                )
                return try Self.encode(VPTaskSlotsResponse.with {
                    $0.laneID = res.config.laneID
                    $0.limit = UInt32(res.config.limit)
                    $0.activeCount = UInt32(res.activeCount)
                    $0.readyToStart = res.readyToStart.map(Self.vpTaskItem)
                })
            }

        case .secretList:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            let names = try await secretService.listNames()
            return try Self.encode(VPSecretListResponse.with { $0.names = names })

        case .secretPut:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            return try await idempotent(op, commandID: commandID) {
                let request = try VPSecretPutRequest(serializedBytes: payload)
                try await secretService.set(request.name, value: request.value)
                return try Self.encode(VPEmpty())
            }

        case .secretDelete:
            guard case .local = origin else { throw DomainError(VPErrorCode.notAuthorized, ["op": op.rawValue]) }
            return try await idempotent(op, commandID: commandID) {
                let request = try VPSecretDeleteRequest(serializedBytes: payload)
                try await secretService.delete(request.name)
                return try Self.encode(VPEmpty())
            }

        default:
            throw DomainError(VPErrorCode.protocolUnknownOp, ["op": op.rawValue])
        }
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

    static func vpTaskItem(_ task: TaskRecord) -> VPTaskItem {
        .with {
            $0.id = task.id
            $0.projectID = task.projectID ?? ""
            $0.parentID = task.parentID ?? ""
            $0.title = task.title
            $0.body = task.body
            $0.status = task.status.rawValue
            $0.priority = task.priority.rawValue
            $0.blockedBy = task.blockedBy
            $0.labels = task.labels
            $0.ownerStatus = task.ownerStatus ?? ""
            $0.claimHolder = task.claimHolder ?? ""
            $0.claimEpoch = UInt32(max(0, task.claimEpoch))
            $0.linkedThreads = task.linkedThreads
            $0.linkedCommits = task.linkedCommits
            $0.createdAtMs = VPMap.millis(task.createdAt)
            $0.updatedAtMs = VPMap.millis(task.updatedAt)
        }
    }
}
