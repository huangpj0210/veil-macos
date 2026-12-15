@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation
import os
import Testing
@testable import VeilSurfaces
@preconcurrency import VideoToolbox

private final class SyntheticH264Encoder {
    private let session: VTCompressionSession
    var emitted: [KernelVideoFrame] = []

    init(width: Int, height: Int) throws {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            throw NSError(domain: "SyntheticH264Encoder", code: Int(status))
        }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTCompressionSessionPrepareToEncodeFrames(created)
        self.session = created
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    func encodeSolidFrame(width: Int, height: Int, ptsMicros: Int64, red: UInt8, green: UInt8, blue: UInt8, forceKeyframe: Bool) throws {
        var pixelBuffer: CVPixelBuffer?
        let attrs: CFDictionary = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else {
            throw NSError(domain: "SyntheticH264Encoder", code: -1)
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let row = ptr + y * stride
                for x in 0..<width {
                    let offset = x * 4
                    row[offset] = blue
                    row[offset + 1] = green
                    row[offset + 2] = red
                    row[offset + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let props: CFDictionary? = forceKeyframe ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
        nonisolated(unsafe) var captured: [KernelVideoFrame] = []
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: ptsMicros, timescale: 1_000_000),
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { status, _, sample in
            guard status == noErr, let sample else { return }
            captured.append(contentsOf: Self.extractFrames(from: sample, ptsMicros: ptsMicros))
        }
        guard status == noErr else {
            throw NSError(domain: "SyntheticH264Encoder", code: Int(status))
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        emitted.append(contentsOf: captured)
    }

    private static func extractFrames(from sample: CMSampleBuffer, ptsMicros: Int64) -> [KernelVideoFrame] {
        var out: [KernelVideoFrame] = []
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFDictionary.self)
            if let notSync = CFDictionaryGetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque()) {
                let val = unsafeBitCast(notSync, to: CFBoolean.self)
                isKeyframe = !CFBooleanGetValue(val)
            }
        }
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return [] }
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        if isKeyframe {
            var spsPtr: UnsafePointer<UInt8>?
            var ppsPtr: UnsafePointer<UInt8>?
            var spsSize = 0
            var ppsSize = 0
            var nalLength = Int32(4)
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLength) == noErr,
               CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &nalLength) == noErr,
               let spsPtr, let ppsPtr {
                var cfg = Data([UInt8(nalLength), UInt8(spsSize >> 8), UInt8(spsSize & 0xFF)])
                cfg.append(spsPtr, count: spsSize)
                cfg.append(contentsOf: [UInt8(ppsSize >> 8), UInt8(ppsSize & 0xFF)])
                cfg.append(ppsPtr, count: ppsSize)
                out.append(KernelVideoFrame(page: 1, ptsMicros: ptsMicros, flags: 2, width: Int(dims.width), height: Int(dims.height), payload: cfg))
            }
        }
        if let block = CMSampleBufferGetDataBuffer(sample) {
            let len = CMBlockBufferGetDataLength(block)
            var data = Data(count: len)
            let copied = data.withUnsafeMutableBytes { buf -> OSStatus in
                guard let base = buf.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: base)
            }
            if copied == noErr {
                out.append(KernelVideoFrame(page: 1, ptsMicros: ptsMicros, flags: isKeyframe ? 1 : 0, width: Int(dims.width), height: Int(dims.height), payload: data))
            }
        }
        return out
    }
}

struct BrowserVideoRecorderTests {
    @Test func multiFrameRecordingProducesPlayableEvenMP4() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mp4 = tempDir.appendingPathComponent("multi.mp4")

        let encoder = try SyntheticH264Encoder(width: 1600, height: 901)
        for i in 0..<12 {
            try encoder.encodeSolidFrame(
                width: 1600, height: 901,
                ptsMicros: 1_000_000 + Int64(i) * 70_000,
                red: UInt8((i * 20) % 255), green: 120, blue: 220,
                forceKeyframe: i == 0
            )
        }

        let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 1280))
        for frame in encoder.emitted { recorder.append(frame) }

        let result = try await recorder.finish(endUptimeMicros: 1_000_000 + 12 * 70_000)
        #expect(result.width == 1280)
        #expect(result.height % 2 == 0)
        #expect(result.frames >= 8)
        #expect(result.bytes > 0)
        #expect(FileManager.default.fileExists(atPath: mp4.path))

        let asset = AVURLAsset(url: mp4)
        let playable = try await asset.load(.isPlayable)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(playable)
        #expect(tracks.count == 1)
        let naturalSize = try await tracks[0].load(.naturalSize)
        #expect(Int(naturalSize.width) == result.width)
        #expect(Int(naturalSize.height) == result.height)
    }

    @Test func staticFrameHoldProducesExpectedDuration() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mp4 = tempDir.appendingPathComponent("static.mp4")

        let encoder = try SyntheticH264Encoder(width: 640, height: 480)
        try encoder.encodeSolidFrame(width: 640, height: 480, ptsMicros: 5_000_000, red: 40, green: 180, blue: 90, forceKeyframe: true)

        let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 1280))
        for frame in encoder.emitted { recorder.append(frame) }

        let result = try await recorder.finish(endUptimeMicros: 5_600_000)
        #expect(result.durationMs >= 500)
        let asset = AVURLAsset(url: mp4)
        let duration = try await asset.load(.duration)
        #expect(CMTimeGetSeconds(duration) >= 0.45)

        let generator = AVAssetImageGenerator(asset: asset)
        let image = try generator.copyCGImage(at: .zero, actualTime: nil)
        #expect(image.width == 640 && image.height == 480)
    }

    @Test func midRecordingResolutionChangeScalesCleanly() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mp4 = tempDir.appendingPathComponent("resize.mp4")

        let first = try SyntheticH264Encoder(width: 1280, height: 800)
        for i in 0..<3 {
            try first.encodeSolidFrame(width: 1280, height: 800, ptsMicros: 1_000_000 + Int64(i) * 80_000,
                                       red: 10, green: 200, blue: 50, forceKeyframe: i == 0)
        }
        let second = try SyntheticH264Encoder(width: 800, height: 600)
        for i in 0..<3 {
            try second.encodeSolidFrame(width: 800, height: 600, ptsMicros: 1_300_000 + Int64(i) * 80_000,
                                        red: 220, green: 50, blue: 40, forceKeyframe: i == 0)
        }

        let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 1280))
        for frame in first.emitted + second.emitted { recorder.append(frame) }

        let result = try await recorder.finish(endUptimeMicros: 1_550_000)
        #expect(result.width == 1280 && result.height == 800)
        #expect(result.frames >= 4)
        let asset = AVURLAsset(url: mp4)
        #expect(try await asset.load(.isPlayable))
    }

    @Test func takeoverMayReleaseLastOwnerBeforeWriterCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("veil-takeover-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let encoder = try SyntheticH264Encoder(width: 320, height: 240)
        for i in 0..<5 {
            try encoder.encodeSolidFrame(width: 320, height: 240, ptsMicros: 1_000_000 + Int64(i) * 70_000,
                                         red: 100, green: 100, blue: 200, forceKeyframe: i == 0)
        }
        weak var released: BrowserVideoRecorder?
        do {
            let recorder = try BrowserVideoRecorder(outputURL: directory.appendingPathComponent("partial.mp4"))
            released = recorder
            for frame in encoder.emitted { recorder.append(frame) }
            let deadline = ContinuousClock.now + .seconds(3)
            while recorder.currentFrameCount == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(recorder.currentFrameCount > 0)
            recorder.abort()
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while released != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("partial.mp4").path))
        // AVFoundation may unlink its sibling staging file just after the writer
        // is released. Use the same deadline and still require an empty directory.
        var remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        while !remaining.isEmpty, remaining.allSatisfy({ $0.hasPrefix("partial.mp4.sb-") }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        }
        #expect(remaining.isEmpty)
    }

    @Test(arguments: [false, true])
    func abortDeletesPartialFile(afterFirstFrame: Bool) async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let mp4 = tempDir.appendingPathComponent("aborted.mp4")

        let encoder = try SyntheticH264Encoder(width: 640, height: 480)
        for i in 0..<4 {
            try encoder.encodeSolidFrame(width: 640, height: 480, ptsMicros: 1_000_000 + Int64(i) * 70_000,
                                       red: 100, green: 100, blue: 200, forceKeyframe: i == 0)
        }

        let deadline = ContinuousClock.now + .seconds(2)
        weak var released: BrowserVideoRecorder?
        do {
            let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 1280))
            released = recorder
            for frame in encoder.emitted { recorder.append(frame) }
            if afterFirstFrame {
                while recorder.currentFrameCount == 0, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(recorder.currentFrameCount > 0)
                try #require(FileManager.default.fileExists(atPath: mp4.path))
            }
            recorder.abort()
            await #expect(throws: BrowserVideoError.aborted) {
                _ = try await recorder.finish()
            }
        }

        // An in-flight decode may still create the file after abort returns.
        // The serial teardown retains the recorder through cancellation and unlink.
        while released != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(released == nil)
        #expect(!FileManager.default.fileExists(atPath: mp4.path))
    }

    /// Regression: abort() landing while finish() is finalizing used to delete the output
    /// file under the in-flight finishWriting completion, yielding success-with-missing-file.
    /// finish()'s block is enqueued synchronously before abort() runs here, so the abort
    /// deterministically lands inside the finalization window: finish must win atomically.
    @Test func abortDuringFinalizationNeverDeletesFinishedOutput() async throws {
        for iteration in 0..<4 {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-abort-race-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let mp4 = tempDir.appendingPathComponent("abort-race-\(iteration).mp4")

            let encoder = try SyntheticH264Encoder(width: 64, height: 64)
            for i in 0..<4 {
                try encoder.encodeSolidFrame(width: 64, height: 64, ptsMicros: 1_000_000 + Int64(i) * 70_000,
                                             red: 120, green: 30, blue: 200, forceKeyframe: i == 0)
            }
            let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 64))
            for frame in encoder.emitted { recorder.append(frame) }
            try await Task.sleep(for: .milliseconds(50))

            async let finishResult = recorder.finish(endUptimeMicros: 1_300_000)
            // Give the finish task a moment to enter finalization so the abort lands inside
            // the finishWriting window; if scheduling delays it further the abort simply wins
            // instead, which the aborted branch below also covers.
            try? await Task.sleep(for: .milliseconds(5))
            recorder.abort()
            do {
                let result = try await finishResult
                // finish won: the output must exist, match the reported size, and stay playable.
                #expect(FileManager.default.fileExists(atPath: mp4.path), "finish succeeded but output missing (iteration \(iteration))")
                let size = ((try? FileManager.default.attributesOfItem(atPath: mp4.path)[.size] as? NSNumber)?.intValue) ?? -1
                #expect(size == result.bytes, "finish succeeded but size mismatch (iteration \(iteration))")
                #expect(result.bytes > 0)
                let asset = AVURLAsset(url: mp4)
                #expect(try await asset.load(.isPlayable))
            } catch BrowserVideoError.aborted {
                // abort won before finalization started: the file must be gone.
                #expect(!FileManager.default.fileExists(atPath: mp4.path), "aborted but output lingers (iteration \(iteration))")
            }
        }
    }

    /// Regression: frames that passed append()'s gate just before finish() set `closed`
    /// could land on the serial queue after the finish teardown and lazily recreate the
    /// writer, rewriting the finalized output file. After finish() returns the file must
    /// stay byte-stable no matter how hard appends raced the finish.
    @Test func appendFloodingFinishNeverMutatesFinalizedFile() async throws {
        let encoder = try SyntheticH264Encoder(width: 64, height: 64)
        for i in 0..<6 {
            try encoder.encodeSolidFrame(width: 64, height: 64, ptsMicros: 1_000_000 + Int64(i) * 60_000,
                                         red: 90, green: 60, blue: 160, forceKeyframe: i == 0)
        }
        let frames = encoder.emitted
        #expect(!frames.isEmpty)

        for iteration in 0..<3 {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-vrec-race-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let mp4 = tempDir.appendingPathComponent("race-\(iteration).mp4")

            let recorder = try BrowserVideoRecorder(outputURL: mp4, options: BrowserVideoOptions(fps: 15, maxWidth: 64))
            let stop = OSAllocatedUnfairLock(initialState: false)
            let flooders = (0..<4).map { _ in
                Task.detached {
                    var index = 0
                    while !stop.withLock({ $0 }) {
                        for _ in 0..<20 {
                            recorder.append(frames[index % frames.count])
                            index += 1
                        }
                        await Task.yield()
                    }
                }
            }
            // Let the flood saturate the serial queue, then finish mid-stream.
            try await Task.sleep(for: .milliseconds(10))
            let result = try await recorder.finish(endUptimeMicros: 1_400_000)
            stop.withLock { $0 = true }
            for flooder in flooders { _ = await flooder.value }

            #expect(result.bytes > 0)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: mp4.path),
                  let sizeAfterFinish = (attrs[.size] as? NSNumber)?.intValue else {
                Issue.record("output missing right after finish")
                continue
            }
            // Drain any in-flight queue work, then verify the finalized file never changes.
            try await Task.sleep(for: .milliseconds(100))
            let sizeLater = ((try? FileManager.default.attributesOfItem(atPath: mp4.path)[.size] as? NSNumber)?.intValue) ?? -1
            #expect(sizeLater == sizeAfterFinish, "finalized output mutated after finish (iteration \(iteration))")
            let asset = AVURLAsset(url: mp4)
            #expect(try await asset.load(.isPlayable))
        }
    }
}
