import CryptoKit
import Foundation
import VeilEngine
import VeilProtocol

private func digest<S: Sequence>(_ rows: S) -> String where S.Element == ImportedMessage {
    var hash = SHA256()
    for row in rows {
        // Role and UTF-8 byte length make the encoding unambiguous across row boundaries.
        hash.update(data: Data("\(row.speaker == .user ? 1 : 0):\(row.text.utf8.count):".utf8))
        hash.update(data: Data(row.text.utf8))
    }
    return Data(hash.finalize()).base64EncodedString()
}

private func excerpts(_ rows: [ImportedMessage]) -> [VPHistoryImportExcerpt] {
    rows.suffix(3).map { row in
        .with {
            $0.fromUser = row.speaker == .user
            let text = EngineStore.truncateUTF8(row.text, maxBytes: 480)
            $0.text = text + (text.utf8.count < row.text.utf8.count ? "…" : "")
        }
    }
}

struct HistoryPlan: Sendable {
    var item: HistorySessionCandidate
    var previous: ThreadRecord?
    var nativeThread: ThreadID?
    var state: VPHistoryImportState = .fresh
    var offset: Int = 0

    var link: HistoryLink {
        HistoryLink(source: item.source, sessionID: item.sessionID, projectPath: item.projectPath ?? "",
                    title: item.title, count: item.messageCount, digest: digest(item.messages))
    }

    var revision: String {
        let fields = [item.selectionID, item.title, item.projectPath ?? "", link.digest, String(state.rawValue),
                      previous?.id.rawValue ?? "", previous?.historyLink?.digest ?? "",
                      String(previous?.nextItemOrdinal ?? 0), String(offset)]
        let data = (try? JSONEncoder().encode(fields)) ?? Data()
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    func candidate(store: EngineStore, preview: Bool) -> VPImportedSessionCandidate {
        .with {
            $0.source = item.source.rawValue
            $0.sessionID = item.selectionID
            $0.projectPath = item.projectPath ?? ""
            $0.title = item.title
            $0.updatedAtMs = VPMap.millis(item.updatedAt)
            $0.messageCount = UInt32(item.messageCount)
            $0.threadID = (previous?.id ?? nativeThread)?.rawValue ?? ""
            $0.state = state
            $0.revision = revision
            if [.update, .conflict, .legacy].contains(state) { $0.addedCount = UInt32(item.messageCount - offset) }
            if preview {
                $0.preview = excerpts(item.messages)
                if [.conflict, .rewritten, .legacy].contains(state), let previous,
                   let rows = try? store.items(in: previous.id, before: nil, limit: 12, maxTextBytes: 484).items {
                    $0.localPreview = excerpts(rows.compactMap {
                        guard $0.item.kind == .userMessage || $0.item.kind == .assistantMessage else { return nil }
                        return ImportedMessage(speaker: $0.item.kind == .userMessage ? .user : .assistant, text: $0.text)
                    })
                }
            }
        }
    }
}

private struct LegacyImport {
    let thread: ThreadRecord
    let driver: String
    let projectPath: String?
    let messages: [ImportedMessage]

    // Older versions saved up to 24 rows / 12k characters, with no source ID.
    // Require a unique contiguous match. Even a perfect match needs human confirmation.
    func offsets(in item: HistorySessionCandidate) -> [Int] {
        guard item.source.driver == driver, projectPath == nil || projectPath == item.projectPath,
              !messages.isEmpty, item.messageCount >= messages.count else { return [] }
        let clipped = messages.reduce(0) { $0 + $1.text.count } == 12_000
        return (messages.count...item.messageCount).filter { end in
            let slice = item.messages[(end - messages.count)..<end]
            if slice.elementsEqual(messages) { return true }
            guard clipped, let first = slice.first, let saved = messages.first,
                  first.speaker == saved.speaker, first.text.hasPrefix(saved.text) else { return false }
            return slice.dropFirst().elementsEqual(messages.dropFirst())
        }
    }
}

extension HostContext {
    func historyPlans(home: String) async -> [HistoryPlan] {
        let items = await historyCatalog.sessions(home: home)
        let (threads, instances, projects, native) = await processor.read { state in
            let sessions = state.sessions.values.compactMap { session -> (String, ThreadRecord)? in
                guard let id = session.nativeSessionID, !id.isEmpty, let thread = state.threads[session.threadID] else { return nil }
                return (session.driver + ":" + id, thread)
            }
            return (state.threads.values.filter { $0.importedThroughOrdinal != nil && $0.historyLink?.detached != true },
                    state.instances, state.projects, Dictionary(sessions, uniquingKeysWith: { first, _ in first }))
        }
        let linked = threads.filter { $0.historyLink != nil }
        let legacy: [LegacyImport] = threads.compactMap { thread in
            guard thread.historyLink == nil, let count = thread.importedThroughOrdinal, count > 0, count <= 24,
                  let driver = instances[thread.selection.instance]?.driver,
                  let rows = try? store.items(in: thread.id, before: count + 1, limit: Int(count), maxTextBytes: 48_000).items,
                  rows.count == Int(count) else { return nil }
            return LegacyImport(thread: thread, driver: driver, projectPath: thread.projectID.flatMap { projects[$0]?.rootPath },
                                messages: rows.map { ImportedMessage(speaker: $0.item.kind == .userMessage ? .user : .assistant, text: $0.text) })
        }
        let keys = Set(items.map(\.selectionID))
        var plans = items.map { item -> HistoryPlan in
            var plan = HistoryPlan(item: item)
            var matches = linked.filter { $0.historyLink?.key == item.selectionID }
            if matches.isEmpty, item.nativeID {
                matches = linked.filter {
                    guard let link = $0.historyLink else { return false }
                    return !keys.contains(link.key) && link.source.driver == item.source.driver && link.sessionID == item.sessionID
                }
            }
            plan.previous = matches.first
            if item.ambiguous || matches.count > 1 {
                plan.state = .ambiguous
            } else if item.incomplete {
                plan.state = .incomplete
            } else if let thread = plan.previous, let link = thread.historyLink {
                let prefix = item.messageCount >= link.count && digest(item.messages.prefix(link.count)) == link.digest
                if thread.lifecycle != .active { plan.state = .paused }
                else if thread.historyBusy { plan.state = .busy }
                else if !prefix { plan.state = .rewritten }
                else {
                    plan.offset = link.count
                    if thread.continuedLocally {
                        plan.state = item.messageCount == link.count ? .local : .conflict
                    } else if item.messageCount > link.count || (!thread.userRenamed && item.title != link.title) {
                        plan.state = .update
                    } else { plan.state = .current }
                }
            } else if item.nativeID, let thread = native[item.source.driver + ":" + item.sessionID] {
                // A provider running for Veil may also write its own local log.
                plan.nativeThread = thread.id
                plan.state = .local
            } else {
                let options = legacy.flatMap { old in old.offsets(in: item).map { (old.thread, $0) } }
                if let (thread, offset) = options.first {
                    plan.previous = thread
                    plan.offset = offset
                    if options.count > 1 || thread.continuedLocally { plan.state = .ambiguous }
                    else if thread.lifecycle != .active { plan.state = .paused }
                    else if thread.historyBusy { plan.state = .busy }
                    else { plan.state = .legacy }
                }
            }
            return plan
        }
        let owners = Dictionary(grouping: plans.compactMap { $0.previous?.id }, by: { $0 })
        for index in plans.indices {
            if let id = plans[index].previous?.id, owners[id, default: []].count > 1 {
                plans[index].state = .ambiguous
            }
        }
        for thread in linked where owners[thread.id] == nil {
            guard let link = thread.historyLink, !keys.contains(link.key) else { continue }
            let missing = HistorySessionCandidate(source: link.source, sessionID: link.sessionID, filePath: "",
                                                  projectPath: link.projectPath, title: thread.title ?? link.title,
                                                  updatedAt: thread.updatedAt, messageCount: link.count, messages: [])
            plans.append(HistoryPlan(item: missing, previous: thread, state: .missing))
        }
        return plans
    }

    func scanHistoryImport(
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        includePreview: Bool = false
    ) async -> VPHistoryImportScanResponse {
        let plans = await historyPlans(home: homeDirectory)
        var counts: [HistorySource: Int] = [:]
        return .with {
            $0.autoUpdateProjects = historyProjects.sorted()
            $0.sessions = plans.compactMap { plan in
                if plan.previous == nil {
                    guard counts[plan.item.source, default: 0] < HistorySource.scanLimit else { return nil }
                    counts[plan.item.source, default: 0] += 1
                }
                return plan.candidate(store: store, preview: includePreview)
            }
        }
    }
}
