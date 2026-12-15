import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// THR-14. The ring and the popover always describe the same session reading.
struct ContextUsageButton: View {
    let usage: VPContextUsage
    var showsTitle = false
    @State private var showing = false

    private var tint: Color {
        if usage.windowTokens > 0, usage.usedTokens >= usage.windowTokens { return VeilTheme.danger }
        if usage.autoCompactTokens > 0, usage.usedTokens >= usage.autoCompactTokens { return VeilTheme.warning }
        return VeilTheme.link
    }

    private var value: Text {
        guard let fraction = usage.fractionUsed else {
            return Text(verbatim: usage.usedTokens.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))))
        }
        // Don't round a nonempty session to zero or a nearly full one to full.
        if fraction > 0, fraction < 0.01 { return Text("composer.context.less_than \(0.01.formatted(.percent))") }
        if fraction > 0.99, fraction < 1 { return Text("composer.context.more_than \(0.99.formatted(.percent))") }
        if fraction > 1 { return Text("composer.context.more_than \(1.0.formatted(.percent))") }
        return Text(verbatim: fraction.formatted(.percent.precision(.fractionLength(0))))
    }

    private var summary: Text {
        guard usage.windowTokens > 0 else { return tokens(usage.usedTokens) }
        return Text("composer.context.accessible \(usage.usedTokens.formatted()) \(usage.windowTokens.formatted())")
    }

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 5) {
                if let fraction = usage.fractionUsed {
                    ring(fraction, lineWidth: 2.2)
                        .frame(width: 13, height: 13)
                } else {
                    Image(systemName: "circle.dashed").font(.system(size: 14))
                }
                if showsTitle {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Text("composer.context.title")
                            value
                        }.fixedSize()
                        value.fixedSize()
                    }
                    .font(.system(size: 12, weight: .medium)).monospacedDigit()
                } else {
                    value.font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
            }
            .foregroundStyle(showing ? VeilTheme.primaryText : VeilTheme.composerSecondaryText)
            .padding(.horizontal, 7)
            .frame(height: 28)
            .background(showing ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .fixedSize(horizontal: !showsTitle, vertical: true)
        .buttonStyle(HoverHighlightStyle())
        .help(Text("composer.context.help"))
        .accessibilityIdentifier("composer.context")
        .accessibilityLabel(Text("composer.context.title"))
        .accessibilityValue(summary)
        .popover(isPresented: $showing, arrowEdge: .bottom) { details }
    }

    private func ring(_ fraction: Double, lineWidth: CGFloat) -> some View {
        Circle()
            .stroke(VeilTheme.primaryText.opacity(0.13), lineWidth: lineWidth)
            .overlay {
                if fraction > 0 {
                    Circle().trim(from: 0, to: min(1, fraction))
                        .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let fraction = usage.fractionUsed, let remaining = usage.remainingTokens {
                HStack(spacing: 18) {
                    ring(fraction, lineWidth: 5.5)
                        .frame(width: 64, height: 64)
                        .overlay {
                            VStack(spacing: 1) {
                                value.font(.system(size: 17, weight: .semibold, design: .rounded))
                                    .lineLimit(1).minimumScaleFactor(0.72)
                                Text("composer.context.used").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                            .padding(5)
                        }
                        .padding(3)
                        .accessibilityElement(children: .combine)
                    if usage.usedTokens > usage.windowTokens {
                        headline(Text("composer.context.over"), count: usage.usedTokens - usage.windowTokens)
                    } else {
                        headline(Text("composer.context.remaining"), count: remaining)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    headline(Text("composer.context.title"), count: usage.usedTokens)
                    Text("composer.context.no_window").font(.callout).foregroundStyle(.secondary)
                }
            }
            if usage.windowTokens > 0 || usage.autoCompactTokens > 0 {
                Divider()
                VStack(spacing: 9) {
                    if usage.windowTokens > 0 {
                        row(Text("composer.context.used"), count: usage.usedTokens)
                        row(Text("composer.context.window"), count: usage.windowTokens)
                    }
                    if usage.autoCompactTokens > 0 {
                        row(Text("composer.context.compact"), count: usage.autoCompactTokens)
                    }
                }
            }
            if let date = usage.reportedAt {
                let timestamp = date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
                HStack(spacing: 5) {
                    Image(systemName: "clock").accessibilityHidden(true)
                    Text("composer.context.updated \(timestamp)")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .help(date.formatted(date: .long, time: .standard))
            }
        }
        .monospacedDigit()
        .padding(18)
        .frame(width: 286, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(VeilTheme.background.opacity(0.94))
    }

    private func headline(_ title: Text, count: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title.font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: count.formatted())
                    .font(.system(size: 23, weight: .semibold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text("composer.context.unit").font(.callout).foregroundStyle(.secondary).fixedSize()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(tokens(count))
    }

    private func row(_ title: Text, count: UInt64) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            title.foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(verbatim: count.formatted()).fontWeight(.medium)
        }
        .font(.system(size: 13))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(tokens(count))
    }

    private func tokens(_ count: UInt64) -> Text {
        Text("composer.context.tokens \(count.formatted())")
    }
}
