import AppKit
import UserNotifications
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MAC-03: actionable notifications for requests and results, following the
/// attention rules of requirements §5.1. Nothing pops up for a thread the user
/// is looking at, a request handled anywhere disappears everywhere, and
/// declining is always one step away. Text is localized here, on the client
/// (§15.2); actions go straight back over the local connection.
@MainActor
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    enum Category {
        static let gate = "com.veildawn.veil.pipeline"
        static let finalGate = "com.veildawn.veil.pipeline.final"
        static let approval = "com.veildawn.veil.approval"
        static let question = "com.veildawn.veil.question"
        /// High-risk or complex requests: shown in full in the app only.
        static let open = "com.veildawn.veil.open"
        static let result = "com.veildawn.veil.result"
    }

    enum Action {
        static let cancelRun = "cancel_run"
        static let approve = "approve"
        static let decline = "decline"
        static let declineWithNote = "decline_note"
        static let answer = "answer"
        static let open = "open"
    }

    static let resultsKey = "notifications.results"
    static let tasksKey = "notifications.tasks"
    nonisolated static let soundKey = "notifications.sound"
    static let dockBadgeKey = "notifications.dock_badge"

    nonisolated static var soundEnabled: Bool {
        UserDefaults.standard.object(forKey: soundKey) as? Bool ?? true
    }

    static var dockBadgeEnabled: Bool {
        UserDefaults.standard.object(forKey: dockBadgeKey) as? Bool ?? true
    }

    weak var host: HostStore?
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    private let started = Date()
    /// Requests already seen open, and the ones with a delivered notification, per thread.
    private var seen: Set<String> = []
    private var delivered: [String: Set<String>] = [:]
    private var notifiedDeliveryIDs: Set<String> = []
    private var pending: [(action: String, info: [String: String], text: String)] = []

    private var center: UNUserNotificationCenter { UNUserNotificationCenter.current() }

    override init() {
        super.init()
        center.delegate = self
        center.setNotificationCategories(Self.categories())
        refreshAuthorization()
    }

    func refreshAuthorization() {
        Task {
            let settings = await center.notificationSettings()
            authorization = settings.authorizationStatus
            host?.notificationsChanged()
        }
    }

    /// Asks the system for permission. Only called after the app has
    /// explained why (ONB-13).
    func requestAuthorization() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        refreshAuthorization()
    }

    private var canPost: Bool { authorization == .authorized || authorization == .provisional }

    // MARK: Inputs

    /// Sidebar changes: finished turns, the Dock badge, and which threads need
    /// a live subscription so their requests can be shown.
    func shellChanged(from old: ShellModel, to new: ShellModel, live: Bool) {
        refreshDockBadge(needsYou: new.counts.needsYou)
        guard let host else { return }
        for thread in new.threads.values where thread.pendingRequests > 0 { _ = host.threadStore(for: thread.id) }
        if !live {
            // Seed existing deliveries on cold-boot/reconnect snapshot so we never replay old alerts.
            for task in new.tasks.values where task.hasCurrentDelivery && !task.currentDelivery.id.isEmpty {
                notifiedDeliveryIDs.insert(task.currentDelivery.id)
            }
            return
        }
        guard UserDefaults.standard.object(forKey: Self.resultsKey) as? Bool ?? true else { return }
        for thread in AttentionRules.finishedTurns(from: old, to: new) where !host.isShowing(thread.id) && !host.wasStoppedRecently(thread.id) {
            postResult(thread)
        }
        // RT-10 / MAC-32: Task delivery and task failure result notifications.
        for alert in AttentionRules.taskAlerts(from: old, to: new, notifiedDeliveryIDs: &notifiedDeliveryIDs) {
            let tid = alert.task.threadID
            if !tid.isEmpty && (host.isShowing(tid) || host.wasStoppedRecently(tid)) { continue }
            postTaskAlert(alert)
        }
    }

    func refreshDockBadge(needsYou: UInt32) {
        NSApp.dockTile.badgeLabel = (Self.dockBadgeEnabled && needsYou > 0) ? String(needsYou) : nil
    }

    /// A thread's timeline changed: new requests are announced, settled ones withdrawn.
    func threadChanged(_ model: ThreadModel) {
        guard let thread = model.thread, let host else { return }
        let open = model.openRequests
        let openIDs = Set(open.map(\.id))
        let settled = (delivered[thread.id] ?? []).subtracting(openIDs)
        if !settled.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: settled.map(Self.identifier))
            delivered[thread.id]?.subtract(settled)
        }
        for request in open where seen.insert(request.id).inserted {
            // Only what arrives while the app runs; older requests are already on screen.
            guard Date(timeIntervalSince1970: TimeInterval(request.createdAtMs) / 1000) > started.addingTimeInterval(-5),
                  !host.isShowing(request.presentThreadID.isEmpty ? thread.id : request.presentThreadID) else { continue }
            post(request, in: thread)
        }
    }

    // MARK: Posting

    static func identifier(_ requestID: String) -> String { "request.\(requestID)" }

    /// A team chat is named by the member whose turn it is, and the group (MA-50).
    private func chatTitle(_ thread: VPThreadSummary, request: VPRuntimeRequest? = nil) -> String? {
        guard let host, TeamPlan.isChat(thread) else { return nil }
        let worker = request.flatMap { TeamPlan.requestingTaskMember($0, in: thread.id, threads: host.shell.threads) }
        guard let title = TeamPlan.chatTitle(thread, member: host.team.name(ofMember: worker ?? thread.memberID),
                                             group: host.team.chat(id: thread.id)?.title) else { return nil }
        return title.group.map { String(localized: "team.notify.group_title \(title.member) \($0)") } ?? title.member
    }

    private func post(_ request: VPRuntimeRequest, in thread: VPThreadSummary) {
        guard canPost else { return }
        // Either subscription can deliver a forwarded approval first.
        let chat = host?.shell.threads[request.presentThreadID].flatMap { TeamPlan.isChat($0) ? $0 : nil }
        let presenter = chat ?? thread
        let content = UNMutableNotificationContent()
        content.title = chatTitle(presenter, request: request) ?? VeilLabels.title(presenter)
        content.subtitle = VeilLabels.requestKind(request.kind)
        content.body = request.kind == .surfaceAccess ? String(localized: "notify.request.surface_access") : AttentionRules.summary(request)
        content.sound = Self.soundEnabled ? .default : nil
        content.threadIdentifier = presenter.id
        var info: [String: String] = ["thread": request.presentThreadID.isEmpty ? thread.id : request.presentThreadID, "request": request.id]
        switch AttentionRules.quickAction(for: request) {
        case .approve:
            content.categoryIdentifier = Category.approval
            let (accept, decline) = AttentionRules.decisions(for: request)
            info["accept"] = accept.optionID
            info["decline"] = decline.optionID
            info["declineKind"] = switch decline.kind {
            case .cancel: "cancel"
            case .declineForSession: "declineForSession"
            default: "decline"
            }
        case .reply:
            content.categoryIdentifier = Category.question
            info["question"] = request.questions.first?.id ?? ""
        case .open:
            content.categoryIdentifier = Category.open
        }
        if let explanation = VeilLabels.pipelineGate(request) {
            content.body = explanation
            if [.low, .medium].contains(request.risk),
               let accept = request.options.first(where: { $0.kind == .accept }),
               let cancel = request.options.first(where: { $0.kind == .cancel }) {
                let revise = request.options.first { $0.kind == .decline }
                content.categoryIdentifier = revise == nil ? Category.finalGate : Category.gate
                info["accept"] = accept.id
                info["decline"] = revise?.id
                info["cancel"] = cancel.id
            }
        }
        content.userInfo = info
        let id = Self.identifier(request.id)
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        delivered[thread.id, default: []].insert(request.id)
    }

    private func postResult(_ thread: VPThreadSummary) {
        guard canPost else { return }
        let content = UNMutableNotificationContent()
        content.title = chatTitle(thread) ?? VeilLabels.title(thread)
        switch thread.status {
        case .failed, .cannotRun:
            content.body = thread.hasStatusError ? ErrorText.describe(thread.statusError) : String(localized: "notify.failed")
        case .limited:
            content.body = String(localized: "notify.limited")
        default:
            content.body = thread.changeStats.files > 0
                ? String(localized: "notify.finished.changes \(Int(thread.changeStats.files))")
                : String(localized: "notify.finished")
        }
        content.sound = Self.soundEnabled ? .default : nil
        content.threadIdentifier = thread.id
        content.categoryIdentifier = Category.result
        content.userInfo = ["thread": thread.id]
        // One result per thread: a newer one replaces the last.
        center.add(UNNotificationRequest(identifier: "result.\(thread.id)", content: content, trigger: nil))
    }

    /// MAC-32: Task delivery and failure notifications titled "<Assignee> · <Task Title>".
    /// Clicking opens TaskDetailView directly.
    private func postTaskAlert(_ alert: AttentionRules.TaskAlert) {
        guard canPost, let host else { return }
        let task = alert.task
        let assignee = TaskStageStyle.assigneeName(for: task, host: host)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "notify.task.title \(assignee) \(task.title)")
        let identifier: String
        switch alert.kind {
        case let .delivered(deliveryID):
            if task.currentDelivery.changeStats.files > 0 {
                content.body = String(localized: "notify.task.delivered_changes \(Int(task.currentDelivery.changeStats.files))")
            } else {
                content.body = String(localized: "notify.task.delivered")
            }
            identifier = "taskDelivery.\(deliveryID)"
        case .failed:
            if task.hasStatusError {
                content.body = ErrorText.describe(task.statusError)
            } else if task.substate == .limited {
                content.body = String(localized: "notify.limited")
            } else {
                content.body = String(localized: "notify.failed")
            }
            identifier = "taskFailed.\(task.id)"
        }
        content.sound = Self.soundEnabled ? .default : nil
        content.threadIdentifier = task.threadID.isEmpty ? task.id : task.threadID
        content.categoryIdentifier = Category.result
        content.userInfo = ["task": task.id, "thread": task.threadID]
        center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    /// Posts a notification when a scheduled task finishes running in the background.
    func scheduledTaskFinished(_ task: VPScheduledTask) {
        guard canPost,
              UserDefaults.standard.object(forKey: Self.tasksKey) as? Bool ?? true,
              let host,
              !task.threadID.isEmpty,
              !host.isShowing(task.threadID) else {
            return
        }
        let content = UNMutableNotificationContent()
        content.title = task.name
        content.subtitle = String(localized: "notify.schedule.subtitle")
        if task.lastRunOutcome == .failed {
            content.body = task.hasLastError ? ErrorText.describe(task.lastError) : String(localized: "notify.schedule.failed")
        } else {
            content.body = String(localized: "notify.schedule.completed")
        }
        content.sound = Self.soundEnabled ? .default : nil
        content.threadIdentifier = task.threadID
        content.categoryIdentifier = Category.result
        content.userInfo = ["thread": task.threadID]
        // Use the same `result.<threadID>` slot so it cleanly replaces or merges with thread turn alerts.
        center.add(UNNotificationRequest(identifier: "result.\(task.threadID)", content: content, trigger: nil))
    }

    private static func categories() -> Set<UNNotificationCategory> {
        let approve = UNNotificationAction(identifier: Action.approve, title: String(localized: "notify.action.approve"), options: [])
        let decline = UNNotificationAction(identifier: Action.decline, title: String(localized: "notify.action.decline"), options: [.destructive])
        let note = UNTextInputNotificationAction(identifier: Action.declineWithNote, title: String(localized: "notify.action.decline_note"),
                                                 options: [.destructive], textInputButtonTitle: String(localized: "notify.action.send"),
                                                 textInputPlaceholder: String(localized: "notify.action.note_placeholder"))
        let answer = UNTextInputNotificationAction(identifier: Action.answer, title: String(localized: "notify.action.reply"), options: [],
                                                   textInputButtonTitle: String(localized: "notify.action.send"),
                                                   textInputPlaceholder: String(localized: "notify.action.answer_placeholder"))
        let revise = UNTextInputNotificationAction(identifier: Action.declineWithNote, title: String(localized: "pipeline.revise"),
                                                   options: [], textInputButtonTitle: String(localized: "notify.action.send"),
                                                   textInputPlaceholder: String(localized: "notify.action.note_placeholder"))
        let cancelRun = UNNotificationAction(identifier: Action.cancelRun, title: String(localized: "pipeline.stop"), options: [.destructive])
        let open = UNNotificationAction(identifier: Action.open, title: String(localized: "notify.action.open"), options: [.foreground])
        return [
            UNNotificationCategory(identifier: Category.gate, actions: [approve, revise, cancelRun], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.finalGate, actions: [approve, cancelRun], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.approval, actions: [approve, decline, note], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.question, actions: [answer, open], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.open, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.result, actions: [open], intentIdentifiers: []),
        ]
    }

    // MARK: Delegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        Self.soundEnabled ? [.banner, .list, .sound] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        var info: [String: String] = [:]
        for (key, value) in response.notification.request.content.userInfo {
            if let key = key as? String, let value = value as? String { info[key] = value }
        }
        let text = (response as? UNTextInputNotificationResponse)?.userText ?? ""
        await handle(action: action, info: info, text: text)
    }

    func hostConnected() {
        let queued = pending
        pending = []
        guard !queued.isEmpty else { return }
        Task {
            for item in queued {
                await handle(action: item.action, info: item.info, text: item.text)
            }
        }
    }

    private func handle(action: String, info: [String: String], text: String) async {
        if action == UNNotificationDismissActionIdentifier { return }
        guard let host else {
            pending.append((action, info, text))
            return
        }
        let thread = info["thread"] ?? ""
        let request = info["request"] ?? ""
        switch action {
        case Action.approve, Action.decline, Action.declineWithNote, Action.answer, Action.cancelRun:
            guard host.connection == .connected else {
                pending.append((action, info, text))
                return
            }
        default:
            break
        }
        switch action {
        case Action.cancelRun:
            guard let cancel = info["cancel"] else { return host.show(thread: thread) }
            await host.respond(request: request, fromNotification: true, decision: .with {
                $0.kind = .cancel
                $0.optionID = cancel
            })
        case Action.approve:
            await host.respond(request: request, fromNotification: true, decision: .with {
                $0.kind = .accept
                $0.optionID = info["accept"] ?? ""
            })
        case Action.decline, Action.declineWithNote:
            await host.respond(request: request, fromNotification: true, decision: .with {
                $0.kind = switch info["declineKind"] {
                case "cancel": .cancel
                case "declineForSession": .declineForSession
                default: .decline
                }
                $0.optionID = info["decline"] ?? ""
                $0.feedback = text
            })
        case Action.answer:
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else { return host.show(thread: thread) }
            await host.respond(request: request, fromNotification: true, decision: .with {
                $0.kind = .answer
                $0.answers = [.with {
                    $0.questionID = info["question"] ?? ""
                    $0.values = [answer]
                }]
            })
        case UNNotificationDismissActionIdentifier:
            break
        default:
            if let taskID = info["task"], !taskID.isEmpty {
                host.show(task: taskID)
            } else {
                host.show(thread: thread)
            }
        }
    }
}
