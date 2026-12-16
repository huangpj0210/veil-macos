import Foundation
import SwiftProtobuf
import VeilEngine
import VeilProtocol

typealias StreamSender = @Sendable (UInt64, any Message) throws -> Void

/// Snapshot first, then deltas built from committed changes (§11.2). Every
/// subscriber sees every commit in global `seq` order, so a non-contiguous
/// seq means it fell behind; it then catches up from the store, or takes a
/// fresh snapshot when the gap is too large.
protocol SnapshotSubscription: Sendable {
    var host: HostContext { get }
    var send: StreamSender { get }
    func snapshot() async throws -> (seq: UInt64, message: any Message)
    func isRelevant(_ payload: EventPayload) -> Bool
    func delta(_ events: [StoredEvent]) async throws -> (any Message)?
    func catchUp(after cursor: UInt64) throws -> EngineStore.EventPage?
}

extension SnapshotSubscription {
    func run(resume: UInt64, acknowledgeIdle: Bool = false, onReady: (@Sendable () -> Void)? = nil) async throws {
        let (busID, stream) = host.processor.bus.subscribeForCatchUp()
        defer { host.processor.bus.unsubscribe(busID) }

        var cursor: UInt64
        if resume > 0, let page = try catchUp(after: resume) {
            let relevant = page.events.filter { isRelevant($0.payload) }
            // A resumed shell releases the connection gate even if no event changed.
            if acknowledgeIdle || !relevant.isEmpty, let message = try await delta(relevant) {
                cursor = try await sendDeltaOrSnapshot(head: page.head, message: message)
            } else {
                cursor = page.head
            }
        } else {
            cursor = try await sendSnapshot()
        }
        onReady?()

        for await notification in stream {
            try Task.checkCancellation()
            var events = notification.events.filter { $0.seq > cursor }
            guard let first = events.first else { continue }
            var head = notification.lastSeq
            if first.seq != cursor + 1 {
                guard let page = try catchUp(after: cursor) else {
                    cursor = try await sendSnapshot()
                    continue
                }
                events = page.events
                head = max(head, page.head)
            }
            let relevant = events.filter { isRelevant($0.payload) }
            if !relevant.isEmpty, let message = try await delta(relevant) {
                cursor = try await sendDeltaOrSnapshot(head: head, message: message)
            } else {
                cursor = head
            }
        }
    }

    private func sendDeltaOrSnapshot(head: UInt64, message: any Message) async throws -> UInt64 {
        guard try Self.fitsFrameBudget(message) else {
            return try await sendSnapshot()
        }
        do {
            try send(head, message)
            return head
        } catch let error as DomainError where error.code == VPErrorCode.protocolFrameTooLarge {
            return try await sendSnapshot()
        }
    }

    static func fitsFrameBudget(_ message: any Message, limit: Int = ThreadSubscription.maxFrameWireBytes) throws -> Bool {
        if let threadUpdate = message as? VPThreadUpdate, case let .delta(delta)? = threadUpdate.kind {
            var remaining = limit
            for append in delta.appends {
                remaining -= append.text.utf8.count
                if remaining < 0 { return false }
            }
            for item in delta.items {
                remaining -= item.text.utf8.count
                if remaining < 0 { return false }
            }
        }
        let payload = try message.serializedData()
        guard payload.count <= limit else { return false }
        let frame = VPFrame.with {
            $0.streamItem = .with {
                $0.sid = UInt64.max
                $0.seq = UInt64.max
                $0.payload = payload
            }
        }
        return 4 + (try frame.serializedData().count) <= limit
    }

    private func sendSnapshot() async throws -> UInt64 {
        let (seq, message) = try await snapshot()
        try send(seq, message)
        return seq
    }
}

struct ShellSubscription: SnapshotSubscription {
    let host: HostContext
    let send: StreamSender

    func snapshot() async throws -> (seq: UInt64, message: any Message) {
        let snapshot = try host.store.shellSnapshot()
        let instances = await host.instanceMap()
        let counts = await host.processor.read { $0.counts }
        let threadsByID = await host.processor.read { $0.threads }
        let subtaskCounts = (try? host.store.subtaskCounts(for: snapshot.tasks.map(\.id))) ?? [:]
        let message = VPShellUpdate.with {
            $0.snapshot = .with {
                $0.projects = snapshot.projects.map(VPMap.project)
                $0.threads = snapshot.threads.map { VPMap.thread($0, instances: instances) }
                $0.providers = snapshot.instances.map(VPMap.instance)
                $0.counts = Self.counts(counts)
                $0.setup = .with { $0.hasProject_p = !snapshot.projects.isEmpty }
                $0.tasks = snapshot.tasks.map { task in
                    VPMap.taskSummary(task, thread: task.threadID.flatMap { threadsByID[$0] },
                                      subtasks: subtaskCounts[task.id] ?? .init())
                }
            }
        }
        return (snapshot.seq, message)
    }

    func isRelevant(_ payload: EventPayload) -> Bool {
        switch payload {
        case .project, .projectDeleted, .instance, .instanceDeleted, .thread, .task: true
        default: false
        }
    }

    func delta(_ events: [StoredEvent]) async throws -> (any Message)? {
        var delta = VPShellDelta()
        var threads: [ThreadID: ThreadRecord] = [:]
        var order: [ThreadID] = []
        var tasks: [TaskID: TaskRecord] = [:]
        var taskOrder: [TaskID] = []
        var projects: [ProjectID: ProjectRecord] = [:]
        var projectOrder: [ProjectID] = []
        var deletedProjects: [ProjectID] = []
        var projectsChanged = false
        var providers: [InstanceID: InstanceRecord] = [:]
        var providerOrder: [InstanceID] = []
        var deletedProviders: [InstanceID] = []
        for event in events {
            switch event.payload {
            case let .project(record):
                if projects.updateValue(record, forKey: record.id) == nil { projectOrder.append(record.id) }
                deletedProjects.removeAll { $0 == record.id }
                projectsChanged = true
            case let .projectDeleted(id):
                projects[id] = nil
                if !deletedProjects.contains(id) { deletedProjects.append(id) }
                projectsChanged = true
            case let .instance(record):
                if providers.updateValue(record, forKey: record.id) == nil { providerOrder.append(record.id) }
            case let .instanceDeleted(id):
                providers[id] = nil
                if !deletedProviders.contains(id) { deletedProviders.append(id) }
            case let .thread(record):
                if threads.updateValue(record, forKey: record.id) == nil { order.append(record.id) }
            case let .task(record):
                if tasks.updateValue(record, forKey: record.id) == nil { taskOrder.append(record.id) }
            default:
                break
            }
        }
        for id in projectOrder {
            if let record = projects[id] { delta.projects.append(VPMap.project(record)) }
        }
        delta.removedProjectIds = deletedProjects.map(\.rawValue)
        for id in providerOrder {
            if let record = providers[id] { delta.providers.append(VPMap.instance(record)) }
        }
        delta.removedProviderIds = deletedProviders.map(\.rawValue)
        if !threads.isEmpty {
            let instances = await host.instanceMap()
            for id in order {
                let record = threads[id]!
                if EngineStore.activeGroups.contains(record.group) {
                    delta.threads.append(VPMap.thread(record, instances: instances))
                } else {
                    delta.inactiveThreadIds.append(id.rawValue)
                }
            }
            delta.counts = Self.counts(await host.processor.read { $0.counts })
        }
        if !tasks.isEmpty {
            let allThreads = await host.processor.read { $0.threads }
            let subtaskCounts = (try? host.store.subtaskCounts(for: taskOrder)) ?? [:]
            for id in taskOrder {
                let record = tasks[id]!
                if record.isActiveInShell {
                    let row = record.threadID.flatMap { threads[$0] ?? allThreads[$0] }
                    delta.tasks.append(VPMap.taskSummary(record, thread: row, subtasks: subtaskCounts[id] ?? .init()))
                } else {
                    delta.inactiveTaskIds.append(id.rawValue)
                }
            }
        }
        if projectsChanged {
            let hasProject = await host.processor.read { !$0.projects.isEmpty }
            delta.setup = .with { $0.hasProject_p = hasProject }
        }
        return VPShellUpdate.with { $0.delta = delta }
    }

    func catchUp(after cursor: UInt64) throws -> EngineStore.EventPage? {
        try host.store.events(after: cursor, limit: 5000, maxPayloadBytes: ThreadSubscription.maxFrameWireBytes)
    }

    static func counts(_ counts: AttentionCounts) -> VPCounts {
        .with {
            $0.needsYou = UInt32(counts.needsYou)
            $0.running = UInt32(counts.running)
        }
    }
}

struct ThreadSubscription: SnapshotSubscription {
    static let maxSnapshotTextBytes = 32 * 1024
    static let maxSnapshotWireBytes = 100_000
    static let maxFrameWireBytes = 7 * 1024 * 1024

    let host: HostContext
    let threadID: ThreadID
    let window: Int
    let send: StreamSender

    func snapshot() async throws -> (seq: UInt64, message: any Message) {
        let instances = await host.instanceMap()
        guard let snapshot = try host.store.threadSnapshot(threadID, window: window, maxTextBytes: Self.maxSnapshotTextBytes) else {
            throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
        }

        let mappedThread = VPMap.thread(snapshot.thread, instances: instances)
        let mappedTurns = snapshot.turns.map { VPMap.turn($0, instances: instances) }
        // Budget probes share the mapped metadata. Only a shorter preview
        // needs its own copy of the protobuf item.
        let mappedItems = snapshot.items.map { VPMap.item($0.item, text: $0.text, truncated: $0.truncated) }
        let mappedRequests = snapshot.requests.map(VPMap.request)
        let recentDecisions = snapshot.recentDecisions.compactMap(VPMap.receipt)
        let mappedBrowserSpace = await currentBrowserSpace()
        var baseProtectedTurnIDs: Set<String> = []
        if let active = snapshot.thread.activeTurnID { baseProtectedTurnIDs.insert(active.rawValue) }
        if let last = snapshot.thread.lastTurnID { baseProtectedTurnIDs.insert(last.rawValue) }
        for id in snapshot.thread.queuedTurnIDs { baseProtectedTurnIDs.insert(id.rawValue) }

        func buildCandidate(startIndex: Int, completedTextLimit: Int, maxEarlierSubagents: Int,
                            previewLive: Bool = false) -> VPThreadUpdate {
            let clampedStart = min(max(0, startIndex), snapshot.items.count)
            let droppedEntries = snapshot.items[..<clampedStart]

            let items = mappedItems[clampedStart...].map { item -> VPItem in
                guard previewLive || item.status != .inProgress, item.text.utf8.count > completedTextLimit else { return item }
                var preview = item
                preview.text = EngineStore.truncateUTF8(item.text, maxBytes: completedTextLimit)
                preview.textTruncated = true
                return preview
            }

            let earlierSubagents: [VPItem]
            if maxEarlierSubagents <= 0 {
                earlierSubagents = []
            } else if clampedStart == 0 {
                earlierSubagents = Array(snapshot.earlierTools.prefix(maxEarlierSubagents).map { VPMap.item($0) }.filter { $0.toolCall.hasSubagent })
            } else {
                let droppedChildren = droppedEntries.compactMap { entry -> ItemRecord? in
                    entry.item.toolCall?.subagent != nil ? entry.item : nil
                }
                var combined = droppedChildren + snapshot.earlierTools
                combined.sort { lhs, rhs in
                    let lhsActive = lhs.threadID == threadID && lhs.status == .inProgress
                    let rhsActive = rhs.threadID == threadID && rhs.status == .inProgress
                    if lhsActive != rhsActive { return lhsActive }
                    if lhs.ordinal != rhs.ordinal { return lhs.ordinal > rhs.ordinal }
                    return lhs.id.rawValue > rhs.id.rawValue
                }
                var seenIDs: Set<ItemID> = []
                var selected: [VPItem] = []
                for record in combined where seenIDs.insert(record.id).inserted {
                    let mapped = VPMap.item(record)
                    if mapped.toolCall.hasSubagent {
                        selected.append(mapped)
                        if selected.count >= maxEarlierSubagents { break }
                    }
                }
                earlierSubagents = selected
            }

            let turns: [VPTurn]
            if clampedStart == 0 && maxEarlierSubagents >= 256 {
                turns = mappedTurns
            } else {
                var neededTurnIDs = baseProtectedTurnIDs
                for item in items where !item.turnID.isEmpty { neededTurnIDs.insert(item.turnID) }
                for item in earlierSubagents where !item.turnID.isEmpty { neededTurnIDs.insert(item.turnID) }
                turns = mappedTurns.filter { neededTurnIDs.contains($0.id) }
            }

            return VPThreadUpdate.with {
                $0.snapshot = .with {
                    $0.thread = mappedThread
                    $0.turns = turns
                    $0.items = items
                    $0.earlierSubagents = earlierSubagents
                    $0.requests = mappedRequests
                    $0.recentDecisions = recentDecisions
                    $0.hasMoreBefore_p = snapshot.hasMoreBefore || clampedStart > 0
                    if let mappedBrowserSpace { $0.browserSpace = mappedBrowserSpace }
                }
            }
        }

        let full = buildCandidate(startIndex: 0, completedTextLimit: Self.maxSnapshotTextBytes, maxEarlierSubagents: 256)
        if try Self.fitsWireBudget(full) {
            return (snapshot.seq, full)
        }

        if snapshot.items.isEmpty {
            for subagentCap in [64, 16, 0] {
                let candidate = buildCandidate(startIndex: 0, completedTextLimit: 512, maxEarlierSubagents: subagentCap)
                if try Self.fitsWireBudget(candidate) || subagentCap == 0 {
                    return (snapshot.seq, candidate)
                }
            }
            return (snapshot.seq, full)
        }

        let tailStart = max(0, snapshot.items.count - min(snapshot.items.count, 12))
        var chosenSubagentCap = 0
        for subagentCap in [256, 64, 16, 0] {
            let probe = buildCandidate(startIndex: snapshot.items.count - 1, completedTextLimit: 512, maxEarlierSubagents: subagentCap)
            if try Self.fitsWireBudget(probe) || subagentCap == 0 {
                chosenSubagentCap = subagentCap
                break
            }
        }

        var chosenTextLimit = 512
        for textLimit in [16 * 1024, 8 * 1024, 4 * 1024, 2 * 1024, 512] {
            let probe = buildCandidate(startIndex: tailStart, completedTextLimit: textLimit, maxEarlierSubagents: chosenSubagentCap)
            if try Self.fitsWireBudget(probe) {
                chosenTextLimit = textLimit
                break
            }
        }

        var low = 0
        var high = snapshot.items.count - 1
        var bestMessage: VPThreadUpdate?
        while low <= high {
            let mid = low + (high - low) / 2
            let candidate = buildCandidate(startIndex: mid, completedTextLimit: chosenTextLimit, maxEarlierSubagents: chosenSubagentCap)
            if try Self.fitsWireBudget(candidate) {
                bestMessage = candidate
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        if let bestMessage {
            return (snapshot.seq, bestMessage)
        }

        let singleTail = buildCandidate(startIndex: snapshot.items.count - 1, completedTextLimit: 512, maxEarlierSubagents: 0)
        if try Self.fitsWireBudget(singleTail, limit: Self.maxFrameWireBytes) {
            return (snapshot.seq, singleTail)
        }
        // Preserve a paging anchor even when the live body alone exceeds the frame.
        if mappedItems.last?.status == .inProgress {
            let preview = buildCandidate(startIndex: mappedItems.count - 1, completedTextLimit: Self.maxSnapshotTextBytes,
                                         maxEarlierSubagents: 0, previewLive: true)
            if try Self.fitsWireBudget(preview, limit: Self.maxFrameWireBytes) {
                return (snapshot.seq, preview)
            }
        }
        let minimal = buildCandidate(startIndex: snapshot.items.count, completedTextLimit: 0, maxEarlierSubagents: 0)
        return (snapshot.seq, minimal)
    }

    private static func fitsWireBudget(_ message: VPThreadUpdate, limit: Int = maxSnapshotWireBytes) throws -> Bool {
        // Text alone can be many MiB on reconnect. Reject obvious misses
        // without allocating a payload and a second copy inside a frame.
        var remaining = limit
        for item in message.snapshot.items {
            remaining -= item.text.utf8.count
            if remaining < 0 { return false }
        }
        return try wireBytes(of: message) <= limit
    }

    static func wireBytes(of message: VPThreadUpdate) throws -> Int {
        let payload = try message.serializedData()
        let frame = VPFrame.with {
            $0.streamItem = .with {
                $0.sid = UInt64.max
                $0.seq = UInt64.max
                $0.payload = payload
            }
        }
        return 4 + (try frame.serializedData().count)
    }

    func isRelevant(_ payload: EventPayload) -> Bool { payload.threadIDs.contains(threadID) }

    func delta(_ events: [StoredEvent]) async throws -> (any Message)? {
        var delta = VPThreadDelta()
        let instances = await host.instanceMap()
        var thread: ThreadRecord?
        var browserChanged = false
        for event in events {
            switch event.payload {
            case let .thread(record) where record.id == threadID: thread = record
            case let .turn(record): delta.turns.append(VPMap.turn(record, instances: instances))
            case let .item(record): delta.items.append(VPMap.item(record, text: nil))
            case let .text(op):
                delta.appends.append(.with {
                    $0.itemID = op.itemID.rawValue
                    $0.text = op.text
                    $0.replace = op.replace
                })
            case let .request(record): delta.requests.append(VPMap.request(record))
            case .browserSpace, .browserPage: browserChanged = true
            default: break
            }
        }
        if let thread { delta.thread = VPMap.thread(thread, instances: instances) }
        if browserChanged, let space = await currentBrowserSpace() {
            delta.browserSpace = space
        }
        return VPThreadUpdate.with { $0.delta = delta }
    }

    func runThread(resume: UInt64) async throws {
        guard let browser = host.browser else {
            try await run(resume: resume)
            return
        }
        let presentStream = browser.watchPresent(thread: threadID)
        let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.run(resume: resume, onReady: {
                    readyContinuation.yield()
                    readyContinuation.finish()
                })
            }
            group.addTask {
                for await _ in readyStream { break }
                try Task.checkCancellation()
                if resume > 0, let space = await self.currentBrowserSpace(), space.presentSeq > 0 {
                    try self.send(0, VPThreadUpdate.with { $0.delta = .with { $0.browserSpace = space } })
                }
                for await _ in presentStream {
                    try Task.checkCancellation()
                    if let space = await self.currentBrowserSpace() {
                        try self.send(0, VPThreadUpdate.with { $0.delta = .with { $0.browserSpace = space } })
                    }
                }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }

    private func currentBrowserSpace() async -> VPBrowserSpace? {
        let (space, pages) = await host.processor.read { state -> (BrowserSpaceRecord?, [BrowserPageRecord]) in
            let space = state.browserSpaces[threadID]
            let pages = state.browserPages.values.filter { $0.threadID == threadID && $0.status == .open }
            return (space, Array(pages))
        }
        let present = host.browser?.presentState(for: threadID)
        guard space != nil || !pages.isEmpty || (present?.seq ?? 0) > 0 else { return nil }
        let record = space ?? BrowserSpaceRecord(threadID: threadID, now: Date())
        return BrowserMap.space(record, pages: pages, live: host.browser)
    }

    func catchUp(after cursor: UInt64) throws -> EngineStore.EventPage? {
        try host.store.events(after: cursor, thread: threadID, limit: 5000, maxPayloadBytes: ThreadSubscription.maxFrameWireBytes)
    }
}
