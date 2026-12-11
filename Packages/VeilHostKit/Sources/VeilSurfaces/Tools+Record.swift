import Darwin
import Foundation
import os
import VeilEngine

/// Thread-safe handle to an in-progress browser recording.
final class ActiveRecording: Sendable {
    struct Mutable {
        var events: [BrowserVideoEvent] = []
        var abortedReason: String?
        var autoStopTask: Task<Void, Never>?
        var autoStopTruncated = false
        var sinkDetached = false
    }

    let id: String
    let threadID: ThreadID
    let surfaceID: SurfaceID
    let pageLabel: String
    let sinkID: UUID
    let recorder: BrowserVideoRecorder
    let startedUptimeMicros: Int64
    let startedWallMs: Int64
    let startEpoch: UInt64
    let startDiagnosticSeq: Int
    let options: BrowserVideoOptions
    let lock = OSAllocatedUnfairLock(initialState: Mutable())

    init(id: String, threadID: ThreadID, surfaceID: SurfaceID, pageLabel: String, sinkID: UUID,
         recorder: BrowserVideoRecorder, startedUptimeMicros: Int64, startEpoch: UInt64,
         startDiagnosticSeq: Int, options: BrowserVideoOptions) {
        self.id = id
        self.threadID = threadID
        self.surfaceID = surfaceID
        self.pageLabel = pageLabel
        self.sinkID = sinkID
        self.recorder = recorder
        self.startedUptimeMicros = startedUptimeMicros
        self.startedWallMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.startEpoch = startEpoch
        self.startDiagnosticSeq = startDiagnosticSeq
        self.options = options
    }

    var elapsedMs: Int {
        let now = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
        return max(0, Int((now - startedUptimeMicros) / 1000))
    }

    func recordEvent(kind: String, detail: JSON = [:]) {
        let t = elapsedMs
        lock.withLock { state in
            guard state.abortedReason == nil, state.events.count < 500 else { return }
            state.events.append(BrowserVideoEvent(tMs: t, kind: kind, detail: detail))
        }
    }

    func setAutoStopTask(_ task: Task<Void, Never>) {
        lock.withLock { $0.autoStopTask = task }
    }

    func cancelAutoStop() {
        lock.withLock { state in
            state.autoStopTask?.cancel()
            state.autoStopTask = nil
        }
    }

    func markAborted(_ reason: String) {
        lock.withLock { state in
            if state.abortedReason == nil { state.abortedReason = reason }
            state.autoStopTask?.cancel()
            state.autoStopTask = nil
        }
    }

    var abortedReason: String? { lock.withLock { $0.abortedReason } }

    func snapshotEvents() -> [BrowserVideoEvent] {
        lock.withLock { $0.events }
    }
}

/// Scoped recording state attached to a `veil_browser_act` call.
enum ActRecordingHandle: Sendable {
    case scoped(recording: ActiveRecording, live: LivePage, postRollMs: Int, delivery: String)
    case existing(ActiveRecording)
}

extension BrowserService {
    static let maxClipsPerThread = 16
    static let autoInlineMaxBytes = 4 * 1024 * 1024
    static let explicitInlineMaxBytes = 8 * 1024 * 1024
    static let maxResourceReadBytes = 20 * 1024 * 1024

    // MARK: - Recording lifecycle helpers

    func attachRecordingSink(_ recording: ActiveRecording, to live: LivePage) {
        let recorder = recording.recorder
        let sink: @Sendable (KernelVideoFrame) -> Void = { frame in
            recorder.append(frame)
        }
        live.state.withLock { state in
            state.videoSinks[recording.sinkID] = (fps: recording.options.fps, startedAtMs: recording.startedWallMs, sink: sink)
        }
        let kernel = state.withLock { $0.kernel }
        reconcileViewers(live, joined: .video)
        kernel?.control(["op": "invalidate", "page": JSON(live.kernelPage)])
        notifyRecordingStateChanged(live)
    }

    func detachRecordingSink(_ recording: ActiveRecording, from live: LivePage?) {
        let shouldDetach = recording.lock.withLock { state -> Bool in
            guard !state.sinkDetached else { return false }
            state.sinkDetached = true
            return true
        }
        guard shouldDetach, let live else { return }
        live.state.withLock { state in
            state.videoSinks[recording.sinkID] = nil
        }
        reconcileViewers(live)
        notifyRecordingStateChanged(live)
    }

    func notifyRecordingStateChanged(_ live: LivePage) {
        live.broadcast(.page(live.liveState()))
        guard let thread = live.threadID else { return }
        let (cachedSpace, isActing) = state.withLock { ($0.spaces[thread], $0.acting.contains(thread)) }
        if let cachedSpace {
            live.broadcast(.overlay(overlay(cachedSpace, acting: isActing, page: live)))
        } else {
            Task.detached { [weak self] in
                guard let self, let space = await self.processor.read({ $0.browserSpaces[thread] }) else { return }
                let actingNow = self.state.withLock { $0.acting.contains(thread) }
                live.broadcast(.overlay(self.overlay(space, acting: actingNow, page: live)))
            }
        }
    }

    func abortRecording(for thread: ThreadID, reason: String) {
        let removed = state.withLock { state -> ActiveRecording? in
            state.activeRecordings.removeValue(forKey: thread)
        }
        guard let removed else { return }
        removed.markAborted(reason)
        detachRecordingSink(removed, from: live(removed.surfaceID))
        removed.recorder.abort()
    }

    func abortRecording(forSurface surface: SurfaceID, reason: String) {
        let matching = state.withLock { state -> [ThreadID] in
            state.activeRecordings.compactMap { $0.value.surfaceID == surface ? $0.key : nil }
        }
        for thread in matching {
            abortRecording(for: thread, reason: reason)
        }
    }

    func abortAllRecordings(reason: String) {
        let threads = state.withLock { Array($0.activeRecordings.keys) }
        for thread in threads {
            abortRecording(for: thread, reason: reason)
        }
    }

    private func makeRecordingURL(thread: ThreadID, id: String) -> URL {
        let dir = (threadDownloadsDirectory(thread) as NSString).appendingPathComponent("recordings")
        return URL(fileURLWithPath: dir).appendingPathComponent("\(id).mp4")
    }

    private func makeClipID() -> String {
        let stamp = Int(Date().timeIntervalSince1970 * 1000)
        return "rec-\(stamp)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    private func parseVideoOptions(_ arguments: JSON, defaultDurationMs: Int = 3_000,
                                   defaultMaxDurationMs: Int = 30_000) throws -> (options: BrowserVideoOptions, durationMs: Int, delivery: String) {
        let fps: Int
        if let rawFPS = arguments["fps"], !rawFPS.isNull {
            guard let val = rawFPS.int else {
                throw StepFailure("invalid_argument", ["field": "fps", "expected": "an integer between 1 and 30"])
            }
            fps = val
        } else {
            fps = 15
        }

        let maxWidth: Int
        if let rawWidth = arguments["maxWidth"], !rawWidth.isNull {
            guard let val = rawWidth.int else {
                throw StepFailure("invalid_argument", ["field": "maxWidth", "expected": "an integer (0 for native or 320-1920)"])
            }
            maxWidth = val
        } else {
            maxWidth = 1280
        }

        let durationMs: Int
        if let rawDuration = arguments["durationMs"], !rawDuration.isNull {
            guard let val = rawDuration.int else {
                throw StepFailure("invalid_argument", ["field": "durationMs", "expected": "an integer between 300 and 30000"])
            }
            durationMs = min(30_000, max(300, val))
        } else {
            durationMs = defaultDurationMs
        }

        let maxDurationMs: Int
        if let rawMaxDuration = arguments["maxDurationMs"], !rawMaxDuration.isNull {
            guard let val = rawMaxDuration.int else {
                throw StepFailure("invalid_argument", ["field": "maxDurationMs", "expected": "an integer between 1000 and 60000"])
            }
            maxDurationMs = min(60_000, max(1_000, val))
        } else {
            maxDurationMs = min(60_000, max(1_000, defaultMaxDurationMs))
        }

        let delivery = arguments["delivery"]?.string ?? "auto"
        guard ["auto", "file", "inline"].contains(delivery) else {
            throw StepFailure("invalid_argument", ["field": "delivery", "expected": "auto, file or inline"])
        }

        return (BrowserVideoOptions(fps: fps, maxWidth: maxWidth, maxDurationMs: maxDurationMs), durationMs, delivery)
    }

    private func buildTimeline(recording: ActiveRecording, live: LivePage?) -> [BrowserVideoEvent] {
        var events = recording.snapshotEvents()
        if let live {
            for entry in live.driver.diagnostics(after: recording.startDiagnosticSeq) {
                let relMs = max(0, Int(entry.timestampMs - recording.startedWallMs))
                switch entry.kind {
                case .console:
                    guard entry.level == "error" || entry.level == "warn" else { continue }
                    events.append(BrowserVideoEvent(
                        tMs: min(relMs, recording.elapsedMs),
                        kind: "console",
                        detail: ["level": JSON(entry.level), "text": JSON(String(entry.text.prefix(200)))]
                    ))
                case .network:
                    var detail: [String: JSON] = [
                        "method": JSON(entry.method ?? "GET"),
                        "url": JSON(String((entry.url ?? "").prefix(200))),
                    ]
                    if let status = entry.status { detail["status"] = JSON(status) } else { detail["error"] = JSON(entry.text) }
                    events.append(BrowserVideoEvent(tMs: min(relMs, recording.elapsedMs), kind: "network", detail: .object(detail)))
                }
            }
            for obs in live.driver.observations(after: recording.startDiagnosticSeq) {
                switch obs.kind {
                case let .navigated(url):
                    events.append(BrowserVideoEvent(tMs: recording.elapsedMs, kind: "navigated", detail: ["url": JSON(url)]))
                case let .dialog(dialog):
                    events.append(BrowserVideoEvent(tMs: recording.elapsedMs, kind: "dialog", detail: ["type": JSON(dialog.type)]))
                case .crashed:
                    events.append(BrowserVideoEvent(tMs: recording.elapsedMs, kind: "crashed", detail: [:]))
                default:
                    break
                }
            }
        }
        return events.sorted { $0.tMs < $1.tMs }
    }

    private func storeClip(_ clip: BrowserVideoClip, for thread: ThreadID) {
        state.withLock { state in
            var clips = state.completedClips[thread] ?? []
            clips.append(clip)
            if clips.count > Self.maxClipsPerThread {
                clips.removeFirst(clips.count - Self.maxClipsPerThread)
            }
            state.completedClips[thread] = clips
        }
    }

    private func finalizeClip(recording: ActiveRecording, live: LivePage?,
                              delivery: String, inlineVideoResource: Bool) async throws -> (clip: BrowserVideoClip, json: JSON, resource: BrowserToolResult.EmbeddedResource?) {
        recording.cancelAutoStop()
        let currentLive = live ?? self.live(recording.surfaceID)
        if let currentLive {
            state.withLock { $0.kernel }?.control(["op": "invalidate", "page": JSON(currentLive.kernelPage)])
            if recording.recorder.currentFrameCount == 0 {
                let startWait = ContinuousClock.now
                let waitDeadline = startWait + .milliseconds(4000)
                var lastRetry = startWait
                while recording.recorder.currentFrameCount == 0, ContinuousClock.now < waitDeadline {
                    if let reason = recording.abortedReason {
                        detachRecordingSink(recording, from: currentLive)
                        removeActiveRecording(recording)
                        recording.recorder.abort()
                        throw await hardStopForReason(recording.threadID, reason: reason)
                    }
                    let now = ContinuousClock.now
                    if now - lastRetry >= .milliseconds(700) {
                        lastRetry = now
                        state.withLock { $0.kernel }?.control(["op": "invalidate", "page": JSON(currentLive.kernelPage)])
                    }
                    try? await Task.sleep(for: .milliseconds(30))
                }
            } else {
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
        detachRecordingSink(recording, from: currentLive)
        removeActiveRecording(recording)

        try await assertAgentMayReturn(recording.threadID)
        if let current = await processor.read({ $0.browserSpaces[recording.threadID] }),
           current.epoch != recording.startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            recording.recorder.abort()
            throw await refuse(recording.threadID, "browser.control_taken", current)
        }
        if let reason = recording.abortedReason {
            recording.recorder.abort()
            throw await hardStopForReason(recording.threadID, reason: reason)
        }

        let endMicros = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
        let result: BrowserVideoResult
        do {
            result = try await recording.recorder.finish(endUptimeMicros: endMicros)
        } catch BrowserVideoError.aborted {
            throw await hardStopForReason(recording.threadID, reason: recording.abortedReason ?? "control_taken")
        } catch BrowserVideoError.noFrames {
            throw StepFailure("page_unresponsive", ["reason": "no_video_frames"])
        } catch let BrowserVideoError.writerFailed(msg) {
            throw StepFailure("page_unresponsive", ["reason": JSON(msg)])
        }

        do {
            try await assertAgentMayReturn(recording.threadID)
            if let current = await processor.read({ $0.browserSpaces[recording.threadID] }),
               current.epoch != recording.startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
                try? FileManager.default.removeItem(atPath: result.path)
                throw await refuse(recording.threadID, "browser.control_taken", current)
            }
            if let reason = recording.abortedReason {
                try? FileManager.default.removeItem(atPath: result.path)
                throw await hardStopForReason(recording.threadID, reason: reason)
            }
        } catch {
            try? FileManager.default.removeItem(atPath: result.path)
            throw error
        }

        let truncated = recording.lock.withLock { $0.autoStopTruncated ? "max_duration" : nil } ?? result.truncated
        let timeline = buildTimeline(recording: recording, live: currentLive)
        let clip = BrowserVideoClip(
            id: recording.id,
            threadID: recording.threadID,
            surfaceID: recording.surfaceID,
            pageLabel: recording.pageLabel,
            path: result.path,
            width: result.width,
            height: result.height,
            fps: result.fps,
            frames: result.frames,
            durationMs: result.durationMs,
            bytes: result.bytes,
            truncated: truncated,
            timeline: timeline
        )
        storeClip(clip, for: recording.threadID)

        var jsonObj = clip.toJSON(includeTimeline: true).object ?? [:]
        var resource: BrowserToolResult.EmbeddedResource?
        var inlineOmitted: String?
        let shouldTryInline: Bool
        let limit: Int
        switch delivery {
        case "inline":
            shouldTryInline = true
            limit = Self.explicitInlineMaxBytes
        case "auto":
            shouldTryInline = inlineVideoResource
            limit = Self.autoInlineMaxBytes
        default:
            shouldTryInline = false
            limit = 0
        }

        if shouldTryInline {
            if result.bytes <= limit, let data = try? Data(contentsOf: URL(fileURLWithPath: result.path)) {
                resource = BrowserToolResult.EmbeddedResource(uri: clip.uri, mimeType: clip.mimeType, data: data)
                jsonObj["delivered"] = "inline_and_file"
            } else {
                jsonObj["delivered"] = "file"
                inlineOmitted = "too_large"
            }
        } else {
            jsonObj["delivered"] = "file"
        }
        if let inlineOmitted { jsonObj["inlineOmitted"] = JSON(inlineOmitted) }

        return (clip, .object(jsonObj), resource)
    }

    private func removeActiveRecording(_ recording: ActiveRecording) {
        state.withLock {
            if $0.activeRecordings[recording.threadID]?.id == recording.id {
                $0.activeRecordings.removeValue(forKey: recording.threadID)
            }
        }
    }

    private func hardStopForReason(_ thread: ThreadID, reason: String) async -> Refusal {
        let code = reason == "space_ended" ? "browser.space_ended" : "browser.control_taken"
        return await refuse(thread, code, await processor.read { $0.browserSpaces[thread] })
    }

    // MARK: - veil_browser_record tool

    func recordTool(_ thread: ThreadID, _ arguments: JSON, inlineVideoResource: Bool) async throws -> BrowserToolResult {
        try await allowRead(thread)
        let action = arguments["action"]?.string ?? "capture"
        guard ["capture", "start", "stop", "status", "discard"].contains(action) else {
            throw StepFailure("invalid_argument", ["field": "action", "expected": "capture, start, stop, status or discard"])
        }

        switch action {
        case "status":
            let active = state.withLock { $0.activeRecordings[thread] }
            let clips = state.withLock { $0.completedClips[thread] ?? [] }
            let activeJSON: JSON = active.map { rec in
                [
                    "recordingId": JSON(rec.id),
                    "page": JSON(rec.pageLabel),
                    "elapsedMs": JSON(rec.elapsedMs),
                    "frames": JSON(rec.recorder.currentFrameCount),
                    "fps": JSON(rec.options.fps),
                    "maxWidth": JSON(rec.options.maxWidth),
                    "maxDurationMs": JSON(rec.options.maxDurationMs),
                ]
            } ?? .null
            return BrowserToolResult([
                "ok": true,
                "active": activeJSON,
                "clips": .array(clips.map { $0.toJSON(includeTimeline: false) }),
            ])

        case "discard":
            let hadActive = state.withLock { $0.activeRecordings[thread] != nil }
            abortRecording(for: thread, reason: "discarded")
            return BrowserToolResult(["ok": true, "discarded": JSON(hadActive)])

        case "start":
            if state.withLock({ $0.activeRecordings[thread] != nil }) {
                throw StepFailure("recording_active")
            }
            let (options, _, _) = try parseVideoOptions(arguments)
            let (record, live) = try await target(thread, arguments)
            let epoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
            let id = makeClipID()
            let outputURL = makeRecordingURL(thread: thread, id: id)
            let recorder = try BrowserVideoRecorder(outputURL: outputURL, options: options)
            let startMicros = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
            let recording = ActiveRecording(
                id: id,
                threadID: thread,
                surfaceID: record.id,
                pageLabel: record.label ?? "",
                sinkID: UUID(),
                recorder: recorder,
                startedUptimeMicros: startMicros,
                startEpoch: epoch,
                startDiagnosticSeq: live.driver.currentSeq,
                options: options
            )
            state.withLock { $0.activeRecordings[thread] = recording }
            attachRecordingSink(recording, to: live)

            let maxMs = options.maxDurationMs
            let autoTask = Task.detached { [weak self, weak live] in
                try? await Task.sleep(for: .milliseconds(maxMs))
                guard !Task.isCancelled, let self else { return }
                recording.lock.withLock { $0.autoStopTruncated = true }
                self.detachRecordingSink(recording, from: live)
            }
            recording.setAutoStopTask(autoTask)

            let deadline = ContinuousClock.now + .milliseconds(450)
            while recorder.currentFrameCount == 0, ContinuousClock.now < deadline {
                if let reason = recording.abortedReason {
                    state.withLock { _ = $0.activeRecordings.removeValue(forKey: thread) }
                    detachRecordingSink(recording, from: live)
                    recorder.abort()
                    throw await hardStopForReason(thread, reason: reason)
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
            try await assertAgentMayReturn(thread)
            return BrowserToolResult([
                "ok": true,
                "recordingId": JSON(id),
                "page": JSON(record.label ?? ""),
                "status": "recording",
                "fps": JSON(options.fps),
                "maxWidth": JSON(options.maxWidth),
                "maxDurationMs": JSON(options.maxDurationMs),
            ])

        case "stop":
            let delivery = arguments["delivery"]?.string ?? "auto"
            guard ["auto", "file", "inline"].contains(delivery) else {
                throw StepFailure("invalid_argument", ["field": "delivery", "expected": "auto, file or inline"])
            }
            guard let recording = state.withLock({ $0.activeRecordings[thread] }) else {
                throw StepFailure("no_active_recording")
            }
            let (_, json, resource) = try await finalizeClip(
                recording: recording,
                live: live(recording.surfaceID),
                delivery: delivery,
                inlineVideoResource: inlineVideoResource
            )
            var out = json.object ?? [:]
            out["ok"] = true
            return BrowserToolResult(.object(out), resource: resource)

        default: // "capture"
            if state.withLock({ $0.activeRecordings[thread] != nil }) {
                throw StepFailure("recording_active")
            }
            let (options, durationMs, delivery) = try parseVideoOptions(arguments, defaultDurationMs: 3_000)
            let (record, live) = try await target(thread, arguments)
            let epoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
            let id = makeClipID()
            let outputURL = makeRecordingURL(thread: thread, id: id)
            let recorder = try BrowserVideoRecorder(outputURL: outputURL, options: options)
            let startMicros = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
            let recording = ActiveRecording(
                id: id,
                threadID: thread,
                surfaceID: record.id,
                pageLabel: record.label ?? "",
                sinkID: UUID(),
                recorder: recorder,
                startedUptimeMicros: startMicros,
                startEpoch: epoch,
                startDiagnosticSeq: live.driver.currentSeq,
                options: options
            )
            state.withLock { $0.activeRecordings[thread] = recording }
            attachRecordingSink(recording, to: live)

            let deadline = ContinuousClock.now + .milliseconds(durationMs)
            while ContinuousClock.now < deadline {
                if let reason = recording.abortedReason {
                    state.withLock { _ = $0.activeRecordings.removeValue(forKey: thread) }
                    detachRecordingSink(recording, from: live)
                    recorder.abort()
                    throw await hardStopForReason(thread, reason: reason)
                }
                if let current = await processor.read({ $0.browserSpaces[thread] }),
                   current.epoch != epoch || current.controller.isExplicitHuman || current.waitingHandback {
                    state.withLock { _ = $0.activeRecordings.removeValue(forKey: thread) }
                    detachRecordingSink(recording, from: live)
                    recorder.abort()
                    throw await refuse(thread, "browser.control_taken", current)
                }
                if recorder.currentTruncatedReason != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }

            let (_, json, resource) = try await finalizeClip(
                recording: recording,
                live: live,
                delivery: delivery,
                inlineVideoResource: inlineVideoResource
            )
            var out = json.object ?? [:]
            out["ok"] = true
            return BrowserToolResult(.object(out), resource: resource)
        }
    }

    // MARK: - Scoped recording for veil_browser_act

    func beginActRecording(thread: ThreadID, record: BrowserPageRecord, live: LivePage,
                           epoch: UInt64, rawRecord: JSON?, batchTimeoutSeconds: Int = 60) async throws -> ActRecordingHandle? {
        let optsJSON: JSON?
        if let rawRecord, !rawRecord.isNull {
            if let boolVal = rawRecord.bool {
                optsJSON = boolVal ? [:] : nil
            } else if rawRecord.object != nil {
                optsJSON = rawRecord
            } else {
                throw StepFailure("invalid_argument", ["field": "record", "expected": "a boolean or options object"])
            }
        } else {
            optsJSON = nil
        }

        if let existing = state.withLock({ $0.activeRecordings[thread] }) {
            return .existing(existing)
        }
        guard let optsJSON else { return nil }

        let preRollMs = min(2_000, max(0, optsJSON["preRollMs"]?.int ?? 150))
        let postRollMs = min(5_000, max(0, optsJSON["postRollMs"]?.int ?? 400))
        let defaultMaxDurationMs = min(60_000, max(30_000, batchTimeoutSeconds * 1_000 + preRollMs + postRollMs))
        let (options, _, delivery) = try parseVideoOptions(optsJSON, defaultMaxDurationMs: defaultMaxDurationMs)

        let id = makeClipID()
        let outputURL = makeRecordingURL(thread: thread, id: id)
        let recorder = try BrowserVideoRecorder(outputURL: outputURL, options: options)
        let startMicros = Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000)
        let recording = ActiveRecording(
            id: id,
            threadID: thread,
            surfaceID: record.id,
            pageLabel: record.label ?? "",
            sinkID: UUID(),
            recorder: recorder,
            startedUptimeMicros: startMicros,
            startEpoch: epoch,
            startDiagnosticSeq: live.driver.currentSeq,
            options: options
        )
        attachRecordingSink(recording, to: live)
        state.withLock { $0.activeRecordings[thread] = recording }

        let waitMs = max(preRollMs, 150)
        let deadline = ContinuousClock.now + .milliseconds(waitMs)
        while ContinuousClock.now < deadline {
            if state.withLock({ $0.cancelled.contains(thread) }) {
                detachRecordingSink(recording, from: live)
                removeActiveRecording(recording)
                recorder.abort()
                return .scoped(recording: recording, live: live, postRollMs: postRollMs, delivery: delivery)
            }
            if preRollMs == 0, recorder.currentFrameCount > 0 {
                break
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return .scoped(recording: recording, live: live, postRollMs: postRollMs, delivery: delivery)
    }

    func recordStepMarker(_ handle: ActRecordingHandle?, step index: Int, action: String, label: String?, ok: Bool, ms: Int) {
        let recording: ActiveRecording
        switch handle {
        case let .scoped(rec, _, _, _): recording = rec
        case let .existing(rec): recording = rec
        case nil: return
        }
        var detail: [String: JSON] = [
            "step": JSON(index),
            "action": JSON(action),
            "ok": JSON(ok),
            "ms": JSON(ms),
        ]
        if let label, !label.isEmpty { detail["label"] = JSON(label) }
        recording.recordEvent(kind: "step", detail: .object(detail))
    }

    func abortActRecording(_ handle: ActRecordingHandle?, reason: String) {
        guard case let .scoped(recording, live, _, _) = handle else { return }
        recording.markAborted(reason)
        detachRecordingSink(recording, from: live)
        removeActiveRecording(recording)
        recording.recorder.abort()
    }

    func finishActRecording(_ handle: ActRecordingHandle?, inlineVideoResource: Bool,
                            isCancelled: @Sendable () -> Bool) async throws -> (json: JSON, resource: BrowserToolResult.EmbeddedResource?)? {
        guard case let .scoped(recording, live, postRollMs, delivery) = handle else { return nil }
        if postRollMs > 0 {
            let deadline = ContinuousClock.now + .milliseconds(postRollMs)
            while ContinuousClock.now < deadline {
                if isCancelled() || recording.abortedReason != nil {
                    abortActRecording(handle, reason: recording.abortedReason ?? "control_taken")
                    return nil
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        if isCancelled() || recording.abortedReason != nil {
            abortActRecording(handle, reason: recording.abortedReason ?? "control_taken")
            return nil
        }
        let (_, json, resource) = try await finalizeClip(
            recording: recording,
            live: live,
            delivery: delivery,
            inlineVideoResource: inlineVideoResource
        )
        return (json, resource)
    }

    // MARK: - MCP Resources

    public enum BrowserResourceError: Error, Sendable, Equatable {
        case refused(String)
        case notFound
        case tooLarge
    }

    public func listRecordings(for thread: ThreadID) async throws -> [BrowserVideoClip] {
        do {
            try await allowRead(thread)
        } catch let stop as Refusal {
            throw BrowserResourceError.refused(stop.result.text ?? BrowserCatalog.guidance("control_taken"))
        } catch {
            throw BrowserResourceError.refused(BrowserCatalog.guidance("control_taken"))
        }
        return state.withLock { $0.completedClips[thread] ?? [] }
    }

    public func readRecording(uri: String, for thread: ThreadID) async throws -> (clip: BrowserVideoClip, data: Data) {
        do {
            try await allowRead(thread)
        } catch let stop as Refusal {
            throw BrowserResourceError.refused(stop.result.text ?? BrowserCatalog.guidance("control_taken"))
        } catch {
            throw BrowserResourceError.refused(BrowserCatalog.guidance("control_taken"))
        }
        guard let clip = state.withLock({ $0.completedClips[thread]?.first(where: { $0.uri == uri }) }) else {
            throw BrowserResourceError.notFound
        }
        let url = URL(fileURLWithPath: clip.path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw BrowserResourceError.notFound
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0, size <= Self.maxResourceReadBytes else {
            throw size > Self.maxResourceReadBytes ? BrowserResourceError.tooLarge : BrowserResourceError.notFound
        }
        let data = try Data(contentsOf: url)
        return (clip, data)
    }
}
