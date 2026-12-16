import Foundation
import Observation
import VeilProtocol

/// Loads and refreshes a single task's full detail (rounds, deliveries, reviews, subtasks)
/// while a detail panel, popover, or sheet is open, and releases resources on close (RT-04).
@MainActor @Observable
public final class TaskDetailStore {
    public let taskID: String
    public private(set) var detail: VPTaskDetail?
    public private(set) var loading = false
    public private(set) var error: VPVeilError?

    @ObservationIgnored private var loader: (@MainActor (String) async throws -> VPTaskDetail)?
    @ObservationIgnored private var activeFetch: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var lastSummarySignature: VPTaskSummary?

    public init(taskID: String, loader: (@MainActor (String) async throws -> VPTaskDetail)? = nil) {
        self.taskID = taskID
        self.loader = loader
    }

    public func attach(loader: @escaping @MainActor (String) async throws -> VPTaskDetail) {
        self.loader = loader
        refresh()
    }

    public func detach() {
        activeFetch?.cancel()
        activeFetch = nil
        loader = nil
    }

    /// Call whenever the shell's `VPTaskSummary` for `taskID` changes (or clears on terminal eviction).
    public func observeShellSummary(_ summary: VPTaskSummary?) {
        guard summary != lastSummarySignature else { return }
        let hadPrevious = lastSummarySignature != nil || detail != nil
        lastSummarySignature = summary
        if hadPrevious {
            refresh()
        }
    }

    /// Applies a fresh detail returned directly from a mutation (`task.review`, `task.deliver`, etc.).
    public func apply(_ updated: VPTaskDetail) {
        guard updated.summary.id == taskID else { return }
        detail = updated
        lastSummarySignature = updated.summary
        error = nil
    }

    /// Triggers an asynchronous reload via `task.get`. Coalesces rapid changes by generation.
    public func refresh() {
        guard let loader else { return }
        activeFetch?.cancel()
        generation &+= 1
        let myGen = generation
        loading = detail == nil
        activeFetch = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let fetched = try await loader(self.taskID)
                guard !Task.isCancelled, self.generation == myGen else { return }
                self.detail = fetched
                self.lastSummarySignature = fetched.summary
                self.error = nil
                self.loading = false
            } catch let remote as VPRemoteError {
                guard !Task.isCancelled, self.generation == myGen else { return }
                self.error = remote.error
                self.loading = false
            } catch {
                guard !Task.isCancelled, self.generation == myGen else { return }
                self.loading = false
            }
        }
    }
}
