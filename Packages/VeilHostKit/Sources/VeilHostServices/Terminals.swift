import Darwin
import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem
import VeilTransport
import VeilWorkspace

/// Host-owned pseudo-terminal manager (WS-06, §9.5, §11.3).
/// Owns shell PTY lifetimes and bounded per-session ring buffers, independent
/// of any client window or connection.
actor TerminalService {
    static let maxSessionsTotal = 64
    static let maxSessionsPerThread = 16
    static let maxChunkBytes = 65_536
    static let maxWatcherBacklogBytes = 2 * 1024 * 1024

    private struct Watcher {
        let send: @Sendable (VPTerminalOutput) -> Void
        let finish: @Sendable () -> Void
        var remainingCredit: UInt64
        var pendingSnapshot = Data()
        var pendingSnapshotTruncated = false
        var hasSnapshotPending = false
        var isFirstSnapshotChunk = true
        var pendingLive = Data()
        var needsResync = false
        var needsExitDelivery = false
        var cooldownTask: Task<Void, Never>?
    }

    private final class Session {
        let id: String
        let threadID: String?
        var title: String
        let cwd: String
        let shell: String
        var rows: UInt16
        var cols: UInt16
        var running = true
        var exitCode: Int32 = 0
        let createdAtMs: Int64
        let process: PseudoTerminalProcess
        let observer: any ProcessObserver
        var reportedExit = false
        var ring = TerminalRingBuffer()
        var watchers: [UUID: Watcher] = [:]
        var readerTask: Task<Void, Never>?
        var exitTask: Task<Void, Never>?

        init(
            id: String,
            threadID: String?,
            title: String,
            cwd: String,
            shell: String,
            rows: UInt16,
            cols: UInt16,
            createdAtMs: Int64,
            process: PseudoTerminalProcess,
            observer: any ProcessObserver
        ) {
            self.id = id
            self.threadID = threadID
            self.title = title
            self.cwd = cwd
            self.shell = shell
            self.rows = rows
            self.cols = cols
            self.createdAtMs = createdAtMs
            self.process = process
            self.observer = observer
        }

        func reportExitIfNeeded() {
            guard !reportedExit else { return }
            reportedExit = true
            observer.exited(process.stamp)
        }

        func info() -> VPTerminalSessionInfo {
            .with {
                $0.terminalID = id
                $0.threadID = threadID ?? ""
                $0.title = title
                $0.cwd = cwd
                $0.shell = shell
                $0.rows = UInt32(rows)
                $0.cols = UInt32(cols)
                $0.running = running
                $0.exitCode = exitCode
                $0.createdAtMs = createdAtMs
            }
        }
    }

    private var sessions: [String: Session] = [:]

    func list(threadID: String?) -> [VPTerminalSessionInfo] {
        sessions.values
            .filter { threadID == nil || $0.threadID == threadID }
            .sorted { ($0.createdAtMs, $0.id) < ($1.createdAtMs, $1.id) }
            .map { $0.info() }
    }

    func open(
        threadID: String?,
        cwd: String,
        shell requestedShell: String?,
        action: VPProjectAction? = nil,
        rows rawRows: UInt16,
        cols rawCols: UInt16,
        environment baseEnvironment: [String: String],
        appVersion: String,
        observer: any ProcessObserver
    ) async throws -> VPTerminalSessionInfo {
        if sessions.count >= Self.maxSessionsTotal {
            throw DomainError(VPErrorCode.terminalLimitReached)
        }
        if let threadID {
            let perThread = sessions.values.filter { $0.threadID == threadID }.count
            if perThread >= Self.maxSessionsPerThread {
                throw DomainError(VPErrorCode.terminalLimitReached)
            }
        }

        let rows = Self.clampRows(rawRows == 0 ? 30 : rawRows)
        let cols = Self.clampCols(rawCols == 0 ? 100 : rawCols)
        let shell = action == nil ? Self.resolveShell(requestedShell) : "/bin/zsh"
        let shellName = (shell as NSString).lastPathComponent
        let arguments = action.map { ["-lc", $0.command] } ?? Self.shellArguments(for: shellName)

        var env = baseEnvironment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Veil"
        env["TERM_PROGRAM_VERSION"] = appVersion
        if env["LANG"]?.isEmpty != false { env["LANG"] = "en_US.UTF-8" }
        if env["LC_CTYPE"]?.isEmpty != false { env["LC_CTYPE"] = "UTF-8" }
        env.removeValue(forKey: "TERM_SESSION_ID")
        env.removeValue(forKey: "VEIL_ENV_PROBE")
        env["VEIL_SUBPROCESS"] = "1"

        let terminalID = TypeID.make("trm")
        let process: PseudoTerminalProcess
        do {
            process = try PseudoTerminalProcess(
                executable: shell,
                arguments: arguments,
                environment: env,
                directory: cwd,
                rows: rows,
                columns: cols
            )
        } catch {
            throw DomainError(VPErrorCode.terminalSpawnFailed, ["shell": shellName])
        }

        observer.started(process.stamp, kind: "terminal", owner: terminalID)
        let session = Session(
            id: terminalID,
            threadID: threadID,
            title: action?.name ?? shellName,
            cwd: cwd,
            shell: shell,
            rows: rows,
            cols: cols,
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            process: process,
            observer: observer
        )
        sessions[terminalID] = session

        session.readerTask = Task.detached { [weak self] in
            for await chunk in process.output {
                guard !Task.isCancelled else { break }
                await self?.ingest(terminalID: terminalID, chunk: chunk)
            }
        }
        session.exitTask = Task.detached { [weak self] in
            let code = await process.wait()
            await self?.markExited(terminalID: terminalID, code: code)
        }
        return session.info()
    }

    func resize(terminalID: String, rows rawRows: UInt16, cols rawCols: UInt16) throws {
        guard let session = sessions[terminalID] else {
            throw DomainError(VPErrorCode.terminalNotFound, ["terminal": terminalID])
        }
        let rows = Self.clampRows(rawRows)
        let cols = Self.clampCols(rawCols)
        guard rows > 0, cols > 0 else { return }
        if session.rows != rows || session.cols != cols {
            session.rows = rows
            session.cols = cols
            if session.running {
                session.process.resize(rows: rows, columns: cols)
            }
        }
    }

    func write(terminalID: String, data: Data) {
        guard let session = sessions[terminalID], session.running, !data.isEmpty else { return }
        session.process.write(data)
    }

    func close(terminalID: String) async throws {
        guard let session = sessions.removeValue(forKey: terminalID) else {
            throw DomainError(VPErrorCode.terminalNotFound, ["terminal": terminalID])
        }
        session.readerTask?.cancel()
        session.exitTask?.cancel()
        let watchers = session.watchers
        session.watchers.removeAll()
        for watcher in watchers.values {
            watcher.cooldownTask?.cancel()
            watcher.finish()
        }
        await session.process.terminate(grace: .seconds(1))
        session.process.close()
        session.reportExitIfNeeded()
    }

    func shutdownAll() async {
        let all = Array(sessions.values)
        sessions.removeAll()
        for session in all {
            session.readerTask?.cancel()
            session.exitTask?.cancel()
            for watcher in session.watchers.values {
                watcher.cooldownTask?.cancel()
                watcher.finish()
            }
            session.watchers.removeAll()
            await session.process.terminate(grace: .milliseconds(500))
            session.process.close()
            session.reportExitIfNeeded()
        }
    }

    func attach(
        terminalID: String,
        rows: UInt16,
        cols: UInt16,
        initialCredit: UInt64,
        send: @escaping @Sendable (VPTerminalOutput) -> Void,
        finish: @escaping @Sendable () -> Void
    ) throws -> UUID {
        guard let session = sessions[terminalID] else {
            throw DomainError(VPErrorCode.terminalNotFound, ["terminal": terminalID])
        }
        if rows > 0, cols > 0 {
            let clampedRows = Self.clampRows(rows)
            let clampedCols = Self.clampCols(cols)
            if session.rows != clampedRows || session.cols != clampedCols {
                session.rows = clampedRows
                session.cols = clampedCols
                if session.running {
                    session.process.resize(rows: clampedRows, columns: clampedCols)
                }
            }
        }

        let watcherID = UUID()
        let snap = session.ring.snapshot()
        var watcher = Watcher(
            send: send,
            finish: finish,
            remainingCredit: initialCredit == 0 ? 512 * 1024 : initialCredit
        )
        watcher.pendingSnapshot = snap.data
        watcher.pendingSnapshotTruncated = snap.truncated
        watcher.hasSnapshotPending = true
        watcher.isFirstSnapshotChunk = true
        watcher.needsExitDelivery = !session.running

        session.watchers[watcherID] = watcher
        flushWatcher(terminalID: terminalID, watcherID: watcherID)
        return watcherID
    }

    func detach(terminalID: String, watcherID: UUID) {
        guard let session = sessions[terminalID],
              let removed = session.watchers.removeValue(forKey: watcherID) else { return }
        removed.cooldownTask?.cancel()
    }

    func grantCredit(terminalID: String, watcherID: UUID, bytes: UInt64) {
        guard bytes > 0, let session = sessions[terminalID],
              var watcher = session.watchers[watcherID] else { return }
        watcher.remainingCredit = watcher.remainingCredit &+ bytes
        session.watchers[watcherID] = watcher
        flushWatcher(terminalID: terminalID, watcherID: watcherID)
    }

    private func ingest(terminalID: String, chunk: Data) {
        guard let session = sessions[terminalID], !chunk.isEmpty else { return }
        session.ring.append(chunk)

        let watcherIDs = Array(session.watchers.keys)
        for watcherID in watcherIDs {
            guard var watcher = session.watchers[watcherID] else { continue }
            if watcher.pendingLive.count + chunk.count > Self.maxWatcherBacklogBytes {
                watcher.pendingLive.removeAll(keepingCapacity: false)
                watcher.needsResync = true
                session.watchers[watcherID] = watcher
                continue
            }
            watcher.pendingLive.append(chunk)
            let shouldFlushNow = !watcher.hasSnapshotPending
                && !watcher.needsResync
                && watcher.remainingCredit > 0
                && (watcher.cooldownTask == nil || watcher.pendingLive.count >= Self.maxChunkBytes)
            session.watchers[watcherID] = watcher

            if shouldFlushNow {
                flushWatcher(terminalID: terminalID, watcherID: watcherID)
                armCooldown(terminalID: terminalID, watcherID: watcherID)
            }
        }
    }

    private func markExited(terminalID: String, code: Int32) {
        guard let session = sessions[terminalID] else { return }
        session.running = false
        session.exitCode = code
        session.reportExitIfNeeded()
        let watcherIDs = Array(session.watchers.keys)
        for watcherID in watcherIDs {
            guard var watcher = session.watchers[watcherID] else { continue }
            watcher.needsExitDelivery = true
            session.watchers[watcherID] = watcher
            flushWatcher(terminalID: terminalID, watcherID: watcherID)
        }
    }

    private func armCooldown(terminalID: String, watcherID: UUID) {
        guard let session = sessions[terminalID],
              var watcher = session.watchers[watcherID],
              watcher.cooldownTask == nil else { return }
        watcher.cooldownTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2))
            guard !Task.isCancelled else { return }
            await self?.cooldownFired(terminalID: terminalID, watcherID: watcherID)
        }
        session.watchers[watcherID] = watcher
    }

    private func cooldownFired(terminalID: String, watcherID: UUID) {
        guard let session = sessions[terminalID],
              var watcher = session.watchers[watcherID] else { return }
        watcher.cooldownTask = nil
        session.watchers[watcherID] = watcher
        flushWatcher(terminalID: terminalID, watcherID: watcherID)
    }

    private func flushWatcher(terminalID: String, watcherID: UUID) {
        guard let session = sessions[terminalID],
              var watcher = session.watchers[watcherID] else { return }

        if watcher.needsResync && watcher.remainingCredit > 0 {
            watcher.pendingLive.removeAll(keepingCapacity: false)
            let snap = session.ring.snapshot()
            watcher.pendingSnapshot = snap.data
            watcher.pendingSnapshotTruncated = true
            watcher.hasSnapshotPending = true
            watcher.isFirstSnapshotChunk = true
            watcher.needsResync = false
        }

        while true {
            if watcher.hasSnapshotPending {
                if watcher.pendingSnapshot.isEmpty {
                    watcher.hasSnapshotPending = false
                    let sendExited = !session.running && watcher.pendingLive.isEmpty && watcher.needsExitDelivery
                    if sendExited { watcher.needsExitDelivery = false }
                    watcher.send(VPTerminalOutput.with {
                        $0.snapshot = watcher.isFirstSnapshotChunk
                        $0.truncated = watcher.pendingSnapshotTruncated
                        $0.exited = sendExited
                        $0.exitCode = session.exitCode
                        $0.rows = UInt32(session.rows)
                        $0.cols = UInt32(session.cols)
                    })
                    watcher.isFirstSnapshotChunk = false
                    continue
                }
                let budget = Int(min(UInt64(Self.maxChunkBytes), watcher.remainingCredit))
                guard budget > 0 else { break }
                let take = min(budget, watcher.pendingSnapshot.count)
                let chunk = Data(watcher.pendingSnapshot.prefix(take))
                watcher.pendingSnapshot.removeFirst(take)
                watcher.remainingCredit -= UInt64(take)
                let snapDone = watcher.pendingSnapshot.isEmpty
                if snapDone { watcher.hasSnapshotPending = false }
                let sendExited = snapDone && watcher.pendingLive.isEmpty && !session.running && watcher.needsExitDelivery
                if sendExited { watcher.needsExitDelivery = false }
                watcher.send(VPTerminalOutput.with {
                    $0.chunk = chunk
                    $0.snapshot = watcher.isFirstSnapshotChunk
                    $0.truncated = watcher.pendingSnapshotTruncated
                    $0.exited = sendExited
                    $0.exitCode = session.exitCode
                    $0.rows = UInt32(session.rows)
                    $0.cols = UInt32(session.cols)
                })
                watcher.isFirstSnapshotChunk = false
                continue
            }

            if !watcher.pendingLive.isEmpty {
                let budget = Int(min(UInt64(Self.maxChunkBytes), watcher.remainingCredit))
                guard budget > 0 else { break }
                let take = min(budget, watcher.pendingLive.count)
                let chunk = Data(watcher.pendingLive.prefix(take))
                watcher.pendingLive.removeFirst(take)
                watcher.remainingCredit -= UInt64(take)
                let sendExited = watcher.pendingLive.isEmpty && !session.running && watcher.needsExitDelivery
                if sendExited { watcher.needsExitDelivery = false }
                watcher.send(VPTerminalOutput.with {
                    $0.chunk = chunk
                    $0.exited = sendExited
                    $0.exitCode = session.exitCode
                    $0.rows = UInt32(session.rows)
                    $0.cols = UInt32(session.cols)
                })
                continue
            }

            if watcher.needsExitDelivery && !session.running {
                watcher.needsExitDelivery = false
                watcher.send(VPTerminalOutput.with {
                    $0.exited = true
                    $0.exitCode = session.exitCode
                    $0.rows = UInt32(session.rows)
                    $0.cols = UInt32(session.cols)
                })
            }
            break
        }

        session.watchers[watcherID] = watcher
    }

    private static func clampRows(_ rows: UInt16) -> UInt16 {
        min(500, max(1, rows))
    }

    private static func clampCols(_ cols: UInt16) -> UInt16 {
        min(500, max(2, cols))
    }

    private static func resolveShell(_ requested: String?) -> String {
        if let requested, !requested.isEmpty, FileManager.default.isExecutableFile(atPath: requested) {
            return requested
        }
        let user = LoginShellEnvironment.userShell()
        if FileManager.default.isExecutableFile(atPath: user) {
            return user
        }
        return "/bin/zsh"
    }

    private static func shellArguments(for shellName: String) -> [String] {
        switch shellName {
        case "zsh", "bash", "fish", "sh": ["-l"]
        default: []
        }
    }
}

/// Manages active `terminal.attach` bidirectional streams for one VP connection.
final class TerminalStreams: Sendable {
    private enum Slot {
        case pending(inputs: [VPTerminalInput], credit: UInt64)
        case ready(terminalID: String, watcherID: UUID)
    }

    private let host: HostContext
    private let slots = OSAllocatedUnfairLock(initialState: [UInt64: Slot]())
    private let inputQueue: AsyncStream<(String, VPTerminalInput)>.Continuation

    init(host: HostContext) {
        self.host = host
        let (stream, continuation) = AsyncStream<(String, VPTerminalInput)>.makeStream()
        inputQueue = continuation
        Task.detached { [weak host] in
            for await (terminalID, input) in stream {
                guard let host else { continue }
                if input.rows > 0, input.cols > 0 {
                    try? await host.terminals.resize(
                        terminalID: terminalID,
                        rows: UInt16(clamping: input.rows),
                        cols: UInt16(clamping: input.cols)
                    )
                }
                if !input.data.isEmpty {
                    await host.terminals.write(terminalID: terminalID, data: input.data)
                }
            }
        }
    }

    deinit {
        inputQueue.finish()
    }

    /// Synchronously registers `sid` before the detached attach task runs so
    /// immediate client `StreamItem`/`StreamCredit` frames are never dropped.
    func prepareStream(sid: UInt64) {
        slots.withLock { $0[sid] = .pending(inputs: [], credit: 0) }
    }

    func received(_ item: VPStreamItem) -> Bool {
        enum Action {
            case unhandled
            case buffered
            case forward(String, VPTerminalInput)
        }
        let action: Action = slots.withLock { dict in
            guard let slot = dict[item.sid] else { return .unhandled }
            guard let input = try? VPTerminalInput(serializedBytes: item.payload) else { return .buffered }
            switch slot {
            case .pending(var inputs, let credit):
                inputs.append(input)
                dict[item.sid] = .pending(inputs: inputs, credit: credit)
                return .buffered
            case let .ready(terminalID, _):
                return .forward(terminalID, input)
            }
        }
        switch action {
        case .unhandled: return false
        case .buffered: return true
        case let .forward(terminalID, input):
            inputQueue.yield((terminalID, input))
            return true
        }
    }

    func receivedCredit(_ credit: VPStreamCredit) {
        guard credit.bytes > 0 else { return }
        let ready: (String, UUID)? = slots.withLock { dict in
            guard let slot = dict[credit.sid] else { return nil }
            switch slot {
            case let .pending(inputs, existing):
                dict[credit.sid] = .pending(inputs: inputs, credit: existing &+ credit.bytes)
                return nil
            case let .ready(terminalID, watcherID):
                return (terminalID, watcherID)
            }
        }
        if let (terminalID, watcherID) = ready {
            Task {
                await host.terminals.grantCredit(
                    terminalID: terminalID,
                    watcherID: watcherID,
                    bytes: credit.bytes
                )
            }
        }
    }

    func closeStream(_ sid: UInt64) {
        let removed = slots.withLock { $0.removeValue(forKey: sid) }
        if case let .ready(terminalID, watcherID) = removed {
            Task {
                await host.terminals.detach(terminalID: terminalID, watcherID: watcherID)
            }
        }
    }

    func closeAll() {
        let removed = slots.withLock { dict -> [Slot] in
            defer { dict.removeAll() }
            return Array(dict.values)
        }
        let readyList: [(String, UUID)] = removed.compactMap {
            if case let .ready(tid, wid) = $0 { return (tid, wid) }
            return nil
        }
        guard !readyList.isEmpty else { return }
        Task {
            for (tid, wid) in readyList {
                await host.terminals.detach(terminalID: tid, watcherID: wid)
            }
        }
    }

    func attach(
        sid: UInt64,
        payload: Data,
        initialCredit: UInt64,
        send: @escaping StreamSender
    ) async throws {
        let request = try VPTerminalAttachRequest(serializedBytes: payload)
        guard !request.terminalID.isEmpty else {
            slots.withLock { _ = $0.removeValue(forKey: sid) }
            throw DomainError(VPErrorCode.invalidArgument, ["field": "terminal_id"])
        }
        let (stream, continuation) = AsyncStream<VPTerminalOutput>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let watcherID: UUID
        do {
            watcherID = try await host.terminals.attach(
                terminalID: request.terminalID,
                rows: UInt16(clamping: request.rows),
                cols: UInt16(clamping: request.cols),
                initialCredit: initialCredit,
                send: { output in continuation.yield(output) },
                finish: { continuation.finish() }
            )
        } catch {
            slots.withLock { _ = $0.removeValue(forKey: sid) }
            throw error
        }

        let drained: (inputs: [VPTerminalInput], credit: UInt64)? = slots.withLock { dict in
            let prior = dict[sid]
            dict[sid] = .ready(terminalID: request.terminalID, watcherID: watcherID)
            if case let .pending(inputs, credit) = prior {
                return (inputs, credit)
            }
            return nil
        }
        if let drained {
            for input in drained.inputs {
                inputQueue.yield((request.terminalID, input))
            }
            if drained.credit > 0 {
                await host.terminals.grantCredit(
                    terminalID: request.terminalID,
                    watcherID: watcherID,
                    bytes: drained.credit
                )
            }
        }

        defer {
            _ = slots.withLock { $0.removeValue(forKey: sid) }
            continuation.finish()
            Task { [host] in
                await host.terminals.detach(terminalID: request.terminalID, watcherID: watcherID)
            }
        }
        var seq: UInt64 = 0
        for await output in stream {
            try Task.checkCancellation()
            seq += 1
            try send(seq, output)
        }
    }
}

/// The VP calls of one feature, with exactly the host services they use.
struct TerminalRoutes {
    let appVersion: String
    let environment: EnvironmentBox
    let observer: any ProcessObserver
    let store: EngineStore
    let terminals: TerminalService

    init(_ host: HostContext) {
        appVersion = host.appVersion
        environment = host.environment
        observer = host.observer
        store = host.store
        terminals = host.terminals
    }

    /// Routes for terminalClose, terminalList, terminalOpen, terminalResize.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.terminalList) { host, request, call in try await Self(host).handleTerminalList(request, call) }
        routes.on(.terminalOpen) { host, request, call in try await Self(host).handleTerminalOpen(request, call) }
        routes.on(.terminalClose) { host, request, call in try await Self(host).handleTerminalClose(request, call) }
        routes.on(.terminalResize) { host, request, call in try await Self(host).handleTerminalResize(request, call) }
    }

    func handleTerminalList(_ request: VPTerminalListRequest, _ call: CallContext) async throws -> VPTerminalListResponse {
        let filter: String? = request.threadID.isEmpty ? nil : try HostContext.threadID(request.threadID).rawValue
        let terminals = await terminals.list(threadID: filter)
        return VPTerminalListResponse.with { $0.terminals = terminals }
    }

    func handleTerminalOpen(_ request: VPTerminalOpenRequest, _ call: CallContext) async throws -> VPTerminalOpenResponse {
        let threadID: ThreadID? = request.threadID.isEmpty ? nil : try HostContext.threadID(request.threadID)
        let cwd = try await resolveTerminalDirectory(requested: request.cwd, threadID: threadID, origin: .local)
        let shell = request.shell.isEmpty ? nil : request.shell
        let info = try await terminals.open(
            threadID: threadID?.rawValue,
            cwd: cwd,
            shell: shell,
            rows: UInt16(clamping: request.rows),
            cols: UInt16(clamping: request.cols),
            environment: environment.current,
            appVersion: appVersion,
            observer: observer
        )
        return VPTerminalOpenResponse.with { $0.terminal = info }
    }

    func handleTerminalClose(_ request: VPTerminalCloseRequest, _ call: CallContext) async throws -> VPEmpty {
        guard !request.terminalID.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "terminal_id"])
        }
        try await terminals.close(terminalID: request.terminalID)
        return VPEmpty()
    }

    func handleTerminalResize(_ request: VPTerminalResizeRequest, _ call: CallContext) async throws -> VPEmpty {
        guard !request.terminalID.isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "terminal_id"])
        }
        try await terminals.resize(
            terminalID: request.terminalID,
            rows: UInt16(clamping: request.rows),
            cols: UInt16(clamping: request.cols)
        )
        return VPEmpty()
    }

    private func resolveTerminalDirectory(requested: String, threadID: ThreadID?, origin: Origin) async throws -> String {
        if !requested.isEmpty {
            guard let canonical = PathTools.canonical(requested) else {
                throw DomainError(VPErrorCode.projectPathNotFound, ["path": requested])
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), isDir.boolValue else {
                throw DomainError(VPErrorCode.projectNotDirectory, ["path": canonical])
            }
            return canonical
        }
        if let threadID {
            guard let thread = try store.thread(threadID) else {
                throw DomainError(VPErrorCode.threadNotFound, ["thread": threadID.rawValue])
            }
            if let path = thread.workspace.path, FileManager.default.fileExists(atPath: path) {
                return path
            }
            if let projectID = thread.projectID, let project = try store.project(projectID),
               FileManager.default.fileExists(atPath: project.rootPath) {
                return project.rootPath
            }
        }
        return NSHomeDirectory()
    }
}
