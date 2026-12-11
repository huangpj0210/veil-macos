import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

extension HostContext {
    func scheduleCall(_ op: VPOperation, payload: Data, commandID: String) async throws -> [UInt8] {
        switch op {
        case .scheduleList:
            let request = try VPScheduleListRequest(serializedBytes: payload)
            let tasks = try await scheduledTasks.list(
                threadID: request.threadID.isEmpty ? nil : request.threadID,
                projectID: request.projectID.isEmpty ? nil : request.projectID,
                includeCompleted: request.includeCompleted
            )
            return try Self.encode(VPScheduleListResponse.with { $0.tasks = tasks })

        case .scheduleCreate:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPScheduleCreateRequest(serializedBytes: payload)
                let created = try await scheduledTasks.create(request)
                return try Self.encode(VPScheduledTaskResponse.with { $0.task = created })
            }

        case .scheduleUpdate:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPScheduleUpdateRequest(serializedBytes: payload)
                let updated = try await scheduledTasks.update(request)
                return try Self.encode(VPScheduledTaskResponse.with { $0.task = updated })
            }

        case .scheduleDelete:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPScheduleDeleteRequest(serializedBytes: payload)
                try await scheduledTasks.delete(id: request.taskID)
                return try Self.encode(VPEmpty())
            }

        case .scheduleRun:
            return try await idempotent(op, commandID: commandID) {
                let request = try VPScheduleRunRequest(serializedBytes: payload)
                let outcome = try await scheduledTasks.runNow(id: request.taskID)
                return try Self.encode(VPScheduleRunResponse.with {
                    $0.task = outcome.task
                    $0.threadID = outcome.threadID
                    $0.turnID = outcome.turnID
                })
            }

        default:
            throw DomainError(VPErrorCode.protocolUnknownOp, ["op": op.rawValue])
        }
    }
}
