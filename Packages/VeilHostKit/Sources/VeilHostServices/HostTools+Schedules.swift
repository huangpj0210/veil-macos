import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces

extension HostToolDispatcher {
    static let proposeRuleInstead = HostToolResult(
        json: ["ok": false, "error": "propose_a_rule",
               "hint": "In a team chat, propose the rule with veil_rule_propose. The user confirms it in the conversation."],
        isError: true
    )

    func handleScheduleTool(_ name: String, arguments: JSON, thread: ThreadID) async throws -> HostToolResult {
        // A team chat has rules (MA-56): a member proposes one with
        // `veil_rule_propose`, and only the user's confirmation starts it.
        if name != "veil_schedule_list", await processor.read({ $0.threads[thread]?.chat != nil }) {
            return Self.proposeRuleInstead
        }
        switch name {
        case "veil_schedule_create":
            return try await handleScheduleCreate(arguments: arguments, thread: thread)
        case "veil_schedule_list":
            let threadOnly = arguments["current_thread_only"]?.bool ?? false
            let includeCompleted = arguments["include_completed"]?.bool ?? true
            let callerProjectID = await processor.read { $0.threads[thread]?.projectID?.rawValue }
            let tasks = try await scheduledTasks.list(
                threadID: threadOnly ? thread.rawValue : nil,
                projectID: threadOnly ? nil : callerProjectID,
                includeCompleted: includeCompleted
            ).filter { task in
                if threadOnly { return task.threadID == thread.rawValue }
                if let callerProjectID {
                    return task.projectID == callerProjectID || task.threadID == thread.rawValue
                }
                return task.projectID.isEmpty || task.threadID == thread.rawValue
            }
            return HostToolResult(
                json: ["ok": true, "tasks": .array(tasks.map(Self.encodeScheduledTask))],
                isError: false
            )
        case "veil_schedule_update":
            return try await handleScheduleUpdate(arguments: arguments, thread: thread)
        case "veil_schedule_delete":
            guard let taskID = arguments["task_id"]?.string, !taskID.isEmpty else {
                return HostToolResult(json: ["ok": false, "error": "missing task_id"], isError: true)
            }
            try await assertScheduleAccess(taskID, for: thread)
            try await scheduledTasks.delete(id: taskID)
            return HostToolResult(json: ["ok": true, "deleted": JSON(taskID)], isError: false)
        default:
            return HostToolResult(json: ["ok": false, "error": JSON("unknown tool \(name)")], isError: true)
        }
    }

    private func handleScheduleCreate(arguments: JSON, thread: ThreadID) async throws -> HostToolResult {
        guard let name = arguments["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return HostToolResult(json: ["ok": false, "error": "missing name"], isError: true)
        }
        guard let instructions = arguments["instructions"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty else {
            return HostToolResult(json: ["ok": false, "error": "missing instructions"], isError: true)
        }
        let rule = try Self.parseScheduleRule(from: arguments, base: nil)
        let inCurrentThread = arguments["in_current_thread"]?.bool ?? true
        let paused = arguments["paused"]?.bool ?? false
        let threadRecord = await processor.read { $0.threads[thread] }

        var req = VPScheduleCreateRequest()
        req.name = name
        req.instructions = instructions
        req.rule = rule
        req.paused = paused
        if inCurrentThread {
            req.threadID = thread.rawValue
        } else if let record = threadRecord {
            req.projectID = record.projectID?.rawValue ?? ""
            req.workspaceMode = switch record.workspaceMode {
            case .main: .main
            case .worktree: .worktree
            case .scratch: .scratch
            }
            req.selection = VPMap.selection(record.selection)
            req.runtimeMode = VPMap.mode(record.runtimeMode)
        }

        let created = try await scheduledTasks.create(req)
        return HostToolResult(json: ["ok": true, "task": Self.encodeScheduledTask(created)], isError: false)
    }

    private func handleScheduleUpdate(arguments: JSON, thread: ThreadID) async throws -> HostToolResult {
        guard let taskID = arguments["task_id"]?.string, !taskID.isEmpty else {
            return HostToolResult(json: ["ok": false, "error": "missing task_id"], isError: true)
        }
        let existing = try await assertScheduleAccess(taskID, for: thread)
        var req = VPScheduleUpdateRequest()
        req.taskID = taskID
        if let name = arguments["name"]?.string {
            req.name = name
        }
        if let instructions = arguments["instructions"]?.string {
            req.instructions = instructions
        }
        if let statusRaw = arguments["status"]?.string {
            switch statusRaw.lowercased() {
            case "active": req.status = .active
            case "paused": req.status = .paused
            default: throw DomainError(VPErrorCode.invalidArgument, ["field": "status"])
            }
        }
        let hasRuleField = [
            "frequency", "hour", "minute", "weekdays", "month_day", "month",
            "interval", "unit", "start_at", "end_at", "max_occurrences", "rrule", "timezone",
        ].contains { arguments[$0] != nil && arguments[$0] != .null }
        if hasRuleField {
            req.rule = try Self.parseScheduleRule(from: arguments, base: existing.rule)
        }
        let updated = try await scheduledTasks.update(req)
        return HostToolResult(json: ["ok": true, "task": Self.encodeScheduledTask(updated)], isError: false)
    }

    @discardableResult
    private func assertScheduleAccess(_ taskID: String, for thread: ThreadID) async throws -> VPScheduledTask {
        guard let existing = try await scheduledTasks.get(id: taskID) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": taskID])
        }
        // A rule belongs to its chat's user: no turn of an agent changes or removes it.
        guard existing.memberID.isEmpty else { throw DomainError(VPErrorCode.notAuthorized, ["task": taskID]) }
        if existing.threadID == thread.rawValue { return existing }
        let callerProjectID = await processor.read { $0.threads[thread]?.projectID?.rawValue }
        if let callerProjectID {
            guard existing.projectID == callerProjectID else {
                throw DomainError(VPErrorCode.notAuthorized, ["task": taskID])
            }
        } else {
            guard existing.projectID.isEmpty else {
                throw DomainError(VPErrorCode.notAuthorized, ["task": taskID])
            }
        }
        return existing
    }

    static func parseScheduleRule(from args: JSON, base: VPScheduleRule?) throws -> VPScheduleRule {
        var rule = base ?? VPScheduleRule()
        if let tz = args["timezone"]?.string { rule.timezone = tz }
        if let rrule = args["rrule"]?.string, !rrule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rule = try ScheduleRecurrence.parseRRule(
                rrule,
                defaultHour: base?.hour ?? 9,
                defaultMinute: base?.minute ?? 0,
                startAtMs: rule.startAtMs,
                timezone: rule.timezone
            )
        }
        if let freqRaw = args["frequency"]?.string {
            switch freqRaw.lowercased() {
            case "once": rule.frequency = .once
            case "daily": rule.frequency = .daily
            case "weekly": rule.frequency = .weekly
            case "monthly": rule.frequency = .monthly
            case "annually", "yearly": rule.frequency = .annually
            case "custom": rule.frequency = .custom
            default: throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "frequency"])
            }
        } else if base == nil && rule.frequency == .unspecified {
            rule.frequency = .daily
        }

        if let hour = args["hour"]?.int {
            guard (0...23).contains(hour) else { throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "hour"]) }
            rule.hour = UInt32(hour)
        } else if base == nil && args["rrule"] == nil {
            rule.hour = 9
        }
        if let minute = args["minute"]?.int {
            guard (0...59).contains(minute) else { throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "minute"]) }
            rule.minute = UInt32(minute)
        }
        if let weekdays = args["weekdays"]?.array {
            rule.weekdays = try weekdays.map { item -> UInt32 in
                guard let v = item.int, (1...7).contains(v) else {
                    throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "weekdays"])
                }
                return UInt32(v)
            }
        }
        if let monthDay = args["month_day"]?.int {
            guard (1...31).contains(monthDay) else { throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "month_day"]) }
            rule.monthDay = UInt32(monthDay)
        }
        if let month = args["month"]?.int {
            guard (1...12).contains(month) else { throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "month"]) }
            rule.month = UInt32(month)
        }
        if let interval = args["interval"]?.int {
            guard (1...365).contains(interval) else { throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "interval"]) }
            rule.interval = UInt32(interval)
        }
        if let unitRaw = args["unit"]?.string {
            switch unitRaw.lowercased() {
            case "day": rule.unit = .day
            case "week": rule.unit = .week
            case "month": rule.unit = .month
            case "year": rule.unit = .year
            default: throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "unit"])
            }
        }
        if let startAt = args["start_at"]?.string, !startAt.isEmpty {
            guard let date = parseISO8601(startAt) else {
                throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "start_at"])
            }
            rule.startAtMs = VPMap.millis(date)
        }
        if let endAt = args["end_at"]?.string {
            if endAt.isEmpty {
                rule.endKind = .never
                rule.endAtMs = 0
            } else {
                guard let date = parseISO8601(endAt) else {
                    throw DomainError(VPErrorCode.scheduleInvalidRule, ["field": "end_at"])
                }
                rule.endKind = .onDate
                rule.endAtMs = VPMap.millis(date)
            }
        }
        if let maxOccurrences = args["max_occurrences"]?.int {
            if maxOccurrences <= 0 {
                rule.endKind = .never
                rule.maxOccurrences = 0
            } else {
                rule.endKind = .afterCount
                rule.maxOccurrences = UInt32(maxOccurrences)
            }
        }
        return rule
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = frac.date(from: trimmed) { return d }
        let std = ISO8601DateFormatter()
        std.formatOptions = [.withInternetDateTime]
        if let d = std.date(from: trimmed) { return d }
        let localFmt = DateFormatter()
        localFmt.locale = Locale(identifier: "en_US_POSIX")
        localFmt.timeZone = .current
        for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            localFmt.dateFormat = pattern
            if let d = localFmt.date(from: trimmed) { return d }
        }
        return nil
    }

    static func encodeScheduledTask(_ task: VPScheduledTask) -> JSON {
        let status: String = switch task.status {
        case .active: "active"
        case .paused: "paused"
        case .completed: "completed"
        default: "unspecified"
        }
        let frequency: String = switch task.rule.frequency {
        case .once: "once"
        case .daily: "daily"
        case .weekly: "weekly"
        case .monthly: "monthly"
        case .annually: "annually"
        case .custom: "custom"
        default: "unspecified"
        }
        let unit: String = switch task.rule.unit {
        case .day: "day"
        case .week: "week"
        case .month: "month"
        case .year: "year"
        default: ""
        }
        return [
            "id": JSON(task.id),
            "name": JSON(task.name),
            "instructions": JSON(task.instructions),
            "status": JSON(status),
            "thread_id": JSON(task.threadID),
            "project_id": JSON(task.projectID),
            "frequency": JSON(frequency),
            "interval": JSON(Int(task.rule.interval)),
            "unit": JSON(unit),
            "hour": JSON(Int(task.rule.hour)),
            "minute": JSON(Int(task.rule.minute)),
            "weekdays": .array(task.rule.weekdays.map { JSON(Int($0)) }),
            "month_day": JSON(Int(task.rule.monthDay)),
            "month": JSON(Int(task.rule.month)),
            "start_at_ms": JSON(Int(clamping: task.rule.startAtMs)),
            "end_at_ms": JSON(Int(clamping: task.rule.endAtMs)),
            "max_occurrences": JSON(Int(task.rule.maxOccurrences)),
            "timezone": JSON(task.rule.timezone),
            "rrule": JSON(task.rule.rrule),
            "next_run_at_ms": JSON(Int(clamping: task.nextRunAtMs)),
            "last_run_at_ms": JSON(Int(clamping: task.lastRunAtMs)),
            "run_count": JSON(Int(task.runCount)),
        ]
    }
}
