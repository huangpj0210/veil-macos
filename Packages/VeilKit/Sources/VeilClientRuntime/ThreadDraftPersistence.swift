import Foundation
import VeilProtocol

extension ComposerContents {
    /// Persist references to uploaded blobs only. Browser picks are live
    /// capabilities, potentially private, and never leave the in-memory draft.
    var persisted: VPThreadDraft? {
        let ready = attachments.compactMap(\.attachment)
        guard !text.isEmpty || !ready.isEmpty || !threadRefs.isEmpty || route != nil || !roleID.isEmpty || !reviewComments.isEmpty else { return nil }
        return .with {
            $0.text = text
            $0.attachments = ready
            $0.delivery = delivery
            $0.roleID = roleID
            if let route { $0.route = route }
            $0.references = threadRefs.map { ref in .with { $0.threadID = ref.id; $0.title = ref.title } }
            $0.comments = reviewComments.map { comment in
                .with {
                    $0.path = comment.path
                    $0.lineNumber = comment.lineNumber
                    $0.side = comment.side
                    $0.snippet = comment.snippet
                    $0.body = comment.body
                }
            }
        }
    }

    init(_ value: VPThreadDraft) {
        self.init(text: value.text, attachments: value.attachments,
                  threadRefs: value.references.map { DraftThreadRef(id: $0.threadID, title: $0.title) },
                  route: value.hasRoute ? value.route : nil)
        roleID = value.roleID
        delivery = value.delivery == .steer ? .steer : .queue
        reviewComments = value.comments.map {
            ReviewComment(path: $0.path, lineNumber: $0.lineNumber, side: $0.side, snippet: $0.snippet, body: $0.body)
        }
    }
}

extension ThreadDraftModel {
    var persisted: VPThreadDraft? {
        var value = contents.persisted ?? VPThreadDraft()
        value.saved = saved.compactMap(\.persisted)
        if let unsent = pending?.contents.persisted { value.saved.append(unsent) }
        return value == VPThreadDraft() ? nil : value
    }

    func restore(_ value: VPThreadDraft?, keepingEdits: Bool) {
        if keepingEdits {
            // Edits made offline or before the read finished take precedence.
            // Keep a differing remote version recoverable without mixing prompts.
            if let value, value != persisted {
                for copy in value.saved + [value] {
                    let candidate = ComposerContents(copy)
                    guard !candidate.isEmpty, candidate.persisted != contents.persisted,
                          candidate.persisted != pending?.contents.persisted,
                          !saved.contains(where: { $0.persisted == candidate.persisted }) else { continue }
                    saved.append(candidate)
                }
            }
        } else {
            contents = value.map(ComposerContents.init) ?? ComposerContents()
            saved = value?.saved.map(ComposerContents.init) ?? []
            if contents.isEmpty, let latest = saved.popLast() { contents = latest }
        }
    }
}

/// Each thread has a single writer shared by all windows. Reads, saves and
/// reconnects are serialized independently of the conversation subscription.
@MainActor
private final class ThreadDraftSession {
    let id: String
    let model = ThreadDraftModel()
    private var client: VPClient?
    private var revision: UInt64?
    private var lastSaved: VPThreadDraft?
    // A disconnect can lose the acknowledgement after the host committed.
    private var outstanding: VPThreadDraftPutRequest?
    private var debounce: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var restoring = false
    private(set) var dirty = false

    init(id: String) {
        self.id = id
        model.changed = { [weak self] in self?.edited() }
    }

    func attach(_ client: VPClient?) {
        guard self.client !== client else { return }
        self.client = client
        debounce?.cancel()
        worker?.cancel()
        worker = nil
        revision = nil
        if client != nil { start() }
    }

    private func edited() {
        guard !restoring else { return }
        dirty = true
        guard client != nil else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            self?.start()
        }
    }

    private func start() {
        guard let client, worker == nil else { return }
        worker = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self.worker = nil } }
            do {
                if revision == nil {
                    let read: VPThreadDraftResponse = try await client.call(.threadDraftGet, VPThreadDraftGetRequest.with { $0.threadID = id })
                    try Task.checkCancellation()
                    reconcile(read)
                }
                while dirty, let revision {
                    let value = model.persisted
                    if value == lastSaved { dirty = false; break }
                    let request = VPThreadDraftPutRequest.with {
                        $0.threadID = id
                        $0.expectedRevision = revision
                        if let value { $0.draft = value }
                    }
                    outstanding = request
                    let result: VPThreadDraftResponse = try await client.call(.threadDraftPut, request)
                    try Task.checkCancellation()
                    outstanding = nil
                    if result.conflict {
                        reconcile(result)
                        // Avoid contending indefinitely with another writer.
                        model.saveFailed = dirty
                        return
                    }
                    self.revision = result.revision
                    lastSaved = value
                    dirty = model.persisted != value
                }
                model.saveFailed = false
            } catch {
                if !Task.isCancelled { model.saveFailed = true }
            }
        }
    }

    private func reconcile(_ read: VPThreadDraftResponse) {
        revision = read.revision
        let remote = read.hasDraft ? read.draft : nil
        let ownWrite = outstanding.map {
            $0.expectedRevision &+ 1 == read.revision && $0.hasDraft == read.hasDraft && $0.draft == read.draft
        } ?? false
        outstanding = nil
        if !ownWrite && (remote != lastSaved || !dirty && model.isEmpty) {
            restoring = true
            model.restore(remote, keepingEdits: dirty || !model.browserAnnotations.isEmpty || !model.browserPageRefs.isEmpty)
            restoring = false
        }
        lastSaved = remote
        dirty = model.persisted != remote
    }

    func flush() async {
        debounce?.cancel()
        if dirty || model.saveFailed { start() }
        await worker?.value
    }
}

@MainActor
public final class ThreadDraftRegistry {
    private var sessions: [String: ThreadDraftSession] = [:]
    private var client: VPClient?

    public init() {}

    public func attach(_ client: VPClient?) {
        self.client = client
        for session in sessions.values { session.attach(client) }
    }

    public func draft(for threadID: String) -> ThreadDraftModel {
        if let session = sessions[threadID] { return session.model }
        let session = ThreadDraftSession(id: threadID)
        sessions[threadID] = session
        session.attach(client)
        return session.model
    }

    public func hasDraft(for threadID: String) -> Bool { sessions[threadID]?.model.isEmpty == false }

    public func clear(for threadID: String) { sessions[threadID]?.model.clear() }

    public func pruneEmpty(except keep: Set<String> = []) {
        sessions = sessions.filter { id, session in
            keep.contains(id) || !session.model.isEmpty || session.dirty
        }
    }

    public func flush() async {
        for session in Array(sessions.values) { await session.flush() }
    }
}
