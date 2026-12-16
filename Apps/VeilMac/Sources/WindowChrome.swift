import AppKit
import SwiftUI
import VeilUI

/// Where the window's traffic lights sit, so the custom top bars line up with
/// them on every macOS version (their size and inset changed in macOS 26).
struct WindowChrome: Equatable {
    /// Space to leave at the leading edge of the top-left bar.
    var leadingInset: CGFloat = 80
    /// Height of a top bar whose vertical center matches the traffic lights.
    var barHeight: CGFloat = 40
    /// Height of the window's titlebar region when using full-size content view.
    var titlebarHeight: CGFloat = 0
}

private struct WindowChromeKey: EnvironmentKey {
    static let defaultValue = WindowChrome()
}

extension EnvironmentValues {
    var windowChrome: WindowChrome {
        get { self[WindowChromeKey.self] }
        set { self[WindowChromeKey.self] = newValue }
    }
}

private struct IsSecondarySplitPaneKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var isSecondarySplitPane: Bool {
        get { self[IsSecondarySplitPaneKey.self] }
        set { self[IsSecondarySplitPaneKey.self] = newValue }
    }
}

/// Configures the hosting window (transparent title bar over full-size
/// content) and reports the traffic-light metrics whenever they can change.
struct WindowChromeReader: NSViewRepresentable {
    @Binding var chrome: WindowChrome
    var tabbingMode: NSWindow.TabbingMode = .preferred
    var windowTitle: String? = nil
    var ensureResizable: Bool = false
    var clearsToolbar: Bool = false

    func makeNSView(context: Context) -> ChromeProbeView {
        let view = ChromeProbeView()
        view.report = { next in
            if chrome != next { chrome = next }
        }
        view.tabbingMode = tabbingMode
        view.windowTitle = windowTitle
        view.ensureResizable = ensureResizable
        view.clearsToolbar = clearsToolbar
        return view
    }

    func updateNSView(_ view: ChromeProbeView, context: Context) {
        view.report = { next in
            if chrome != next { chrome = next }
        }
        view.tabbingMode = tabbingMode
        view.windowTitle = windowTitle
        view.ensureResizable = ensureResizable
        view.clearsToolbar = clearsToolbar
        view.applyWindowStyle()
    }
}

final class ChromeProbeView: NSView {
    var report: ((WindowChrome) -> Void)?
    var tabbingMode: NSWindow.TabbingMode = .preferred
    var windowTitle: String?
    var ensureResizable: Bool = false
    var clearsToolbar: Bool = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        guard let window else { return }
        applyWindowStyle()
        let names: [Notification.Name] = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification,
                                          NSWindow.didChangeBackingPropertiesNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.measure() }
            }
        }
        Task { @MainActor [weak self] in
            self?.applyWindowStyle()
            self?.measure()
        }
    }

    @MainActor
    func applyWindowStyle() {
        guard let window else { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.styleMask.insert(.fullSizeContentView)
        window.backgroundColor = VeilTheme.backgroundColor
        // MAC-01: main windows may merge into tabs as the system offers.
        window.tabbingMode = tabbingMode
        if ensureResizable {
            window.styleMask.insert(.resizable)
        }
        if clearsToolbar, window.toolbar != nil {
            window.toolbar = nil
        }
        if let windowTitle, window.title != windowTitle {
            window.title = windowTitle
        }
    }

    private func measure() {
        guard let window else { return }
        if window.styleMask.contains(.fullScreen) {
            report?(WindowChrome(leadingInset: 12, barHeight: 40, titlebarHeight: 0))
            return
        }
        guard let close = window.standardWindowButton(.closeButton) else { return }
        let trailingButton = window.standardWindowButton(.zoomButton) ?? window.standardWindowButton(.miniaturizeButton) ?? close
        let closeFrame = close.convert(close.bounds, to: nil)
        let trailingFrame = trailingButton.convert(trailingButton.bounds, to: nil)
        let centerFromTop = window.frame.height - closeFrame.midY
        let titlebarHeight = max(0, (window.frame.height - window.contentLayoutRect.maxY).rounded())
        report?(
            WindowChrome(
                leadingInset: (trailingFrame.maxX + 14).rounded(),
                barHeight: max(36, (centerFromTop * 2).rounded()),
                titlebarHeight: titlebarHeight
            )
        )
    }
}

/// Captures the window a WindowModel belongs to and registers it, so menu
/// commands and notification clicks reach one window rather than every one.
struct WindowAccessor: NSViewRepresentable {
    let model: WindowModel

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        Task { @MainActor in attach(view) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        Task { @MainActor in attach(view) }
    }

    @MainActor private func attach(_ view: NSView) {
        guard let window = view.window else { return }
        if model.nsWindow !== window { model.nsWindow = window }
        WindowRegistry.register(model)
    }
}

/// Empty top-bar space that moves the window like a title bar, and zooms or
/// minimizes on double-click as the user chose in System Settings.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 else {
                window?.performDrag(with: event)
                return
            }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "Minimize": window?.performMiniaturize(nil)
            case "None": break
            default: window?.performZoom(nil)
            }
        }
    }
}

/// A borderless icon button for top bars and the rail.
struct ChromeButton: View {
    let systemImage: String
    let help: LocalizedStringKey
    var active = false
    let action: () -> Void

    init(_ systemImage: String, help: LocalizedStringKey, active: Bool = false, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.help = help
        self.active = active
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .regular))
                .frame(width: 28, height: 26)
                .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
                .background(active ? VeilTheme.rowSelected : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }
}

/// Subtle hover and press feedback for chrome buttons.
struct HoverHighlightStyle: ButtonStyle {
    var cornerRadius: CGFloat = 7
    var disabledOpacity: Double = 0.35
    func makeBody(configuration: Configuration) -> some View {
        HoverHighlightLabel(configuration: configuration, cornerRadius: cornerRadius, disabledOpacity: disabledOpacity)
    }
}

private struct HoverHighlightLabel: View {
    let configuration: ButtonStyleConfiguration
    let cornerRadius: CGFloat
    let disabledOpacity: Double
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .background(hovering && isEnabled ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : disabledOpacity)
            .onHover { hovering = $0 }
    }
}

/// A localized action shared by the inspector and browser toolbars.
struct RoundToolbarButton: View {
    let icon: String
    let help: LocalizedStringKey
    var diameter: CGFloat = 28
    var filled = false
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: diameter < 26 ? 11 : 12.5, weight: diameter < 28 ? .medium : .regular))
                .frame(width: diameter, height: max(26, diameter))
                .contentShape(Rectangle())
        }
        .buttonStyle(RoundToolbarButtonStyle(filled: filled, selected: selected))
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }
}

/// Round toolbar controls keep the same silhouette and hit area through
/// hover, press and selection. Draw a single background behind the glyph.
struct RoundToolbarButtonStyle: ButtonStyle {
    var filled = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        RoundLabel(configuration: configuration, filled: filled, selected: selected)
    }

    private struct RoundLabel: View {
        let configuration: ButtonStyleConfiguration
        let filled: Bool
        let selected: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false

        private var fill: Color {
            if selected { return VeilTheme.link.opacity(configuration.isPressed ? 0.22 : hovering ? 0.17 : 0.12) }
            if enabled && configuration.isPressed { return VeilTheme.rowSelected }
            if enabled && hovering { return VeilTheme.rowHover }
            return filled ? VeilTheme.surface : .clear
        }

        var body: some View {
            configuration.label
                .foregroundStyle(selected ? VeilTheme.link : (hovering && enabled ? VeilTheme.primaryText : VeilTheme.secondaryText))
                .background(fill, in: Circle())
                .contentShape(.focusEffect, Circle())
                .opacity(enabled ? 1 : 0.35)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onHover { hovering = $0 }
        }
    }
}

/// A 1pt border-flush separator that smoothly illuminates with a layered halo
/// when its resizable handle is hovered or dragged.
struct GlowingBorderLine: View {
    let intensity: Double
    var showsRestingLine: Bool = true
    var verticalInset: CGFloat = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var clampedIntensity: Double { min(max(intensity, 0), 1) }

    var body: some View {
        let isDark = colorScheme == .dark
        let coreColor = isDark ? VeilTheme.link : VeilTheme.badge
        let glowColor = isDark ? VeilTheme.badge : VeilTheme.link
        let edgeMask = LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .white, location: 0.06),
                .init(color: .white, location: 0.94),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        let coreGradient = LinearGradient(
            stops: [
                .init(color: coreColor.opacity(0.35), location: 0),
                .init(color: coreColor, location: 0.05),
                .init(color: coreColor, location: 0.95),
                .init(color: coreColor.opacity(0.35), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        let specularGradient = LinearGradient(
            stops: [
                .init(color: Color.white.opacity(0.35 * (isDark ? 0.35 : 0.12)), location: 0),
                .init(color: Color.white.opacity(isDark ? 0.35 : 0.12), location: 0.05),
                .init(color: Color.white.opacity(isDark ? 0.35 : 0.12), location: 0.95),
                .init(color: Color.white.opacity(0.35 * (isDark ? 0.35 : 0.12)), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )

        ZStack {
            if showsRestingLine {
                Rectangle()
                    .fill(VeilTheme.separator)
                    .frame(width: 1)
            }
            ZStack {
                Rectangle()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: glowColor.opacity(isDark ? 0.10 : 0.06), location: 0.25),
                                .init(color: glowColor.opacity(isDark ? 0.28 : 0.16), location: 0.5),
                                .init(color: glowColor.opacity(isDark ? 0.10 : 0.06), location: 0.75),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 13)
                    .mask(edgeMask)

                Rectangle()
                    .fill(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: glowColor.opacity(isDark ? 0.45 : 0.28), location: 0.5),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 5)
                    .mask(edgeMask)

                Rectangle()
                    .fill(coreGradient)
                    .frame(width: 1)
                    .overlay {
                        Rectangle()
                            .fill(specularGradient)
                            .frame(width: 1)
                    }
                    .shadow(color: glowColor.opacity(isDark ? 0.85 : 0.55), radius: 2, x: 0, y: 0)
            }
            .opacity(clampedIntensity)
        }
        .frame(width: 1)
        .padding(.vertical, verticalInset)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: clampedIntensity)
        .allowsHitTesting(false)
    }
}

/// Drag to resize a column; the width is a device preference. A handle on a
/// column's leading edge grows the column when dragged to the left.
struct ResizeHandle: View {
    @Binding var width: Double
    let range: ClosedRange<CGFloat>
    var growsLeading = false
    var showsRestingLine = false
    @State private var origin: CGFloat?
    @State private var hovering = false
    @State private var cursorPushed = false

    private var isResizable: Bool { range.lowerBound < range.upperBound }

    private var activeIntensity: Double {
        guard isResizable else { return 0 }
        return (origin != nil || hovering) ? 1.0 : 0
    }

    var body: some View {
        ZStack {
            GlowingBorderLine(intensity: activeIntensity, showsRestingLine: showsRestingLine)
            Color.clear
                .frame(width: 7)
                .contentShape(Rectangle())
        }
        .frame(width: 7)
        .onHover { inside in
            let active = inside && isResizable
            hovering = active
            if active, !cursorPushed {
                NSCursor.resizeLeftRight.push()
                cursorPushed = true
            } else if !active, cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .onChange(of: isResizable) { _, resizable in
            if !resizable {
                hovering = false
                origin = nil
                if cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    // A smaller window may have clamped the saved width.
                    // Start the drag at the visible edge, not the saved one.
                    let start = origin ?? min(max(CGFloat(width), range.lowerBound), range.upperBound)
                    if origin == nil { origin = start }
                    let delta = growsLeading ? -value.translation.width : value.translation.width
                    width = Double(min(max(start + delta, range.lowerBound), range.upperBound))
                }
                .onEnded { _ in origin = nil }
        )
        .allowsHitTesting(isResizable)
    }
}
