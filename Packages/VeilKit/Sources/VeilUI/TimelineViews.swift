import SwiftUI
import VeilProtocol

public struct StatusBadge: View {
    let status: VPThreadStatus
    public init(_ status: VPThreadStatus) { self.status = status }

    public var body: some View {
        HStack(spacing: 4) {
            Circle().fill(status.tint).frame(width: 7, height: 7)
            Text(verbatim: VeilLabels.status(status))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Layout

/// One visual row of the conversation. Consecutive tool activity inside a
/// turn (reasoning, commands, edits, tools, searches) folds into one row, so
/// the conversation reads as messages with collapsible work between them.
public enum TimelineRow: Identifiable, Equatable, Sendable {
    case user(VPItem)
    case assistant(VPItem)
    case activity(ActivityGroup)
    case plan(VPItem)
    case notice(VPItem)
    /// The thread moved to another agent (MA-24).
    case agentSwitch(VPItem)

    public var id: String {
        switch self {
        case let .user(item), let .assistant(item), let .plan(item), let .notice(item), let .agentSwitch(item): item.id
        case let .activity(group): group.id
        }
    }
}

extension VPItem {
    /// Providers can attach proposed paths and line counts before approval.
    /// Keep them on the activity for inspection, but only report applied changes.
    public var isAppliedFileChange: Bool { kind == .fileChange && status == .completed }

    /// Web tools such as weather lookups can share the search item kind
    /// without providing a query. This also applies to saved conversations.
    public var webSearchDetail: String? {
        guard kind == .webSearch else { return nil }
        let detail = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    /// Only group completed, unnamed web calls; skip completed whitespace-only reasoning.
    /// Live and unsuccessful steps still have an outcome or indicator to show.
    var hasActivityDetail: Bool {
        switch kind {
        case .webSearch: status != .completed || webSearchDetail != nil
        case .reasoning: status == .inProgress || textTruncated || text.contains(where: { !$0.isWhitespace })
        default: true
        }
    }

    public var isEffectivelyFailed: Bool {
        if status == .failed { return true }
        if kind == .command, command.hasExitCode, command.exitCode != 0 { return true }
        if kind == .toolCall, status == .completed, ToolCallPresentation.resultIndicatesFailure(toolCall.resultSummary) {
            return true
        }
        return false
    }
}

public struct ActivityGroup: Identifiable, Equatable, Sendable {
    private struct Digest: Sendable {
        var isInProgress = false
        var commandCount = 0
        var toolCount = 0
        var browserActionCount = 0
        var browserHosts: [String] = []
        var readCount = 0
        var fileSearchCount = 0
        var codeSearchCount = 0
        var webFetchCount = 0
        var otherToolCount = 0
        var searchCount = 0
        var webActionCount = 0
        var omittedWebCount = 0
        var summaryIcon = "globe"
        var hasDetails = false
        var latestOutcomeFailed = false
        var latestToolFailed = false
        var editedPaths: [String] = []
        var incompleteEditCount = 0
        var declinedCount = 0
        var hasFailure = false
        var lastItemEffectiveFailure = false

        init(_ items: [VPItem]) {
            var seenHosts: Set<String> = []
            var seenReads: Set<String> = []
            var seenEdited: Set<String> = []
            var allWebSearch = true
            var allReasoning = true
            var hasNonReasoning = false
            var nonReasoningAllWebOrBrowser = true
            var nonReasoningAllRead = true
            var nonReasoningAllSearch = true

            for item in items {
                if item.status == .inProgress { isInProgress = true }
                if item.status == .declined { declinedCount += 1 }
                let itemHasDetail = item.hasActivityDetail
                if itemHasDetail { hasDetails = true }
                let failed = item.isEffectivelyFailed
                if failed { hasFailure = true }
                lastItemEffectiveFailure = failed

                if item.kind != .webSearch { allWebSearch = false }
                if item.kind != .reasoning {
                    allReasoning = false
                    hasNonReasoning = true
                    latestToolFailed = failed
                }

                switch item.kind {
                case .command:
                    commandCount += 1
                    nonReasoningAllWebOrBrowser = false
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                case .fileChange:
                    if item.isAppliedFileChange {
                        for change in item.fileChanges where !change.path.isEmpty && seenEdited.insert(change.path).inserted {
                            editedPaths.append(change.path)
                        }
                    } else if item.status == .interrupted || item.status == .failed {
                        incompleteEditCount += 1
                    }
                    nonReasoningAllWebOrBrowser = false
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                case .toolCall:
                    toolCount += 1
                    let cat = ToolCallPresentation.category(for: item.toolCall)
                    if !(cat == .browser || cat == .webFetch || cat == .webSearch) { nonReasoningAllWebOrBrowser = false }
                    if cat != .read { nonReasoningAllRead = false }
                    if !(cat == .fileSearch || cat == .codeSearch) { nonReasoningAllSearch = false }
                    switch cat {
                    case .browser:
                        browserActionCount += 1
                        if let host = ToolCallPresentation.browserHost(for: item.toolCall),
                           seenHosts.insert(host).inserted {
                            browserHosts.append(host)
                        }
                    case .read:
                        if let path = ToolCallPresentation.readFilePath(for: item.toolCall) {
                            if seenReads.insert(path).inserted { readCount += 1 }
                        } else {
                            readCount += 1
                        }
                    case .fileSearch:
                        fileSearchCount += 1
                    case .codeSearch:
                        codeSearchCount += 1
                    case .webSearch:
                        webActionCount += 1
                        if ToolCallPresentation.webSearchQuery(for: item.toolCall) != nil { searchCount += 1 }
                    case .webFetch:
                        webFetchCount += 1
                    case .host, .builtin, .external:
                        otherToolCount += 1
                    }
                case .webSearch:
                    webActionCount += 1
                    if item.webSearchDetail != nil { searchCount += 1 }
                    if !itemHasDetail { omittedWebCount += 1 }
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                case .reasoning:
                    break
                default:
                    nonReasoningAllWebOrBrowser = false
                    nonReasoningAllRead = false
                    nonReasoningAllSearch = false
                }
            }

            if allWebSearch {
                summaryIcon = "globe"
            } else if allReasoning {
                summaryIcon = "brain"
            } else if hasNonReasoning && nonReasoningAllWebOrBrowser {
                summaryIcon = "globe"
            } else if hasNonReasoning && nonReasoningAllRead {
                summaryIcon = "eye"
            } else if hasNonReasoning && nonReasoningAllSearch {
                summaryIcon = "magnifyingglass"
            } else {
                summaryIcon = "hammer"
            }

            if !isInProgress, let last = items.last {
                latestOutcomeFailed = lastItemEffectiveFailure || last.status == .declined
            }
        }

        mutating func refreshReasoningDynamic(_ items: [VPItem]) {
            isInProgress = items.contains { $0.status == .inProgress }
            hasDetails = items.contains(where: \.hasActivityDetail)
            if let last = items.last {
                if last.kind == .reasoning {
                    lastItemEffectiveFailure = last.status == .failed
                }
                latestOutcomeFailed = !isInProgress && (lastItemEffectiveFailure || last.status == .declined)
            } else {
                latestOutcomeFailed = false
            }
        }
    }

    private var updatingReasoningOnly = false
    private var digest: Digest

    public var items: [VPItem] {
        didSet {
            if !updatingReasoningOnly {
                digest = Digest(items)
            }
        }
    }

    public init(items: [VPItem]) {
        self.items = items
        self.digest = Digest(items)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
    }

    mutating func updateReasoning(at offset: Int, with item: VPItem) {
        updatingReasoningOnly = true
        items[offset] = item
        updatingReasoningOnly = false
        digest.refreshReasoningDynamic(items)
    }

    public var id: String { items.first?.id ?? "" }
    public var turnID: String { items.first?.turnID ?? "" }

    public var isInProgress: Bool { digest.isInProgress }
    public var commandCount: Int { digest.commandCount }
    public var toolCount: Int { digest.toolCount }
    public var browserActionCount: Int { digest.browserActionCount }
    public var hasBrowserActions: Bool { digest.browserActionCount > 0 }
    public var browserHosts: [String] { digest.browserHosts }
    public var readCount: Int { digest.readCount }
    public var fileSearchCount: Int { digest.fileSearchCount }
    public var codeSearchCount: Int { digest.codeSearchCount }
    public var webFetchCount: Int { digest.webFetchCount }
    public var otherToolCount: Int { digest.otherToolCount }
    public var searchCount: Int { digest.searchCount }
    var webActionCount: Int { digest.webActionCount }
    var omittedWebCount: Int { digest.omittedWebCount }
    var singleGeneratedImage: VPToolCallInfo? {
        guard items.count == 1, let item = items.first,
              ToolCallPresentation.generatedImageURL(for: item) != nil else { return nil }
        return item.toolCall
    }

    var summaryIcon: String {
        singleGeneratedImage.map { ToolCallPresentation.icon(for: $0) } ?? digest.summaryIcon
    }
    var hasDetails: Bool { digest.hasDetails }
    var detailItems: [VPItem] { items.filter(\.hasActivityDetail) }
    public var latestThoughtLine: String? {
        for item in items.reversed() where item.kind == .reasoning {
            if let line = ThoughtPreview.liveLine(item.text) { return line }
        }
        return nil
    }
    var latestOutcomeFailed: Bool { digest.latestOutcomeFailed }
    public var latestToolFailed: Bool { digest.latestToolFailed }
    public var editedPaths: [String] { digest.editedPaths }
    var incompleteEditCount: Int { digest.incompleteEditCount }
    public var declinedCount: Int { digest.declinedCount }
    public var hasFailure: Bool { digest.hasFailure }
    /// The step the agent reports as running right now, if any.
    public var current: VPItem? { items.last { $0.status == .inProgress } }
}

public enum TimelineLayout {
    static let activityKinds: Set<VPItemKind> = [.reasoning, .command, .fileChange, .toolCall, .webSearch]

    public static func rows(_ items: [VPItem], includePlans: Bool = false) -> [TimelineRow] {
        var lastIndexByTurn: [String: Int] = [:]
        for (index, item) in items.enumerated() where !item.turnID.isEmpty {
            lastIndexByTurn[item.turnID] = index
        }
        var rows: [TimelineRow] = []
        // Mutating a group copied from rows.last duplicates its growing array
        // on every append. Keep one uniquely owned buffer until the row ends.
        var activity: [VPItem] = []
        func flush() {
            guard !activity.isEmpty else { return }
            if !activity.allSatisfy({ $0.kind == .reasoning && !$0.hasActivityDetail }) {
                rows.append(.activity(ActivityGroup(items: activity)))
            }
            activity = []
        }
        for (index, rawItem) in items.enumerated() {
            var item = rawItem
            if item.kind == .reasoning, item.status == .inProgress, !item.turnID.isEmpty,
               (lastIndexByTurn[item.turnID] ?? index) > index {
                item.status = .completed
            }
            if item.kind == .plan, !includePlans {
                continue
            }
            if activityKinds.contains(item.kind) {
                if let first = activity.first, first.turnID != item.turnID { flush() }
                activity.append(item)
                continue
            }
            flush()
            switch item.kind {
            case .userMessage:
                if item.status != .interrupted {
                    rows.append(.user(item))
                }
            case .assistantMessage:
                rows.append(.assistant(item))
            case .plan:
                rows.append(.plan(item))
            case .agentSwitch:
                if case let .user(previous)? = rows.last, !item.turnID.isEmpty, previous.turnID == item.turnID {
                    rows.insert(.agentSwitch(item), at: rows.count - 1)
                } else {
                    rows.append(.agentSwitch(item))
                }
            default:
                rows.append(.notice(item))
            }
        }
        flush()
        return rows
    }
}

// MARK: - Rows

/// The user's own message: a right-aligned bubble. Shown verbatim.
public struct UserMessageBubble: View {
    let item: VPItem
    /// Titles for `@thread` reference chips (THR-04); nil hides them nowhere,
    /// they just fall back to a generic label.
    var threadTitle: (String) -> String? = { _ in nil }
    var loadFullText: ((String) -> Void)? = nil
    var onEditResend: (() -> Void)? = nil
    @State private var expanded = false
    @State private var copied = false
    @State private var hovered = false

    public init(_ item: VPItem, threadTitle: @escaping (String) -> String? = { _ in nil },
                loadFullText: ((String) -> Void)? = nil,
                onEditResend: (() -> Void)? = nil) {
        self.item = item
        self.threadTitle = threadTitle
        self.loadFullText = loadFullText
        self.onEditResend = onEditResend
    }

    private var hasText: Bool { !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isLong: Bool {
        item.text.count > 600 || item.text.split(separator: "\n", omittingEmptySubsequences: false).count > 10
    }

    public var body: some View {
        HStack {
            Spacer(minLength: 80)
            VStack(alignment: .trailing, spacing: 6) {
                if !item.attachments.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(item.attachments.enumerated()), id: \.offset) { _, attachment in AttachmentChip(attachment: attachment) }
                    }
                }
                if !item.threadRefs.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(item.threadRefs.enumerated()), id: \.offset) { _, ref in
                            ThreadRefChip(title: threadTitle(ref))
                        }
                    }
                }
                if !item.text.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: item.text)
                            .font(.system(size: 14))
                            .lineSpacing(3)
                            .foregroundStyle(VeilTheme.userBubbleText)
                            .lineLimit(isLong && !expanded ? 8 : nil)
                            .textSelection(.enabled)
                        if isLong {
                            Button { expanded.toggle() } label: {
                                Text(expanded ? "user_message.show_less" : "user_message.show_more", bundle: .module)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.userBubbleText.opacity(0.75))
                            }
                            .buttonStyle(.plain)
                        }
                        if item.textTruncated, let loadFullText {
                            Button { loadFullText(item.id) } label: {
                                Text("timeline.show_full", bundle: .module)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(VeilTheme.userBubbleText.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(VeilTheme.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                if hasText || onEditResend != nil {
                    HStack(spacing: 2) {
                        if let onEditResend {
                            Button(action: onEditResend) {
                                Image(systemName: "pencil")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(MessageFooterIconButtonStyle())
                            .help(Text("message.edit_resend", bundle: .module))
                            .accessibilityLabel(Text("message.edit_resend", bundle: .module))
                        }
                        if hasText {
                            Button(action: copyText) {
                                Image(systemName: copied ? "checkmark" : "square.on.square")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(MessageFooterIconButtonStyle(tint: copied ? VeilTheme.added : nil))
                            .help(Text(copied ? "message.copied" : "message.copy", bundle: .module))
                            .accessibilityLabel(Text(copied ? "message.copied" : "message.copy", bundle: .module))
                        }
                    }
                    .opacity(hovered || copied ? 1 : 0)
                }
            }
            .frame(maxWidth: 560, alignment: .trailing)
            .onHover { hovered = $0 }
        }
    }

    private func copyText() {
        VeilClipboard.copy(item.text)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

/// A thread a message referenced with `@thread` (THR-04).
public struct ThreadRefChip: View {
    let title: String?

    public init(title: String?) { self.title = title }

    public var body: some View {
        Label {
            Text(verbatim: title ?? VeilLabels.string("timeline.thread_ref"))
                .lineLimit(1)
                .truncationMode(.middle)
        } icon: {
            Image(systemName: "bubble.left.and.bubble.right")
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(VeilTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.6)))
        .frame(maxWidth: 220)
    }
}

/// A file sent with a message: its kind and name (THR-04).
public struct AttachmentChip: View {
    let name: String
    let isImage: Bool
    let reference: Bool

    public init(attachment: VPAttachment) {
        name = attachment.fileName
        isImage = attachment.mediaType.hasPrefix("image/")
        reference = attachment.blobID.isEmpty
    }

    public init(name: String, isImage: Bool, reference: Bool) {
        self.name = name
        self.isImage = isImage
        self.reference = reference
    }

    public var body: some View {
        Label {
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: isImage ? "photo" : (reference ? "at" : "doc"))
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(VeilTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.6)))
        .frame(maxWidth: 220)
    }
}

/// An agent message rendered as Markdown. Agent text is shown, never executed (SEC-06).
public struct AssistantMessageView: View {
    let item: VPItem
    var meta: AssistantMessageMeta? = nil
    var loadFullText: ((String) -> Void)? = nil
    var onFork: (() -> Void)? = nil
    var onOpenTurnDiff: ((String) -> Void)? = nil
    var onRollbackTurn: ((String) -> Void)? = nil
    var retryActions: AssistantRetryActions? = nil
    public init(_ item: VPItem, meta: AssistantMessageMeta? = nil,
                loadFullText: ((String) -> Void)? = nil, onFork: (() -> Void)? = nil,
                onOpenTurnDiff: ((String) -> Void)? = nil,
                onRollbackTurn: ((String) -> Void)? = nil,
                retryActions: AssistantRetryActions? = nil) {
        self.item = item
        self.meta = meta
        self.loadFullText = loadFullText
        self.onFork = onFork
        self.onOpenTurnDiff = onOpenTurnDiff
        self.onRollbackTurn = onRollbackTurn
        self.retryActions = retryActions
    }

    /// Chats show this same action set in a popover instead of beneath every bubble.
    public var footer: some View {
        AssistantMessageFooter(text: item.text, meta: meta, onFork: onFork,
                               onOpenTurnDiff: onOpenTurnDiff, onRollbackTurn: onRollbackTurn,
                               retryActions: retryActions)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MarkdownView(item.text).equatable()
            if item.textTruncated, let loadFullText {
                Button { loadFullText(item.id) } label: {
                    Text("timeline.show_full", bundle: .module)
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.accent)
                }
                .buttonStyle(.plain)
            }
            if item.status != .inProgress, !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                footer
                    .padding(.top, 2)
            }
        }
    }
}

/// Extracts a clean, single-sentence or bold-heading live preview from
/// streaming reasoning Markdown.
public enum ThoughtPreview {
    private static let maxSourceLength = 4096
    private static let maxPreviewLength = 280
    private static let boldHeadingRegex = try! NSRegularExpression(pattern: #"^\s*\*\*([^*\r\n]+)\*\*[ \t]*$"#, options: .anchorsMatchLines)
    private static let linkRegex = try! NSRegularExpression(pattern: #"!?\[([^\]]*)\]\((?:\\.|[^\\()]|\((?:\\.|[^\\()])*\))*\)"#)
    private static let linePrefixRegex = try! NSRegularExpression(pattern: #"^[ \t]*(?:#{1,6}|[-*+]|\d+\.)[ \t]+"#, options: .anchorsMatchLines)
    private static let pairedBoldRegex = try! NSRegularExpression(pattern: #"\*\*([^*\n]+)\*\*"#)
    private static let unclosedBoldRegex = try! NSRegularExpression(pattern: #"(?:^|(?<=\s))\*\*(?=[^\s*])"#)
    private static let italicAsteriskRegex = try! NSRegularExpression(pattern: #"(^|[^\w*])\*(?!\s)([^*\n]+)(?<!\s)\*(?![\w*])"#)
    private static let italicUnderscoreRegex = try! NSRegularExpression(pattern: #"(^|\W)_(?![\s_])((?:[^_\n]|(?<=\w)_(?=\w))+)(?<![\s_])_(?!\w)"#)
    private static let sentenceEndRegex = try! NSRegularExpression(pattern: #"[.?!]["'”’)]?(?=\s)|[。！？]["'”’）」』]?"#)

    public static func liveLine(_ markdown: String) -> String? {
        guard markdown.contains(where: { !$0.isWhitespace }) else { return nil }
        let tail = String(markdown.suffix(maxSourceLength))
        let tailNS = tail as NSString
        let headingMatches = boldHeadingRegex.matches(in: tail, range: NSRange(location: 0, length: tailNS.length))
        if let last = headingMatches.last, last.numberOfRanges > 1 {
            let rawHeading = tailNS.substring(with: last.range(at: 1))
            let cleaned = clean(rawHeading, clipSentence: false)
            if !cleaned.isEmpty { return cap(cleaned) }
        }
        let head = String(markdown.prefix(768))
        let cleaned = clean(head, clipSentence: true)
        return cleaned.isEmpty ? nil : cap(cleaned)
    }

    private static func clean(_ source: String, clipSentence: Bool) -> String {
        var text = replace(linkRegex, in: source, template: "$1")
        text = replace(linePrefixRegex, in: text, template: "")
        text = text.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "~~", with: "")
        text = replace(pairedBoldRegex, in: text, template: "$1")
        text = replace(unclosedBoldRegex, in: text, template: "")
        text = replace(italicAsteriskRegex, in: text, template: "$1$2")
        text = replace(italicUnderscoreRegex, in: text, template: "$1$2")
        let normalized = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        guard clipSentence else { return normalized }
        let ns = normalized as NSString
        if let end = sentenceEndRegex.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(to: end.range.location + end.range.length)
        }
        return normalized
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func cap(_ text: String) -> String {
        text.count > maxPreviewLength ? String(text.prefix(maxPreviewLength - 1)) + "…" : text
    }
}

public struct LiveShimmer: ViewModifier {
    let active: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(active: Bool, tint: Color? = nil) {
        self.active = active
        self.tint = tint
    }

    public func body(content: Content) -> some View {
        if active, !reduceMotion {
            // The band is a Core Animation layer: the sweep costs the app nothing per frame.
            content
                .overlay {
                    ShimmerSweep(color: tint ?? VeilTheme.primaryText.opacity(0.45))
                        .allowsHitTesting(false)
                        .mask(content)
                }
        } else {
            content
        }
    }
}
