import QuartzCore
import SwiftUI
import VeilProtocol

#if os(macOS)
import AppKit

/// The video layer, and a person's pointer and keyboard (§10.9). An input
/// method's composition stays here; only committed text goes to the page (I18N-07).
struct SurfaceVideo: NSViewRepresentable {
    let session: SurfaceSession
    let active: Bool

    func makeNSView(context: Context) -> SurfaceInputView {
        let view = SurfaceInputView(session: session)
        view.setActive(active)
        return view
    }
    func updateNSView(_ view: SurfaceInputView, context: Context) {
        view.attach(session)
        view.setActive(active)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SurfaceInputView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

final class SurfaceInputView: NSView, @preconcurrency NSTextInputClient {
    private static let disabledLayerActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "backgroundColor": NSNull(),
        "contents": NSNull(),
        "sublayers": NSNull(),
    ]

    var session: SurfaceSession
    private var marked = NSAttributedString()
    private var sentDown: [UInt16: (key: String, code: String, modifiers: UInt32)] = [:]
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []

    init(session: SurfaceSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layerContentsPlacement = .topLeft
        clipsToBounds = true
        layer?.masksToBounds = true
        layer?.actions = Self.disabledLayerActions
        wire(session)
    }

    override func makeBackingLayer() -> CALayer {
        let backing = CALayer()
        backing.masksToBounds = true
        backing.actions = Self.disabledLayerActions
        return backing
    }

    func attach(_ next: SurfaceSession) {
        guard session !== next else { return }
        session.onEdgeColor = nil
        session.layer.removeFromSuperlayer()
        session = next
        wire(next)
        reportContainer()
    }

    private func wire(_ target: SurfaceSession) {
        layer?.addSublayer(target.layer)
        updateBackdropColor()
        // Space a growing viewer uncovers takes the page's edge color (or theme backdrop in layer mode) until the next frame.
        target.onEdgeColor = { [weak self] _ in
            self?.updateBackdropColor()
        }
    }

    private func resolvedBackdropColor() -> CGColor {
        if let edge = session.edgeColor {
            return edge
        }
        var resolved = CGColor(gray: 1, alpha: 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = VeilTheme.backgroundColor.cgColor
        }
        return resolved
    }

    private func updateBackdropColor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = resolvedBackdropColor()
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackdropColor()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    override var acceptsFirstResponder: Bool { !isHidden }
    override var isFlipped: Bool { true }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { releasePressedKeys() }
        return resigned
    }

    func setActive(_ active: Bool) {
        let shouldHide = !active
        guard isHidden != shouldHide else { return }
        isHidden = shouldHide
        if shouldHide {
            releasePressedKeys()
            if window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        } else {
            reportContainer()
        }
    }

    private func reportContainer() {
        guard !isHidden, bounds.size.width > 0, bounds.size.height > 0 else { return }
        let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        session.containerChanged(bounds.size, scale: scale)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportContainer()
    }

    /// Called on every pass of a live resize, so the page follows the drag.
    override func layout() {
        super.layout()
        reportContainer()
    }

    private func removeWindowObservers() {
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObservers.removeAll()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { releasePressedKeys() }
        removeWindowObservers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        if let window {
            let resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.reportContainer()
                }
            }
            let resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releasePressedKeys()
                }
            }
            let resyncNames: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didEndLiveResizeNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ]
            windowObservers = [resizeObserver, resignObserver] + resyncNames.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, !self.isHidden else { return }
                        self.reportContainer()
                        self.session.resyncIfNeeded()
                    }
                }
            }
        }
        updateBackdropColor()
        reportContainer()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportContainer()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) | (flags.contains(.option) ? 4 : 0) | (flags.contains(.command) ? 8 : 0)
    }

    private func point(_ event: NSEvent, clamping: Bool = false) -> CGPoint? {
        let location = convert(event.locationInWindow, from: nil)
        return clamping ? session.clampedNormalized(location) : session.normalized(location)
    }

    private func pointer(_ event: NSEvent, _ phase: VPPointerPhase, button: UInt32) {
        let dragging = event.type == .leftMouseDragged || event.type == .rightMouseDragged || event.type == .otherMouseDragged
        guard let p = point(event, clamping: dragging || phase == .leave || phase == .up) else { return }
        session.send(.with {
            $0.pointer = .with {
                $0.phase = phase
                $0.x = Float(p.x)
                $0.y = Float(p.y)
                $0.button = button
                $0.clicks = UInt32(max(1, phase == .move ? 1 : event.clickCount))
                $0.modifiers = Self.modifiers(event.modifierFlags)
            }
        })
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); pointer(event, .down, button: 0) }
    override func mouseUp(with event: NSEvent) { pointer(event, .up, button: 0) }
    override func mouseDragged(with event: NSEvent) { pointer(event, .move, button: 0) }
    override func mouseMoved(with event: NSEvent) { pointer(event, .move, button: 0) }
    override func mouseExited(with event: NSEvent) { pointer(event, .leave, button: 0) }
    override func rightMouseDown(with event: NSEvent) { pointer(event, .down, button: 2) }
    override func rightMouseUp(with event: NSEvent) { pointer(event, .up, button: 2) }
    override func otherMouseDown(with event: NSEvent) { pointer(event, .down, button: 1) }
    override func otherMouseUp(with event: NSEvent) { pointer(event, .up, button: 1) }

    override func scrollWheel(with event: NSEvent) {
        guard let p = point(event) else { return }
        let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 40
        session.send(.with {
            $0.wheel = .with {
                $0.x = Float(p.x)
                $0.y = Float(p.y)
                $0.dx = Float(-event.scrollingDeltaX * factor)
                $0.dy = Float(-event.scrollingDeltaY * factor)
                $0.modifiers = Self.modifiers(event.modifierFlags)
            }
        })
    }

    static let named: [UInt16: (String, String)] = [
        36: ("Enter", "Enter"), 76: ("Enter", "NumpadEnter"), 48: ("Tab", "Tab"), 51: ("Backspace", "Backspace"), 53: ("Escape", "Escape"),
        117: ("Delete", "Delete"), 123: ("ArrowLeft", "ArrowLeft"), 124: ("ArrowRight", "ArrowRight"), 125: ("ArrowDown", "ArrowDown"),
        126: ("ArrowUp", "ArrowUp"), 115: ("Home", "Home"), 119: ("End", "End"), 116: ("PageUp", "PageUp"), 121: ("PageDown", "PageDown"), 49: (" ", "Space"),
        55: ("Meta", "MetaLeft"), 54: ("Meta", "MetaRight"), 56: ("Shift", "ShiftLeft"), 60: ("Shift", "ShiftRight"),
        59: ("Control", "ControlLeft"), 62: ("Control", "ControlRight"), 58: ("Alt", "AltLeft"), 61: ("Alt", "AltRight"),
        122: ("F1", "F1"), 120: ("F2", "F2"), 99: ("F3", "F3"), 118: ("F4", "F4"), 96: ("F5", "F5"), 97: ("F6", "F6"),
        98: ("F7", "F7"), 100: ("F8", "F8"), 101: ("F9", "F9"), 109: ("F10", "F10"), 103: ("F11", "F11"), 111: ("F12", "F12"),
    ]

    static let physicalCodes: [UInt16: String] = [
        0: "KeyA", 1: "KeyS", 2: "KeyD", 3: "KeyF", 4: "KeyH", 5: "KeyG", 6: "KeyZ", 7: "KeyX", 8: "KeyC", 9: "KeyV",
        11: "KeyB", 12: "KeyQ", 13: "KeyW", 14: "KeyE", 15: "KeyR", 16: "KeyY", 17: "KeyT", 31: "KeyO", 32: "KeyU",
        34: "KeyI", 35: "KeyP", 37: "KeyL", 38: "KeyJ", 40: "KeyK", 45: "KeyN", 46: "KeyM",
        18: "Digit1", 19: "Digit2", 20: "Digit3", 21: "Digit4", 23: "Digit5", 22: "Digit6", 26: "Digit7", 28: "Digit8",
        25: "Digit9", 29: "Digit0", 24: "Equal", 27: "Minus", 30: "BracketRight", 33: "BracketLeft", 39: "Quote",
        41: "Semicolon", 42: "Backslash", 43: "Comma", 44: "Slash", 47: "Period", 50: "Backquote",
        65: "NumpadDecimal", 67: "NumpadMultiply", 69: "NumpadAdd", 75: "NumpadDivide", 78: "NumpadSubtract", 81: "NumpadEqual",
        82: "Numpad0", 83: "Numpad1", 84: "Numpad2", 85: "Numpad3", 86: "Numpad4", 87: "Numpad5", 88: "Numpad6",
        89: "Numpad7", 91: "Numpad8", 92: "Numpad9",
    ]

    private func key(_ event: NSEvent, down: Bool) {
        let textualEvent = event.type == .keyDown || event.type == .keyUp
        let characters = textualEvent ? event.charactersIgnoringModifiers ?? "" : ""
        let produced = textualEvent ? event.characters ?? "" : ""
        let producedIsPrintable = produced.count == 1 && produced.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
        let keyCharacters = producedIsPrintable ? produced : characters
        let firstChar = characters.first
        let fallbackCode = characters.count == 1 && firstChar?.isASCII == true && firstChar?.isLetter == true ? "Key" + characters.uppercased() : ""
        let (key, code) = Self.named[event.keyCode] ?? (keyCharacters, Self.physicalCodes[event.keyCode] ?? fallbackCode)
        session.send(.with {
            $0.key = .with {
                $0.phase = down ? .down : .up
                $0.key = key
                $0.code = code
                $0.nativeKeyCode = UInt32(event.keyCode)
                $0.text = down && (event.keyCode == 36 || event.keyCode == 76) ? "\r" : ""
                $0.modifiers = Self.modifiers(event.modifierFlags)
            }
        })
        if down {
            sentDown[event.keyCode] = (key, code, Self.modifiers(event.modifierFlags))
        } else {
            sentDown.removeValue(forKey: event.keyCode)
        }
    }

    private func releasePressedKeys() {
        let pressed = sentDown
        sentDown.removeAll()
        for (keyCode, info) in pressed.sorted(by: { $0.key < $1.key }) {
            session.send(.with {
                $0.key = .with {
                    $0.phase = .up
                    $0.key = info.key
                    $0.code = info.code
                    $0.nativeKeyCode = UInt32(keyCode)
                    $0.modifiers = info.modifiers
                }
            })
        }
    }

    override func keyDown(with event: NSEvent) {
        key(event, down: true)
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        if sentDown[event.keyCode] != nil { key(event, down: false) }
    }

    override func flagsChanged(with event: NSEvent) {
        let flag: NSEvent.ModifierFlags?
        switch event.keyCode {
        case 54, 55: flag = .command
        case 56, 60: flag = .shift
        case 58, 61: flag = .option
        case 59, 62: flag = .control
        default: flag = nil
        }
        guard let flag else { return }
        let down = event.modifierFlags.contains(flag) ? sentDown[event.keyCode] == nil : false
        key(event, down: down)
    }

    static func applicationShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        let lower = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if ["q", "w", "h", "m", ","].contains(lower) { return true }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let command: NSEvent.ModifierFlags = [.command]
        let shiftCommand: NSEvent.ModifierFlags = [.shift, .command]
        let controlCommand: NSEvent.ModifierFlags = [.control, .command]
        let optionCommand: NSEvent.ModifierFlags = [.option, .command]
        switch lower {
        case "n":
            return flags == command || flags == shiftCommand
        case "b", "t":
            return flags == shiftCommand
        case "f", "\\":
            return flags == command
        case "s":
            return flags == controlCommand
        case "i":
            return flags == optionCommand
        default:
            return false
        }
    }

    /// Shortcuts such as Command-A go to the page while it has focus (except app-level shortcuts).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard session.personMayAct, window?.firstResponder === self,
              event.modifierFlags.contains(.command), event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }
        if Self.applicationShortcut(event) {
            return super.performKeyEquivalent(with: event)
        }
        key(event, down: true)
        key(event, down: false)
        return true
    }

    // NSTextInputClient: committed text goes to the page; marked text stays local.
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = NSAttributedString()
        guard !text.isEmpty else { return }
        session.send(.with { $0.text = .with { $0.text = text } })
    }

    override func doCommand(by selector: Selector) {}

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString) ?? NSAttributedString(string: (string as? String) ?? "")
    }

    func unmarkText() { marked = NSAttributedString() }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { marked.length > 0 ? NSRange(location: 0, length: marked.length) : NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { marked.length > 0 }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        window?.convertToScreen(convert(NSRect(x: bounds.midX, y: bounds.midY, width: 1, height: 20), to: nil)) ?? .zero
    }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}
#else
import UIKit

/// The video layer with touches mapped to the pointer (SRF-05).
struct SurfaceVideo: UIViewRepresentable {
    let session: SurfaceSession
    let active: Bool

    func makeUIView(context: Context) -> SurfaceTouchView {
        let view = SurfaceTouchView(session: session)
        view.setActive(active)
        return view
    }
    func updateUIView(_ view: SurfaceTouchView, context: Context) {
        view.attach(session)
        view.setActive(active)
    }
}

final class SurfaceTouchView: UIView {
    private var session: SurfaceSession

    init(session: SurfaceSession) {
        self.session = session
        super.init(frame: .zero)
        clipsToBounds = true
        wire(session)
    }

    func setActive(_ active: Bool) {
        let shouldHide = !active
        guard isHidden != shouldHide else { return }
        isHidden = shouldHide
        if !shouldHide, bounds.size.width > 0, bounds.size.height > 0 {
            session.containerChanged(bounds.size, scale: Double(traitCollection.displayScale))
        }
    }

    func attach(_ next: SurfaceSession) {
        guard session !== next else { return }
        session.onEdgeColor = nil
        session.layer.removeFromSuperlayer()
        session = next
        wire(next)
        next.containerChanged(bounds.size, scale: Double(traitCollection.displayScale))
    }

    private func wire(_ target: SurfaceSession) {
        layer.addSublayer(target.layer)
        updateBackdropColor()
        target.onEdgeColor = { [weak self] _ in
            self?.updateBackdropColor()
        }
    }

    private func updateBackdropColor() {
        let color = session.edgeColor ?? VeilTheme.backgroundColor.resolvedColor(with: traitCollection).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.backgroundColor = color
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !isHidden, bounds.size.width > 0, bounds.size.height > 0 else { return }
        session.containerChanged(bounds.size, scale: Double(traitCollection.displayScale))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isHidden, bounds.size.width > 0, bounds.size.height > 0 else { return }
        session.containerChanged(bounds.size, scale: Double(traitCollection.displayScale))
    }

    private func send(_ touches: Set<UITouch>, _ phase: VPPointerPhase) {
        guard let touch = touches.first, let p = session.normalized(touch.location(in: self)) else { return }
        session.send(.with {
            $0.pointer = .with {
                $0.phase = phase
                $0.x = Float(p.x)
                $0.y = Float(p.y)
                $0.clicks = 1
            }
        })
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { send(touches, .down) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { send(touches, .move) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { send(touches, .up) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { send(touches, .up) }
}
#endif
