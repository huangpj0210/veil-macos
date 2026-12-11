import Foundation
import VeilEngine
import VeilProtocol

/// Bounded in-memory ring buffers for live command output (THR-02, §6.4).
/// Chunks stream directly to clients that expanded a command row and never
/// enter the SQLite event store.
actor CommandOutputHub {
    struct Key: Hashable, Sendable {
        let sessionID: SessionID
        let nativeItemID: String
    }

    private struct Watcher {
        let continuation: AsyncStream<VPItemOutputUpdate>.Continuation
        var pending = Data()
    }

    private struct Entry {
        var buffer = Data()
        var truncated = false
        var finished = false
        var watchers: [UUID: Watcher] = [:]
        var flushTask: Task<Void, Never>?
        var lastUpdated = Date()
    }

    let maxBytes: Int
    let maxEntries: Int
    let flushInterval: Duration
    private var entries: [Key: Entry] = [:]

    init(maxBytes: Int = 256 * 1024, maxEntries: Int = 64, flushInterval: Duration = .milliseconds(16)) {
        self.maxBytes = max(1, maxBytes)
        self.maxEntries = max(1, maxEntries)
        self.flushInterval = flushInterval
    }

    func append(sessionID: SessionID, nativeItemID: String, chunk: Data) {
        guard !chunk.isEmpty else { return }
        let key = Key(sessionID: sessionID, nativeItemID: nativeItemID)
        var entry = entries[key] ?? Entry()
        guard !entry.finished else { return }
        Self.appendBounded(&entry.buffer, chunk: chunk, limit: maxBytes, truncated: &entry.truncated)
        let watcherIDs = Array(entry.watchers.keys)
        for id in watcherIDs {
            entry.watchers[id]?.pending.append(chunk)
        }
        entry.lastUpdated = Date()
        entries[key] = entry
        scheduleFlush(for: key)
        evictIfNeeded()
    }

    func snapshotBytes(sessionID: SessionID, nativeItemID: String) -> (data: Data, truncated: Bool)? {
        let key = Key(sessionID: sessionID, nativeItemID: nativeItemID)
        guard let entry = entries[key] else { return nil }
        return (entry.buffer, entry.truncated)
    }

    func finish(sessionID: SessionID, nativeItemID: String, finalOutput: Data? = nil) {
        let key = Key(sessionID: sessionID, nativeItemID: nativeItemID)
        var entry = entries[key] ?? Entry()
        guard !entry.finished else { return }
        entry.flushTask?.cancel()
        entry.flushTask = nil
        entries[key] = entry
        flushPending(for: key)
        entry = entries[key] ?? Entry()
        entry.finished = true
        entry.lastUpdated = Date()
        let watchers = entry.watchers
        entry.watchers.removeAll()

        var update = VPItemOutputUpdate.with {
            $0.done = true
            $0.truncated = entry.truncated
        }
        if entry.buffer.isEmpty, let finalOutput, !finalOutput.isEmpty {
            var truncated = false
            var bounded = Data()
            Self.appendBounded(&bounded, chunk: finalOutput, limit: maxBytes, truncated: &truncated)
            entry.buffer = bounded
            entry.truncated = truncated
            update.chunk = bounded
            update.reset = true
            update.truncated = truncated
        }
        entries[key] = entry
        evictIfNeeded()
        for watcher in watchers.values {
            watcher.continuation.yield(update)
            watcher.continuation.finish()
        }
    }

    func finishSession(_ sessionID: SessionID) {
        let keys = entries.keys.filter { $0.sessionID == sessionID }
        for key in keys where entries[key]?.finished == false {
            finish(sessionID: key.sessionID, nativeItemID: key.nativeItemID, finalOutput: nil)
        }
    }

    func watch(sessionID: SessionID, nativeItemID: String) -> AsyncStream<VPItemOutputUpdate> {
        let key = Key(sessionID: sessionID, nativeItemID: nativeItemID)
        let (stream, continuation) = AsyncStream<VPItemOutputUpdate>.makeStream(bufferingPolicy: .bufferingNewest(256))
        var entry = entries[key] ?? Entry()
        let snapshot = VPItemOutputUpdate.with {
            $0.chunk = entry.buffer
            $0.reset = true
            $0.done = entry.finished
            $0.truncated = entry.truncated
        }
        continuation.yield(snapshot)
        if entry.finished {
            continuation.finish()
            return stream
        }
        let watcherID = UUID()
        entry.watchers[watcherID] = Watcher(continuation: continuation)
        entry.lastUpdated = Date()
        entries[key] = entry
        evictIfNeeded()
        continuation.onTermination = { _ in
            Task { await self.unwatch(key: key, watcherID: watcherID) }
        }
        return stream
    }

    private func scheduleFlush(for key: Key) {
        guard entries[key]?.flushTask == nil, entries[key]?.watchers.isEmpty == false else { return }
        entries[key]?.flushTask = Task { [flushInterval] in
            try? await Task.sleep(for: flushInterval)
            guard !Task.isCancelled else { return }
            self.flush(key)
        }
    }

    private func flush(_ key: Key) {
        entries[key]?.flushTask = nil
        flushPending(for: key)
    }

    private func flushPending(for key: Key) {
        guard var entry = entries[key] else { return }
        var deliveries: [(AsyncStream<VPItemOutputUpdate>.Continuation, VPItemOutputUpdate)] = []
        let watchers = entry.watchers
        for (id, var watcher) in watchers where !watcher.pending.isEmpty {
            let update = VPItemOutputUpdate.with {
                $0.chunk = watcher.pending
                $0.reset = false
                $0.done = false
                $0.truncated = entry.truncated
            }
            watcher.pending = Data()
            entry.watchers[id] = watcher
            deliveries.append((watcher.continuation, update))
        }
        entries[key] = entry
        for (continuation, update) in deliveries {
            continuation.yield(update)
        }
    }

    private func unwatch(key: Key, watcherID: UUID) {
        entries[key]?.watchers.removeValue(forKey: watcherID)
        if entries[key]?.watchers.isEmpty == true {
            entries[key]?.flushTask?.cancel()
            entries[key]?.flushTask = nil
        }
    }

    private func evictIfNeeded() {
        while entries.count > maxEntries {
            let candidate = entries
                .filter { $0.value.finished && $0.value.watchers.isEmpty }
                .min(by: { $0.value.lastUpdated < $1.value.lastUpdated })?.key
            guard let candidate else { break }
            entries.removeValue(forKey: candidate)
        }
    }

    private static func appendBounded(_ buffer: inout Data, chunk: Data, limit: Int, truncated: inout Bool) {
        if chunk.count >= limit {
            buffer = Data(chunk.suffix(limit))
            truncated = true
            return
        }
        buffer.append(chunk)
        if buffer.count > limit {
            buffer = Data(buffer.suffix(limit))
            truncated = true
        }
    }
}
