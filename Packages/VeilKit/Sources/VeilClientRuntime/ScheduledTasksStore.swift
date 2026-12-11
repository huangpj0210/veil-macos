import Foundation
import Observation
import VeilProtocol

/// Pure state reducer for `schedule.subscribe`, shared across clients.
public struct ScheduledTasksModel: Sendable, Equatable {
    public private(set) var tasksByID: [String: VPScheduledTask] = [:]
    public private(set) var hasSnapshot = false

    public init() {}

    public mutating func apply(_ update: VPScheduleUpdate) {
        switch update.kind {
        case let .snapshot(snapshot):
            tasksByID = Dictionary(snapshot.tasks.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            hasSnapshot = true
        case let .delta(delta):
            for task in delta.tasks {
                tasksByID[task.id] = task
            }
            for id in delta.removedTaskIds {
                tasksByID.removeValue(forKey: id)
            }
        case nil:
            break
        }
    }

    public mutating func reset() {
        tasksByID.removeAll()
        hasSnapshot = false
    }

    /// Active tasks ordered by soonest `nextRunAtMs` first.
    public var activeTasks: [VPScheduledTask] {
        tasksByID.values
            .filter { $0.status == .active }
            .sorted {
                let lhsNext = $0.nextRunAtMs > 0 ? $0.nextRunAtMs : Int64.max
                let rhsNext = $1.nextRunAtMs > 0 ? $1.nextRunAtMs : Int64.max
                if lhsNext != rhsNext { return lhsNext < rhsNext }
                return ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id)
            }
    }

    /// Paused tasks ordered by most recently updated first.
    public var pausedTasks: [VPScheduledTask] {
        tasksByID.values
            .filter { $0.status == .paused }
            .sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    /// Completed tasks ordered by most recent run/update first.
    public var completedTasks: [VPScheduledTask] {
        tasksByID.values
            .filter { $0.status == .completed }
            .sorted {
                let lhsTime = $0.lastRunAtMs > 0 ? $0.lastRunAtMs : $0.updatedAtMs
                let rhsTime = $1.lastRunAtMs > 0 ? $1.lastRunAtMs : $1.updatedAtMs
                if lhsTime != rhsTime { return lhsTime > rhsTime }
                return $0.id > $1.id
            }
    }

    public var allTasks: [VPScheduledTask] {
        activeTasks + pausedTasks + completedTasks
    }

    public var activeCount: Int {
        tasksByID.values.reduce(0) { $0 + ($1.status == .active ? 1 : 0) }
    }

    public var activeRunningCount: Int {
        tasksByID.values.reduce(0) { $0 + ($1.lastRunOutcome == .running ? 1 : 0) }
    }

    public func tasks(forThread threadID: String) -> [VPScheduledTask] {
        guard !threadID.isEmpty else { return [] }
        return allTasks.filter { $0.threadID == threadID }
    }
}

/// Live client store managing the `schedule.subscribe` stream on a `VPClient`.
@MainActor @Observable
public final class ScheduledTasksStore {
    public private(set) var model = ScheduledTasksModel()
    public private(set) var revision = 0

    /// Invoked when a live delta transitions a scheduled run from `.running` to `.succeeded` or `.failed`.
    @ObservationIgnored public var onRunFinished: ((VPScheduledTask) -> Void)?
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?

    public init() {}

    public var tasksByID: [String: VPScheduledTask] { model.tasksByID }
    public var activeTasks: [VPScheduledTask] { model.activeTasks }
    public var pausedTasks: [VPScheduledTask] { model.pausedTasks }
    public var completedTasks: [VPScheduledTask] { model.completedTasks }
    public var allTasks: [VPScheduledTask] { model.allTasks }
    public var activeCount: Int { model.activeCount }
    public var activeRunningCount: Int { model.activeRunningCount }

    public func tasks(forThread threadID: String) -> [VPScheduledTask] {
        model.tasks(forThread: threadID)
    }

    public func attach(_ client: VPClient) {
        subscriptionTask?.cancel()
        subscriptionTask = Task { [weak self] in
            let stream = client.subscribe(.scheduleSubscribe)
            do {
                for try await item in stream.items {
                    guard !Task.isCancelled, let self else { break }
                    let update = try VPScheduleUpdate(serializedBytes: item.payload)
                    let previous = self.model.tasksByID
                    let hadSnapshot = self.model.hasSnapshot
                    self.model.apply(update)
                    self.revision &+= 1
                    if hadSnapshot, case let .delta(delta) = update.kind {
                        for updated in delta.tasks {
                            if let old = previous[updated.id],
                               old.lastRunOutcome == .running,
                               (updated.lastRunOutcome == .succeeded || updated.lastRunOutcome == .failed) {
                                self.onRunFinished?(updated)
                            }
                        }
                    }
                }
            } catch {}
        }
    }

    public func detach() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        model.reset()
        revision &+= 1
    }

    /// Optimistically applies a task mutation response ahead of the subscription delta.
    public func apply(_ task: VPScheduledTask) {
        model.apply(.with { $0.delta = .with { $0.tasks = [task] } })
        revision &+= 1
    }

    public func applyDeleted(id: String) {
        model.apply(.with { $0.delta = .with { $0.removedTaskIds = [id] } })
        revision &+= 1
    }
}

/// Extracts inline scheduled-task snapshots from `veil_schedule_create` / `veil_schedule_update`
/// tool call payloads in a conversation timeline so inline cards render even if later deleted.
public enum ScheduledTaskPayloadParser {
    public struct InlineCardEntry: Identifiable, Equatable, Sendable {
        public let itemID: String
        public let snapshot: VPScheduledTask
        public var id: String { "\(itemID):\(snapshot.id)" }

        public init(itemID: String, snapshot: VPScheduledTask) {
            self.itemID = itemID
            self.snapshot = snapshot
        }
    }

    public static func extractEntries(from items: [VPItem]) -> [InlineCardEntry] {
        var entries: [InlineCardEntry] = []
        var seenTaskIDs: Set<String> = []
        for item in items where item.kind == .toolCall && item.status == .completed {
            let toolName = canonicalScheduleTool(server: item.toolCall.server, tool: item.toolCall.tool)
            guard toolName == "veil_schedule_create" || toolName == "veil_schedule_update" else { continue }
            guard let snapshot = parseTaskSnapshot(from: item.toolCall.resultSummary) else { continue }
            if seenTaskIDs.insert(snapshot.id).inserted {
                entries.append(InlineCardEntry(itemID: item.id, snapshot: snapshot))
            } else if let idx = entries.firstIndex(where: { $0.snapshot.id == snapshot.id }) {
                entries[idx] = InlineCardEntry(itemID: item.id, snapshot: snapshot)
            }
        }
        return entries
    }

    public static func canonicalScheduleTool(server: String, tool: String) -> String? {
        let trimmed = tool.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let srv = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if (srv == "veil" || srv.isEmpty) && trimmed.hasPrefix("veil_schedule_") {
            return trimmed
        }
        for prefix in ["mcp__veil__", "veil.", "veil:", "veil/", "veil__"] where trimmed.hasPrefix(prefix) {
            let stripped = String(trimmed.dropFirst(prefix.count))
            if stripped.hasPrefix("veil_schedule_") { return stripped }
        }
        return nil
    }

    public static func parseTaskSnapshot(from rawResult: String) -> VPScheduledTask? {
        let trimmed = rawResult.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        guard let taskObj = locateTaskDict(in: root) else { return nil }
        guard let id = taskObj["id"] as? String, !id.isEmpty,
              let name = taskObj["name"] as? String else { return nil }

        let instructions = (taskObj["instructions"] as? String) ?? ""
        let statusStr = ((taskObj["status"] as? String) ?? "active").lowercased()
        let status: VPScheduledTaskStatus = switch statusStr {
        case "paused": .paused
        case "completed": .completed
        default: .active
        }
        let freqStr = ((taskObj["frequency"] as? String) ?? "daily").lowercased()
        let freq: VPScheduleFrequency = switch freqStr {
        case "once": .once
        case "weekly": .weekly
        case "monthly": .monthly
        case "annually", "yearly": .annually
        case "custom": .custom
        default: .daily
        }
        let unitStr = ((taskObj["unit"] as? String) ?? "").lowercased()
        let unit: VPScheduleUnit = switch unitStr {
        case "day": .day
        case "week": .week
        case "month": .month
        case "year": .year
        default: .unspecified
        }
        let weekdays = ((taskObj["weekdays"] as? [Any]) ?? []).compactMap { val -> UInt32? in
            if let n = val as? Int, (1...7).contains(n) { return UInt32(n) }
            if let n = val as? NSNumber, (1...7).contains(n.intValue) { return UInt32(n.intValue) }
            return nil
        }

        let rule = VPScheduleRule.with {
            $0.frequency = freq
            $0.interval = UInt32(max(1, (taskObj["interval"] as? Int) ?? 1))
            $0.unit = unit
            $0.hour = UInt32(max(0, min(23, (taskObj["hour"] as? Int) ?? 9)))
            $0.minute = UInt32(max(0, min(59, (taskObj["minute"] as? Int) ?? 0)))
            $0.weekdays = weekdays
            $0.monthDay = UInt32(max(0, min(31, (taskObj["month_day"] as? Int) ?? 0)))
            $0.month = UInt32(max(0, min(12, (taskObj["month"] as? Int) ?? 0)))
            $0.startAtMs = int64Value(taskObj["start_at_ms"])
            $0.endAtMs = int64Value(taskObj["end_at_ms"])
            $0.maxOccurrences = UInt32(max(0, (taskObj["max_occurrences"] as? Int) ?? 0))
            $0.timezone = (taskObj["timezone"] as? String) ?? ""
            $0.rrule = (taskObj["rrule"] as? String) ?? ""
        }

        return VPScheduledTask.with {
            $0.id = id
            $0.name = name
            $0.instructions = instructions
            $0.status = status
            $0.rule = rule
            $0.threadID = (taskObj["thread_id"] as? String) ?? ""
            $0.projectID = (taskObj["project_id"] as? String) ?? ""
            $0.nextRunAtMs = int64Value(taskObj["next_run_at_ms"])
            $0.lastRunAtMs = int64Value(taskObj["last_run_at_ms"])
            $0.runCount = UInt32(max(0, (taskObj["run_count"] as? Int) ?? 0))
        }
    }

    private static func int64Value(_ raw: Any?) -> Int64 {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let n = raw as? NSNumber { return n.int64Value }
        return 0
    }

    private static func locateTaskDict(in value: Any, depth: Int = 0) -> [String: Any]? {
        guard depth <= 3 else { return nil }
        if let dict = value as? [String: Any] {
            if (dict["ok"] as? Bool) != false, let task = dict["task"] as? [String: Any] {
                return task
            }
            if let structured = dict["structuredContent"], let found = locateTaskDict(in: structured, depth: depth + 1) {
                return found
            }
            if let content = dict["content"], let found = locateTaskDict(in: content, depth: depth + 1) {
                return found
            }
        } else if let arr = value as? [Any] {
            for elem in arr {
                if let dict = elem as? [String: Any], let text = dict["text"] as? String,
                   let data = text.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data),
                   let found = locateTaskDict(in: parsed, depth: depth + 1) {
                    return found
                }
                if let found = locateTaskDict(in: elem, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }
}
