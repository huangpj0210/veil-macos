import Foundation
import Observation
import VeilProtocol

/// Pure state reducer for `team.subscribe`, shared across clients (MA-50).
public struct TeamModel: Sendable, Equatable {
    public private(set) var membersByID: [String: VPTeamMember] = [:]
    public private(set) var chatsByID: [String: VPTeamChat] = [:]
    /// The event rules of the group chats (MA-57). Timed rules are schedules.
    public private(set) var eventRulesByID: [String: VPEventRule] = [:]
    public private(set) var hasSnapshot = false

    public init() {}

    public mutating func apply(_ update: VPTeamUpdate) {
        switch update.kind {
        case let .snapshot(snapshot):
            membersByID = Dictionary(snapshot.members.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            chatsByID = Dictionary(snapshot.chats.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            eventRulesByID = Dictionary(snapshot.eventRules.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            hasSnapshot = true
        case let .delta(delta):
            for member in delta.members {
                membersByID[member.id] = member
            }
            for id in delta.removedMemberIds {
                membersByID.removeValue(forKey: id)
            }
            for chat in delta.chats {
                chatsByID[chat.id] = chat
            }
            for id in delta.removedChatIds {
                chatsByID.removeValue(forKey: id)
            }
            for rule in delta.eventRules {
                eventRulesByID[rule.id] = rule
            }
            for id in delta.removedEventRuleIds {
                eventRulesByID.removeValue(forKey: id)
            }
        case nil:
            break
        }
    }

    public mutating func reset() {
        membersByID.removeAll()
        chatsByID.removeAll()
        eventRulesByID.removeAll()
        hasSnapshot = false
    }

    /// Members in the order the user put them.
    public var members: [VPTeamMember] {
        membersByID.values.sorted { ($0.sort, $0.name) < ($1.sort, $1.name) }
    }

    /// Group chats, most recently changed first.
    public var groups: [VPTeamChat] {
        chatsByID.values.filter { $0.kind == .group }.sorted { ($0.updatedAtMs, $0.id) > ($1.updatedAtMs, $1.id) }
    }

    public func member(id: String) -> VPTeamMember? {
        membersByID[id]
    }

    public func chat(id: String) -> VPTeamChat? {
        chatsByID[id]
    }

    /// Prefer the requested chat, then the most recent group, then the first
    /// existing conversation in member order. Opening the page never starts a chat.
    public func selectedChat(id: String?) -> VPTeamChat? {
        if let id, let chat = chatsByID[id] { return chat }
        if let group = chatsByID.values.lazy.filter({ $0.kind == .group })
            .max(by: { ($0.updatedAtMs, $0.id) < ($1.updatedAtMs, $1.id) }) { return group }
        let directs = directChatsByMemberID
        guard !directs.isEmpty else { return nil }
        for member in members {
            if let chat = directs[member.id] { return chat }
        }
        return nil
    }

    /// The event rules of a chat, most recently made first.
    public func eventRules(in chatID: String) -> [VPEventRule] {
        eventRulesByID.values.filter { $0.chatID == chatID }.sorted { ($0.createdAtMs, $0.id) > ($1.createdAtMs, $1.id) }
    }

    /// The one conversation a member has with the user.
    public func directChat(memberID: String) -> VPTeamChat? {
        chatsByID.values.first { $0.kind == .direct && $0.memberID == memberID }
    }

    /// Batch lookup for the member directory, in the same traversal order as directChat(memberID:).
    var directChatsByMemberID: [String: VPTeamChat] {
        Dictionary(chatsByID.values.lazy.filter { $0.kind == .direct }.map { ($0.memberID, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// A member's name for old messages; empty when the member is gone.
    public func name(ofMember memberID: String) -> String {
        membersByID[memberID]?.name ?? ""
    }
}

/// Live client store managing the `team.subscribe` stream on a `VPClient`.
@MainActor @Observable
public final class TeamStore {
    public private(set) var model = TeamModel()
    public private(set) var revision = 0
    /// Members' notes as last read or saved (MA-55), by member and project.
    /// An empty project is the general note of a direct chat.
    public private(set) var memories: [String: VPMemory] = [:]

    @ObservationIgnored private var noteReads: [String: Task<VPMemory, any Error>] = [:]
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?

    public init() {}

    public var hasSnapshot: Bool { model.hasSnapshot }
    public var members: [VPTeamMember] { model.members }
    public var groups: [VPTeamChat] { model.groups }

    public func member(id: String) -> VPTeamMember? { model.member(id: id) }
    public func chat(id: String) -> VPTeamChat? { model.chat(id: id) }
    public func eventRules(in chatID: String) -> [VPEventRule] { model.eventRules(in: chatID) }
    public func eventRule(id: String) -> VPEventRule? { model.eventRulesByID[id] }
    public func directChat(memberID: String) -> VPTeamChat? { model.directChat(memberID: memberID) }
    public func name(ofMember memberID: String) -> String { model.name(ofMember: memberID) }
    public func memory(memberID: String, projectID: String) -> VPMemory? { memories["\(memberID)|\(projectID)"] }

    public func attach(_ client: VPClient, onFailure: @escaping @MainActor (VPVeilError) -> Void = { _ in }) {
        subscriptionTask?.cancel()
        subscriptionTask = Task { [weak self] in
            let stream = client.subscribe(.teamSubscribe, VPTeamSubscribeRequest())
            do {
                for try await item in stream.items {
                    guard !Task.isCancelled, let self else { break }
                    guard let update = try? VPTeamUpdate(serializedBytes: item.payload), update.kind != nil else {
                        throw VPClient.Failure.unexpectedFrame
                    }
                    self.receive(update)
                }
                if !Task.isCancelled { onFailure(SubscriptionFailure.describe(nil, operation: "team.subscribe")) }
            } catch {
                if !Task.isCancelled { onFailure(SubscriptionFailure.describe(error, operation: "team.subscribe")) }
            }
        }
    }

    public func detach() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
        for read in noteReads.values { read.cancel() }
        noteReads.removeAll()
        model.reset()
        memories.removeAll()
        revision &+= 1
    }

    /// The editor and multiple visible note rows may mount in one pass.
    /// Share an in-flight read, but never let an old connection fill the cache.
    public func readMemory(memberID: String, projectID: String,
                           fetch: @escaping @MainActor () async throws -> VPMemory) async throws -> VPMemory {
        let key = "\(memberID)|\(projectID)"
        if let read = noteReads[key] { return try await read.value }
        let read = Task {
            defer { if !Task.isCancelled { noteReads[key] = nil } }
            try Task.checkCancellation()
            let result = try await fetch()
            try Task.checkCancellation()
            apply(result)
            return memories[key] ?? result
        }
        noteReads[key] = read
        return try await read.value
    }

    /// A memory-only delta must not invalidate the conversation directory.
    func receive(_ update: VPTeamUpdate) {
        switch update.kind {
        case .snapshot:
            model.apply(update)
            memories = memories.filter { model.membersByID[$0.value.memberID] != nil }
            revision &+= 1
        case let .delta(delta):
            if !delta.members.isEmpty || !delta.chats.isEmpty || !delta.removedMemberIds.isEmpty || !delta.removedChatIds.isEmpty
                || !delta.eventRules.isEmpty || !delta.removedEventRuleIds.isEmpty {
                model.apply(update)
                if !delta.removedMemberIds.isEmpty {
                    memories = memories.filter { model.membersByID[$0.value.memberID] != nil }
                }
                revision &+= 1
            }
            for memory in delta.memories { apply(memory) }
        case nil: break
        }
    }

    /// A delayed read or command receipt must not replace a newer subscription
    /// delta. With no intervening write, the active ID can only decrease (undo).
    public func apply(_ memory: VPMemory) {
        guard model.membersByID[memory.memberID] != nil else { return }
        let key = "\(memory.memberID)|\(memory.projectID)"
        if let current = memories[key] {
            guard memory.latestWriteID >= current.latestWriteID else { return }
            if current.latestWriteID > 0, memory.latestWriteID == current.latestWriteID,
               memory.revisionID >= current.revisionID { return }
            if memory == current { return }
        }
        memories[key] = memory
        revision &+= 1
    }

    /// Optimistically applies a member ahead of the subscription delta.
    public func apply(_ member: VPTeamMember) {
        apply([member])
    }

    public func apply(_ members: [VPTeamMember]) {
        model.apply(.with { $0.delta = .with { $0.members = members } })
        revision &+= 1
    }

    /// Optimistically applies a chat ahead of the subscription delta.
    public func apply(_ chat: VPTeamChat) {
        model.apply(.with { $0.delta = .with { $0.chats = [chat] } })
        revision &+= 1
    }

    /// Optimistically applies an event rule ahead of the subscription delta.
    public func apply(_ rule: VPEventRule) {
        model.apply(.with { $0.delta = .with { $0.eventRules = [rule] } })
        revision &+= 1
    }

    public func applyDeleted(ruleID: String) {
        model.apply(.with { $0.delta = .with { $0.removedEventRuleIds = [ruleID] } })
        revision &+= 1
    }

    public func applyDeleted(memberID: String) {
        receive(.with { $0.delta = .with { $0.removedMemberIds = [memberID] } })
    }

    public func applyDeleted(chatID: String) {
        model.apply(.with { $0.delta = .with { $0.removedChatIds = [chatID] } })
        revision &+= 1
    }
}

/// Local editor state for one member and project. Count user edits, including
/// deliberate clearing and edits made while a write or undo is in flight.
public struct TeamMemoryDraft: Sendable, Equatable {
    public private(set) var text = ""
    public private(set) var editCount: UInt64 = 0
    public private(set) var baseRevision: Int64 = 0
    private var baseline = ""
    public var isDirty: Bool { text != baseline }

    public init() {}

    public mutating func edit(_ text: String) {
        self.text = text
        editCount &+= 1
    }

    /// Keep the revision the user actually edited. A concurrent write must
    /// require explicit resolution, even after the subscription has caught up.
    public mutating func receive(_ saved: VPMemory, acknowledging submitted: UInt64? = nil) {
        if let submitted {
            if editCount == submitted { text = saved.text }
        } else {
            guard !isDirty || text == saved.text else { return }
            text = saved.text
        }
        baseline = saved.text
        baseRevision = saved.revisionID
    }
}
