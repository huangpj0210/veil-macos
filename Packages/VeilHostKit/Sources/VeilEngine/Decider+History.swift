import Foundation
import VeilProtocol

/// Persisted in the thread projection in the same transaction as the imported items.
/// The source count and the local ordinal can differ for imports made by older builds.
package struct HistoryLink: Codable, Equatable, Sendable {
    package var source: HistorySource
    package var sessionID: String
    package var projectPath: String
    package var title: String
    package var count: Int
    package var digest: String
    package var detached = false

    package init(source: HistorySource, sessionID: String, projectPath: String, title: String, count: Int, digest: String) {
        self.source = source
        self.sessionID = sessionID
        self.projectPath = projectPath
        self.title = title
        self.count = count
        self.digest = digest
    }

    package var key: String { source.rawValue + ":" + sessionID }
}

extension ThreadRecord {
    package var historyBusy: Bool {
        activeTurnID != nil || settlingTurnID != nil || !queuedTurnIDs.isEmpty || pendingRequestCount > 0
    }

    package var continuedLocally: Bool {
        nextTurnOrdinal != 1 || lastTurnID != nil || activeSessionID != nil ||
            importedThroughOrdinal != nextItemOrdinal - 1
    }
}

/// The host prepares a snapshot, the command processor checks it again under
/// serialization. A turn may have started after the picker was opened.
public struct HistoryMutation: Sendable {
    struct Version: Sendable {
        let id: ThreadID
        let historyLink: HistoryLink?
        let importedThroughOrdinal: UInt64?
        let nextItemOrdinal: UInt64
    }

    let previous: Version?
    let create: NewThread?
    let link: HistoryLink
    let messages: [ImportedMessage]

    package init(previous: ThreadRecord?, create: NewThread?, link: HistoryLink, messages: [ImportedMessage]) {
        self.previous = previous.map {
            Version(id: $0.id, historyLink: $0.historyLink, importedThroughOrdinal: $0.importedThroughOrdinal,
                    nextItemOrdinal: $0.nextItemOrdinal)
        }
        self.create = create
        self.link = link
        self.messages = messages
    }
}

extension DecisionContext {
    mutating func syncHistory(_ change: HistoryMutation) throws {
        guard envelope.origin == .local else { throw DomainError(VPErrorCode.notAuthorized) }
        guard change.messages.count <= 60_000, !change.link.detached else { throw DomainError(VPErrorCode.invalidArgument) }
        guard !state.threads.values.contains(where: {
            $0.id != change.previous?.id && $0.historyLink?.detached == false && $0.historyLink?.key == change.link.key
        }) else { throw DomainError(VPErrorCode.commandConflict) }

        if let previous = change.previous {
            var current = try thread(previous.id)
            guard current.lifecycle == .active, !current.historyBusy else { throw DomainError(VPErrorCode.threadBusy) }
            guard current.historyLink == previous.historyLink, current.historyLink?.detached != true,
                  current.importedThroughOrdinal != nil, current.importedThroughOrdinal == previous.importedThroughOrdinal,
                  current.nextItemOrdinal == previous.nextItemOrdinal else { throw DomainError(VPErrorCode.commandConflict) }
            if change.create != nil {
                guard current.historyLink != nil else { throw DomainError(VPErrorCode.commandConflict) }
                current.historyLink?.detached = true
                put(current, bump: false)
            } else {
                guard !current.continuedLocally else { throw DomainError(VPErrorCode.commandConflict) }
            }
        }

        var destination: ThreadRecord
        if let spec = change.create {
            guard spec.delegation == nil, spec.initialMessage == nil, spec.importedHistory.isEmpty,
                  spec.forkedFromThreadID == nil || (spec.forkedFromThreadID == change.previous?.id &&
                    spec.forkedUpToOrdinal == change.previous?.importedThroughOrdinal) else {
                throw DomainError(VPErrorCode.invalidArgument)
            }
            try createThread(spec)
            guard case let .thread(id, _) = result else { throw DomainError(VPErrorCode.hostInternal) }
            destination = try thread(id)
            destination.userRenamed = false
        } else if let previous = change.previous {
            destination = try thread(previous.id)
            if !destination.userRenamed { destination.title = Self.cleanTitle(change.link.title) }
        } else {
            throw DomainError(VPErrorCode.invalidArgument)
        }

        destination.historyLink = change.link
        destination.importedThroughOrdinal = destination.nextItemOrdinal - 1 + UInt64(change.messages.count)
        put(destination)
        for message in change.messages {
            var item = newItem(thread: destination.id, turn: nil,
                               kind: message.speaker == .user ? .userMessage : .assistantMessage, status: .completed)
            replaceText(&item, message.text)
            put(item)
        }
        result = .thread(destination.id, turn: nil)
    }
}
