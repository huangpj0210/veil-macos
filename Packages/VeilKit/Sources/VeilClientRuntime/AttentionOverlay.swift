import Foundation
import VeilProtocol

/// Pure summary item for the floating Picture-in-Picture / docked attention monitor.
public struct AttentionPiPItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case waitingApproval
        case waitingAnswer
        case running
        case failed
        case finished
    }

    public var id: String { threadID }
    public var threadID: String
    public var title: String
    public var projectName: String?
    public var kind: Kind
    public var pendingRequests: UInt32
    public var updatedAtMs: Int64

    public init(
        threadID: String,
        title: String,
        projectName: String?,
        kind: Kind,
        pendingRequests: UInt32,
        updatedAtMs: Int64
    ) {
        self.threadID = threadID
        self.title = title
        self.projectName = projectName
        self.kind = kind
        self.pendingRequests = pendingRequests
        self.updatedAtMs = updatedAtMs
    }
}

/// Pure view model plan computed from `ShellModel` so both Mac PiP and docked monitor
/// stay thin and testable without AppKit/SwiftUI dependencies.
public struct AttentionOverlayPlan: Equatable, Sendable {
    public var needsAttention: [AttentionPiPItem]
    public var running: [AttentionPiPItem]
    public var recentFinished: [AttentionPiPItem]
    public var badgeCount: Int

    public init(
        needsAttention: [AttentionPiPItem] = [],
        running: [AttentionPiPItem] = [],
        recentFinished: [AttentionPiPItem] = []
    ) {
        self.needsAttention = needsAttention
        self.running = running
        self.recentFinished = recentFinished
        self.badgeCount = needsAttention.count
    }

    public var isEmpty: Bool {
        needsAttention.isEmpty && running.isEmpty && recentFinished.isEmpty
    }

    /// Picks up to `limit` highest-priority items for the compact floating PiP card:
    /// waiting items first, then active/finished items if any.
    public func compactItems(limit: Int = 3) -> [AttentionPiPItem] {
        guard limit > 0 else { return [] }
        let ordered = needsAttention + running + recentFinished
        return Array(ordered.prefix(limit))
    }

    public static func build(
        shell: ShellModel,
        activeThreadID: String?,
        dismissedThreadIDs: Set<String> = [],
        includeRunning: Bool = true
    ) -> AttentionOverlayPlan {
        var needsAttention: [AttentionPiPItem] = []
        var running: [AttentionPiPItem] = []
        var recentFinished: [AttentionPiPItem] = []

        for thread in shell.threads.values {
            guard thread.id != activeThreadID else { continue }
            guard !dismissedThreadIDs.contains(thread.id) else { continue }
            guard !AttentionRules.waitingOnParent(thread) else { continue }
            let projectName = shell.projects[thread.projectID]?.name
            let title = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.isEmpty ? thread.id : title

            let isAttention = thread.group == .needsYou
                || thread.pendingRequests > 0
                || thread.status == .waitingApproval
                || thread.status == .waitingAnswer
                || thread.status == .failed

            if isAttention {
                let kind: AttentionPiPItem.Kind
                switch thread.status {
                case .waitingApproval: kind = .waitingApproval
                case .waitingAnswer: kind = .waitingAnswer
                case .failed: kind = .failed
                default: kind = thread.pendingRequests > 0 ? .waitingAnswer : .finished
                }
                needsAttention.append(
                    AttentionPiPItem(
                        threadID: thread.id,
                        title: displayTitle,
                        projectName: projectName,
                        kind: kind,
                        pendingRequests: thread.pendingRequests,
                        updatedAtMs: thread.updatedAtMs
                    )
                )
            } else if includeRunning,
                      [.starting, .running, .queued, .preparing].contains(thread.status)
            {
                running.append(
                    AttentionPiPItem(
                        threadID: thread.id,
                        title: displayTitle,
                        projectName: projectName,
                        kind: .running,
                        pendingRequests: thread.pendingRequests,
                        updatedAtMs: thread.updatedAtMs
                    )
                )
            } else if thread.turnCompletedAtMs > 0 {
                recentFinished.append(
                    AttentionPiPItem(
                        threadID: thread.id,
                        title: displayTitle,
                        projectName: projectName,
                        kind: .finished,
                        pendingRequests: thread.pendingRequests,
                        updatedAtMs: thread.updatedAtMs
                    )
                )
            }
        }

        let sortRule: (AttentionPiPItem, AttentionPiPItem) -> Bool = { lhs, rhs in
            (lhs.pendingRequests, lhs.updatedAtMs, lhs.threadID) > (rhs.pendingRequests, rhs.updatedAtMs, rhs.threadID)
        }
        needsAttention.sort(by: sortRule)
        running.sort(by: sortRule)
        recentFinished.sort(by: sortRule)

        return AttentionOverlayPlan(
            needsAttention: needsAttention,
            running: running,
            recentFinished: recentFinished
        )
    }
}
