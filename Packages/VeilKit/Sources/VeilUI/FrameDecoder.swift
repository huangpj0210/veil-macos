import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox

/// A decoded buffer handed to the main thread; nothing else touches it meanwhile.
struct DecodedFrame: @unchecked Sendable { let buffer: CVPixelBuffer }

/// Hardware H.264 decoding to IOSurface-backed BGRA buffers that a layer can show directly.
final class FrameDecoder: @unchecked Sendable {
    private struct SessionHandle: @unchecked Sendable {
        let session: VTDecompressionSession
        let generation: UInt64
    }

    var output: ((CVPixelBuffer) -> Void)?
    var onDecodeFailure: (@Sendable () -> Void)?
    private let lock = OSAllocatedUnfairLock()
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var generation: UInt64 = 0
    private var pendingDisplay: (buffer: CVPixelBuffer, pts: CMTime, generation: UInt64)?
    private var displayScheduled = false
    private var lastDisplayedPTS: CMTime = .invalid

    func decode(_ sample: CMSampleBuffer) {
        guard let current = CMSampleBufferGetFormatDescription(sample) else { return }
        lock.lock()
        let handle: SessionHandle?
        if session == nil || format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: current) }) == true {
            if let existing = session { VTDecompressionSessionInvalidate(existing) }
            session = nil
            format = nil
            pendingDisplay = nil
            lastDisplayedPTS = .invalid
            generation &+= 1
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            var created: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: current, decoderSpecification: nil,
                                                      imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                                      decompressionSessionOut: &created)
            if status == noErr, let created {
                session = created
                format = current
                handle = SessionHandle(session: created, generation: generation)
            } else {
                handle = nil
            }
        } else if let session {
            handle = SessionHandle(session: session, generation: generation)
        } else {
            handle = nil
        }
        lock.unlock()
        guard let handle else { return }
        let gen = handle.generation
        let decodeStatus = VTDecompressionSessionDecodeFrame(handle.session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
                                                             infoFlagsOut: nil) { [weak self] status, _, image, presentationTimeStamp, _ in
            guard let self else { return }
            guard status == noErr, let image else {
                if status != noErr {
                    self.invalidateIfMatching(generation: gen)?()
                }
                return
            }
            self.enqueueDisplay(image, pts: presentationTimeStamp, generation: gen)
        }
        if decodeStatus != noErr {
            invalidateIfMatching(generation: gen)?()
        }
    }

    private func enqueueDisplay(_ buffer: CVPixelBuffer, pts: CMTime, generation targetGeneration: UInt64) {
        lock.lock()
        guard generation == targetGeneration else {
            lock.unlock()
            return
        }
        if lastDisplayedPTS.isValid, pts.isValid, CMTimeCompare(pts, lastDisplayedPTS) < 0 {
            lock.unlock()
            return
        }
        if let existing = pendingDisplay, existing.generation == targetGeneration,
           existing.pts.isValid, pts.isValid, CMTimeCompare(pts, existing.pts) < 0 {
            lock.unlock()
            return
        }
        pendingDisplay = (buffer, pts, targetGeneration)
        let shouldDispatch = !displayScheduled
        if shouldDispatch {
            displayScheduled = true
        }
        lock.unlock()
        if shouldDispatch {
            DispatchQueue.main.async { [weak self] in
                self?.drainPendingDisplay()
            }
        }
    }

    private func drainPendingDisplay() {
        lock.lock()
        displayScheduled = false
        guard let pending = pendingDisplay, pending.generation == generation else {
            pendingDisplay = nil
            lock.unlock()
            return
        }
        pendingDisplay = nil
        if pending.pts.isValid {
            lastDisplayedPTS = pending.pts
        }
        lock.unlock()
        let frame = DecodedFrame(buffer: pending.buffer)
        output?(frame.buffer)
    }

    @discardableResult
    private func invalidateIfMatching(generation targetGeneration: UInt64) -> (@Sendable () -> Void)? {
        lock.lock()
        guard generation == targetGeneration, let existing = session else {
            lock.unlock()
            return nil
        }
        VTDecompressionSessionInvalidate(existing)
        session = nil
        format = nil
        pendingDisplay = nil
        lastDisplayedPTS = .invalid
        generation &+= 1
        let failureCallback = onDecodeFailure
        lock.unlock()
        return failureCallback
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        pendingDisplay = nil
        lastDisplayedPTS = .invalid
        generation &+= 1
    }

    /// The color at the frame's right edge, for space a growing viewer uncovers.
    static func edgeColor(_ buffer: CVPixelBuffer) -> CGColor? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0 else { return nil }
        let pixel = base.advanced(by: (height / 2) * row + (width - 1) * 4).assumingMemoryBound(to: UInt8.self)
        return CGColor(srgbRed: CGFloat(pixel[2]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[0]) / 255, alpha: 1)
    }

    deinit { invalidate() }
}
