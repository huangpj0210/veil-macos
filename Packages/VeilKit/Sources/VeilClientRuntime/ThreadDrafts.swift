import Foundation
import Observation
import VeilProtocol

/// A file or image staged in an unsent message draft (THR-04, THR-05).
public struct DraftAttachment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var isImage: Bool
    public var attachment: VPAttachment?
    /// A file the user can retry or remove. Never saved on the host.
    public var failedFile: URL?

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
    public var sourceLocation: String
    public var summary: String
    public var note: String

    public init(id: UUID = UUID(), surfaceID: String, label: String, url: String, selector: String, summary: String, note: String,
                sourceLocation: String = "") {
        self.id = id
        self.surfaceID = surfaceID
        self.label = label
        self.url = url
        self.selector = selector
        self.sourceLocation = sourceLocation
        self.summary = summary
        self.note = note
    }

    public var chipLabel: String {
        let head = label.isEmpty ? "page" : label
        if !sourceLocation.isEmpty { return "\(head) · \(sourceLocation)" }
        return selector.isEmpty ? head : "\(head) · \(selector)"
    }
}

/// A frozen copy of one message. In-flight requests never read from the
/// editor again, including after reconnecting and retrying a lost receipt.
public struct ComposerContents: Equatable, Sendable {
    public var text = ""
    public var attachments: [DraftAttachment] = []
    public var threadRefs: [DraftThreadRef] = []
    public var browserPageRefs: [DraftBrowserPageRef] = []
    public var browserAnnotations: [DraftBrowserAnnotation] = []
    public var roleID = ""
    public var route: VPModelSelection?
    public var delivery: VPDelivery = .queue
    public var reviewComments: [ReviewComment] = []

    public init() {}

    public init(text: String, attachments: [VPAttachment], threadRefs: [DraftThreadRef], route: VPModelSelection? = nil) {
        self.text = text
        self.attachments = attachments.map {
            DraftAttachment(name: $0.fileName, isImage: $0.mediaType.hasPrefix("image/"), attachment: $0)
        }
        self.threadRefs = threadRefs
        self.route = route
    }

    public var isEmpty: Bool {
        text.isEmpty && attachments.isEmpty && threadRefs.isEmpty && browserPageRefs.isEmpty
            && browserAnnotations.isEmpty && route == nil && roleID.isEmpty && reviewComments.isEmpty
    }
}

public struct OutgoingMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let contents: ComposerContents
    public let request: VPTurnSendRequest

    /// The same message for one member of a team chat (MA-50); an empty id names nobody.
    public func addressing(memberID: String) -> OutgoingMessage {
        guard !memberID.isEmpty else { return self }
        var next = request
        next.memberID = memberID
        return OutgoingMessage(id: id, contents: contents, request: next)
    }

    private init(id: String, contents: ComposerContents, request: VPTurnSendRequest) {
        self.id = id
        self.contents = contents
        self.request = request
    }

    init?(threadID: String, contents: ComposerContents, delivery: VPDelivery) {
        guard contents.roleID.isEmpty || (contents.route == nil && delivery != .steer),
              contents.attachments.allSatisfy(\.isReady) else { return nil }
        let text = [
            ReviewCommentsFormatter.format(contents.reviewComments),
            BrowserContextFormatter.format(pages: contents.browserPageRefs, annotations: contents.browserAnnotations),
            contents.text.trimmingCharacters(in: .whitespacesAndNewlines),
        ].filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !text.isEmpty || !contents.attachments.isEmpty else { return nil }
        id = TypeID.make("cmd")
        self.contents = contents
        request = .with {
            $0.threadID = threadID
            $0.delivery = delivery
            $0.roleID = contents.roleID
            if let route = contents.route { $0.route = route }
            $0.message = .with {
                $0.text = text
                $0.clientMessageID = UUID().uuidString
                $0.attachments = contents.attachments.compactMap(\.attachment)
                $0.threadRefs = contents.threadRefs.map(\.id)
            }
        }
    }
}

@MainActor @Observable
public final class ThreadDraftModel {
    public var text = "" { didSet { changed?() } }
    public var attachments: [DraftAttachment] = [] { didSet { changed?() } }
    public var threadRefs: [DraftThreadRef] = [] { didSet { changed?() } }
    public var browserPageRefs: [DraftBrowserPageRef] = []
    public var browserAnnotations: [DraftBrowserAnnotation] = []
    public var roleID = "" { didSet { changed?() } }
    public var route: VPModelSelection? { didSet { changed?() } }
    public var delivery: VPDelivery = .queue { didSet { changed?() } }
    public var reviewComments: [ReviewComment] = [] { didSet { changed?() } }
    public var isSending = false
    public private(set) var pending: OutgoingMessage? { didSet { changed?() } }
    public internal(set) var saved: [ComposerContents] = [] { didSet { changed?() } }
    public internal(set) var saveFailed = false
    @ObservationIgnored var changed: (() -> Void)?

    public init() {}

    public var contents: ComposerContents {
        get {
            var value = ComposerContents()
            value.text = text
            value.attachments = attachments
            value.threadRefs = threadRefs
            value.browserPageRefs = browserPageRefs
            value.browserAnnotations = browserAnnotations
            value.roleID = roleID
            value.route = route
            value.delivery = delivery
            value.reviewComments = reviewComments
            return value
        }
        set {
            text = newValue.text
            attachments = newValue.attachments
            threadRefs = newValue.threadRefs
            browserPageRefs = newValue.browserPageRefs
            browserAnnotations = newValue.browserAnnotations
            roleID = newValue.roleID
            route = newValue.route
            delivery = newValue.delivery
            reviewComments = newValue.reviewComments
        }
    }

    public var isEmpty: Bool { contents.isEmpty && !isSending && pending == nil && saved.isEmpty }

    public func clear() { contents = ComposerContents() }

    public func replacePreservingDraft(_ replacement: ComposerContents) {
        if !contents.isEmpty { saved.append(contents) }
        contents = replacement
    }

    public func restoreSaved() {
        guard let value = saved.popLast() else { return }
        if !contents.isEmpty { saved.insert(contents, at: 0) }
        contents = value
    }

    public func beginSend(threadID: String, delivery: VPDelivery, resending: ComposerContents? = nil,
                          memberID: String = "") -> OutgoingMessage? {
        // MA-51. A named message starts a turn for that member. Resolve the
        // recipient before saving the request so a retry sends the same bytes.
        let mode: VPDelivery = memberID.isEmpty ? delivery : .queue
        guard pending == nil, !isSending,
              let message = OutgoingMessage(threadID: threadID, contents: resending ?? contents, delivery: mode)?
                .addressing(memberID: memberID) else { return nil }
        pending = message
        isSending = true
        if resending == nil { clear() }
        return message
    }

    public func retry() -> OutgoingMessage? {
        guard !isSending, let pending else { return nil }
        isSending = true
        return pending
    }

    public func finish(_ id: String, accepted: Bool) {
        guard pending?.id == id else { return }
        isSending = false
        if accepted { pending = nil }
    }

    public func restoreFailed() {
        guard !isSending, let pending else { return }
        replacePreservingDraft(pending.contents)
        self.pending = nil
    }
}
