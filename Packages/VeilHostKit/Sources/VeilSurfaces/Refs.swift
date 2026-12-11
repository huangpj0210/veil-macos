import Foundation
import os

/// A node's identity (§6.2.5): its frame, the document the frame shows (loader
/// id) and its backend node id. A new document means every ref into the old one is stale.
public struct NodeKey: Hashable, Sendable {
    public var frame: String
    public var loader: String
    public var backendNodeID: Int
}

/// Ref numbers per page: `@1`, `@2`… from 1, never reused. The same node keeps
/// its number across snapshots. Kept in memory only; a host restart forgets them.
public final class RefRegistry: Sendable {
    private struct State {
        var byKey: [NodeKey: Int] = [:]
        var byRef: [Int: NodeKey] = [:]
        var next = 1
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func ref(for key: NodeKey) -> Int {
        state.withLock { state in
            if let existing = state.byKey[key] { return existing }
            let ref = state.next
            state.next += 1
            state.byKey[key] = ref
            state.byRef[ref] = key
            return ref
        }
    }

    public func key(for ref: Int) -> NodeKey? { state.withLock { $0.byRef[ref] } }

    public func existingRef(for key: NodeKey) -> Int? { state.withLock { $0.byKey[key] } }

    /// After a script ran in the page every ref is stale; numbers are not reused.
    public func invalidateAll() {
        state.withLock { state in
            state.byKey = [:]
            state.byRef = [:]
        }
    }
}
