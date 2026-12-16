import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct SubagentsPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.scenePhase) private var phase
    @AppStorage("subagents.showTimeline") private var showTimeline = true
    let children: [VPThreadSummary]
    let nativeChildren: [VPItem]
    let turns: [VPTurn]
    let isActive: Bool

    private func sections(at date: Date) -> [SubagentTimeline] {
        SubagentTimeline.sections(native: nativeChildren, turns: turns, delegated: children,
                                  nowMs: Int64(date.timeIntervalSince1970 * 1000))
    }

    var body: some View {
        if children.isEmpty && nativeChildren.isEmpty {
            InspectorMessage(icon: Inspector.subagents.icon, title: "inspector.subagents.empty.title", message: "inspector.subagents.empty.message")
        } else {
            VStack(spacing: 0) {
                Picker("subagents.timeline.layout", selection: $showTimeline) {
                    Text("subagents.timeline.chart").tag(true)
                    Text("subagents.timeline.list").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                Divider()
                if showTimeline {
                    let current = sections(at: .now)
                    if isActive && phase == .active && current.contains(where: \.isLive) {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            chart(sections(at: context.date))
                        }
                    } else {
                        chart(current)
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(nativeChildren, id: \.id) { nativeRow($0, band: nil) }
                            ForEach(children, id: \.id) { threadRow($0, band: nil) }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func chart(_ groups: [SubagentTimeline]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(groups) { group in
                    SubagentScale(group: group)
                    ForEach(group.lanes) { lane in
                        let band = SubagentBand(interval: lane.interval, bounds: group.bounds, live: lane.isLive)
                        switch lane.child {
                        case let .native(item):
                            nativeRow(item, band: band)
                        case let .delegated(thread):
                            threadRow(thread, band: band)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("inspector.subagents.timeline")
    }

    @ViewBuilder private func nativeRow(_ item: VPItem, band: SubagentBand?) -> some View {
        NativeSubagentRow(item: item, band: band) { before in
            try await host.request(.itemBody, VPItemBodyRequest.with {
                $0.itemID = item.id
                $0.subagentContext = true
                $0.beforeStep = before
            })
        }
        Divider().padding(.leading, 14)
    }

    private func threadRow(_ child: VPThreadSummary, band: SubagentBand?) -> some View {
        Button { window.go(.thread(child.id)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    AgentLogo(child.driver, size: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: VeilLabels.title(child)).font(.system(size: 12.5)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
                        let summary = [child.roleID, child.selection.model, child.usedFallback ? String(localized: "orchestration.fallback") : "",
                                       VeilLabels.status(child.status)].filter { !$0.isEmpty }.joined(separator: " · ")
                        Text(verbatim: summary).lineLimit(1).font(.system(size: 11)).foregroundStyle(VeilTheme.tertiaryText)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(VeilTheme.tertiaryText)
                }
                if let band { band.tintColor(child.status.tint) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
    }
}

private struct SubagentScale: View {
    let group: SubagentTimeline

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Group {
                    if group.id == .delegated {
                        Text("subagents.timeline.delegated")
                    } else if let turn = group.turn, turn.ordinal > 0 {
                        Text("subagents.timeline.turn \(Int(turn.ordinal))")
                    } else {
                        Text("subagents.timeline.native")
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                Spacer(minLength: 0)
                if group.peak > 0 {
                    Text("subagents.timeline.peak \(group.peak)")
                        .foregroundStyle(VeilTheme.link)
                }
            }
            if group.parallelMs > 0 {
                Text("subagents.timeline.overlap \(SubagentBand.duration(group.parallelMs))")
            }
            if let turn = group.turn {
                if turn.status == .waitingRequest {
                    Label("subagents.timeline.waiting", systemImage: "pause.circle").foregroundStyle(VeilTheme.warning)
                }
                if turn.hasUsage {
                    Text("subagents.timeline.turnTokens \(TokenFormat.compact(TokenFormat.totalTokens(turn.usage)))")
                }
            }
            if let bounds = group.bounds {
                HStack(spacing: 4) {
                    Text(Date(timeIntervalSince1970: Double(bounds.lowerBound) / 1000), format: .dateTime.hour().minute().second())
                    Spacer(minLength: 0)
                    Text(verbatim: SubagentBand.duration(bounds.upperBound - bounds.lowerBound))
                    Spacer(minLength: 0)
                    Text(Date(timeIntervalSince1970: Double(bounds.upperBound) / 1000), format: .dateTime.hour().minute().second())
                }
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(VeilTheme.secondaryText.opacity(0.06))
        .help(Text("subagents.timeline.help"))
        .accessibilityElement(children: .combine)
    }
}

/// Every row is inset by the same amount so equal timestamps line up.
struct SubagentBand: View {
    let interval: Range<Int64>?
    let bounds: Range<Int64>?
    let live: Bool
    private var color: Color = VeilTheme.link

    init(interval: Range<Int64>?, bounds: Range<Int64>?, live: Bool) {
        self.interval = interval
        self.bounds = bounds
        self.live = live
    }

    func tintColor(_ color: Color) -> Self {
        var copy = self
        copy.color = color
        return copy
    }

    static func duration(_ ms: Int64) -> String {
        let value = Duration.milliseconds(ms)
        if ms < 1000 { return value.formatted(.units(allowed: [.milliseconds], width: .narrow)) }
        return value.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    var body: some View {
        if let interval, let bounds {
            let from = interval.lowerBound - bounds.lowerBound
            let elapsed = interval.upperBound - interval.lowerBound
            let label = Text("subagents.timeline.offset \(Self.duration(from)) \(Self.duration(elapsed))")
            GeometryReader { proxy in
                let width = max(0, proxy.size.width)
                let scale = width / CGFloat(max(1, bounds.upperBound - bounds.lowerBound))
                let bar = min(width, max(3, CGFloat(elapsed) * scale))
                let left = min(width - bar, CGFloat(from) * scale)
                ZStack(alignment: .leading) {
                    Capsule().fill(VeilTheme.secondaryText.opacity(0.12))
                    Capsule().fill(color.opacity(live ? 0.95 : 0.72))
                        .frame(width: bar)
                        .offset(x: left)
                }
            }
            .frame(height: 7)
            .padding(.vertical, 3)
            .help(label)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        } else {
            Text("subagents.timeline.missing")
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
    }
}
