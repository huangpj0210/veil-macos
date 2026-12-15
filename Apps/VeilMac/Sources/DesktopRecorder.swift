import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VeilUI

private final class ScreenVideoWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.veildawn.veil.desktop-recorder")
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private var started = false
    private var finished = false

    init(outputURL: URL, width: Int, height: Int) throws {
        assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: max(2, width),
            AVVideoHeightKey: max(2, height),
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = true
        if assetWriter.canAdd(videoInput) {
            assetWriter.add(videoInput)
        }
        super.init()
    }

    var sampleQueue: DispatchQueue { queue }

    func startWriting() -> Bool {
        assetWriter.startWriting()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferDataIsReady(sampleBuffer),
              !finished else {
            return
        }
        let status = assetWriter.status
        guard status == .writing || status == .unknown else { return }
        if !started {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid else { return }
            assetWriter.startSession(atSourceTime: pts)
            started = true
        }
        if videoInput.isReadyForMoreMediaData {
            videoInput.append(sampleBuffer)
        }
    }

    func finish() async {
        await withCheckedContinuation { continuation in
            queue.async {
                guard !self.finished else {
                    continuation.resume()
                    return
                }
                self.finished = true
                guard self.started, self.assetWriter.status == .writing else {
                    self.assetWriter.cancelWriting()
                    continuation.resume()
                    return
                }
                self.videoInput.markAsFinished()
                self.assetWriter.finishWriting {
                    continuation.resume()
                }
            }
        }
    }
}

/// ScreenCaptureKit display recorder writing `.mp4` clips to temporary files for attachment (SRF-10).
@MainActor @Observable final class DesktopRecorder {
    private(set) var isRecording = false
    private(set) var startedAt: Date?
    private(set) var lastError: String?

    func clearError() { lastError = nil }

    private var stream: SCStream?
    private var writer: ScreenVideoWriter?
    private var outputURL: URL?

    func toggle(onRecorded: @escaping @MainActor (URL) -> Void) async {
        if isRecording {
            if let url = await stop() {
                onRecorded(url)
            }
        } else {
            await start()
        }
    }

    func start() async {
        guard !isRecording else { return }
        lastError = nil
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else {
                lastError = String(localized: "recorder.error.no_display")
                return
            }

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("veil-recording-\(UUID().uuidString.prefix(8)).mp4")
            try? FileManager.default.removeItem(at: url)

            let scale = 1
            let width = max(2, display.width * scale)
            let height = max(2, display.height * scale)

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = width
            config.height = height
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.showsCursor = true

            let writer = try ScreenVideoWriter(outputURL: url, width: width, height: height)
            guard writer.startWriting() else {
                lastError = String(localized: "recorder.error.writer")
                return
            }

            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.sampleQueue)
            try await stream.startCapture()

            self.writer = writer
            self.stream = stream
            self.outputURL = url
            startedAt = Date()
            isRecording = true
        } catch {
            lastError = error.localizedDescription
            isRecording = false
            startedAt = nil
            writer = nil
            stream = nil
            outputURL = nil
        }
    }

    func stop() async -> URL? {
        guard isRecording else { return nil }
        isRecording = false
        startedAt = nil
        let activeStream = stream
        let activeWriter = writer
        let url = outputURL
        stream = nil
        writer = nil
        outputURL = nil

        if let activeStream {
            try? await activeStream.stopCapture()
        }
        if let activeWriter {
            await activeWriter.finish()
        }
        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }
}
