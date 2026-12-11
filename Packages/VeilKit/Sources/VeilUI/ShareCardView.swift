import Foundation
import SwiftUI
import VeilProtocol

public enum ShareCardMetricTone: String, Equatable, Sendable {
    case neutral, positive, negative
}

public struct ShareCardMetricItem: Equatable, Sendable {
    public var label: String
    public var value: String
    public var delta: String?
    public var tone: ShareCardMetricTone

    public init(label: String, value: String, delta: String? = nil, tone: ShareCardMetricTone = .neutral) {
        self.label = label
        self.value = value
        self.delta = delta
        self.tone = tone
    }
}

/// Safe allowlisted interactive/display blocks rendered natively (`SEC-06`: zero HTML/JS).
public enum ShareCardBlock: Equatable, Sendable {
    case markdown(text: String)
    case metrics(columns: Int, items: [ShareCardMetricItem])
    case choices(id: String, prompt: String, options: [String], multiSelect: Bool)
    case yesNo(id: String, prompt: String, yesLabel: String, noLabel: String)
    case attachment(path: String, mediaType: String, caption: String?)
    case localhostPreview(port: Int, path: String?, title: String?)
}

/// Decodes allowlisted share blocks from JSON produced either by Swift's synthesized
/// enum encoding (`{"markdown":{"text":"..."}}`) or explicit-type objects (`{"type":"markdown","text":"..."}`).
/// Unknown or unsafe block types (e.g. `html`, `script`) are dropped.
public enum ShareCardParser {
    public static func decodeBlocks(from json: String) -> [ShareCardBlock] {
        guard let data = json.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return rawArray.compactMap(decodeBlock)
    }

    private static func decodeBlock(_ obj: [String: Any]) -> ShareCardBlock? {
        if let kind = obj["type"] as? String {
            return decodePayload(kind: kind, payload: obj)
        }
        if obj.count == 1, let (kind, value) = obj.first, let payload = value as? [String: Any] {
            return decodePayload(kind: kind, payload: payload)
        }
        return nil
    }

    private static func decodePayload(kind: String, payload: [String: Any]) -> ShareCardBlock? {
        switch kind {
        case "markdown":
            guard let text = payload["text"] as? String else { return nil }
            return .markdown(text: text)
        case "metrics":
            let cols = (payload["columns"] as? Int) ?? 2
            guard let rawItems = payload["items"] as? [[String: Any]] else { return nil }
            let items: [ShareCardMetricItem] = rawItems.compactMap { row in
                guard let label = row["label"] as? String,
                      let value = row["value"] as? String else { return nil }
                let delta = row["delta"] as? String
                let tone = ShareCardMetricTone(rawValue: (row["tone"] as? String) ?? "neutral") ?? .neutral
                return ShareCardMetricItem(label: label, value: value, delta: delta, tone: tone)
            }
            return .metrics(columns: max(1, min(4, cols)), items: items)
        case "choices":
            guard let id = payload["id"] as? String,
                  let prompt = payload["prompt"] as? String,
                  let options = payload["options"] as? [String] else { return nil }
            let multi = (payload["multiSelect"] as? Bool) ?? (payload["multi_select"] as? Bool) ?? false
            return .choices(id: id, prompt: prompt, options: options, multiSelect: multi)
        case "yesNo", "yes_no":
            guard let id = payload["id"] as? String,
                  let prompt = payload["prompt"] as? String else { return nil }
            let yes = (payload["yesLabel"] as? String) ?? (payload["yes_label"] as? String) ?? VeilLabels.string("share.yes")
            let no = (payload["noLabel"] as? String) ?? (payload["no_label"] as? String) ?? VeilLabels.string("share.no")
            return .yesNo(id: id, prompt: prompt, yesLabel: yes, noLabel: no)
        case "attachment":
            guard let path = payload["path"] as? String else { return nil }
            let mediaType = (payload["mediaType"] as? String) ?? (payload["media_type"] as? String) ?? "application/octet-stream"
            let caption = payload["caption"] as? String
            return .attachment(path: path, mediaType: mediaType, caption: caption)
        case "localhostPreview", "localhost_preview":
            guard let port = payload["port"] as? Int, (1...65_535).contains(port) else { return nil }
            let path = payload["path"] as? String
            let title = payload["title"] as? String
            return .localhostPreview(port: port, path: path, title: title)
        default:
            return nil
        }
    }
}

/// Interactive review / inbox share card rendered with safe allowlisted SwiftUI blocks.
public struct ShareCardView: View {
    public let card: VPShareCard
    public let onAnswer: (_ text: String, _ data: [String: [String]], _ dismiss: Bool) -> Void

    @State private var selections: [String: Set<String>] = [:]
    @State private var replyText = ""

    public init(
        card: VPShareCard,
        onAnswer: @escaping (_ text: String, _ data: [String: [String]], _ dismiss: Bool) -> Void
    ) {
        self.card = card
        self.onAnswer = onAnswer
    }

    public var body: some View {
        let blocks = ShareCardParser.decodeBlocks(from: card.blocksJson)
        let isAnswered = card.status != "open"

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: card.title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if !card.contentDigest.isEmpty {
                    Text(verbatim: String(card.contentDigest.prefix(8)))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                Text(statusKey, bundle: .module)
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(VeilTheme.codeBackground, in: Capsule())
            }

            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block, disabled: isAnswered)
            }

            if !isAnswered {
                HStack(spacing: 8) {
                    TextField(text: $replyText) {
                        Text("share.reply.placeholder", bundle: .module)
                    }
                    .textFieldStyle(.roundedBorder)

                    Button {
                        let mapped = selections.mapValues { Array($0).sorted() }
                        onAnswer(replyText, mapped, false)
                    } label: {
                        Text("share.submit", bundle: .module)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        onAnswer("", [:], true)
                    } label: {
                        Text("share.dismiss", bundle: .module)
                    }
                    .buttonStyle(.bordered)
                }
            } else if !card.answerText.isEmpty {
                Text(verbatim: card.answerText)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(12)
        .background(VeilTheme.codeBackground.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(VeilTheme.separator, lineWidth: 1)
        )
    }

    private var statusKey: LocalizedStringKey {
        switch card.status {
        case "answered": "share.status.answered"
        case "dismissed": "share.status.dismissed"
        default: "share.status.open"
        }
    }

    @ViewBuilder
    private func blockView(_ block: ShareCardBlock, disabled: Bool) -> some View {
        switch block {
        case let .markdown(text):
            Text(verbatim: text)
                .font(.system(size: 12))
                .textSelection(.enabled)
        case let .metrics(columns, items):
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.label)
                            .font(.system(size: 10))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text(verbatim: item.value)
                            .font(.system(size: 14, weight: .semibold).monospacedDigit())
                        if let delta = item.delta, !delta.isEmpty {
                            Text(verbatim: delta)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(metricColor(item.tone))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        case let .choices(id, prompt, options, multiSelect):
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: prompt)
                    .font(.system(size: 12, weight: .medium))
                HStack(spacing: 6) {
                    ForEach(options, id: \.self) { option in
                        let selected = selections[id]?.contains(option) ?? false
                        Button {
                            var current = selections[id] ?? []
                            if multiSelect {
                                if selected { current.remove(option) } else { current.insert(option) }
                            } else {
                                current = selected ? [] : [option]
                            }
                            selections[id] = current
                        } label: {
                            Text(verbatim: option)
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .tint(selected ? .accentColor : .secondary)
                        .disabled(disabled)
                    }
                }
            }
        case let .yesNo(id, prompt, yesLabel, noLabel):
            HStack(spacing: 8) {
                Text(verbatim: prompt)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Button {
                    selections[id] = [yesLabel]
                    onAnswer(yesLabel, selections.mapValues { Array($0).sorted() }, false)
                } label: {
                    Text(verbatim: yesLabel)
                }
                .buttonStyle(.borderedProminent)
                .disabled(disabled)

                Button {
                    selections[id] = [noLabel]
                    onAnswer(noLabel, selections.mapValues { Array($0).sorted() }, false)
                } label: {
                    Text(verbatim: noLabel)
                }
                .buttonStyle(.bordered)
                .disabled(disabled)
            }
        case let .attachment(path, mediaType, caption):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11))
                    Text(verbatim: URL(fileURLWithPath: path).lastPathComponent)
                        .font(.system(size: 12, weight: .medium))
                    Text(verbatim: mediaType)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                if let caption, !caption.isEmpty {
                    Text(verbatim: caption)
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
        case let .localhostPreview(port, path, title):
            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.system(size: 11))
                Text(verbatim: title ?? "http://localhost:\(port)\(path ?? "")")
                    .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    private func metricColor(_ tone: ShareCardMetricTone) -> Color {
        switch tone {
        case .positive: .green
        case .negative: .red
        case .neutral: VeilTheme.secondaryText
        }
    }
}
