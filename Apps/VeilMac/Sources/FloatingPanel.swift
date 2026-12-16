import AppKit
import Observation
import SwiftUI

/// Open state of a floating panel, shared by the button that opens it and
/// the panel window itself.
@MainActor @Observable
final class PanelPresentation {
    var isOpen = false
    /// Set by explicit closes (Return, Esc, a double-click): give the parent window its focus back.
    @ObservationIgnored var returnFocus = false
    @ObservationIgnored private var closedAt = Date.distantPast

    /// A click elsewhere closes the panel on mouse-down; when that click is on
    /// the opening button, its action must not reopen it right away.
    func toggle() {
        if isOpen {
            isOpen = false
        } else if Date().timeIntervalSince(closedAt) > 0.3 {
            isOpen = true
        }
    }

    func dismiss(returningFocus: Bool = false) {
        guard isOpen else { return }
        returnFocus = returningFocus
        isOpen = false
        closedAt = Date()
    }
}

enum PanelPlacement {
    case trailing
    case outsideComposer(minHeight: CGFloat)
    case centeredAbove(minHeight: CGFloat)
}

/// A floating glass panel above its anchor, with no arrow. Liquid Glass on macOS
/// 26 and later, the menu material before (architecture §3.4). It closes when
/// it loses focus, on Esc, and when the presentation closes.
struct FloatingPanel<Content: View>: NSViewRepresentable {
    let presentation: PanelPresentation
    let size: CGSize
    var placement: PanelPlacement = .trailing
    /// Passive panels never take key status: keystrokes stay in the view
    /// below, clicks still reach the rows. For the `@` completion (THR-04).
    var passive = false
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ anchor: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.presentation = presentation
        coordinator.placement = placement
        if presentation.isOpen {
            coordinator.show(AnyView(content()), size: size, anchor: anchor, passive: passive)
        } else {
            coordinator.close()
        }
    }

    static func dismantleNSView(_ anchor: NSView, coordinator: Coordinator) {
        coordinator.close()
        coordinator.presentation?.dismiss()
    }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        weak var presentation: PanelPresentation?
        var placement: PanelPlacement = .trailing
        private var panel: KeyPanel?
        private var hosting: NSHostingView<AnyView>?
        private weak var anchor: NSView?
        private var preferredSize: CGSize = .zero
        private var observers: [NSObjectProtocol] = []

        func show(_ content: AnyView, size: CGSize, anchor: NSView, passive: Bool = false) {
            self.anchor = anchor
            preferredSize = size
            if let hosting {
                hosting.rootView = content
                place()
                return
            }
            guard let parent = anchor.window else { return }
            let panel = KeyPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: passive ? [.borderless, .nonactivatingPanel] : [.borderless], backing: .buffered, defer: true)
            panel.passive = passive
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isMovable = false
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
            panel.delegate = self
            panel.onCancel = { [weak self] in self?.presentation?.dismiss(returningFocus: true) }

            let hosting = NSHostingView(rootView: content)
            hosting.sizingOptions = []
            panel.contentView = Self.background(around: hosting, size: size)
            self.panel = panel
            self.hosting = hosting

            parent.addChildWindow(panel, ordered: .above)
            place()
            panel.alphaValue = 0
            if passive { panel.orderFront(nil) } else { panel.makeKeyAndOrderFront(nil) }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                panel.animator().alphaValue = 1
            }, completionHandler: {
                // The shadow follows what the window shows, so take it once the
                // rounded glass is drawn; taken earlier it is a rectangle.
                MainActor.assumeIsolated { panel.invalidateShadow() }
            })
            DispatchQueue.main.async { panel.invalidateShadow() }
            // The button can move or change width without the window resizing.
            anchor.postsFrameChangedNotifications = true
            let changes: [(Notification.Name, AnyObject)] = [
                (NSView.frameDidChangeNotification, anchor), (NSWindow.didResizeNotification, parent),
                (NSWindow.didMoveNotification, parent), (NSWindow.didChangeScreenNotification, parent)
            ]
            observers = changes.map { name, object in
                NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                }
            } + [NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: parent, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.presentation?.dismiss() }
            }]
        }

        func close() {
            guard let panel else { return }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            panel.delegate = nil
            let parent = panel.parent
            let refocus = presentation?.returnFocus == true && panel.isKeyWindow
            self.panel = nil
            hosting = nil
            parent?.removeChildWindow(panel)
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.1
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    panel.orderOut(nil)
                    // Detach the content so its views let go of window-bound monitors.
                    panel.contentView = nil
                }
            })
            if refocus { parent?.makeKeyAndOrderFront(nil) }
        }

        func windowDidResignKey(_ notification: Notification) {
            // A click elsewhere, another window or another app: like a menu, it goes away.
            presentation?.dismiss()
        }

        func windowDidBecomeKey(_ notification: Notification) {
            // A passive panel must never end up key: clicks on it do not activate,
            // but hand key status straight back if one slips through.
            guard let panel, panel.passive, let parent = panel.parent else { return }
            parent.makeKeyAndOrderFront(nil)
        }

        private func place() {
            guard let panel, let anchor, let window = anchor.window else { return }
            let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
            let visible = window.screen?.visibleFrame ?? window.frame
            let gap: CGFloat = 8
            var size = preferredSize
            var origin = CGPoint(x: rect.maxX - size.width, y: rect.maxY + gap)
            if case let .centeredAbove(minHeight) = placement {
                origin.x = rect.midX - size.width / 2
                // Short screens can still fit the picker above the button by scrolling its lists.
                size.height = min(size.height, max(minHeight, visible.maxY - origin.y))
            }
            if case let .outsideComposer(minHeight) = placement {
                let above = visible.maxY - rect.maxY - 2 * gap
                let below = rect.minY - visible.minY - 2 * gap
                let useBelow = above < size.height && below > above
                size.height = min(size.height, max(minHeight, useBelow ? below : above))
                if useBelow { origin.y = rect.minY - gap - size.height }
                origin.y = min(max(origin.y, visible.minY + gap), visible.maxY - gap - size.height)
            }
            if origin.y + size.height > visible.maxY { origin.y = max(visible.minY, rect.minY - gap - size.height) }
            origin.x = min(max(origin.x, visible.minX + gap), visible.maxX - size.width - gap)
            let frame = CGRect(origin: origin, size: size)
            if panel.frame != frame { panel.setFrame(frame, display: true) }
        }

        private static func background(around content: NSView, size: CGSize) -> NSView {
            content.frame = CGRect(origin: .zero, size: size)
            content.autoresizingMask = [.width, .height]
            if #available(macOS 26, *) {
                let glass = NSGlassEffectView(frame: CGRect(origin: .zero, size: size))
                glass.cornerRadius = radius
                glass.contentView = content
                // Nothing may draw outside the rounded shape, or the window's
                // shadow and edge stay rectangular around it.
                clip(glass, radius: radius)
                clip(content, radius: radius)
                return glass
            }
            let material = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
            material.material = .menu
            material.blendingMode = .behindWindow
            material.state = .active
            material.maskImage = roundedMask(radius: 12)
            material.addSubview(content)
            clip(content, radius: 12)
            return material
        }

        private static var radius: CGFloat { 18 }

        private static func clip(_ view: NSView, radius: CGFloat) {
            view.wantsLayer = true
            view.layer?.cornerRadius = radius
            view.layer?.cornerCurve = .continuous
            view.layer?.masksToBounds = true
        }

        private static func roundedMask(radius: CGFloat) -> NSImage {
            let edge = radius * 2 + 1
            let image = NSImage(size: CGSize(width: edge, height: edge), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            image.resizingMode = .stretch
            return image
        }
    }
}

/// A borderless panel that takes keyboard focus, for text fields in it.
final class KeyPanel: NSPanel {
    var onCancel: (() -> Void)?
    var passive = false
    override var canBecomeKey: Bool { !passive }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
