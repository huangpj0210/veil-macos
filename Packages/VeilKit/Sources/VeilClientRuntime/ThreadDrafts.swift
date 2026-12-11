import Foundation
import Observation
import VeilProtocol

/// A file or image staged in an unsent message draft (THR-04, THR-05).
public struct DraftAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var isImage: Bool
    public var attachment: VPAttachment?

    public init(id: UUID = UUID(), name: String, isImage: Bool, attachment: VPAttachment? = nil) {
        self.id = id
        self.name = name
        self.isImage = isImage
        self.attachment = attachment
    }

    public var isReady: Bool { attachment != nil }
}

/// A thread referenced with `@thread` in an unsent message draft (THR-04, THR-05).
public struct DraftThreadRef: Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// A live browser tab referenced with `@` or "Mention in Chat" in an unsent draft.
public struct DraftBrowserPageRef: Identifiable, Equatable, Sendable {
    public let surfaceID: String
    public var label: String
    public var title: String
    public var url: String
    public var id: String { surfaceID }

    public init(surfaceID: String, label: String, title: String, url: String) {
        self.surfaceID = surfaceID
        self.label = label
        self.title = title
        self.url = url
    }

    public var chipLabel: String {
        if !label.isEmpty, !title.isEmpty { return "\(label) · \(title)" }
        if !title.isEmpty { return title }
        if !label.isEmpty { return label }
        return url
    }
}

/// An element annotation picked from the live browser panel for the next outgoing message.
public struct DraftBrowserAnnotation: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var surfaceID: String
    public var label: String
    public var url: String
    public var selector: String
    public var summary: String
    public var note: String

    public init(id: UUID = UUID(), surfaceID: String, label: String, url: String, selector: String, summary: String, note: String) {
        self.id = id
        self.surfaceID = surfaceID
        self.label = label
        self.url = url
        self.selector = selector
        self.summary = summary
        self.note = note
    }

    public var chipLabel: String {
        let head = label.isEmpty ? "page" : label
        return selector.isEmpty ? head : "\(head) · \(selector)"
    }
}

/// Per-thread unsent composer state preserved across thread navigation (THR-05).
@MainActor @Observable
public final class ThreadDraftModel {
    public var text: String = ""
    public var attachments: [DraftAttachment] = []
    public var threadRefs: [DraftThreadRef] = []
    public var browserPageRefs: [DraftBrowserPageRef] = []
    public var browserAnnotations: [DraftBrowserAnnotation] = []
    public var route: VPModelSelection? = nil
    public var delivery: VPDelivery = .queue
    public var reviewComments: [ReviewComment] = []
    public var isSending: Bool = false

    public init() {}

    public var isEmpty: Bool {
        text.isEmpty
            && attachments.isEmpty
            && threadRefs.isEmpty
            && browserPageRefs.isEmpty
            && browserAnnotations.isEmpty
            && route == nil
            && reviewComments.isEmpty
            && !isSending
    }

    public func clear() {
        text = ""
        attachments = []
        threadRefs = []
        browserPageRefs = []
        browserAnnotations = []
        route = nil
        delivery = .queue
        reviewComments = []
    }
}

/// Retains per-thread unsent drafts while threads switch in and out of view (THR-05).
@MainActor
public final class ThreadDraftRegistry {
    private var drafts: [String: ThreadDraftModel] = [:]

    public init() {}

    public func draft(for threadID: String) -> ThreadDraftModel {
        if let existing = drafts[threadID] { return existing }
        let model = ThreadDraftModel()
        drafts[threadID] = model
        return model
    }

    public func hasDraft(for threadID: String) -> Bool {
        guard let model = drafts[threadID] else { return false }
        return !model.isEmpty
    }

    public func clear(for threadID: String) {
        drafts[threadID]?.clear()
    }

    public func pruneEmpty(except keep: Set<String> = []) {
        drafts = drafts.filter { id, model in
            keep.contains(id) || !model.isEmpty
        }
    }
}
