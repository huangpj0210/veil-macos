import Foundation
import os
import VeilSystem

/// Where the browser kernel (`veil-browser.app`, architecture §10.4) is and how to start it.
public struct BrowserKernelConfiguration: Sendable {
    public var appPath: String
    /// CEF's root cache directory; profiles live below it.
    public var rootDirectory: String
    /// Default download directory. Each task space gets its own below it.
    public var downloadsDirectory: String
    public var logPath: String?

    public init(appPath: String, rootDirectory: String, downloadsDirectory: String, logPath: String? = nil) {
        self.appPath = appPath
        self.rootDirectory = rootDirectory
        self.downloadsDirectory = downloadsDirectory
        self.logPath = logPath
    }

    public var executablePath: String { (appPath as NSString).appendingPathComponent("Contents/MacOS/veil-browser") }

    /// The kernel's version as stamped by the build (the CEF version).
    public var version: String? {
        let path = (appPath as NSString).appendingPathComponent("Contents/Resources/veil-kernel-version")
        return (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executablePath) }
}

/// One encoded frame from the kernel: AVCC H.264, or the SPS/PPS that precede a keyframe.
public struct KernelVideoFrame: Sendable {
    public var page: Int
    public var ptsMicros: Int64
    public var flags: UInt8
    public var width: Int
    public var height: Int
    public var payload: Data

    public var isKeyframe: Bool { flags & 1 != 0 }
    public var isConfig: Bool { flags & 2 != 0 }
}

/// Callbacks from the kernel's reader. They run on the reader task and must not block.
public struct KernelHandlers: Sendable {
    public var event: @Sendable (JSON, ProcessStamp) -> Void
    public var devtools: @Sendable (Int, Data, ProcessStamp) -> Void
    public var video: @Sendable (KernelVideoFrame, ProcessStamp) -> Void
    public var exited: @Sendable (Int32, ProcessStamp) -> Void

    public init(event: @escaping @Sendable (JSON, ProcessStamp) -> Void, devtools: @escaping @Sendable (Int, Data, ProcessStamp) -> Void,
                video: @escaping @Sendable (KernelVideoFrame, ProcessStamp) -> Void, exited: @escaping @Sendable (Int32, ProcessStamp) -> Void) {
        self.event = event
        self.devtools = devtools
        self.video = video
        self.exited = exited
    }
}

public enum KernelError: Error, Sendable, Equatable {
    case notInstalled
    case launchFailed
    case exitedBeforeReady(Int32)
    case readyTimeout
}

/// The `veil-browser` process and the framed pipe to it (see the kernel's protocol.h).
public final class BrowserKernel: Sendable {
    enum FrameType: UInt8 {
        case hostControl = 0x01, hostDevTools = 0x02, kernelEvent = 0x81, kernelDevTools = 0x82, kernelVideo = 0x83
    }

    public let process: ChildProcess
    public let info: JSON
    private let writes = DispatchQueue(label: "com.veildawn.veil.kernel.write")
    private let acceptingWrites = OSAllocatedUnfairLock(initialState: true)
    private let stderrTail: OSAllocatedUnfairLock<Data>
    private static let log = Logger(subsystem: "com.veildawn.veil.veild", category: "browser-kernel")

    private init(process: ChildProcess, info: JSON, stderrTail: OSAllocatedUnfairLock<Data>) {
        self.process = process
        self.info = info
        self.stderrTail = stderrTail
    }

    /// Starts the kernel and returns once it reported `ready`.
    public static func launch(_ configuration: BrowserKernelConfiguration, handlers: KernelHandlers, environment: [String: String],
                              started: @escaping @Sendable (ProcessStamp) -> Void = { _ in },
                              readyTimeout: Duration = .seconds(45)) async throws -> BrowserKernel {
        guard configuration.isInstalled else { throw KernelError.notInstalled }
        let rootURL = URL(fileURLWithPath: configuration.rootDirectory)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let downloadsURL = URL(fileURLWithPath: configuration.downloadsDirectory)
        try? FileManager.default.createDirectory(at: downloadsURL, withIntermediateDirectories: true)
        let resolvedRoot = rootURL.resolvingSymlinksInPath().path
        let resolvedDownloads = downloadsURL.resolvingSymlinksInPath().path
        let resolvedExecutable = URL(fileURLWithPath: configuration.executablePath).resolvingSymlinksInPath().path
        var arguments = ["--veil-root=\(resolvedRoot)", "--veil-downloads=\(resolvedDownloads)"]
        if let log = configuration.logPath {
            let logURL = URL(fileURLWithPath: log)
            let logDir = logURL.deletingLastPathComponent()
            if !logDir.path.isEmpty {
                try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            }
            let resolvedLog = logDir.resolvingSymlinksInPath().appendingPathComponent(logURL.lastPathComponent).path
            arguments.append("--veil-log=\(resolvedLog)")
        }
        let process: ChildProcess
        do {
            process = try ChildProcess(executable: resolvedExecutable, arguments: arguments, environment: environment,
                                       directory: resolvedRoot)
        } catch {
            throw KernelError.launchFailed
        }
        started(process.stamp)

        let stderrTail = OSAllocatedUnfairLock(initialState: Data())
        Task.detached {
            for await chunk in process.stderr {
                stderrTail.withLock { tail in
                    tail.append(chunk)
                    if tail.count > 16_384 { tail = tail.suffix(16_384) }
                }
            }
        }

        struct ReadyState {
            var settled: Result<JSON, KernelError>?
            var continuation: CheckedContinuation<JSON, any Error>?
        }
        let readyState = OSAllocatedUnfairLock(initialState: ReadyState())
        func settle(_ result: Result<JSON, KernelError>) {
            let waiter = readyState.withLock { state -> CheckedContinuation<JSON, any Error>? in
                if state.settled == nil { state.settled = result }
                defer { state.continuation = nil }
                return state.continuation
            }
            if let waiter {
                switch result {
                case let .success(info): waiter.resume(returning: info)
                case let .failure(error): waiter.resume(throwing: error)
                }
            }
        }

        Task.detached {
            var decoder = KernelFrameDecoder()
            for await chunk in process.stdout {
                decoder.append(chunk)
                do {
                    while let (type, payload) = try decoder.next() {
                        switch FrameType(rawValue: type) {
                        case .kernelEvent:
                            guard let event = try? JSON.parse(payload) else { continue }
                            if event["ev"]?.string == "ready" { settle(.success(event)) }
                            handlers.event(event, process.stamp)
                        case .kernelDevTools:
                            guard payload.count > 4 else { continue }
                            handlers.devtools(payload.readU32(at: 0), payload.subdata(in: (payload.startIndex + 4)..<payload.endIndex), process.stamp)
                        case .kernelVideo:
                            guard payload.count >= 21 else { continue }
                            let start = payload.startIndex
                            handlers.video(KernelVideoFrame(page: payload.readU32(at: 0), ptsMicros: payload.readI64(at: 4), flags: payload[start + 12],
                                                            width: payload.readU32(at: 13), height: payload.readU32(at: 17),
                                                            payload: payload.subdata(in: (start + 21)..<payload.endIndex)), process.stamp)
                        default:
                            continue
                        }
                    }
                } catch {
                    await process.terminate(grace: .milliseconds(200))
                    break
                }
            }
            let status = await process.wait()
            settle(.failure(.exitedBeforeReady(status)))
            handlers.exited(status, process.stamp)
        }

        let timeout = Task.detached {
            try? await Task.sleep(for: readyTimeout)
            settle(.failure(.readyTimeout))
        }
        defer { timeout.cancel() }
        do {
            let info = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSON, any Error>) in
                let settled = readyState.withLock { state -> Result<JSON, KernelError>? in
                    if let settled = state.settled { return settled }
                    state.continuation = continuation
                    return nil
                }
                if let settled {
                    switch settled {
                    case let .success(info): continuation.resume(returning: info)
                    case let .failure(error): continuation.resume(throwing: error)
                    }
                }
            }
            return BrowserKernel(process: process, info: info, stderrTail: stderrTail)
        } catch {
            await process.terminate(grace: .milliseconds(500))
            log.error("kernel failed to start: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    public var diagnostics: String { String(decoding: stderrTail.withLock { $0 }, as: UTF8.self) }

    private func send(_ type: FrameType, _ payload: Data, closing: Bool = false) {
        guard payload.count + 1 <= KernelFrameDecoder.maxFrameBytes else { return }
        var frame = Data(capacity: payload.count + 5)
        let length = UInt32(payload.count + 1)
        frame.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF), type.rawValue])
        frame.append(payload)
        let outgoing = frame
        // A viewer may still be resizing or cancelling its watch during
        // shutdown. Enqueue the last frame and close admission atomically.
        acceptingWrites.withLock { open in
            guard open else { return }
            if closing { open = false }
            writes.async { [process] in _ = process.write(outgoing) }
        }
    }

    /// A control op (see protocol.h), e.g. `["op": "create", "page": 1, …]`.
    public func control(_ message: JSON) { send(.hostControl, message.data()) }

    public func devtools(page: Int, _ message: Data) {
        var payload = Data(capacity: message.count + 4)
        let id = UInt32(page)
        payload.append(contentsOf: [UInt8(id >> 24), UInt8(id >> 16 & 0xFF), UInt8(id >> 8 & 0xFF), UInt8(id & 0xFF)])
        payload.append(message)
        send(.hostDevTools, payload)
    }

    /// Asks the kernel to close its pages and exit; escalates if it does not.
    public func shutdown() async {
        send(.hostControl, JSON.object(["op": "shutdown"]).data(), closing: true)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let settled = OSAllocatedUnfairLock(initialState: false)
            let complete: @Sendable () -> Void = {
                let first = settled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if first { continuation.resume() }
            }
            self.writes.async { complete() }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(500)) { complete() }
        }
        await process.terminate(grace: .seconds(4))
    }
}

struct KernelFramingError: Error {}

struct KernelFrameDecoder {
    private var buffer = Data()
    private var offset = 0
    static let maxFrameBytes = 64 << 20

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func next() throws -> (UInt8, Data)? {
        let available = buffer.count - offset
        guard available >= 5 else { return nil }
        let length = buffer.readU32(at: offset)
        guard length > 0, length <= Self.maxFrameBytes else {
            buffer.removeAll(keepingCapacity: false)
            offset = 0
            throw KernelFramingError()
        }
        guard available >= 4 + length else { return nil }
        let start = buffer.startIndex + offset
        let type = buffer[start + 4]
        let payload = buffer.subdata(in: (start + 5)..<(start + 4 + length))
        offset += 4 + length
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: false)
            offset = 0
        } else if offset >= 65_536 && offset * 2 >= buffer.count {
            buffer.removeFirst(offset)
            offset = 0
        }
        return (type, payload)
    }
}

extension Data {
    func readU32(at offset: Int) -> Int {
        let start = startIndex + offset
        return Int(self[start]) << 24 | Int(self[start + 1]) << 16 | Int(self[start + 2]) << 8 | Int(self[start + 3])
    }

    func readI64(at offset: Int) -> Int64 {
        var value: UInt64 = 0
        for index in 0..<8 { value = value << 8 | UInt64(self[startIndex + offset + index]) }
        return Int64(bitPattern: value)
    }
}
