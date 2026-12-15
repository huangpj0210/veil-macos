import AppKit
import SwiftUI
import VeilClientRuntime

/// MAC-01. Equal widths keep the destination under the pointer stable as page
/// titles, recording timers and terminal titles change during a swipe.
public struct InspectorTabLayout: Equatable {
    public static let gap: CGFloat = 4
    public static let minimumWidth: CGFloat = 96
    let count: Int
    let width: CGFloat

    public static func needsScrolling(count: Int, width: CGFloat) -> Bool {
        count > 1 && CGFloat(count) * (minimumWidth + gap) > width + gap
    }

    var tabWidth: CGFloat { min(136, width) }
    var stride: CGFloat { tabWidth + Self.gap }
    var limit: CGFloat { max(0, CGFloat(count) * stride - Self.gap - width) }

    func offset(at position: CGFloat) -> CGFloat {
        min(limit, max(0, position * stride - (width - tabWidth) / 2))
    }

    /// Keep a spare tab at each edge for short snap animations. Even a very
    /// large deck only needs to build the pills around the current viewport.
    func visibleRange(at position: CGFloat) -> Range<Int> {
        let left = offset(at: position)
        let start = max(0, Int(left / stride) - 1)
        let end = min(count, Int(ceil((left + width) / stride)) + 1)
        return start..<end
    }
}

/// No session changes during preview. Clamp each delta, so reversing at an
/// edge never requires paying back an overshoot.
struct InspectorTabSwipe: Equatable {
    private(set) var position: CGFloat?

    mutating func move(by points: CGFloat, from index: Int, layout: InspectorTabLayout) {
        guard layout.count > 1, points.isFinite else { return }
        let next = (position ?? CGFloat(index)) + points / layout.stride
        position = min(CGFloat(layout.count - 1), max(0, next))
    }

    var destination: Int? { position.map { Int($0.rounded()) } }

    mutating func finish(cancelled: Bool) -> Int? {
        defer { position = nil }
        return cancelled ? nil : destination
    }
}

/// The overflow viewport only. Commands and the new-tab button live outside
/// the clip so they stay available even when the last tab is off screen.
public struct InspectorTabStrip<Pill: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var swipe = InspectorTabSwipe()
    @State private var dragTranslation: CGFloat?
    @GestureState private var dragging = false

    private let tabs: [InspectorTab]
    private let active: Int
    private let select: (InspectorTab) -> Void
    private let pill: (InspectorTab) -> Pill

    public init(tabs: [InspectorTab], active: Int, select: @escaping (InspectorTab) -> Void,
                @ViewBuilder pill: @escaping (InspectorTab) -> Pill) {
        self.tabs = tabs
        self.active = active
        self.select = select
        self.pill = pill
    }

    public var body: some View {
        GeometryReader { proxy in
            let layout = InspectorTabLayout(count: tabs.count, width: proxy.size.width)
            let position = swipe.position ?? CGFloat(active)
            let offset = layout.offset(at: position)
            let range = layout.visibleRange(at: position)
            HStack(spacing: InspectorTabLayout.gap) {
                ForEach(tabs[range]) { tab in
                    pill(tab)
                        .frame(width: layout.tabWidth)
                        .overlay {
                            if let target = swipe.destination, target != active,
                               tabs.indices.contains(target), tab.id == tabs[target].id {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(VeilTheme.link.opacity(0.045))
                                    .strokeBorder(VeilTheme.link.opacity(0.5), lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
            .fixedSize()
            .offset(x: CGFloat(range.lowerBound) * layout.stride - offset)
            .frame(width: layout.width, height: proxy.size.height, alignment: .leading)
            .clipped()
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [offset > 0 ? .clear : .black, .black],
                                   startPoint: .leading, endPoint: .trailing).frame(width: 10)
                    Color.black
                    LinearGradient(colors: [.black, offset < layout.limit ? .clear : .black],
                                   startPoint: .leading, endPoint: .trailing).frame(width: 10)
                }
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { value in
                        let x = value.translation.width
                        swipe.move(by: (dragTranslation ?? 0) - x, from: active, layout: layout)
                        dragTranslation = x
                    }
                    .onEnded { _ in finish(cancelled: false) }
            )
            .overlay {
                TabWheelInput(
                    move: { delta in
                        guard !dragging else { return }
                        swipe.move(by: delta, from: active, layout: layout)
                    },
                    finish: { cancelled in
                        if !dragging { finish(cancelled: cancelled) }
                    },
                    step: layout.stride
                )
            }
        }
        .onChange(of: dragging) { _, value in
            if !value && dragTranslation != nil { finish(cancelled: true) }
        }
        .onChange(of: active) { finish(cancelled: true) }
        .onDisappear { finish(cancelled: true) }
    }

    private func finish(cancelled: Bool) {
        guard swipe.position != nil else { return }
        dragTranslation = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            if let index = swipe.finish(cancelled: cancelled), index != active, tabs.indices.contains(index) {
                select(tabs[index])
            }
        }
    }
}

/// Claim only scrolling inside this strip. All clicks, contextual menus and
/// accessibility actions still go to the original SwiftUI buttons.
private struct TabWheelInput: NSViewRepresentable {
    let move: (CGFloat) -> Void
    let finish: (Bool) -> Void
    let step: CGFloat

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) { view.input = self }

    final class Receiver: NSView {
        var input: TabWheelInput?
        private var idle: Task<Void, Never>?

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }

        override func scrollWheel(with event: NSEvent) {
            // Momentum follows finger lift on macOS. It must not select a
            // second destination after the physical gesture has already ended.
            guard event.momentumPhase.isEmpty, let input else { return }
            idle?.cancel()
            if event.phase.contains(.cancelled) {
                input.finish(true)
                return
            }
            let x = event.scrollingDeltaX
            let y = event.scrollingDeltaY
            // Only horizontal finger movement counts. Diagonal drift must
            // not move the preview backward near a change of direction.
            let delta = event.phase.isEmpty && abs(y) > abs(x) ? y : x
            if delta != 0 {
                input.move(event.hasPreciseScrollingDeltas ? -delta : (delta > 0 ? -input.step : input.step))
            }
            if event.phase.contains(.ended) {
                input.finish(false)
            } else if event.phase.isEmpty {
                // Conventional mice have no lift phase. Group fast wheel
                // ticks into a single selection once the wheel settles.
                idle = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
                    self?.input?.finish(false)
                }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { idle?.cancel() }
        }
    }
}
