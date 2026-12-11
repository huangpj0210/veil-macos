import Foundation
import VeilClientRuntime
import VeilProtocol

enum ScheduledTaskEditorTarget: Identifiable, Equatable {
    case create(
        threadID: String? = nil,
        projectID: String? = nil,
        presetName: String = "",
        presetInstructions: String = "",
        presetRule: VPScheduleRule? = nil
    )
    case edit(VPScheduledTask)

    var id: String {
        switch self {
        case let .create(threadID, projectID, presetName, _, _):
            "create:\(threadID ?? ""):\(projectID ?? ""):\(presetName)"
        case let .edit(task):
            "edit:\(task.id)"
        }
    }
}

extension HostStore {
    @discardableResult
    func createScheduledTask(_ request: VPScheduleCreateRequest) async -> VPScheduledTask? {
        guard let response: VPScheduledTaskResponse = await call(.scheduleCreate, request) else { return nil }
        schedules.apply(response.task)
        return response.task
    }

    @discardableResult
    func updateScheduledTask(_ request: VPScheduleUpdateRequest) async -> VPScheduledTask? {
        guard let response: VPScheduledTaskResponse = await call(.scheduleUpdate, request) else { return nil }
        schedules.apply(response.task)
        return response.task
    }

    @discardableResult
    func toggleScheduledTaskPause(_ task: VPScheduledTask) async -> VPScheduledTask? {
        let nextStatus: VPScheduledTaskStatus = task.status == .paused ? .active : .paused
        var req = VPScheduleUpdateRequest()
        req.taskID = task.id
        req.status = nextStatus
        // If resuming a one-time task whose timestamp has already passed, bump it to tomorrow at the same hour/minute.
        if nextStatus == .active, task.rule.frequency == .once {
            let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
            if task.rule.startAtMs <= nowMs {
                var bumped = task.rule
                let tz = ScheduleRecurrence.resolvedTimeZone(bumped.timezone)
                let cal = ScheduleRecurrence.calendar(for: tz)
                let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
                var comps = cal.dateComponents([.year, .month, .day], from: tomorrow)
                comps.hour = Int(bumped.hour)
                comps.minute = Int(bumped.minute)
                comps.second = 0
                if let futureDate = cal.date(from: comps) {
                    bumped.startAtMs = Int64((futureDate.timeIntervalSince1970 * 1000).rounded())
                    req.rule = bumped
                }
            }
        }
        return await updateScheduledTask(req)
    }

    @discardableResult
    func deleteScheduledTask(id: String) async -> Bool {
        let result: VPEmpty? = await call(.scheduleDelete, VPScheduleDeleteRequest.with { $0.taskID = id })
        if result != nil {
            schedules.applyDeleted(id: id)
            return true
        }
        return false
    }

    @discardableResult
    func runScheduledTaskNow(id: String) async -> VPScheduleRunResponse? {
        guard let response: VPScheduleRunResponse = await call(.scheduleRun, VPScheduleRunRequest.with { $0.taskID = id }) else {
            return nil
        }
        schedules.apply(response.task)
        return response
    }
}
