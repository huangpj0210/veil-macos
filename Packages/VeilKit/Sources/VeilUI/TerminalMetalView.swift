#if os(macOS)
import AppKit
import os
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime

/// SwiftUI wrapper around the native `TerminalNSView` Metal terminal surface.
public struct MetalTerminalView: NSViewRepresentable {
    public let session: TerminalSession
    public let fontSize: CGFloat
    public let isActive: Bool
    public let focusToken: Int
    public let searchMatches: [TerminalSearchMatch]
    public let currentSearchIndex: Int
    public let scrollToMatchToken: Int
    public let onOpenURL: (String) -> Void
    public let onFindShortcut: () -> Void
    public let onFontSizeChange: (CGFloat) -> Void

    public init(
        session: TerminalSession,
        fontSize: CGFloat = 13,
        isActive: Bool = true,
        focusToken: Int = 0,
        searchMatches: [TerminalSearchMatch] = [],
        currentSearchIndex: Int = -1,
        scrollToMatchToken: Int = 0,
        onOpenURL: @escaping (String) -> Void = { _ in },
        onFindShortcut: @escaping () -> Void = {},
        onFontSizeChange: @escaping (CGFloat) -> Void = { _ in }
    ) {
        self.session = session
        self.fontSize = fontSize
        self.isActive = isActive
        self.focusToken = focusToken
        self.searchMatches = searchMatches
        self.currentSearchIndex = currentSearchIndex
        self.scrollToMatchToken = scrollToMatchToken
        self.onOpenURL = onOpenURL
        self.onFindShortcut = onFindShortcut
        self.onFontSizeChange = onFontSizeChange
    }

    public func makeNSView(context: Context) -> TerminalNSView {
        let view = TerminalNSView(session: session, fontSize: fontSize)
        view.onOpenURL = onOpenURL
        view.onFindShortcut = onFindShortcut
        view.onFontSizeChange = onFontSizeChange
        return view
    }

    public func updateNSView(_ view: TerminalNSView, context: Context) {
        view.onOpenURL = onOpenURL
        view.onFindShortcut = onFindShortcut
        view.onFontSizeChange = onFontSizeChange
        view.configure(
            session: session,
            fontSize: fontSize,
            isActive: isActive,
            focusToken: focusToken,
            searchMatches: searchMatches,
            currentSearchIndex: currentSearchIndex,
            scrollToMatchToken: scrollToMatchToken
        )
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: TerminalNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    public static func dismantleNSView(_ view: TerminalNSView, coordinator: ()) {
        view.teardown()
    }
}

private final class RenderSignal: Sendable {
    private let dirtyFlag = OSAllocatedUnfairLock(initialState: false)
    private let wakePending = OSAllocatedUnfairLock(initialState: false)
    private let onWake: @MainActor @Sendable () -> Void

    init(onWake: @escaping @MainActor @Sendable () -> Void) {
        self.onWake = onWake
    }

    func trigger() {
        dirtyFlag.withLock { $0 = true }
        let shouldWake = wakePending.withLock { pending -> Bool in
            guard !pending else { return false }
            pending = true
            return true
        }
        if shouldWake {
            let wake = onWake
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.wakePending.withLock { $0 = false }
                MainActor.assumeIsolated { wake() }
            }
        }
    }

    func consumeDirty() -> Bool {
        dirtyFlag.withLock { flag -> Bool in
            defer { flag = false }
            return flag
        }
    }

    var isDirty: Bool {
        dirtyFlag.withLock { $0 }
    }
}

/// Native AppKit view backed directly by `CAMetalLayer`, implementing `NSTextInputClient`
/// for CJK IME composition (I18N-07) and demand-driven 120Hz `CADisplayLink` rendering
/// with 0% idle CPU.
public final class TerminalNSView: NSView, @preconcurrency NSTextInputClient {
    var onOpenURL: ((String) -> Void)?
    var onFindShortcut: (() -> Void)?
    var onFontSizeChange: ((CGFloat) -> Void)?

    private var session: TerminalSession
    private let renderer: TerminalMetalRenderer?
    private var renderState = TerminalRenderState()
    private var fontSize: CGFloat
    private var isActive = true
    private var lastFocusToken = -1
    private var pendingFocus = false
    private var lastScrollMatchToken = -1

    private var displayLink: CADisplayLink?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private var renderSignal: RenderSignal?
    private var blinkTimer: Timer?
    private var scrollAccumulator: CGFloat = 0
    private var lastGridSize: (rows: Int, cols: Int) = (0, 0)
    private var markedTextStorage = NSMutableAttributedString()
    private var trackingArea: NSTrackingArea?
    private var isDraggingSelection = false
    private var hoveredURL: String?

    public init(session: TerminalSession, fontSize: CGFloat = 13) {
        self.session = session
        self.fontSize = fontSize
        self.renderer = TerminalMetalRenderer()
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL])
        self.renderSignal = RenderSignal { [weak self] in
            self?.wakeDisplayLink()
        }
        bindSession(session)
        syncPalette()
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        // DisplayLink & timers must be invalidated on main/lifecycle teardown.
    }

    public override func makeBackingLayer() -> CALayer {
        let metal = CAMetalLayer()
        metal.device = renderer?.device
        metal.pixelFormat = .bgra8Unorm
        metal.framebufferOnly = true
        metal.maximumDrawableCount = 3
        metal.displaySyncEnabled = true
        metal.isOpaque = true
        return metal
    }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { isActive && !isHidden }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            renderState.isFocused = true
            renderState.cursorBlinkOn = true
            session.sendFocus(true)
            updateBlinkTimer()
            scheduleRender()
        }
        return ok
    }

    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            renderState.isFocused = false
            session.sendFocus(false)
            updateBlinkTimer()
            scheduleRender()
        }
        return ok
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let window {
            syncPalette()
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.teardownDisplayLink()
                    self.setupDisplayLink()
                    self.updateDrawableMetrics()
                    self.scheduleRender()
                }
            }
            setupDisplayLink()
            updateDrawableMetrics()
            updateBlinkTimer()
            scheduleRender()
            requestFocusIfNeeded()
        } else {
            teardownDisplayLink()
            blinkTimer?.invalidate()
            blinkTimer = nil
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        setupDisplayLink()
        updateDrawableMetrics()
        scheduleRender()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        syncPalette()
        scheduleRender()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableMetrics()
        scheduleRender()
    }

    public override func layout() {
        super.layout()
        updateDrawableMetrics()
        scheduleRender()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func teardown() {
        session.setFrameDirtyHandler(nil)
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        teardownDisplayLink()
        blinkTimer?.invalidate()
        blinkTimer = nil
    }

    func configure(
        session newSession: TerminalSession,
        fontSize newFontSize: CGFloat,
        isActive newActive: Bool,
        focusToken: Int,
        searchMatches: [TerminalSearchMatch],
        currentSearchIndex: Int,
        scrollToMatchToken: Int
    ) {
        var needsDraw = false
        if session !== newSession {
            session.setFrameDirtyHandler(nil)
            session = newSession
            renderState.scrollOffset = 0
            renderState.selection = nil
            renderState.hoveredLinkRange = nil
            hoveredURL = nil
            lastGridSize = (0, 0)
            bindSession(newSession)
            syncPalette()
            updateDrawableMetrics()
            needsDraw = true
        }
        if abs(fontSize - newFontSize) > 0.05 {
            fontSize = newFontSize
            updateDrawableMetrics()
            needsDraw = true
        }
        if isActive != newActive {
            isActive = newActive
            isHidden = !newActive
            updateBlinkTimer()
            if newActive {
                updateDrawableMetrics()
                needsDraw = true
                requestFocusIfNeeded()
            } else {
                displayLink?.isPaused = true
                if window?.firstResponder === self {
                    window?.makeFirstResponder(nil)
                }
            }
        }
        if focusToken != lastFocusToken {
            lastFocusToken = focusToken
            if newActive {
                pendingFocus = true
                requestFocusIfNeeded()
            }
        }
        if renderState.searchMatches != searchMatches || renderState.currentSearchIndex != currentSearchIndex {
            renderState.searchMatches = searchMatches
            renderState.currentSearchIndex = currentSearchIndex
            needsDraw = true
        }
        if scrollToMatchToken != lastScrollMatchToken {
            lastScrollMatchToken = scrollToMatchToken
            if searchMatches.indices.contains(currentSearchIndex) {
                scrollToAbsoluteRow(searchMatches[currentSearchIndex].row)
                needsDraw = true
            }
        }
        if needsDraw { scheduleRender() }
    }

    private func requestFocusIfNeeded() {
        guard pendingFocus, isActive, !isHidden, window != nil else { return }
        pendingFocus = false
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, !self.isHidden, let win = self.window else { return }
            if win.firstResponder !== self {
                win.makeFirstResponder(self)
            }
        }
    }

    private func bindSession(_ s: TerminalSession) {
        guard let signal = renderSignal else { return }
        s.setFrameDirtyHandler { [weak signal] in
            signal?.trigger()
        }
    }

    private func syncPalette() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        session.setPalette(isDark ? .dark : .light)
    }

    private func updateDrawableMetrics() {
        guard let metal = layer as? CAMetalLayer, let renderer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metal.contentsScale = scale
        let size = bounds.size
        let pxW = max(1, floor(size.width * scale))
        let pxH = max(1, floor(size.height * scale))
        let drawableChanged = metal.drawableSize.width != pxW || metal.drawableSize.height != pxH
        if drawableChanged {
            metal.drawableSize = CGSize(width: pxW, height: pxH)
        }
        _ = renderer.atlas.updateFont(pointSize: fontSize, scale: scale)

        if size.width >= 32, size.height >= 24 {
            let nextGrid = renderer.cellGridSize(forBoundsPt: size)
            if nextGrid != lastGridSize {
                lastGridSize = nextGrid
                session.resize(rows: nextGrid.rows, cols: nextGrid.cols)
            }
        }
        if drawableChanged && pxW > 1 && pxH > 1 && isActive {
            if inLiveResize {
                renderNow()
            } else {
                scheduleRender()
            }
        }
    }

    // MARK: Demand-Driven DisplayLink

    private func setupDisplayLink() {
        guard displayLink == nil, window?.screen != nil else { return }
        let link = displayLink(target: self, selector: #selector(displayLinkTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func teardownDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func scheduleRender() {
        renderSignal?.trigger()
    }

    private func wakeDisplayLink() {
        guard isActive else { return }
        if let link = displayLink {
            link.isPaused = false
        } else {
            renderNow()
        }
    }

    @objc private func displayLinkTick() {
        guard let signal = renderSignal else { return }
        if signal.consumeDirty() && isActive {
            renderNow()
        }
        if !signal.isDirty {
            displayLink?.isPaused = true
        }
    }

    private func renderNow() {
        guard let metal = layer as? CAMetalLayer, let renderer else { return }
        renderer.draw(layer: metal, session: session, renderState: renderState)
    }

    private func updateBlinkTimer() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        let shouldBlink = isActive && renderState.isFocused && window != nil &&
            session.withEmulator { $0.cursorVisible && $0.cursorStyle.isBlinking }
        guard shouldBlink else { return }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.53, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderState.cursorBlinkOn.toggle()
                self.scheduleRender()
            }
        }
    }

    // MARK: Keyboard & Shortcuts

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mods == .command {
            switch chars {
            case "c":
                copySelection()
                return true
            case "v":
                if let text = NSPasteboard.general.string(forType: .string) {
                    renderState.scrollOffset = 0
                    session.sendPaste(text)
                }
                return true
            case "k":
                session.clearScrollbackAndScreen()
                renderState.scrollOffset = 0
                renderState.selection = nil
                return true
            case "a":
                selectAllText()
                return true
            case "f":
                onFindShortcut?()
                return true
            case "=", "+":
                onFontSizeChange?(min(26, fontSize + 1))
                return true
            case "-":
                onFontSizeChange?(max(9, fontSize - 1))
                return true
            case "0":
                onFontSizeChange?(13)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var termMods = TerminalKeyModifiers()
        if mods.contains(.shift) { termMods.insert(.shift) }
        if mods.contains(.option) { termMods.insert(.option) }
        if mods.contains(.control) { termMods.insert(.control) }

        if hasMarkedText() {
            interpretKeyEvents([event])
            return
        }

        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // Control + ASCII key (when not Cmd)
        if mods.contains(.control) && !mods.contains(.command) {
            if let scalars = event.charactersIgnoringModifiers?.unicodeScalars.first {
                let v = scalars.value
                var ctrlByte: UInt8?
                if (0x40...0x5F).contains(v) { ctrlByte = UInt8(v - 0x40) }
                else if (0x61...0x7A).contains(v) { ctrlByte = UInt8(v - 0x60) }
                else if v == 0x20 { ctrlByte = 0x00 }
                else if v == 0x2F { ctrlByte = 0x1F }
                if let byte = ctrlByte {
                    renderState.scrollOffset = 0
                    var bytes: [UInt8] = mods.contains(.option) ? [0x1B, byte] : [byte]
                    session.sendRaw(Data(bytes))
                    bytes.removeAll()
                    return
                }
            }
        }

        // Special keys
        switch event.keyCode {
        case 36, 76: renderState.scrollOffset = 0; session.sendSpecialKey(.enter, modifiers: termMods); return
        case 51: renderState.scrollOffset = 0; session.sendSpecialKey(.backspace, modifiers: termMods); return
        case 48: renderState.scrollOffset = 0; session.sendSpecialKey(.tab, modifiers: termMods); return
        case 53: session.sendSpecialKey(.escape, modifiers: termMods); return
        case 126: session.sendSpecialKey(.up, modifiers: termMods); return
        case 125: session.sendSpecialKey(.down, modifiers: termMods); return
        case 123: session.sendSpecialKey(.left, modifiers: termMods); return
        case 124: session.sendSpecialKey(.right, modifiers: termMods); return
        case 115: session.sendSpecialKey(.home, modifiers: termMods); return
        case 119: session.sendSpecialKey(.end, modifiers: termMods); return
        case 116:
            if mods.contains(.shift) { scrollByPages(-1); return }
            session.sendSpecialKey(.pageUp, modifiers: termMods); return
        case 121:
            if mods.contains(.shift) { scrollByPages(1); return }
            session.sendSpecialKey(.pageDown, modifiers: termMods); return
        case 117: session.sendSpecialKey(.delete, modifiers: termMods); return
        case 114: session.sendSpecialKey(.insert, modifiers: termMods); return
        case 122: session.sendSpecialKey(.f(1), modifiers: termMods); return
        case 120: session.sendSpecialKey(.f(2), modifiers: termMods); return
        case 99: session.sendSpecialKey(.f(3), modifiers: termMods); return
        case 118: session.sendSpecialKey(.f(4), modifiers: termMods); return
        case 96: session.sendSpecialKey(.f(5), modifiers: termMods); return
        case 97: session.sendSpecialKey(.f(6), modifiers: termMods); return
        case 98: session.sendSpecialKey(.f(7), modifiers: termMods); return
        case 100: session.sendSpecialKey(.f(8), modifiers: termMods); return
        case 101: session.sendSpecialKey(.f(9), modifiers: termMods); return
        case 109: session.sendSpecialKey(.f(10), modifiers: termMods); return
        case 103: session.sendSpecialKey(.f(11), modifiers: termMods); return
        case 111: session.sendSpecialKey(.f(12), modifiers: termMods); return
        default: break
        }

        // Option-as-Meta for single ASCII printable character when not composing IME
        if mods.contains(.option) && !mods.contains(.command),
           let chars = event.charactersIgnoringModifiers, chars.count == 1,
           let scalar = chars.unicodeScalars.first, scalar.isASCII {
            renderState.scrollOffset = 0
            session.sendRaw(Data([0x1B] + Array(chars.utf8)))
            return
        }

        interpretKeyEvents([event])
    }

    // MARK: NSTextInputClient (CJK IME)

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let str: String
        if let s = string as? String { str = s }
        else if let attr = string as? NSAttributedString { str = attr.string }
        else { return }
        markedTextStorage = NSMutableAttributedString()
        renderState.markedText = ""
        renderState.scrollOffset = 0
        session.sendText(str)
        scheduleRender()
    }

    public override func doCommand(by selector: Selector) {}

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedTextStorage = NSMutableAttributedString(attributedString: attr)
        } else if let str = string as? String {
            markedTextStorage = NSMutableAttributedString(string: str)
        }
        renderState.markedText = markedTextStorage.string
        scheduleRender()
    }

    public func unmarkText() {
        markedTextStorage = NSMutableAttributedString()
        renderState.markedText = ""
        scheduleRender()
    }

    public func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    public func markedRange() -> NSRange {
        markedTextStorage.length > 0 ? NSRange(location: 0, length: markedTextStorage.length) : NSRange(location: NSNotFound, length: 0)
    }

    public func hasMarkedText() -> Bool { markedTextStorage.length > 0 }

    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window, let renderer else { return .zero }
        let m = renderer.atlas.metrics
        let (row, col) = session.withEmulator { ($0.cursorRow, $0.cursorCol) }
        let localRect = NSRect(
            x: renderer.paddingXPt + CGFloat(col) * m.cellWidthPt,
            y: renderer.paddingYPt + CGFloat(row) * m.cellHeightPt,
            width: m.cellWidthPt,
            height: m.cellHeightPt
        )
        let winRect = convert(localRect, to: nil)
        return window.convertToScreen(winRect)
    }

    public func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    // MARK: Mouse, Selection & Scrolling

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let mods = terminalModifiers(from: event.modifierFlags)
        let (screenRow, col, absRow) = cellCoordinates(for: event)

        if event.modifierFlags.contains(.command),
           let url = session.withEmulator({ $0.extractURL(at: TerminalPoint(row: absRow, col: col)) }) {
            onOpenURL?(url)
            return
        }

        if session.withEmulator({ $0.mouseMode != .none }) && !event.modifierFlags.contains(.option) {
            session.sendMouse(button: 0, col: col, row: screenRow, pressed: true, modifiers: mods)
            return
        }

        let pt = TerminalPoint(row: absRow, col: col)
        if event.clickCount == 2 {
            renderState.selection = session.withEmulator { $0.activeGrid.wordRange(at: pt) }
            isDraggingSelection = false
        } else if event.clickCount >= 3 {
            let maxCol = session.withEmulator { $0.cols - 1 }
            renderState.selection = TerminalSelection(anchor: TerminalPoint(row: absRow, col: 0), active: TerminalPoint(row: absRow, col: maxCol))
            isDraggingSelection = false
        } else {
            renderState.selection = TerminalSelection(anchor: pt, active: pt)
            isDraggingSelection = true
        }
        scheduleRender()
    }

    public override func mouseDragged(with event: NSEvent) {
        let (screenRow, col, absRow) = cellCoordinates(for: event)
        if session.withEmulator({ $0.mouseMode == .buttonEvent || $0.mouseMode == .anyEvent }) && !event.modifierFlags.contains(.option) {
            session.sendMouse(button: 0, col: col, row: screenRow, pressed: true, motion: true, modifiers: terminalModifiers(from: event.modifierFlags))
            return
        }
        guard isDraggingSelection else { return }
        renderState.selection?.active = TerminalPoint(row: absRow, col: col)
        scheduleRender()
    }

    public override func mouseUp(with event: NSEvent) {
        let (screenRow, col, _) = cellCoordinates(for: event)
        if session.withEmulator({ $0.mouseMode != .none }) && !event.modifierFlags.contains(.option) {
            session.sendMouse(button: 0, col: col, row: screenRow, pressed: false, modifiers: terminalModifiers(from: event.modifierFlags))
            return
        }
        isDraggingSelection = false
    }

    public override func mouseMoved(with event: NSEvent) {
        let (screenRow, col, absRow) = cellCoordinates(for: event)
        if session.withEmulator({ $0.mouseMode == .anyEvent }) {
            session.sendMouse(button: 3, col: col, row: screenRow, pressed: true, motion: true, modifiers: terminalModifiers(from: event.modifierFlags))
        }
        if event.modifierFlags.contains(.command),
           let url = session.withEmulator({ $0.extractURL(at: TerminalPoint(row: absRow, col: col)) }) {
            if hoveredURL != url {
                hoveredURL = url
                NSCursor.pointingHand.set()
            }
        } else if hoveredURL != nil {
            hoveredURL = nil
            NSCursor.iBeam.set()
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        let (screenRow, col, _) = cellCoordinates(for: event)
        let (mouseMode, altScreen, scrollbackCount) = session.withEmulator {
            ($0.mouseMode, $0.usingAlternateScreen, $0.activeGrid.scrollbackCount)
        }
        if mouseMode != .none {
            let btn = event.scrollingDeltaY > 0 ? 64 : 65
            if abs(event.scrollingDeltaY) > 0.5 {
                session.sendMouse(button: btn, col: col, row: screenRow, pressed: true, modifiers: terminalModifiers(from: event.modifierFlags))
            }
            return
        }
        if altScreen {
            let lines = Int(event.scrollingDeltaY / 6.0)
            if lines != 0 {
                let key: TerminalSpecialKey = lines > 0 ? .up : .down
                for _ in 0..<min(5, abs(lines)) { session.sendSpecialKey(key) }
            }
            return
        }

        let cellH = renderer?.atlas.metrics.cellHeightPt ?? 17
        let deltaLines: Int
        if event.hasPreciseScrollingDeltas {
            scrollAccumulator += event.scrollingDeltaY
            let steps = Int(scrollAccumulator / cellH)
            scrollAccumulator -= CGFloat(steps) * cellH
            deltaLines = steps
        } else {
            deltaLines = Int(event.scrollingDeltaY.rounded())
        }
        guard deltaLines != 0 else { return }
        let next = min(scrollbackCount, max(0, renderState.scrollOffset + deltaLines))
        if next != renderState.scrollOffset {
            renderState.scrollOffset = next
            scheduleRender()
        }
    }

    // MARK: Drag & Drop File Paths

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        let escaped = urls.map { Self.shellEscape($0.path) }.joined(separator: " ")
        session.sendPaste(escaped)
        window?.makeFirstResponder(self)
        return true
    }

    // MARK: Helpers

    private func cellCoordinates(for event: NSEvent) -> (screenRow: Int, col: Int, absRow: Int) {
        guard let renderer else { return (0, 0, 0) }
        let pt = convert(event.locationInWindow, from: nil)
        let m = renderer.atlas.metrics
        let (rows, cols, scrollback) = session.withEmulator { ($0.rows, $0.cols, $0.activeGrid.scrollbackCount) }
        let rawCol = Int(floor((pt.x - renderer.paddingXPt) / max(1, m.cellWidthPt)))
        let rawRow = Int(floor((pt.y - renderer.paddingYPt) / max(1, m.cellHeightPt)))
        let col = min(cols - 1, max(0, rawCol))
        let screenRow = min(rows - 1, max(0, rawRow))
        let startAbs = max(0, scrollback - min(scrollback, renderState.scrollOffset))
        return (screenRow, col, startAbs + screenRow)
    }

    private func scrollByPages(_ direction: Int) {
        let (rows, scrollback) = session.withEmulator { ($0.rows, $0.activeGrid.scrollbackCount) }
        let step = max(1, rows - 2) * (-direction)
        renderState.scrollOffset = min(scrollback, max(0, renderState.scrollOffset + step))
        scheduleRender()
    }

    private func scrollToAbsoluteRow(_ absRow: Int) {
        let (rows, scrollback) = session.withEmulator { ($0.rows, $0.activeGrid.scrollbackCount) }
        let desiredTop = max(0, min(scrollback, absRow - rows / 3))
        renderState.scrollOffset = max(0, scrollback - desiredTop)
    }

    private func copySelection() {
        guard let sel = renderState.selection, !sel.isEmpty else { return }
        let text = session.withEmulator { $0.activeGrid.text(in: sel) }
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func selectAllText() {
        let (totalLines, cols) = session.withEmulator { ($0.activeGrid.totalLines, $0.cols) }
        guard totalLines > 0 else { return }
        renderState.selection = TerminalSelection(
            anchor: TerminalPoint(row: 0, col: 0),
            active: TerminalPoint(row: totalLines - 1, col: max(0, cols - 1))
        )
        scheduleRender()
    }

    private func terminalModifiers(from flags: NSEvent.ModifierFlags) -> TerminalKeyModifiers {
        var m = TerminalKeyModifiers()
        if flags.contains(.shift) { m.insert(.shift) }
        if flags.contains(.option) { m.insert(.option) }
        if flags.contains(.control) { m.insert(.control) }
        return m
    }

    private static func shellEscape(_ path: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        if path.unicodeScalars.allSatisfy({ safe.contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
