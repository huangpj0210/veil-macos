@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Darwin
import Foundation
import os
import VeilEngine
@preconcurrency import VideoToolbox

/// Options controlling how browser-rendered frames are recorded into `.mp4`.
public struct BrowserVideoOptions: Sendable, Equatable {
    public var fps: Int
    public var maxWidth: Int
    public var maxDurationMs: Int
    public var maxBytes: Int

    public init(fps: Int = 15, maxWidth: Int = 1280, maxDurationMs: Int = 30_000, maxBytes: Int = 20 * 1024 * 1024) {
        self.fps = min(30, max(1, fps))
        self.maxWidth = maxWidth <= 0 ? 0 : min(1920, max(320, maxWidth))
        self.maxDurationMs = min(60_000, max(300, maxDurationMs))
        self.maxBytes = max(256 * 1024, maxBytes)
    }
}

/// Synchronized event marker captured alongside a browser recording.
public struct BrowserVideoEvent: Sendable, Equatable {
    public var tMs: Int
    public var kind: String
    public var detail: JSON

    public init(tMs: Int, kind: String, detail: JSON = [:]) {
        self.tMs = tMs
        self.kind = kind
        self.detail = detail
    }

    public func toJSON() -> JSON {
        ["tMs": JSON(tMs), "kind": JSON(kind), "detail": detail]
    }
}

/// Metadata for a completed browser recording stored on disk for a thread.
public struct BrowserVideoClip: Sendable, Equatable {
    public var id: String
    public var threadID: ThreadID
    public var surfaceID: SurfaceID
    public var pageLabel: String
    public var path: String
    public var uri: String
    public var mimeType: String
    public var width: Int
    public var height: Int
    public var fps: Int
    public var frames: Int
    public var durationMs: Int
    public var bytes: Int
    public var truncated: String?
    public var timeline: [BrowserVideoEvent]
    public var createdAt: Date

    public init(id: String, threadID: ThreadID, surfaceID: SurfaceID, pageLabel: String, path: String,
                width: Int, height: Int, fps: Int, frames: Int, durationMs: Int, bytes: Int,
                truncated: String? = nil, timeline: [BrowserVideoEvent] = [], createdAt: Date = Date()) {
        self.id = id
        self.threadID = threadID
        self.surfaceID = surfaceID
        self.pageLabel = pageLabel
        self.path = path
        self.uri = "veil://browser/recordings/\(id).mp4"
        self.mimeType = "video/mp4"
        self.width = width
        self.height = height
        self.fps = fps
        self.frames = frames
        self.durationMs = durationMs
        self.bytes = bytes
        self.truncated = truncated
        self.timeline = timeline
        self.createdAt = createdAt
    }

    public func toJSON(includeTimeline: Bool = true) -> JSON {
        var obj: [String: JSON] = [
            "id": JSON(id),
            "page": JSON(pageLabel),
            "path": JSON(path),
            "uri": JSON(uri),
            "mimeType": JSON(mimeType),
            "width": JSON(width),
            "height": JSON(height),
            "fps": JSON(fps),
            "frames": JSON(frames),
            "durationMs": JSON(durationMs),
            "bytes": JSON(bytes),
        ]
        if let truncated { obj["truncated"] = JSON(truncated) }
        if includeTimeline { obj["timeline"] = .array(timeline.map { $0.toJSON() }) }
        return .object(obj)
    }
}

/// Output summary produced by `BrowserVideoRecorder.finish`.
public struct BrowserVideoResult: Sendable {
    public var path: String
    public var width: Int
    public var height: Int
    public var fps: Int
    public var frames: Int
    public var durationMs: Int
    public var bytes: Int
    public var truncated: String?
}

public enum BrowserVideoError: Error, Sendable, Equatable {
    case aborted
    case noFrames
    case writerFailed(String)
}

/// Decodes AVCC H.264 `KernelVideoFrame`s from `veil-browser` and writes an `.mp4`
/// clip optimized for agent video inspection (even dimensions, real-time pacing,
/// bounded size/duration, static-frame end hold).
public final class BrowserVideoRecorder: @unchecked Sendable {
    public let outputURL: URL
    public let options: BrowserVideoOptions

    private struct SharedState {
        var closed = false
        var aborted = false
        var finishing = false
        var frameCount = 0
        var truncated: String?
    }

    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let queue = DispatchQueue(label: "com.veildawn.veil.browser.recorder", qos: .userInitiated)

    // Accessed exclusively on `queue`.
    private var formatDescription: CMVideoFormatDescription?
    private var formatDimensions = CMVideoDimensions(width: 0, height: 0)
    private var decompressionSession: VTDecompressionSession?
    private var transferSession: VTPixelTransferSession?
    private var awaitingKeyframe = true

    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var outputWidth = 0
    private var outputHeight = 0

    private var firstFramePtsUs: Int64?
    private var lastSourcePtsUs: Int64 = 0
    private var lastWrittenPtsUs: Int64 = 0
    private var framesWritten = 0
    private var lastFrame: CVPixelBuffer?
    private var truncatedReason: String?
    private var writerError: String?
    private var finishStarted = false

    public init(outputURL: URL, options: BrowserVideoOptions = BrowserVideoOptions()) throws {
        self.outputURL = outputURL
        self.options = options
        try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
    }

    public var currentFrameCount: Int {
        lock.withLock { $0.frameCount }
    }

    public var currentTruncatedReason: String? {
        lock.withLock { $0.truncated }
    }

    public func append(_ frame: KernelVideoFrame) {
        // Check-and-enqueue atomically under the lock: finish()/abort() flip their flags under
        // the same lock before enqueuing teardown, so a frame block can never be ordered after
        // the teardown it must not outlive. queue.async is non-blocking, so this cannot deadlock.
        lock.withLock { state in
            guard !state.closed && !state.aborted && state.truncated == nil else { return }
            queue.async { [weak self] in
                self?.processFrame(frame)
            }
        }
    }

    public func abort() {
        let shouldTeardown = lock.withLock { state -> Bool in
            if state.aborted { return false }
            state.aborted = true
            state.closed = true
            // Once finish() has started it owns the output file through the asynchronous
            // finishWriting finalization; tearing down here would delete the file under it.
            // finish()'s own error paths remove the file when finalization fails.
            return !state.finishing
        }
        guard shouldTeardown else { return }
        // Takeover drops the service's last reference immediately. Keep the
        // writer alive until cancellation also removes its private staging file.
        queue.async { [self] in
            tearDownMedia(cancelWriter: true)
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    public func finish(endUptimeMicros: Int64? = nil) async throws -> BrowserVideoResult {
        let preflight = lock.withLock { state -> (aborted: Bool, alreadyFinishing: Bool) in
            let already = state.finishing
            if !already {
                state.finishing = true
                state.closed = true
            }
            return (state.aborted, already)
        }
        if preflight.alreadyFinishing { throw BrowserVideoError.writerFailed("finish already in progress") }
        if preflight.aborted { throw BrowserVideoError.aborted }

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                finishStarted = true
                if lock.withLock({ $0.aborted }) {
                    tearDownMedia(cancelWriter: true)
                    try? FileManager.default.removeItem(at: outputURL)
                    continuation.resume(throwing: BrowserVideoError.aborted)
                    return
                }
                if let writerError {
                    tearDownMedia(cancelWriter: true)
                    try? FileManager.default.removeItem(at: outputURL)
                    continuation.resume(throwing: BrowserVideoError.writerFailed(writerError))
                    return
                }
                guard let writer, let writerInput, let adaptor, framesWritten > 0, let firstFramePtsUs else {
                    tearDownMedia(cancelWriter: true)
                    try? FileManager.default.removeItem(at: outputURL)
                    continuation.resume(throwing: BrowserVideoError.noFrames)
                    return
                }

                let maxDurationUs = Int64(options.maxDurationMs) * 1000
                let rawEndUs: Int64
                if let endUptimeMicros, endUptimeMicros >= firstFramePtsUs {
                    rawEndUs = endUptimeMicros - firstFramePtsUs
                } else {
                    rawEndUs = lastWrittenPtsUs
                }
                let targetEndUs = min(maxDurationUs, max(lastWrittenPtsUs, rawEndUs))
                if let lastFrame, targetEndUs - lastWrittenPtsUs >= 16_000, writerInput.isReadyForMoreMediaData {
                    let holdTime = CMTime(value: targetEndUs, timescale: 1_000_000)
                    if adaptor.append(lastFrame, withPresentationTime: holdTime) {
                        lastWrittenPtsUs = targetEndUs
                    }
                }

                let finalDurationMs = max(1, Int((max(targetEndUs, lastWrittenPtsUs) + 500) / 1000))
                let width = outputWidth
                let height = outputHeight
                let frames = framesWritten
                let fps = options.fps
                let truncated = truncatedReason
                let outputURL = self.outputURL

                writerInput.markAsFinished()
                releaseSessions()
                self.lastFrame = nil
                self.writer = nil
                self.writerInput = nil
                self.adaptor = nil
                nonisolated(unsafe) let finishedWriter = writer

                finishedWriter.finishWriting {
                    let status = finishedWriter.status
                    let errorMessage = finishedWriter.error?.localizedDescription
                    if status == .completed {
                        let bytes = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.intValue ?? 0
                        continuation.resume(returning: BrowserVideoResult(
                            path: outputURL.path,
                            width: width,
                            height: height,
                            fps: fps,
                            frames: frames,
                            durationMs: finalDurationMs,
                            bytes: bytes,
                            truncated: truncated
                        ))
                    } else {
                        try? FileManager.default.removeItem(at: outputURL)
                        continuation.resume(throwing: BrowserVideoError.writerFailed(errorMessage ?? "unknown"))
                    }
                }
            }
        }
    }

    // MARK: - Queue-confined pipeline

    private func processFrame(_ frame: KernelVideoFrame) {
        // `finishStarted` is queue-confined, so it discriminates by queue order: frame blocks
        // enqueued before finish()'s teardown still process, while any late frame ordered
        // after it must not lazily recreate the writer for the finalized output file.
        guard !finishStarted, !lock.withLock({ $0.aborted }), truncatedReason == nil, writerError == nil else { return }

        if frame.isConfig {
            if let description = parseFormatDescription(frame.payload) {
                let dims = CMVideoFormatDescriptionGetDimensions(description)
                let changed = formatDescription == nil
                    || dims.width != formatDimensions.width
                    || dims.height != formatDimensions.height
                formatDescription = description
                formatDimensions = dims
                if changed {
                    releaseDecompressionSession()
                    awaitingKeyframe = true
                }
            }
            return
        }

        guard let formatDescription else { return }
        if awaitingKeyframe {
            guard frame.isKeyframe else { return }
            awaitingKeyframe = false
        }

        if decompressionSession == nil {
            guard createDecompressionSession(for: formatDescription) else { return }
        }
        guard let decompressionSession else { return }
        guard let sample = makeSampleBuffer(payload: frame.payload, format: formatDescription, ptsMicros: frame.ptsMicros, isKeyframe: frame.isKeyframe) else {
            return
        }

        nonisolated(unsafe) var decodedPixelBuffer: CVPixelBuffer?
        nonisolated(unsafe) var decodeStatus: OSStatus = noErr
        let callStatus = VTDecompressionSessionDecodeFrame(
            decompressionSession,
            sampleBuffer: sample,
            flags: [],
            infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            decodeStatus = status
            if status == noErr, let imageBuffer {
                decodedPixelBuffer = imageBuffer
            }
        }
        if callStatus != noErr || decodeStatus != noErr {
            awaitingKeyframe = true
            return
        }
        guard let pixelBuffer = decodedPixelBuffer else { return }
        appendDecodedFrame(pixelBuffer, ptsMicros: frame.ptsMicros)
    }

    private func appendDecodedFrame(_ pixelBuffer: CVPixelBuffer, ptsMicros: Int64) {
        let srcWidth = CVPixelBufferGetWidth(pixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard srcWidth >= 2, srcHeight >= 2 else { return }

        if writer == nil {
            guard setupWriter(sourceWidth: srcWidth, sourceHeight: srcHeight) else { return }
        }
        guard let writer, let writerInput, let adaptor, let transferSession else { return }
        if writer.status == .failed {
            writerError = writer.error?.localizedDescription ?? "writer failed"
            return
        }

        if let firstFramePtsUs {
            let minIntervalUs = Int64(1_000_000 / max(1, options.fps))
            if framesWritten > 0, ptsMicros - lastSourcePtsUs < minIntervalUs {
                return
            }
            let rawRelUs = max(0, ptsMicros - firstFramePtsUs)
            if rawRelUs > Int64(options.maxDurationMs) * 1000 {
                truncatedReason = "max_duration"
                lock.withLock { $0.truncated = "max_duration" }
                return
            }
        }

        if framesWritten > 0, framesWritten % 10 == 0,
           let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
           let size = (attrs[.size] as? NSNumber)?.intValue,
           size >= options.maxBytes {
            truncatedReason = "max_bytes"
            lock.withLock { $0.truncated = "max_bytes" }
            return
        }

        if !writerInput.isReadyForMoreMediaData {
            let maxWaitNs: UInt64 = framesWritten == 0 ? 200_000_000 : 40_000_000
            let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            while !writerInput.isReadyForMoreMediaData {
                if lock.withLock({ $0.aborted }) { return }
                if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - startNs >= maxWaitNs { return }
                usleep(2_000)
            }
        }
        guard let targetBuffer = makeOutputPixelBuffer(pool: adaptor.pixelBufferPool, width: outputWidth, height: outputHeight) else {
            return
        }
        guard VTPixelTransferSessionTransferImage(transferSession, from: pixelBuffer, to: targetBuffer) == noErr else {
            return
        }

        let relUs: Int64
        if let first = firstFramePtsUs {
            relUs = max(lastWrittenPtsUs + 1_000, ptsMicros - first)
        } else {
            firstFramePtsUs = ptsMicros
            relUs = 0
        }

        let cmTime = CMTime(value: relUs, timescale: 1_000_000)
        guard adaptor.append(targetBuffer, withPresentationTime: cmTime) else {
            writerError = writer.error?.localizedDescription ?? "append failed"
            return
        }

        lastFrame = targetBuffer
        lastSourcePtsUs = ptsMicros
        lastWrittenPtsUs = relUs
        framesWritten += 1
        lock.withLock { $0.frameCount = framesWritten }
    }

    private func setupWriter(sourceWidth: Int, sourceHeight: Int) -> Bool {
        let targetWidth: Int
        if options.maxWidth > 0, sourceWidth > options.maxWidth {
            targetWidth = options.maxWidth
        } else {
            targetWidth = sourceWidth
        }
        let scale = Double(targetWidth) / Double(sourceWidth)
        let evenWidth = max(2, (targetWidth / 2) * 2)
        let scaledHeight = Int((Double(sourceHeight) * scale).rounded())
        let evenHeight = max(2, (scaledHeight / 2) * 2)

        do {
            let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            assetWriter.shouldOptimizeForNetworkUse = true

            let bitrate = max(800_000, min(4_000_000, Int(Double(evenWidth * evenHeight) * Double(options.fps) * 0.14)))
            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
            ]
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: evenWidth,
                AVVideoHeightKey: evenHeight,
                AVVideoCompressionPropertiesKey: compression,
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true
            let sourceAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: evenWidth,
                kCVPixelBufferHeightKey as String: evenHeight,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: sourceAttributes
            )
            guard assetWriter.canAdd(input) else {
                writerError = "cannot add video input"
                return false
            }
            assetWriter.add(input)
            guard assetWriter.startWriting() else {
                writerError = assetWriter.error?.localizedDescription ?? "startWriting failed"
                return false
            }
            assetWriter.startSession(atSourceTime: .zero)

            var transfer: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer) == noErr,
                  let transfer else {
                assetWriter.cancelWriting()
                writerError = "transfer session failed"
                return false
            }
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)

            self.writer = assetWriter
            self.writerInput = input
            self.adaptor = pixelAdaptor
            self.transferSession = transfer
            self.outputWidth = evenWidth
            self.outputHeight = evenHeight
            return true
        } catch {
            writerError = error.localizedDescription
            return false
        }
    }

    private func makeOutputPixelBuffer(pool: CVPixelBufferPool?, width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        if let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer {
            return buffer
        }
        let attrs: CFDictionary = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }

    private func createDecompressionSession(for description: CMVideoFormatDescription) -> Bool {
        releaseDecompressionSession()
        let destinationAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: description,
            decoderSpecification: nil,
            imageBufferAttributes: destinationAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            return false
        }
        decompressionSession = session
        return true
    }

    private func releaseDecompressionSession() {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
    }

    private func releaseSessions() {
        releaseDecompressionSession()
        if let transfer = transferSession {
            VTPixelTransferSessionInvalidate(transfer)
            transferSession = nil
        }
    }

    private func tearDownMedia(cancelWriter: Bool) {
        releaseSessions()
        lastFrame = nil
        if cancelWriter, let writer {
            writer.cancelWriting()
        }
        writer = nil
        writerInput = nil
        adaptor = nil
    }

    private func parseFormatDescription(_ payload: Data) -> CMVideoFormatDescription? {
        let bytes = [UInt8](payload)
        guard bytes.count > 5 else { return nil }
        let nal = Int32(bytes[0])
        guard [1, 2, 4].contains(nal) else { return nil }
        let spsLength = Int(bytes[1]) << 8 | Int(bytes[2])
        guard spsLength > 0, bytes.count >= 3 + spsLength + 2 else { return nil }
        let sps = Array(bytes[3..<(3 + spsLength)])
        let ppsStart = 3 + spsLength
        let ppsLength = Int(bytes[ppsStart]) << 8 | Int(bytes[ppsStart + 1])
        guard ppsLength > 0, bytes.count >= ppsStart + 2 + ppsLength else { return nil }
        let pps = Array(bytes[(ppsStart + 2)..<(ppsStart + 2 + ppsLength)])
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { spsPtr in
            pps.withUnsafeBufferPointer { ppsPtr -> OSStatus in
                guard let spsBase = spsPtr.baseAddress, let ppsBase = ppsPtr.baseAddress else { return -1 }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: nal,
                    formatDescriptionOut: &description
                )
            }
        }
        return status == noErr ? description : nil
    }

    private func makeSampleBuffer(payload: Data, format: CMVideoFormatDescription, ptsMicros: Int64, isKeyframe: Bool) -> CMSampleBuffer? {
        guard payload.count >= 4 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payload.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payload.count,
            flags: 0,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = payload.withUnsafeBytes { bytes -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: ptsMicros, timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var size = payload.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if !isKeyframe,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }
}
