import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

/// The VP calls of one feature, with exactly the host services they use.
struct ScheduleRoutes {
    let scheduledTasks: ScheduledTaskService
    let team: TeamService

    init(_ host: HostContext) {
        scheduledTasks = host.scheduledTasks
        team = host.team
    }

    /// Routes for scheduleCreate, scheduleDelete, scheduleList, scheduleRun, scheduleUpdate.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.scheduleList) { host, request, call in try await Self(host).handleScheduleList(request, call) }
        routes.on(.scheduleCreate) { host, request, call in try await Self(host).handleScheduleCreate(request, call) }
        routes.on(.scheduleUpdate) { host, request, call in try await Self(host).handleScheduleUpdate(request, call) }
        routes.on(.scheduleDelete) { host, request, call in try await Self(host).handleScheduleDelete(request, call) }
        routes.on(.scheduleRun) { host, request, call in try await Self(host).handleScheduleRun(request, call) }
    }

    func handleScheduleList(_ request: VPScheduleListRequest, _ call: CallContext) async throws -> VPScheduleListResponse {
        let tasks = try await scheduledTasks.list(
            threadID: request.threadID.isEmpty ? nil : request.threadID,
            projectID: request.projectID.isEmpty ? nil : request.projectID,
            includeCompleted: request.includeCompleted
        )
        return VPScheduleListResponse.with { $0.tasks = tasks }
    }

    func handleScheduleCreate(_ request: VPScheduleCreateRequest, _ call: CallContext) async throws -> VPScheduledTaskResponse {
        var request = request
        // A rule of a team chat (MA-56): for a member of that chat, on the member's own model and permission.
        if !request.memberID.trimmingCharacters(in: .whitespaces).isEmpty {
            let memberID = request.memberID.trimmingCharacters(in: .whitespaces)
            guard let threadID = ThreadID(validating: request.threadID), let chat = try await team.chat(threadID: threadID),
                  chat.memberIds.contains(memberID), try await team.member(id: memberID) != nil else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "member_id"])
            }
            request.memberID = memberID
        }
        let receipt = AtomicHostReceipt<VPScheduledTask>(op: .scheduleCreate, commandID: call.commandID) { task in
            try VPScheduledTaskResponse.with { $0.task = task }.serializedBytes()
        }
        let created = try await scheduledTasks.create(request, receipt: receipt)
        return VPScheduledTaskResponse.with { $0.task = created }
    }

    func handleScheduleUpdate(_ request: VPScheduleUpdateRequest, _ call: CallContext) async throws -> VPScheduledTaskResponse {
        let receipt = AtomicHostReceipt<VPScheduledTask>(op: .scheduleUpdate, commandID: call.commandID) { task in
            try VPScheduledTaskResponse.with { $0.task = task }.serializedBytes()
        }
        let updated = try await scheduledTasks.update(request, receipt: receipt)
        return VPScheduledTaskResponse.with { $0.task = updated }
    }

    func handleScheduleDelete(_ request: VPScheduleDeleteRequest, _ call: CallContext) async throws -> VPEmpty {
        let receipt = AtomicHostReceipt<Void>(op: .scheduleDelete, commandID: call.commandID) { _ in
            try VPEmpty().serializedBytes()
        }
        try await scheduledTasks.delete(id: request.taskID, receipt: receipt)
        return VPEmpty()
    }

    func handleScheduleRun(_ request: VPScheduleRunRequest, _ call: CallContext) async throws -> VPScheduleRunResponse {
        let outcome = try await scheduledTasks.runNow(id: request.taskID)
        return VPScheduleRunResponse.with {
            $0.task = outcome.task
            $0.threadID = outcome.threadID
            $0.turnID = outcome.turnID
        }
    }
}
