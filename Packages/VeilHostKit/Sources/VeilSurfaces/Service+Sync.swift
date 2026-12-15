import Foundation
import os
import VeilEngine

/// A serial lane: one task space runs one operation at a time (§7.2.8).
final class SerialGate: Sendable {
    private struct State {
        var busy = false
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private enum GateAction { case proceed, enqueue, cancel }

    func run<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let action = state.withLock { state -> GateAction in
                    if Task.isCancelled { return .cancel }
                    if state.busy {
                        state.waiters.append((token, continuation))
                        return .enqueue
                    }
                    state.busy = true
                    return .proceed
                }
                switch action {
                case .proceed: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                case .enqueue: break
                }
            }
        } onCancel: {
            let removed = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let idx = state.waiters.firstIndex(where: { $0.id == token }) else { return nil }
                return state.waiters.remove(at: idx).continuation
            }
            removed?.resume(throwing: CancellationError())
        }
        defer {
            let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                if state.waiters.isEmpty { state.busy = false; return nil }
                return state.waiters.removeFirst().continuation
            }
            next?.resume()
        }
        return try await body()
    }
}

extension LivePage.State {
    /// Enqueue the kernel command under the same page lock as the size change.
    /// BrowserKernel.control only queues the write on its serial writer.
    mutating func resize(to size: LivePage.Viewport, page: Int, kernel: BrowserKernel?) {
        viewport = size
        kernel?.control(["op": "resize", "page": JSON(page), "width": JSON(size.width),
                         "height": JSON(size.height), "scale": JSON(size.scale)])
    }
}

/// Viewer-facing synchronization helpers for `BrowserService`:
/// cursor arrival acknowledgement, panel visibility state, and viewport overrides.
extension BrowserService {
    public struct PresentState: Sendable, Equatable {
        public var visible: Bool
        public var seq: UInt64
        public var surfaceID: SurfaceID?
    }

    public func presentState(for thread: ThreadID) -> PresentState {
        state.withLock {
            let entry = $0.presentState[thread]
            return PresentState(visible: entry?.visible ?? false, seq: entry?.seq ?? 0, surfaceID: entry?.surfaceID)
        }
    }

    public func watchPresent(thread: ThreadID) -> AsyncStream<PresentState> {
        let id = UUID()
        return AsyncStream { continuation in
            let stopping = state.withLock { state -> Bool in
                if state.stopping { return true }
                state.presentWatchers[thread, default: [:]][id] = continuation
                return false
            }
            if stopping {
                continuation.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { state in
                    state.presentWatchers[thread]?.removeValue(forKey: id)
                    if state.presentWatchers[thread]?.isEmpty == true {
                        state.presentWatchers.removeValue(forKey: thread)
                    }
                }
            }
        }
    }

    public func viewportOverride(for surface: SurfaceID) -> (width: Int, height: Int, scale: Double)? {
        live(surface)?.state.withLock { $0.viewportOverride }
    }

    @discardableResult
    func clearViewportOverride(on page: LivePage) async -> (width: Int, height: Int, scale: Double) {
        let fallback = resolvedInitialViewport(for: page.threadID) ?? (1280, 800, 2.0)
        _ = try? await page.driver.call("Emulation.clearDeviceMetricsOverride", timeout: .seconds(5))
        let kernel = kernel(for: page)
        let restored = page.state.withLock { state -> LivePage.Viewport in
            let target = state.preOverrideSize ?? fallback
            state.viewportOverride = nil
            state.preOverrideSize = nil
            state.resize(to: target, page: page.kernelPage, kernel: kernel)
            return target
        }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < deadline {
            if let metrics = try? await page.driver.call("Page.getLayoutMetrics", timeout: .seconds(2)),
               let layout = metrics["cssLayoutViewport"],
               layout["clientWidth"]?.int == restored.width,
               layout["clientHeight"]?.int == restored.height {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        page.broadcast(.page(page.liveState()))
        return restored
    }

    public func resetViewportOverrideForPerson(_ surface: SurfaceID) async throws {
        let page = try await ensureLive(surface)
        _ = await clearViewportOverride(on: page)
    }

    func setPresent(_ visible: Bool, thread: ThreadID, surface: SurfaceID?) async {
        let (nextState, watchers) = state.withLock { state -> (PresentState, [AsyncStream<PresentState>.Continuation]) in
            let next = (state.presentState[thread]?.seq ?? 0) + 1
            state.presentState[thread] = (visible: visible, seq: next, surfaceID: surface)
            let snapshot = PresentState(visible: visible, seq: next, surfaceID: surface)
            let watchers = state.presentWatchers[thread].map { Array($0.values) } ?? []
            return (snapshot, watchers)
        }
        for watcher in watchers {
            watcher.yield(nextState)
        }
        for page in await pages(in: thread) {
            page.broadcast(.page(page.liveState()))
        }
    }

    func nextCursorMoveSeq() -> UInt64 {
        state.withLock { state in
            state.cursorMoveSeq &+= 1
            if state.cursorMoveSeq == 0 { state.cursorMoveSeq = 1 }
            return state.cursorMoveSeq
        }
    }

    /// Waits briefly for watching viewers to animate the agent cursor to `moveSeq`
    /// (§5.2.5 / P2 alignment). Returns immediately when no viewer is watching.
    func waitForCursorArrival(surface: SurfaceID, moveSeq: UInt64, maxWait: Duration = .milliseconds(220)) async {
        guard let page = live(surface), page.hasWatchers, !Task.isCancelled else { return }
        let kernelStamp = page.kernelStamp
        let token = UUID()
        let timeoutTask = Task.detached { [weak self] in
            try? await Task.sleep(for: maxWait)
            self?.state.withLock { $0.cursorWaiters.removeValue(forKey: token)?.continuation }?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let shouldResumeNow = self.state.withLock { state -> Bool in
                    if state.stopping || Task.isCancelled || state.pages[surface]?.hasWatchers != true {
                        return true
                    }
                    state.cursorWaiters[token] = State.CursorWaiter(moveSeq: moveSeq, kernelStamp: kernelStamp, continuation: continuation)
                    return false
                }
                if shouldResumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            self.state.withLock { $0.cursorWaiters.removeValue(forKey: token)?.continuation }?.resume()
        }
        timeoutTask.cancel()
    }

    public func ackCursorArrival(_ surface: SurfaceID, moveSeq: UInt64) {
        guard moveSeq > 0 else { return }
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            let keys = state.cursorWaiters.compactMap { $0.value.moveSeq <= moveSeq ? $0.key : nil }
            return keys.compactMap { state.cursorWaiters.removeValue(forKey: $0)?.continuation }
        }
        waiters.forEach { $0.resume() }
    }

    func threadDownloadsDirectory(_ thread: ThreadID) -> String {
        resolvedThreadDownloadsDirectory(thread)
    }

    func clampedViewport(width: Int?, height: Int?, scale: Double?, fallback: (width: Int, height: Int, scale: Double)? = nil) -> (width: Int, height: Int, scale: Double)? {
        guard width != nil || height != nil || scale != nil || fallback != nil else { return nil }
        let base = fallback ?? (1280, 800, 2.0)
        let resolvedWidth = width.flatMap { (200...3840).contains($0) ? $0 : nil } ?? base.width
        let resolvedHeight = height.flatMap { (200...2400).contains($0) ? $0 : nil } ?? base.height
        let resolvedScale = scale.flatMap { $0.isFinite && (1.0...3.0).contains($0) ? $0 : nil } ?? base.scale
        return (resolvedWidth, resolvedHeight, resolvedScale)
    }

    func resolvedInitialViewport(for thread: ThreadID?, width: Int? = nil, height: Int? = nil, scale: Double? = nil) -> (width: Int, height: Int, scale: Double)? {
        let known = state.withLock { s in
            thread.flatMap { s.lastKnownViewport[$0] } ?? s.lastKnownViewportAny
        }
        return clampedViewport(width: width, height: height, scale: scale, fallback: known)
    }

    func recordKnownViewport(for thread: ThreadID?, width: Int, height: Int, scale: Double) {
        guard let thread, (200...3840).contains(width), (200...2400).contains(height), scale.isFinite, (1.0...3.0).contains(scale) else { return }
        state.withLock {
            $0.lastKnownViewport[thread] = (width, height, scale)
            $0.lastKnownViewportAny = (width, height, scale)
        }
    }

    func beginPageActivity(_ thread: ThreadID, on live: LivePage, space: BrowserSpaceRecord) {
        state.withLock { _ = $0.acting.insert(thread) }
        reconcileViewers(live)
        live.broadcast(.overlay(overlay(space, acting: true, page: live)))
    }

    func endPageActivity(_ thread: ThreadID, on live: LivePage) {
        state.withLock { _ = $0.acting.remove(thread) }
        reconcileViewers(live)
        Task.detached { [weak self] in
            guard let self else { return }
            guard let latest = await self.processor.read({ $0.browserSpaces[thread] }),
                  latest.controller == .agent(thread), !latest.waitingHandback else { return }
            live.broadcast(.overlay(self.overlay(latest, acting: false, page: live)))
        }
    }

    // MARK: Helpers

    /// VP modifier bits (1 shift, 2 control, 4 option, 8 command) to CEF event flags.
    static func cefModifiers(_ bits: Int) -> Int {
        (bits & 1 != 0 ? 1 << 1 : 0) | (bits & 2 != 0 ? 1 << 2 : 0) | (bits & 4 != 0 ? 1 << 3 : 0) | (bits & 8 != 0 ? 1 << 7 : 0)
    }

    /// VP modifier bits (1 shift, 2 control, 4 option, 8 command) to CDP Input modifier bits (1 alt, 2 ctrl, 4 meta, 8 shift).
    static func cdpModifiers(_ bits: Int) -> Int {
        (bits & 1 != 0 ? 8 : 0) | (bits & 2 != 0 ? 2 : 0) | (bits & 4 != 0 ? 1 : 0) | (bits & 8 != 0 ? 4 : 0)
    }

    /// Routes pointer, wheel, key, and text input through ordered CDP `Input` commands
    /// so freshly loaded pages never drop clicks before Viz hit-test registration
    /// and offscreen windowed pages never drop key events.
    func dispatchHumanInput(_ page: LivePage, _ events: [HumanInput]) async {
        let kernel = kernel(for: page)
        let size = page.size
        let needsFocus = events.contains { event in
            switch event {
            case let .pointer(phase, _, _, _, _, _): return phase == .down
            case let .key(down, _, _, _, _, _): return down
            case .text: return true
            case .wheel: return false
            }
        }
        if needsFocus {
            kernel?.control(["op": "focus", "page": JSON(page.kernelPage), "focused": true])
        }
        for (index, event) in events.enumerated() {
            switch event {
            case let .pointer(phase, x, y, button, clicks, modifiers):
                guard x.isFinite, y.isFinite else { continue }
                if phase == .move, index + 1 < events.count, case .pointer(phase: .move, _, _, _, _, _) = events[index + 1] {
                    continue
                }
                let px = min(max(x, 0), 1) * Double(size.width)
                let py = min(max(y, 0), 1) * Double(size.height)
                if phase == .leave {
                    kernel?.control(["op": "mouse", "page": JSON(page.kernelPage), "kind": "leave", "x": JSON(px),
                                     "y": JSON(py), "modifiers": JSON(Self.cefModifiers(modifiers))])
                    continue
                }
                let bit = button == 1 ? 4 : (button == 2 ? 2 : 1)
                let buttonsMask = page.state.withLock { state -> Int in
                    if phase == .down { state.pressedButtons |= bit } else if phase == .up { state.pressedButtons &= ~bit }
                    return state.pressedButtons
                }
                let buttonName = button == 1 ? "middle" : (button == 2 ? "right" : "left")
                let cdpType = phase == .move ? "mouseMoved" : (phase == .down ? "mousePressed" : "mouseReleased")
                var params: [String: JSON] = [
                    "type": JSON(cdpType),
                    "x": JSON(px),
                    "y": JSON(py),
                    "modifiers": JSON(Self.cdpModifiers(modifiers)),
                    "buttons": JSON(buttonsMask),
                ]
                if phase != .move {
                    params["button"] = JSON(buttonName)
                    params["clickCount"] = JSON(max(1, clicks))
                }
                _ = try? await page.driver.call("Input.dispatchMouseEvent", .object(params), timeout: .seconds(2))
            case let .wheel(x, y, dx, dy, modifiers):
                guard x.isFinite, y.isFinite, dx.isFinite, dy.isFinite else { continue }
                let px = min(max(x, 0), 1) * Double(size.width)
                let py = min(max(y, 0), 1) * Double(size.height)
                let clampedDX = min(max(dx, -10_000), 10_000)
                let clampedDY = min(max(dy, -10_000), 10_000)
                _ = try? await page.driver.call("Input.dispatchMouseEvent", [
                    "type": "mouseWheel",
                    "x": JSON(px),
                    "y": JSON(py),
                    "deltaX": JSON(clampedDX),
                    "deltaY": JSON(clampedDY),
                    "modifiers": JSON(Self.cdpModifiers(modifiers)),
                ], timeout: .seconds(2))
            case let .key(down, key, code, native, text, modifiers):
                let keyDefinition = Keys.definition(key)
                let codeDefinition = Keys.definition(forCode: code)
                let definition = codeDefinition ?? keyDefinition
                let cdp = Self.cdpModifiers(modifiers)
                var params: [String: JSON] = [
                    "key": JSON(key), "code": JSON(code),
                    "windowsVirtualKeyCode": JSON(definition?.keyCode ?? 0),
                    "nativeVirtualKeyCode": JSON(native),
                    "modifiers": JSON(cdp),
                ]
                if down {
                    let printable = modifiers & (2 | 8) == 0 && (text.utf16.first.map { $0 >= 0x20 || $0 == 0x0D } ?? false)
                    params["type"] = JSON(printable ? "keyDown" : "rawKeyDown")
                    if printable { params["text"] = JSON(text); params["unmodifiedText"] = JSON(text) }
                    let commands = Keys.commands(key: key, modifiers: cdp)
                    if !commands.isEmpty { params["commands"] = .array(commands.map { JSON.string($0) }) }
                } else {
                    params["type"] = "keyUp"
                }
                _ = try? await page.driver.call("Input.dispatchKeyEvent", .object(params), timeout: .seconds(2))
            case let .text(text):
                guard !text.isEmpty else { continue }
                _ = try? await page.driver.call("Input.insertText", ["text": JSON(text)], timeout: .seconds(2))
            }
        }
    }

    static func isIPv4Loopback(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(part), (0...255).contains(value) else { return false }
            octets.append(value)
        }
        return octets[0] == 127
    }

    static func isLoopbackHost(_ raw: String) -> Bool {
        var host = raw.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0" || isIPv4Loopback(host)
    }

    static func siteMatches(_ host: String, declared: [String]) -> Bool {
        declared.contains { pattern in
            let lowered = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !lowered.isEmpty, lowered != "*" else { return false }
            if lowered == host { return true }
            if lowered.hasPrefix("*.") {
                let domain = String(lowered.dropFirst(2))
                guard !domain.isEmpty else { return false }
                return host == domain || host.hasSuffix("." + domain)
            }
            return false
        }
    }

    /// Accepts "localhost:3000" or "example.com" as well as full URLs.
    static func normalizedURL(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text == "about:blank" || text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("data:") || text.hasPrefix("file://") { return text }
        if text.contains(" ") || !text.contains(".") && !text.hasPrefix("localhost") { return nil }
        let authority = text.split(separator: "/").first.map(String.init) ?? text
        let host: String
        if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
            host = String(authority[...end])
        } else {
            host = authority.split(separator: ":").first.map(String.init) ?? authority
        }
        let local = isLoopbackHost(host)
        return (local ? "http://" : "https://") + text
    }
}
