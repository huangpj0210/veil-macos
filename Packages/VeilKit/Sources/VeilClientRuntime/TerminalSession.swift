import Foundation
import os
import VeilProtocol

public struct TerminalSessionSnapshot: Sendable, Equatable {
    public var terminalID: String
    public var title: String
    public var currentDirectory: String
    public var shell: String
    public var rows: Int
    public var cols: Int
    public var running: Bool
    public var exitCode: Int32
    public var scrollbackCount: Int
    public var bellCount: UInt64
    public var totalBytes: UInt64
    public var throughputMBps: Double
    public var attached: Bool
    public var truncated: Bool
    public var historyStartID: Int

    public init(
        terminalID: String,
        title: String = "",
        currentDirectory: String = "",
        shell: String = "",
        rows: Int = 30,
        cols: Int = 100,
        running: Bool = true,
        exitCode: Int32 = 0,
        scrollbackCount: Int = 0,
        bellCount: UInt64 = 0,
        totalBytes: UInt64 = 0,
        throughputMBps: Double = 0,
        attached: Bool = false,
        truncated: Bool = false,
        historyStartID: Int = 0
    ) {
        self.terminalID = terminalID
        self.title = title
        self.currentDirectory = currentDirectory
        self.shell = shell
        self.rows = rows
        self.cols = cols
        self.running = running
        self.exitCode = exitCode
        self.scrollbackCount = scrollbackCount
        self.bellCount = bellCount
        self.totalBytes = totalBytes
        self.throughputMBps = throughputMBps
        self.attached = attached
        self.truncated = truncated
        self.historyStartID = historyStartID
    }
}

public struct TerminalKeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift   = TerminalKeyModifiers(rawValue: 1 << 0)
    public static let option  = TerminalKeyModifiers(rawValue: 1 << 1)
    public static let control = TerminalKeyModifiers(rawValue: 1 << 2)

    public var xtermCode: Int {
        var code = 1
        if contains(.shift) { code += 1 }
        if contains(.option) { code += 2 }
        if contains(.control) { code += 4 }
        return code
    }
}

public enum TerminalSpecialKey: Sendable, Equatable {
    case up, down, left, right
    case home, end, pageUp, pageDown, insert, delete
    case backspace, tab, enter, escape
    case f(Int) // 1...12
}

/// High-throughput terminal session connecting a `VPClient` byte stream to a
/// lock-guarded `TerminalEmulator`. Parsing happens on background transport
/// threads and notifies the Metal renderer directly without SwiftUI diffing.
public final class TerminalSession: @unchecked Sendable {
    public static let initialCreditBytes: UInt64 = 512 * 1024
    public static let creditAckThreshold: UInt64 = 65_536

    public let terminalID: String

    private static let maxInputChunkBytes = 256 * 1024

    private struct CoreState {
        var emulator: TerminalEmulator
        var client: VPClient?
        var streamID: UInt64?
        var running: Bool
        var exitCode: Int32 = 0
        var shell: String
        var defaultTitle: String
        var attached = false
        var truncated = false
        var unackedBytes: UInt64 = 0
        var totalBytes: UInt64 = 0
        var windowBytes: UInt64 = 0
        var windowStart = ContinuousClock.now
        var throughputMBps: Double = 0
        var lastMetadataPush = ContinuousClock.now - .seconds(1)
        var metadataScheduled = false
        var onFrameDirty: (@Sendable () -> Void)?
        var onMetadataChange: (@MainActor @Sendable (TerminalSessionSnapshot) -> Void)?
        var syncWatchdog: Task<Void, Never>?
        var resizeTask: Task<Void, Never>?
        var lastSentRows: Int = 0
        var lastSentCols: Int = 0
        var renderFPS: Double = 0
        var lastFrameMs: Double = 0
    }

    private let stateLock = NSLock()
    private var core: CoreState
    private let streamTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let pendingResponses = OSAllocatedUnfairLock<[Data]>(initialState: [])

    public init(info: VPTerminalSessionInfo, maxScrollback: Int = 10_000, palette: TerminalPalette = .dark) {
        self.terminalID = info.terminalID
        let rows = max(1, Int(info.rows == 0 ? 30 : info.rows))
        let cols = max(2, Int(info.cols == 0 ? 100 : info.cols))
        let emulator = TerminalEmulator(rows: rows, cols: cols, maxScrollback: maxScrollback, palette: palette)
        self.core = CoreState(
            emulator: emulator,
            client: nil,
            streamID: nil,
            running: info.running,
            exitCode: info.exitCode,
            shell: info.shell,
            defaultTitle: info.title.isEmpty ? (info.shell as NSString).lastPathComponent : info.title
        )
        setupResponseHandler()
    }

    private func withCore<T>(_ body: (inout CoreState) -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body(&core)
    }

    deinit {
        detach()
    }

    private func setupResponseHandler() {
        withCore { core in
            core.emulator.onResponse = { [weak self] data in
                self?.pendingResponses.withLock { $0.append(data) }
            }
        }
    }

    private func drainPendingResponses() {
        let responses = pendingResponses.withLock { list -> [Data] in
            guard !list.isEmpty else { return [] }
            defer { list.removeAll(keepingCapacity: true) }
            return list
        }
        for data in responses {
            sendRaw(data)
        }
    }

    // MARK: Lifecycle

    public func attach(client: VPClient, rows: Int? = nil, cols: Int? = nil) {
        detach()
        let (targetRows, targetCols) = withCore { core -> (Int, Int) in
            if let rows, let cols, rows > 0, cols > 0 {
                core.emulator.resize(rows: rows, cols: cols)
            }
            core.client = client
            core.attached = true
            core.unackedBytes = 0
            core.lastSentRows = core.emulator.rows
            core.lastSentCols = core.emulator.cols
            return (core.emulator.rows, core.emulator.cols)
        }

        let (sid, items) = client.openByteStream(
            .terminalAttach,
            VPTerminalAttachRequest.with {
                $0.terminalID = terminalID
                $0.rows = UInt32(targetRows)
                $0.cols = UInt32(targetCols)
            },
            initialCredit: Self.initialCreditBytes
        )
        withCore { $0.streamID = sid }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                for try await item in items {
                    guard let self else { break }
                    let output = try VPTerminalOutput(serializedBytes: item.payload)
                    self.consume(output, client: client, sid: sid)
                }
            } catch {
                // Connection dropped or cancelled; keep emulator contents intact for reconnect.
            }
            self?.handleStreamEnded(sid: sid)
        }
        streamTask.withLock { $0 = task }
        pushMetadata(immediate: true)
    }

    public func detach() {
        streamTask.withLock { task -> Task<Void, Never>? in
            defer { task = nil }
            return task
        }?.cancel()

        let (client, sid) = withCore { core -> (VPClient?, UInt64?) in
            let c = core.client
            let s = core.streamID
            core.client = nil
            core.streamID = nil
            core.attached = false
            core.syncWatchdog?.cancel()
            core.syncWatchdog = nil
            core.resizeTask?.cancel()
            core.resizeTask = nil
            return (c, s)
        }
        if let client, let sid {
            client.cancel(stream: sid)
        }
    }

    // MARK: Direct State Access (Renderer & Search)

    public func withEmulator<T>(_ body: (TerminalEmulator) -> T) -> T {
        let result = withCore { body($0.emulator) }
        drainPendingResponses()
        return result
    }

    public func setFrameDirtyHandler(_ handler: (@Sendable () -> Void)?) {
        withCore { $0.onFrameDirty = handler }
    }

    public func setMetadataHandler(_ handler: (@MainActor @Sendable (TerminalSessionSnapshot) -> Void)?) {
        withCore { $0.onMetadataChange = handler }
        if handler != nil { pushMetadata(immediate: true) }
    }

    public func setPalette(_ palette: TerminalPalette) {
        let dirtyHandler = withCore { core -> (@Sendable () -> Void)? in
            guard core.emulator.palette != palette else { return nil }
            core.emulator.palette = palette
            return core.onFrameDirty
        }
        dirtyHandler?()
    }

    public func recordRenderStats(fps: Double, frameMs: Double) {
        withCore { core in
            core.renderFPS = fps
            core.lastFrameMs = frameMs
        }
    }

    public func telemetry() -> (fps: Double, frameMs: Double, throughputMBps: Double, totalBytes: UInt64, rows: Int, cols: Int, scrollback: Int) {
        withCore { core in
            (
                core.renderFPS,
                core.lastFrameMs,
                core.throughputMBps,
                core.totalBytes,
                core.emulator.rows,
                core.emulator.cols,
                core.emulator.activeGrid.scrollbackCount
            )
        }
    }

    public func snapshot() -> TerminalSessionSnapshot {
        withCore { snapshotLocked($0) }
    }

    public func clearScrollbackAndScreen() {
        let dirtyHandler = withCore { core -> (@Sendable () -> Void)? in
            core.emulator.clearScrollbackAndScreen()
            return core.onFrameDirty
        }
        dirtyHandler?()
        pushMetadata(immediate: true)
    }

    // MARK: Host Output Ingestion

    private func consume(_ output: VPTerminalOutput, client: VPClient, sid: UInt64) {
        var dirtyHandler: (@Sendable () -> Void)?
        var ackBytes: UInt64 = 0
        var shouldPushImmediate = false

        withCore { core in
            guard core.streamID == sid else { return }

            if output.rows > 0, output.cols > 0, core.lastSentRows == 0 {
                core.emulator.resize(rows: Int(output.rows), cols: Int(output.cols))
            }

            if output.snapshot {
                core.emulator.clearScrollbackAndScreen()
            }
            if output.truncated {
                core.truncated = true
            }
            if !output.chunk.isEmpty {
                core.emulator.feed(output.chunk)
                let bytes = UInt64(output.chunk.count)
                core.totalBytes &+= bytes
                core.unackedBytes &+= bytes
                core.windowBytes &+= bytes

                let elapsed = core.windowStart.duration(to: ContinuousClock.now)
                let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if secs >= 0.25 {
                    let instantMBps = (Double(core.windowBytes) / (1024 * 1024)) / secs
                    core.throughputMBps = core.throughputMBps == 0 ? instantMBps : (core.throughputMBps * 0.4 + instantMBps * 0.6)
                    core.windowBytes = 0
                    core.windowStart = ContinuousClock.now
                }
            }

            if core.unackedBytes >= Self.creditAckThreshold {
                ackBytes = core.unackedBytes
                core.unackedBytes = 0
            }

            if output.exited {
                core.running = false
                core.exitCode = output.exitCode
                shouldPushImmediate = true
            }

            if core.emulator.synchronizedOutput {
                if core.syncWatchdog == nil {
                    core.syncWatchdog = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        self?.flushSynchronizedFallback()
                    }
                }
            } else {
                core.syncWatchdog?.cancel()
                core.syncWatchdog = nil
                dirtyHandler = core.onFrameDirty
            }
        }

        if ackBytes > 0 {
            client.sendCredit(stream: sid, bytes: ackBytes)
        }
        drainPendingResponses()
        dirtyHandler?()
        pushMetadata(immediate: shouldPushImmediate || output.snapshot)
    }

    private func flushSynchronizedFallback() {
        let dirtyHandler = withCore { core -> (@Sendable () -> Void)? in
            core.syncWatchdog = nil
            return core.onFrameDirty
        }
        dirtyHandler?()
    }

    private func handleStreamEnded(sid: UInt64) {
        withCore { core in
            guard core.streamID == sid else { return }
            core.streamID = nil
            core.attached = false
        }
        pushMetadata(immediate: true)
    }

    private func pushMetadata(immediate: Bool) {
        enum Action {
            case none
            case deliver(TerminalSessionSnapshot, @MainActor @Sendable (TerminalSessionSnapshot) -> Void)
            case schedule
        }
        let action: Action = withCore { core in
            guard let handler = core.onMetadataChange else { return .none }
            let now = ContinuousClock.now
            if immediate || core.lastMetadataPush.duration(to: now) >= .milliseconds(100) {
                core.lastMetadataPush = now
                core.metadataScheduled = false
                return .deliver(snapshotLocked(core), handler)
            }
            if !core.metadataScheduled {
                core.metadataScheduled = true
                return .schedule
            }
            return .none
        }
        switch action {
        case .none: break
        case let .deliver(snap, handler):
            Task { @MainActor in handler(snap) }
        case .schedule:
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                self?.pushMetadata(immediate: true)
            }
        }
    }

    private func snapshotLocked(_ core: CoreState) -> TerminalSessionSnapshot {
        let emuTitle = core.emulator.title
        return TerminalSessionSnapshot(
            terminalID: terminalID,
            title: emuTitle.isEmpty ? core.defaultTitle : emuTitle,
            currentDirectory: core.emulator.currentDirectory,
            shell: core.shell,
            rows: core.emulator.rows,
            cols: core.emulator.cols,
            running: core.running,
            exitCode: core.exitCode,
            scrollbackCount: core.emulator.activeGrid.scrollbackCount,
            bellCount: core.emulator.bellCount,
            totalBytes: core.totalBytes,
            throughputMBps: core.throughputMBps,
            attached: core.attached,
            truncated: core.truncated,
            historyStartID: core.emulator.activeGrid.historyStartID
        )
    }

    // MARK: Resize & Input Encoding

    public func resize(rows newRows: Int, cols newCols: Int) {
        let rows = min(500, max(1, newRows))
        let cols = min(500, max(2, newCols))
        let (changed, dirtyHandler) = withCore { core -> (Bool, (@Sendable () -> Void)?) in
            guard core.emulator.rows != rows || core.emulator.cols != cols else { return (false, nil) }
            core.emulator.resize(rows: rows, cols: cols)
            // Coalesce one frame of live resizing. A continuous drag must not
            // keep restarting the delay or leave the PTY at an intermediate size.
            if core.resizeTask == nil, core.client != nil, core.running {
                core.resizeTask = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                    await self?.commitResize()
                }
            }
            return (true, core.onFrameDirty)
        }
        if changed {
            dirtyHandler?()
            pushMetadata(immediate: false)
        }
    }

    private func commitResize() async {
        let pending = withCore { core -> (VPClient, UInt64?, Int, Int)? in
            guard !Task.isCancelled else { return nil }
            core.resizeTask = nil
            let rows = core.emulator.rows, cols = core.emulator.cols
            guard let client = core.client, core.running,
                  core.lastSentRows != rows || core.lastSentCols != cols else { return nil }
            core.lastSentRows = rows
            core.lastSentCols = cols
            return (client, core.streamID, rows, cols)
        }
        guard let (client, sid, rows, cols) = pending else { return }
        if let sid {
            client.send(input: sid, VPTerminalInput.with {
                $0.rows = UInt32(rows)
                $0.cols = UInt32(cols)
            })
        } else {
            _ = try? await client.call(.terminalResize, VPTerminalResizeRequest.with {
                $0.terminalID = terminalID
                $0.rows = UInt32(rows)
                $0.cols = UInt32(cols)
            }, as: VPEmpty.self)
        }
    }

    public func sendRaw(_ data: Data) {
        guard !data.isEmpty else { return }
        let (client, sid) = withCore { core -> (VPClient?, UInt64?) in
            guard core.running else { return (nil, nil) }
            return (core.client, core.streamID)
        }
        guard let client, let sid else { return }
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = data.index(offset, offsetBy: Self.maxInputChunkBytes, limitedBy: data.endIndex) ?? data.endIndex
            let chunk = Data(data[offset..<end])
            client.send(input: sid, VPTerminalInput.with { $0.data = chunk })
            offset = end
        }
    }

    public func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendRaw(Data(text.utf8))
    }

    public func sendPaste(_ text: String) {
        guard !text.isEmpty else { return }
        let useBracketed = withCore { $0.emulator.bracketedPaste }
        if useBracketed {
            // Strip embedded ESC[201~ to prevent paste injection.
            let sanitized = text.replacingOccurrences(of: "\u{1B}[201~", with: "")
            var data = Data("\u{1B}[200~".utf8)
            data.append(contentsOf: sanitized.utf8)
            data.append(contentsOf: "\u{1B}[201~".utf8)
            sendRaw(data)
        } else {
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            sendRaw(Data(normalized.utf8))
        }
    }

    public func sendFocus(_ focused: Bool) {
        let enabled = withCore { $0.emulator.focusReporting }
        guard enabled else { return }
        sendRaw(Data((focused ? "\u{1B}[I" : "\u{1B}[O").utf8))
    }

    public func sendSpecialKey(_ key: TerminalSpecialKey, modifiers: TerminalKeyModifiers = []) {
        let appCursor = withCore { $0.emulator.applicationCursorKeys }
        let mod = modifiers.xtermCode
        let seq: String
        switch key {
        case .enter: seq = "\r"
        case .backspace: seq = modifiers.contains(.option) ? "\u{1B}\u{7F}" : "\u{7F}"
        case .tab: seq = modifiers.contains(.shift) ? "\u{1B}[Z" : "\t"
        case .escape: seq = "\u{1B}"
        case .up: seq = mod == 1 ? (appCursor ? "\u{1B}OA" : "\u{1B}[A") : "\u{1B}[1;\(mod)A"
        case .down: seq = mod == 1 ? (appCursor ? "\u{1B}OB" : "\u{1B}[B") : "\u{1B}[1;\(mod)B"
        case .right: seq = mod == 1 ? (appCursor ? "\u{1B}OC" : "\u{1B}[C") : "\u{1B}[1;\(mod)C"
        case .left: seq = mod == 1 ? (appCursor ? "\u{1B}OD" : "\u{1B}[D") : "\u{1B}[1;\(mod)D"
        case .home: seq = mod == 1 ? (appCursor ? "\u{1B}OH" : "\u{1B}[H") : "\u{1B}[1;\(mod)H"
        case .end: seq = mod == 1 ? (appCursor ? "\u{1B}OF" : "\u{1B}[F") : "\u{1B}[1;\(mod)F"
        case .insert: seq = mod == 1 ? "\u{1B}[2~" : "\u{1B}[2;\(mod)~"
        case .delete: seq = mod == 1 ? "\u{1B}[3~" : "\u{1B}[3;\(mod)~"
        case .pageUp: seq = mod == 1 ? "\u{1B}[5~" : "\u{1B}[5;\(mod)~"
        case .pageDown: seq = mod == 1 ? "\u{1B}[6~" : "\u{1B}[6;\(mod)~"
        case let .f(n):
            switch n {
            case 1: seq = mod == 1 ? "\u{1B}OP" : "\u{1B}[1;\(mod)P"
            case 2: seq = mod == 1 ? "\u{1B}OQ" : "\u{1B}[1;\(mod)Q"
            case 3: seq = mod == 1 ? "\u{1B}OR" : "\u{1B}[1;\(mod)R"
            case 4: seq = mod == 1 ? "\u{1B}OS" : "\u{1B}[1;\(mod)S"
            case 5: seq = mod == 1 ? "\u{1B}[15~" : "\u{1B}[15;\(mod)~"
            case 6: seq = mod == 1 ? "\u{1B}[17~" : "\u{1B}[17;\(mod)~"
            case 7: seq = mod == 1 ? "\u{1B}[18~" : "\u{1B}[18;\(mod)~"
            case 8: seq = mod == 1 ? "\u{1B}[19~" : "\u{1B}[19;\(mod)~"
            case 9: seq = mod == 1 ? "\u{1B}[20~" : "\u{1B}[20;\(mod)~"
            case 10: seq = mod == 1 ? "\u{1B}[21~" : "\u{1B}[21;\(mod)~"
            case 11: seq = mod == 1 ? "\u{1B}[23~" : "\u{1B}[23;\(mod)~"
            case 12: seq = mod == 1 ? "\u{1B}[24~" : "\u{1B}[24;\(mod)~"
            default: return
            }
        }
        sendRaw(Data(seq.utf8))
    }

    public func sendMouse(
        button: Int,
        col: Int,
        row: Int,
        pressed: Bool,
        motion: Bool = false,
        modifiers: TerminalKeyModifiers = [],
        repeatCount: Int = 1
    ) {
        let (mode, sgr) = withCore { ($0.emulator.mouseMode, $0.emulator.sgrMouseMode) }
        guard mode != .none, repeatCount > 0, (0...3).contains(button) || (64...67).contains(button) else { return }
        if mode == .x10 && (!pressed || button > 2) { return }
        if motion && mode != .anyEvent && !(mode == .buttonEvent && button < 3) { return }
        let modifiers: TerminalKeyModifiers = mode == .x10 ? [] : modifiers
        var cb = button
        if motion { cb += 32 }
        if modifiers.contains(.shift) { cb += 4 }
        if modifiers.contains(.option) { cb += 8 }
        if modifiers.contains(.control) { cb += 16 }
        let x = max(0, min(col, Int.max - 1)) + 1
        let y = max(0, min(row, Int.max - 1)) + 1
        let bytes: [UInt8]
        if sgr {
            let suffix = pressed ? "M" : "m"
            bytes = Array("\u{1B}[<\(cb);\(x);\(y)\(suffix)".utf8)
        } else {
            guard x <= 223, y <= 223 else { return }
            let encoded = pressed ? cb : (cb & ~3) | 3
            bytes = [0x1B, UInt8(ascii: "["), UInt8(ascii: "M"), UInt8(32 + encoded), UInt8(32 + x), UInt8(32 + y)]
        }
        var data = Data(bytes)
        for _ in 1..<min(5, repeatCount) { data.append(contentsOf: bytes) }
        sendRaw(data)
    }
}
