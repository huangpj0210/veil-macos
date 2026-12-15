import Foundation
import SwiftUI
import VeilProtocol

/// Where a thread moved to another agent or model (MA-21, MA-24): a divider
/// naming both sides, provider and model, and, after an agent switch, what
/// the new agent was told, with the handoff itself one click away.
public struct AgentSwitchRowView: View {
    let item: VPItem
    @State private var expanded = false

    public init(_ item: VPItem) { self.item = item }

    private var args: [String: String] { item.notice.args }

    public var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                rule
                if item.notice.code == "context.sync" {
                    Text(verbatim: VeilLabels.string("switch.context \(label("to"))"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                } else {
                    title.fixedSize()
                }
                rule
            }
            if let summary {
                // Beside the summary when it fits, under it when the summary wraps.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { summaryText(summary).fixedSize(); toggle }
                    VStack(spacing: 4) { summaryText(summary); toggle }
                }
            }
            if expanded {
                ScrollView {
                    Text(verbatim: handoff)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxHeight: 320)
                .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private var rule: some View { Rectangle().fill(VeilTheme.separator).frame(height: 1) }

    /// "From A to B", in the word order of the user's language, each side as
    /// the agent's mark with "provider · model".
    private var title: some View {
        HStack(spacing: 5) {
            ForEach(Array(Self.segments(VeilLabels.format("switch.title %@ %@")).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case let .text(text):
                    Text(verbatim: text).foregroundStyle(VeilTheme.tertiaryText)
                case let .argument(position):
                    side(position == 1 ? "from" : "to")
                }
            }
        }
        .font(.system(size: 12, weight: .medium))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: VeilLabels.string("switch.title \(label("from")) \(label("to"))")))
    }

    private func side(_ side: String) -> some View {
        HStack(spacing: 4) {
            AgentLogo(args[side] ?? "", size: 13)
            Text(verbatim: label(side)).lineLimit(1)
        }
        .foregroundStyle(side == "to" ? VeilTheme.primaryText : VeilTheme.secondaryText)
    }

    /// "Codex · GPT-5.6-Luna": the account's name (or driver name) and the model.
    private func label(_ side: String) -> String {
        let custom = args["\(side)_name"].flatMap { $0.isEmpty ? nil : $0 }
        let provider = custom ?? VeilLabels.driver(args[side] ?? "")
        let displayName = args["\(side)_model_name"].flatMap { $0.isEmpty ? nil : $0 }
        let modelID = args["\(side)_model"].flatMap { $0.isEmpty ? nil : $0 }
        guard let model = displayName ?? modelID else { return provider }
        if let effort = args["\(side)_effort"], !effort.isEmpty { return "\(model) · \(VeilLabels.effort(effort))" }
        return "\(provider) · \(model)"
    }

    /// A provider can bind native sessions to individual models. Show the
    /// handoff only when the host actually prepared one.
    private var summary: String? {
        guard ["agent.switched", "model.switched", "context.sync"].contains(item.notice.code) else { return nil }
        guard item.status != .completed || args["mode"] != nil else { return nil }
        switch item.status {
        case .inProgress: return VeilLabels.string("switch.preparing")
        case .completed: break
        default: return nil
        }
        return Self.handoffSummary(args)
    }

    nonisolated static func handoffSummary(_ args: [String: String]) -> String {
        func count(_ key: String) -> Int? { Int(args[key] ?? "").flatMap { $0 > 0 ? $0 : nil } }
        var parts: [String] = []
        if args["request"] == "1" { parts.append(VeilLabels.string("switch.part.request")) }
        if args["plan"] == "1" { parts.append(VeilLabels.string("switch.part.plan")) }
        if let messages = count("messages") { parts.append(VeilLabels.string("switch.part.messages \(messages)")) }
        if let commands = count("commands") { parts.append(VeilLabels.string("switch.part.commands \(commands)")) }
        if let errors = count("errors") { parts.append(VeilLabels.string("switch.part.errors \(errors)")) }
        if let files = count("files") { parts.append(VeilLabels.string("switch.part.files \(files)")) }
        let list = VeilLabels.list(parts)
        var text = switch (args["mode"] == "resumed", parts.isEmpty) {
        case (true, true): VeilLabels.string("switch.resumed.nothing")
        case (true, false): VeilLabels.string("switch.resumed \(list)")
        case (false, true): VeilLabels.string("switch.carried.nothing")
        case (false, false): VeilLabels.string("switch.carried \(list)")
        }
        if let omitted = count("omitted") { text += " · " + VeilLabels.string("switch.part.omitted \(omitted)") }
        return text
    }

    private func summaryText(_ summary: String) -> some View {
        Text(verbatim: summary)
            .font(.system(size: 11.5))
            .foregroundStyle(VeilTheme.tertiaryText)
            .multilineTextAlignment(.center)
    }

    @ViewBuilder private var toggle: some View {
        if !item.text.isEmpty {
            Button { withAnimation(.snappy(duration: 0.2)) { expanded.toggle() } } label: {
                Text(verbatim: VeilLabels.string(expanded ? "switch.hide" : "switch.show"))
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(VeilTheme.link)
            .fixedSize()
        }
    }

    /// The handoff without its machine-readable wrapper lines.
    private var handoff: String {
        var lines = item.text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.first?.hasPrefix("<veil_handoff") == true { lines.removeFirst() }
        if lines.last == "</veil_handoff>" { lines.removeLast() }
        return lines.joined(separator: "\n") + (item.textTruncated ? "\n…" : "")
    }

    enum Segment: Equatable { case text(String), argument(Int) }

    /// Splits a localized format such as "从 %1$@ 切换到 %2$@" into its text
    /// and its numbered arguments, so views can stand in for the arguments.
    static func segments(_ format: String) -> [Segment] {
        var segments: [Segment] = []
        var implicit = 0
        var rest = Substring(format)
        while let range = rest.range(of: #"%(\d+\$)?@"#, options: .regularExpression) {
            let before = rest[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            if !before.isEmpty { segments.append(.text(before)) }
            let token = rest[range]
            implicit += 1
            segments.append(.argument(token.count > 2 ? Int(token.dropFirst().prefix { $0.isNumber }) ?? implicit : implicit))
            rest = rest[range.upperBound...]
        }
        let tail = rest.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { segments.append(.text(tail)) }
        return segments
    }
}
