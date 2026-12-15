import Foundation
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import AppKit

/// Shortens workspace and home paths for compact timeline rows.
public enum ActivityPathFormatter {
    public static func relative(_ path: String, workspaceRoot: String?) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let root = normalizedRoot(workspaceRoot) {
            for candidate in rootCandidates(for: root) {
                if trimmed == candidate { return "." }
                if trimmed.hasPrefix(candidate + "/") {
                    return String(trimmed.dropFirst(candidate.count + 1))
                }
            }
        }

        let home = normalizedRoot(NSHomeDirectory())
        if let home, trimmed.hasPrefix(home + "/") {
            return "~/" + String(trimmed.dropFirst(home.count + 1))
        }
        return trimmed
    }

    static func rootCandidates(for root: String) -> [String] {
        // Only these root-level macOS paths are stable symlinks into `/private`.
        // Treating every `/private/...` path as aliased would make unrelated
        // `/...` paths look workspace-relative.
        for name in ["/tmp", "/var", "/etc"] {
            if root == name || root.hasPrefix(name + "/") { return [root, "/private" + root] }
            let privateName = "/private" + name
            if root == privateName || root.hasPrefix(privateName + "/") {
                return [root, String(root.dropFirst("/private".count))]
            }
        }
        return [root]
    }

    static func normalizedRoot(_ path: String?) -> String? {
        guard var root = path?.trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
            return nil
        }
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return root
    }
}

/// Strips shell wrapper boilerplate (`zsh -lc`, `bash -c`) and redundant
/// workspace path prefixes for single-line command previews.
public enum CommandPresentation {
    private static let shellWrapperRegex = try! NSRegularExpression(
        pattern: #"^(?:/usr/bin/env\s+)?(?:/bin/|/usr/bin/)?(?:zsh|bash|sh|fish)\s+-[a-zA-Z]*c[a-zA-Z]*\s+(.+)$"#,
        options: [.dotMatchesLineSeparators]
    )

    public static func displayText(_ command: String, workspaceRoot: String?) -> String {
        var text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        let ns = text as NSString
        if let match = shellWrapperRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           match.numberOfRanges > 1 {
            text = unwrapQuotes(ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if let root = ActivityPathFormatter.normalizedRoot(workspaceRoot) {
            for candidate in ActivityPathFormatter.rootCandidates(for: root) {
                for cdPrefix in ["cd '\(candidate)' && ", "cd \"\(candidate)\" && ", "cd \(candidate) && "] {
                    if text.hasPrefix(cdPrefix) {
                        text = String(text.dropFirst(cdPrefix.count))
                    }
                }
                text = text.replacingOccurrences(of: candidate + "/", with: "")
            }
        }

        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: " ; ")
        // Approval and timeline rows are a review boundary: bidi/zero-width
        // characters must not let the rendered command differ from what runs.
        return HiddenControlVisuals.visualize(collapseSpaces(joined))
    }

    private static func unwrapQuotes(_ text: String) -> String {
        guard text.count >= 2 else { return text }
        if text.first == "'", text.last == "'" {
            return String(text.dropFirst().dropLast())
        }
        if text.first == "\"", text.last == "\"" {
            return String(text.dropFirst().dropLast())
                .replacingOccurrences(of: #"\""#, with: "\"")
                .replacingOccurrences(of: #"\\"#, with: "\\")
        }
        return text
    }

    private static func collapseSpaces(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var previousSpace = false
        for char in text {
            if char == " " || char == "\t" {
                if !previousSpace {
                    result.append(" ")
                    previousSpace = true
                }
            } else {
                result.append(char)
                previousSpace = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }
}

/// Device-local control for how much intermediate work the timeline expands.
public enum TimelineToolDensity: String, CaseIterable, Identifiable, Sendable {
    case minimal
    case standard
    case detailed

    public static let storageKey = "device.timeline.toolDensity"

    public var id: String { rawValue }
}

private struct VeilToolDensityKey: EnvironmentKey {
    static let defaultValue: TimelineToolDensity = .standard
}

public struct TimelineVoidAction: Equatable, @unchecked Sendable {
    private let token: AnyHashable
    private let handler: @MainActor () -> Void

    @MainActor
    public init(id: AnyHashable = UUID(), _ handler: @escaping @MainActor () -> Void) {
        self.token = id
        self.handler = handler
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token
    }

    @MainActor
    public func callAsFunction() {
        handler()
    }
}

private struct VeilOpenBrowserKey: EnvironmentKey {
    static let defaultValue: TimelineVoidAction? = nil
}

private struct VeilBrowserVisibleKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    var veilToolDensity: TimelineToolDensity {
        get { self[VeilToolDensityKey.self] }
        set { self[VeilToolDensityKey.self] = newValue }
    }

    var veilOpenBrowser: TimelineVoidAction? {
        get { self[VeilOpenBrowserKey.self] }
        set { self[VeilOpenBrowserKey.self] = newValue }
    }

    var veilBrowserVisible: Bool {
        get { self[VeilBrowserVisibleKey.self] }
        set { self[VeilBrowserVisibleKey.self] = newValue }
    }
}

/// Compact token totals and cache hit percentages for turn usage badges.
public enum TokenFormat {
    public static func totalTokens(_ usage: VPUsage) -> UInt64 {
        usage.inputTokens + usage.outputTokens
    }

    public static func compact(_ count: UInt64) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    public static func cacheHitPercent(_ usage: VPUsage) -> Int? {
        guard usage.inputTokens > 0, usage.cachedInputTokens > 0 else { return nil }
        return min(100, Int((Double(usage.cachedInputTokens) / Double(usage.inputTokens) * 100).rounded()))
    }
}

public struct AssistantMessageMeta: Equatable, Sendable {
    public var modelLabel: String
    public var timestampMs: Int64
    public var turnID: String
    public var usage: VPUsage?
    public var changeStats: VPChangeStats?

    public init(modelLabel: String = "", timestampMs: Int64 = 0, turnID: String = "",
                usage: VPUsage? = nil, changeStats: VPChangeStats? = nil) {
        self.modelLabel = modelLabel
        self.timestampMs = timestampMs
        self.turnID = turnID
        self.usage = usage
        self.changeStats = changeStats
    }
}

public struct RetryModelChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let selection: VPModelSelection
    public let isCurrent: Bool

    public init(id: String, title: String, selection: VPModelSelection, isCurrent: Bool) {
        self.id = id
        self.title = title
        self.selection = selection
        self.isCurrent = isCurrent
    }
}

public struct RetryProviderGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let driver: String
    public let choices: [RetryModelChoice]

    public init(id: String, title: String, driver: String, choices: [RetryModelChoice]) {
        self.id = id
        self.title = title
        self.driver = driver
        self.choices = choices
    }
}

public struct AssistantRetryActions {
    public let canRetrySame: Bool
    public let usesRollback: Bool
    public let modelGroups: [RetryProviderGroup]
    public let onRetry: (() -> Void)?
    public let onRetryWithModel: ((VPModelSelection) -> Void)?

    public init(
        canRetrySame: Bool,
        usesRollback: Bool,
        modelGroups: [RetryProviderGroup],
        onRetry: (() -> Void)?,
        onRetryWithModel: ((VPModelSelection) -> Void)?
    ) {
        self.canRetrySame = canRetrySame
        self.usesRollback = usesRollback
        self.modelGroups = modelGroups
        self.onRetry = onRetry
        self.onRetryWithModel = onRetryWithModel
    }
}

public enum RetryModelCatalog {
    public static func groups(providers: [VPProviderInstance], currentSelection: VPModelSelection) -> [RetryProviderGroup] {
        let ready = ModelCatalog.ordered(providers).filter(\.isReady)
        let preferred = ready.filter { !$0.isSynthetic }
        let pool = preferred.isEmpty ? ready : preferred
        return pool.map { provider in
            let title = VeilLabels.instance(provider)
            let visible = provider.models.filter { !$0.hidden }
            let choices: [RetryModelChoice]
            if visible.isEmpty {
                let selection = ModelCatalog.choose(nil, of: provider, from: currentSelection)
                let isCurrent = currentSelection.instanceID == provider.id && currentSelection.model.isEmpty
                choices = [RetryModelChoice(
                    id: "\(provider.id):",
                    title: title,
                    selection: selection,
                    isCurrent: isCurrent
                )]
            } else {
                let activeModel = ModelCatalog.model(of: currentSelection, in: provider)
                choices = visible.map { model in
                    let selection = ModelCatalog.choose(model, of: provider, from: currentSelection)
                    let isCurrent = currentSelection.instanceID == provider.id && activeModel?.id == model.id
                    return RetryModelChoice(
                        id: "\(provider.id):\(model.id)",
                        title: VeilLabels.model(model),
                        selection: selection,
                        isCurrent: isCurrent
                    )
                }
            }
            return RetryProviderGroup(
                id: provider.id,
                title: title,
                driver: provider.driver,
                choices: choices
            )
        }
    }
}

struct AssistantMessageFooter: View {
    let text: String
    let meta: AssistantMessageMeta?
    var onFork: (() -> Void)? = nil
    var onOpenTurnDiff: ((String) -> Void)? = nil
    var onRollbackTurn: ((String) -> Void)? = nil
    var retryActions: AssistantRetryActions? = nil

    @State private var copied = false
    @State private var hovered = false
    @State private var showUsagePopover = false

    private var metaText: String {
        var parts: [String] = []
        if let model = meta?.modelLabel.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            parts.append(model)
        }
        if let ts = meta?.timestampMs, ts > 0 {
            let formatted = Date(timeIntervalSince1970: Double(ts) / 1000)
                .formatted(date: .omitted, time: .shortened)
            parts.append(formatted)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Button(action: copy) {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(MessageFooterIconButtonStyle(tint: copied ? VeilTheme.added : nil))
                .help(Text(copied ? "message.copied" : "message.copy", bundle: .module))
                .accessibilityLabel(Text(copied ? "message.copied" : "message.copy", bundle: .module))

                if let onFork {
                    Button(action: onFork) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .help(Text("message.fork", bundle: .module))
                    .accessibilityLabel(Text("message.fork", bundle: .module))
                }

                if let onRollbackTurn, let turnID = meta?.turnID, !turnID.isEmpty {
                    Button { onRollbackTurn(turnID) } label: {
                        RollbackTurnIcon()
                    }
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .help(Text("message.rollback_turn", bundle: .module))
                    .accessibilityLabel(Text("message.rollback_turn", bundle: .module))
                }

                if let retry = retryActions,
                   (retry.canRetrySame && retry.onRetry != nil) || (retry.onRetryWithModel != nil && !retry.modelGroups.isEmpty) {
                    let retryHelpKey: LocalizedStringKey = retry.canRetrySame ? "message.retry.help" : "message.retry.ask_other_model"
                    Menu {
                        if retry.canRetrySame, let onRetry = retry.onRetry {
                            Button(action: onRetry) {
                                Label {
                                    Text("message.retry.same", bundle: .module)
                                } icon: {
                                    Image(systemName: "arrow.clockwise")
                                }
                            }
                        }
                        if let onRetryWithModel = retry.onRetryWithModel, !retry.modelGroups.isEmpty {
                            if retry.canRetrySame, retry.onRetry != nil {
                                Divider()
                            }
                            Menu {
                                if retry.modelGroups.count == 1, let onlyGroup = retry.modelGroups.first {
                                    retryModelButtons(onlyGroup.choices, action: onRetryWithModel)
                                } else {
                                    ForEach(retry.modelGroups) { group in
                                        Menu {
                                            retryModelButtons(group.choices, action: onRetryWithModel)
                                        } label: {
                                            Text(verbatim: group.title)
                                        }
                                    }
                                }
                            } label: {
                                Text(retry.usesRollback ? "message.retry.with_model" : "message.retry.ask_other_model", bundle: .module)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .menuStyle(.button)
                    .buttonStyle(MessageFooterIconButtonStyle())
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(Text(retryHelpKey, bundle: .module))
                    .accessibilityLabel(Text(retryHelpKey, bundle: .module))
                }
            }

            if !metaText.isEmpty {
                Text(verbatim: metaText)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .lineLimit(1)
            }

            if let usage = meta?.usage, TokenFormat.totalTokens(usage) > 0 {
                let total = TokenFormat.totalTokens(usage)
                Button { showUsagePopover.toggle() } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "gauge.with.dots.needle.33percent")
                            .font(.system(size: 10))
                        Text(verbatim: TokenFormat.compact(total))
                            .font(.system(size: 11))
                            .monospacedDigit()
                    }
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text("message.usage.help", bundle: .module))
                .popover(isPresented: $showUsagePopover, arrowEdge: .bottom) {
                    TurnUsagePopover(usage: usage)
                }
            }

            if let stats = meta?.changeStats, stats.files > 0,
               let onOpenTurnDiff, let turnID = meta?.turnID, !turnID.isEmpty {
                Button { onOpenTurnDiff(turnID) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus.forwardslash.minus")
                            .font(.system(size: 10))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text("message.turn_changes \(Int(stats.files))", bundle: .module)
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.secondaryText)
                        ChangeCounts(additions: Int(stats.additions), deletions: Int(stats.deletions))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(VeilTheme.surface.opacity(0.85), in: Capsule())
                    .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.5)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(Text("turn.fold.view_diff", bundle: .module))
            }

            Spacer(minLength: 0)
        }
        .opacity(hovered || copied || showUsagePopover ? 1 : 0.65)
        .onHover { hovered = $0 }
    }

    private func copy() {
        VeilClipboard.copy(text)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    @ViewBuilder
    private func retryModelButtons(_ choices: [RetryModelChoice], action: @escaping (VPModelSelection) -> Void) -> some View {
        ForEach(choices) { choice in
            Button { action(choice.selection) } label: {
                if choice.isCurrent {
                    Label {
                        Text(verbatim: choice.title)
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                } else {
                    Text(verbatim: choice.title)
                }
            }
        }
    }
}

private struct TurnUsagePopover: View {
    let usage: VPUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("message.usage.title", bundle: .module)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(alignment: .leading, spacing: 4) {
                row("message.usage.input", value: usage.inputTokens.formatted())
                if usage.cachedInputTokens > 0 {
                    row("message.usage.cached", value: cachedText)
                }
                row("message.usage.output", value: usage.outputTokens.formatted())
                if usage.reasoningTokens > 0 {
                    row("message.usage.reasoning", value: usage.reasoningTokens.formatted())
                }
            }

            Rectangle().fill(VeilTheme.separator.opacity(0.6)).frame(height: 1)

            HStack {
                Text("message.usage.total", bundle: .module)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 16)
                Text(verbatim: TokenFormat.totalTokens(usage).formatted())
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(VeilTheme.primaryText)
            }
        }
        .padding(12)
        .frame(minWidth: 210)
    }

    private var cachedText: String {
        let count = usage.cachedInputTokens.formatted()
        if let pct = TokenFormat.cacheHitPercent(usage) {
            return VeilLabels.string("message.usage.cached_with_pct \(count) \(pct)")
        }
        return count
    }

    private func row(_ key: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(key, bundle: .module)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Spacer(minLength: 16)
            Text(verbatim: value)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(VeilTheme.primaryText)
        }
    }
}

enum VeilClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct TimelineRowHoverModifier: ViewModifier {
    let enabled: Bool
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(enabled && hovered ? VeilTheme.rowHover.opacity(0.65) : .clear)
            )
            .onHover { hovered = $0 }
    }
}

extension View {
    func timelineRowHover(enabled: Bool = true) -> some View {
        modifier(TimelineRowHoverModifier(enabled: enabled))
    }
}

/// Unified icon button chrome for message footer and user bubble actions.
struct MessageFooterIconButtonStyle: ButtonStyle {
    var tint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        MessageFooterIconButtonLabel(configuration: configuration, tint: tint)
    }
}

private struct MessageFooterIconButtonLabel: View {
    let configuration: ButtonStyleConfiguration
    let tint: Color?
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .frame(width: 22, height: 22)
            .foregroundStyle(tint ?? (hovering || configuration.isPressed ? VeilTheme.primaryText : VeilTheme.tertiaryText))
            .background(
                configuration.isPressed
                    ? VeilTheme.rowSelected
                    : (hovering && isEnabled ? VeilTheme.rowHover : Color.clear),
                in: shape
            )
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }
}

/// Crisp U-turn rollback glyph optically balanced with adjacent 11.5pt medium footer icons.
struct RollbackTurnIcon: View {
    var body: some View {
        RollbackTurnShape()
            .stroke(style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
            .frame(width: 12, height: 12)
            .accessibilityHidden(true)
    }
}

private struct RollbackTurnShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 12
        let sy = rect.height / 12
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var path = Path()
        path.move(to: pt(4.75, 2.0))
        path.addLine(to: pt(2.25, 4.5))
        path.addLine(to: pt(4.75, 7.0))

        path.move(to: pt(2.25, 4.5))
        path.addLine(to: pt(7.0, 4.5))
        path.addArc(
            center: pt(7.0, 7.25),
            radius: 2.75 * min(sx, sy),
            startAngle: .degrees(-90),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: pt(3.75, 10.0))
        return path
    }
}
