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
    func run(resume: UInt64) async throws {
        let (busID, stream) = host.processor.bus.subscribe()
        defer { host.processor.bus.unsubscribe(busID) }

        var cursor: UInt64
        if resume > 0, let page = try catchUp(after: resume) {
            let relevant = page.events.filter { isRelevant($0.payload) }
            if let last = page.events.last, !relevant.isEmpty, let message = try await delta(relevant) { try send(last.seq, message) }
            cursor = page.head
        } else {
            cursor = try await sendSnapshot()
        }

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
            if !relevant.isEmpty, let message = try await delta(relevant) { try send(head, message) }
            cursor = head
        }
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
        let message = VPShellUpdate.with {
            $0.snapshot = .with {
                $0.projects = snapshot.projects.map(VPMap.project)
                $0.threads = snapshot.threads.map { VPMap.thread($0, instances: instances) }
                $0.providers = snapshot.instances.map(VPMap.instance)
                $0.counts = Self.counts(counts)
                $0.setup = .with { $0.hasProject_p = !snapshot.projects.isEmpty }
            }
        }
        return (snapshot.seq, message)
    }

    func isRelevant(_ payload: EventPayload) -> Bool {
        switch payload {
        case .project, .projectDeleted, .instance, .instanceDeleted, .thread: true
        default: false
        }
    }

    func delta(_ events: [StoredEvent]) async throws -> (any Message)? {
        var delta = VPShellDelta()
        var threads: [ThreadID: ThreadRecord] = [:]
        var order: [ThreadID] = []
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
        if projectsChanged {
            let hasProject = await host.processor.read { !$0.projects.isEmpty }
            delta.setup = .with { $0.hasProject_p = hasProject }
        }
        return VPShellUpdate.with { $0.delta = delta }
    }

    func catchUp(after cursor: UInt64) throws -> EngineStore.EventPage? {
        try host.store.events(after: cursor, limit: 5000)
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
        let mappedRequests = snapshot.requests.map(VPMap.request)
        var baseProtectedTurnIDs: Set<String> = []
        if let active = snapshot.thread.activeTurnID { baseProtectedTurnIDs.insert(active.rawValue) }
        if let last = snapshot.thread.lastTurnID { baseProtectedTurnIDs.insert(last.rawValue) }
        for id in snapshot.thread.queuedTurnIDs { baseProtectedTurnIDs.insert(id.rawValue) }

        func buildCandidate(startIndex: Int, completedTextLimit: Int, maxEarlierSubagents: Int) -> VPThreadUpdate {
            let clampedStart = min(max(0, startIndex), snapshot.items.count)
            let keptEntries = snapshot.items[clampedStart...]
            let droppedEntries = snapshot.items[..<clampedStart]

            let items = keptEntries.map { entry -> VPItem in
                if entry.item.status == .inProgress {
                    return VPMap.item(entry.item, text: entry.text, truncated: false)
                }
                let clipped = Self.truncateUTF8(entry.text, maxBytes: completedTextLimit)
                let truncated = entry.truncated || clipped.utf8.count < entry.text.utf8.count
                return VPMap.item(entry.item, text: clipped, truncated: truncated)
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
                    $0.hasMoreBefore_p = snapshot.hasMoreBefore || clampedStart > 0
                }
            }
        }

        let full = buildCandidate(startIndex: 0, completedTextLimit: Self.maxSnapshotTextBytes, maxEarlierSubagents: 256)
        if try Self.wireBytes(of: full) <= Self.maxSnapshotWireBytes {
            return (snapshot.seq, full)
        }

        if snapshot.items.isEmpty {
            for subagentCap in [64, 16, 0] {
                let candidate = buildCandidate(startIndex: 0, completedTextLimit: 512, maxEarlierSubagents: subagentCap)
                if try Self.wireBytes(of: candidate) <= Self.maxSnapshotWireBytes || subagentCap == 0 {
                    return (snapshot.seq, candidate)
                }
            }
            return (snapshot.seq, full)
        }

        let tailStart = max(0, snapshot.items.count - min(snapshot.items.count, 12))
        var chosenSubagentCap = 0
        for subagentCap in [256, 64, 16, 0] {
            let probe = buildCandidate(startIndex: snapshot.items.count - 1, completedTextLimit: 512, maxEarlierSubagents: subagentCap)
            if try Self.wireBytes(of: probe) <= Self.maxSnapshotWireBytes || subagentCap == 0 {
                chosenSubagentCap = subagentCap
                break
            }
        }

        var chosenTextLimit = 512
        for textLimit in [16 * 1024, 8 * 1024, 4 * 1024, 2 * 1024, 512] {
            let probe = buildCandidate(startIndex: tailStart, completedTextLimit: textLimit, maxEarlierSubagents: chosenSubagentCap)
            if try Self.wireBytes(of: probe) <= Self.maxSnapshotWireBytes {
                chosenTextLimit = textLimit
                break
            }
        }

        var low = 0
        var high = snapshot.items.count - 1
        var bestIndex = snapshot.items.count - 1
        var bestMessage: VPThreadUpdate?
        while low <= high {
            let mid = low + (high - low) / 2
            let candidate = buildCandidate(startIndex: mid, completedTextLimit: chosenTextLimit, maxEarlierSubagents: chosenSubagentCap)
            if try Self.wireBytes(of: candidate) <= Self.maxSnapshotWireBytes {
                bestIndex = mid
                bestMessage = candidate
                high = mid - 1
            } else {
                low = mid + 1
            }
        }
        if let bestMessage, bestIndex >= 0 {
            return (snapshot.seq, bestMessage)
        }

        let singleTail = buildCandidate(startIndex: snapshot.items.count - 1, completedTextLimit: 512, maxEarlierSubagents: 0)
        if try Self.wireBytes(of: singleTail) <= Self.maxFrameWireBytes {
            return (snapshot.seq, singleTail)
        }
        let minimal = buildCandidate(startIndex: snapshot.items.count, completedTextLimit: 0, maxEarlierSubagents: 0)
        return (snapshot.seq, minimal)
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

    static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        var end = text.startIndex
        var bytes = 0
        for character in text {
            let count = String(character).utf8.count
            if bytes + count > maxBytes { break }
            bytes += count
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    func isRelevant(_ payload: EventPayload) -> Bool { payload.threadIDs.contains(threadID) }

    func delta(_ events: [StoredEvent]) async throws -> (any Message)? {
        var delta = VPThreadDelta()
        let instances = await host.instanceMap()
        var thread: ThreadRecord?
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
            default: break
            }
        }
        if let thread { delta.thread = VPMap.thread(thread, instances: instances) }
        return VPThreadUpdate.with { $0.delta = delta }
    }

    func catchUp(after cursor: UInt64) throws -> EngineStore.EventPage? {
        try host.store.events(after: cursor, thread: threadID, limit: 5000)
    }
}
