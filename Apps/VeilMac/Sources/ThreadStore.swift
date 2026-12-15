import AppKit
import Foundation
import Observation
import UserNotifications
import SwiftProtobuf
import VeilClientRuntime
import VeilProtocol
import VeilTransport
import VeilUI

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
    private(set) var recentDecisions: [VPDecisionReceipt] = []
    private(set) var browserSpace: VPBrowserSpace?
    private(set) var hostStartedAtMs: Int64 = 0
    private(set) var nativeSubagents: [VPItem] = []
    private(set) var hasQueuedTurns = false
    private(set) var queuedTurns: [QueuedTurnEntry] = []
    private(set) var hasMoreBefore = false
    private(set) var searchablePreviews: [String] = []
    private(set) var timeline = TimelinePresentation()
    private(set) var snapshotGeneration: UInt64 = 0
    @ObservationIgnored private var earlierTask: Task<Bool, Never>?
    @ObservationIgnored var onError: ((VPVeilError) -> Void)?
    private(set) var timelineRevision: UInt64 = 0
    private(set) var failed: VPVeilError?
    @ObservationIgnored var onChange: ((ThreadModel) -> Void)?
    @ObservationIgnored var onDeactivate: ((String) -> Void)?
    @ObservationIgnored private var snapshotHostStart: Int64?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var client: VPClient?
    @ObservationIgnored private var loadingItemBodies: [String: Task<Void, Never>] = [:]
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

    private func publishMetadata(for update: VPThreadUpdate? = nil, prepending older: [VPItem]? = nil) {
        if case let .delta(delta) = update?.kind {
            if delta.hasThread, thread != model.thread { thread = model.thread }
            if delta.hasBrowserSpace, browserSpace != model.browserSpace { browserSpace = model.browserSpace }
            if !delta.turns.isEmpty || delta.items.contains(where: { $0.kind == .userMessage }) {
                let activeTurn = model.activeTurn
                if self.activeTurn != activeTurn { self.activeTurn = activeTurn }
                if !delta.turns.isEmpty, turns != model.turns { turns = model.turns }
                let hasQueuedTurns = model.hasQueuedTurns
                if self.hasQueuedTurns != hasQueuedTurns { self.hasQueuedTurns = hasQueuedTurns }
                let queuedTurns = model.queuedTurns
                if self.queuedTurns != queuedTurns { self.queuedTurns = queuedTurns }
            }
            for append in delta.appends where append.replace && !searchablePreviews.isEmpty {
                searchablePreviews.removeAll { $0 == append.itemID }
            }
            if !delta.requests.isEmpty {
                let openRequests = model.openRequests
                if self.openRequests != openRequests { self.openRequests = openRequests }
                if recentDecisions != model.recentDecisions { recentDecisions = model.recentDecisions }
                let resolvedQuestions = model.resolvedQuestions
                if self.resolvedQuestions != resolvedQuestions { self.resolvedQuestions = resolvedQuestions }
            }
            if delta.items.contains(where: { $0.kind == .toolCall }) {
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
        if recentDecisions != model.recentDecisions { recentDecisions = model.recentDecisions }
        if browserSpace != model.browserSpace { browserSpace = model.browserSpace }
        let resolvedQuestions = model.resolvedQuestions
        if self.resolvedQuestions != resolvedQuestions { self.resolvedQuestions = resolvedQuestions }
        let nativeSubagents = model.nativeSubagents
        if self.nativeSubagents != nativeSubagents { self.nativeSubagents = nativeSubagents }
        let hasQueuedTurns = model.hasQueuedTurns
        if self.hasQueuedTurns != hasQueuedTurns { self.hasQueuedTurns = hasQueuedTurns }
        let queuedTurns = model.queuedTurns
        if self.queuedTurns != queuedTurns { self.queuedTurns = queuedTurns }
        if hasMoreBefore != model.hasMoreBefore { hasMoreBefore = model.hasMoreBefore }
        TimelinePreviewIndex.update(&searchablePreviews, model: model, prepending: older)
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
            rebuildTimeline()
            timelineRevision &+= 1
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

    private func invalidateReads() {
        earlierTask?.cancel()
        earlierTask = nil
        for task in loadingItemBodies.values { task.cancel() }
        loadingItemBodies.removeAll()
    }

    private func readError(_ error: Error) {
        if let remote = error as? VPRemoteError { onError?(remote.error) }
        else { onError?(VPVeilError(code: VPErrorCode.connectionClosed)) }
    }

    func loadFullText(itemID: String) async {
        guard model.items[itemID]?.textTruncated == true else { return }
        if let read = loadingItemBodies[itemID] { return await read.value }
        guard let client else {
            onError?(VPVeilError(code: VPErrorCode.connectionHostUnreachable))
            return
        }
        let read = Task {
            defer { if !Task.isCancelled { loadingItemBodies[itemID] = nil } }
            do {
                let response: VPItemBodyResponse = try await client.call(.itemBody, VPItemBodyRequest.with { $0.itemID = itemID })
                guard !Task.isCancelled, let preview = model.items[itemID], preview.textTruncated else { return }
                if preview.kind == .userMessage,
                   response.text.utf8.count <= preview.text.utf8.count || !response.text.utf8.starts(with: preview.text.utf8) {
                    onError?(VPVeilError(code: VPErrorCode.protocolInvalidPayload, args: ["op": VPOperation.itemBody.rawValue]))
                    return
                }
                pendingStreamItemIDs.remove(itemID)
                model.setFullText(response.text, for: itemID)
                searchablePreviews.removeAll { $0 == itemID }
                if hasQueuedTurns { queuedTurns = model.queuedTurns }
                let delta = VPThreadDelta.with { $0.appends = [.with { $0.itemID = itemID }] }
                if let rows = timeline.patchRows(delta, items: model.items) {
                    notifyTimelineObservers(.patched(rows))
                } else {
                    rebuildTimeline()
                }
            } catch {
                if !Task.isCancelled { readError(error) }
            }
        }
        loadingItemBodies[itemID] = read
        await read.value
    }

    func ensureFullText(itemID: String) async -> String? {
        await loadFullText(itemID: itemID)
        return Task.isCancelled ? nil : model.completeText(for: itemID)
    }

    private func rebuildTimeline(prepending older: [VPItem]? = nil) {
        // A team chat hides what a member's catch-up leaves and what came before "start fresh" (MA-50/51).
        let chat = model.thread.flatMap { $0.chatKind == .unspecified ? nil : ChatTimelineRules(resetOrdinal: $0.resetOrdinal) }
        if let older, let combined = timeline.prepending(older, turns: model.turns, activeTurnID: activeTurn?.id, chat: chat) {
            timeline = combined
        } else {
            timeline = TimelinePresentation(model.timeline, turns: model.turns, activeTurnID: model.activeTurn?.id, reusing: timeline, chat: chat)
        }
        notifyTimelineObservers(.rebuilt(timeline))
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
            let forward = Task.detached(priority: .userInitiated) {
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
    @discardableResult
    func loadEarlier(limit: Int = 100, quietly: Bool = false) async -> Bool {
        if let earlierTask { return await earlierTask.value }
        guard hasMoreBefore, let client, let id = model.order.first, let first = model.items[id] else { return false }
        let read = Task {
            defer { if !Task.isCancelled { earlierTask = nil } }
            do {
                let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                    $0.threadID = threadID
                    $0.beforeOrdinal = first.ordinal
                    $0.limit = UInt32(clamping: limit)
                })
                guard !Task.isCancelled, model.order.first == id else { return false }
                flushPendingStreamUpdates()
                let older = model.prepend(page)
                publishMetadata(prepending: older)
                rebuildTimeline(prepending: older)
                return model.order.first != id
            } catch {
                if !Task.isCancelled && !quietly { readError(error) }
                return false
            }
        }
        earlierTask = read
        return await read.value
    }

    func attach(_ client: VPClient, hostStartedAtMs: Int64) {
        detach()
        self.client = client
        self.hostStartedAtMs = hostStartedAtMs
        task = Task { [threadID] in
            // A restarted host begins from a fresh snapshot without advancing the event cursor.
            let resume = failed == nil && snapshotHostStart == hostStartedAtMs ? model.cursor : 0
            let stream = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
                $0.threadID = threadID
                $0.window = UInt32(min(500, max(40, model.order.count)))
            }, resume: resume)
            do {
                for try await item in stream.items {
                    guard !Task.isCancelled else { break }
                    guard let update = try? VPThreadUpdate(serializedBytes: item.payload), update.kind != nil else {
                        throw VPClient.Failure.unexpectedFrame
                    }
                    if case let .delta(delta) = update.kind, model.isTextStream(delta) {
                        model.apply(update, seq: item.seq)
                        if !delta.appends.isEmpty {
                            scheduleStreamFlush(for: delta.appends)
                        }
                        if failed != nil { failed = nil }
                        continue
                    }

                    let drainedStreamIDs = pendingStreamItemIDs
                    cancelPendingStreamFlush()
                    if case .snapshot = update.kind {
                        invalidateReads()
                        snapshotGeneration &+= 1
                        snapshotHostStart = hostStartedAtMs
                    }
                    var layoutChanged = false
                    let changesRows: Bool
                    let notifiesAttention: Bool
                    if case let .delta(delta) = update.kind {
                        layoutChanged = delta.turns.contains { !TimelinePresentation.sameLayout(model.turns[$0.id], $0) }
                        changesRows = !drainedStreamIDs.isEmpty || layoutChanged || !delta.appends.isEmpty || delta.items.contains {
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
                        if case var .delta(delta) = update.kind, !layoutChanged {
                            delta.turns = []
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
                            rebuildTimeline()
                            timelineRevision &+= 1
                        }
                    }
                    if failed != nil { failed = nil }
                    if notifiesAttention {
                        onChange?(model)
                    }
                }
                if !Task.isCancelled { failed = SubscriptionFailure.describe(nil, operation: VPOperation.threadSubscribe.rawValue) }
            } catch {
                if !Task.isCancelled { failed = SubscriptionFailure.describe(error, operation: VPOperation.threadSubscribe.rawValue) }
            }
        }
    }

    func detach() {
        // The cursor already includes the last coalesced token.
        flushPendingStreamUpdates()
        invalidateReads()
        task?.cancel()
        task = nil
        client = nil
    }
}
