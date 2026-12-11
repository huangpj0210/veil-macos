import Foundation
import os
import Testing
import VeilEngine
import VeilSystem
@testable import VeilProviders

private final class RecordingProcessObserver: ProcessObserver, @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (started: [(ProcessStamp, String, String)](), exited: [ProcessStamp]()))

    func started(_ stamp: ProcessStamp, kind: String, owner: String) {
        state.withLock { $0.started.append((stamp, kind, owner)) }
    }

    func exited(_ stamp: ProcessStamp) {
        state.withLock { $0.exited.append(stamp) }
    }

    var startedCount: Int { state.withLock { $0.started.count } }
    var exitedCount: Int { state.withLock { $0.exited.count } }
    var lastStarted: (ProcessStamp, String, String)? { state.withLock { $0.started.last } }
}

private final class DummySession: Sendable {}

@Suite("Driver Support Primitives")
struct DriverSupportTests {
    @Test func processExitReporterReportsOnceUnderConcurrency() async {
        let observer = RecordingProcessObserver()
        let stamp = ProcessStamp(pid: 99_999, startSeconds: 100, startMicros: 200)
        let reporter = ProcessExitReporter(observer: observer, stamp: stamp)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask { reporter.report() }
            }
        }
        #expect(observer.exitedCount == 1)
    }

    @Test func withManagedProcessTracksLifecycleOnSuccessAndFailure() async throws {
        struct ExpectedFailure: Error {}

        let observer = RecordingProcessObserver()
        var firstStamp: ProcessStamp?
        let outcome = try await withManagedProcess(
            executable: "/bin/cat",
            arguments: [],
            environment: [:],
            directory: nil,
            driver: "test-driver",
            owner: "inst-1",
            observer: observer,
            grace: .milliseconds(200)
        ) { process, _ in
            firstStamp = process.stamp
            #expect(process.stamp.isAlive)
            #expect(observer.startedCount == 1)
            #expect(observer.lastStarted?.1 == "test-driver")
            #expect(observer.lastStarted?.2 == "inst-1")
            return "ok"
        }
        #expect(outcome == "ok")
        #expect(observer.exitedCount == 1)
        #expect(firstStamp?.isAlive == false)

        var secondStamp: ProcessStamp?
        await #expect(throws: ExpectedFailure.self) {
            try await withManagedProcess(
                executable: "/bin/cat",
                arguments: [],
                environment: [:],
                directory: nil,
                driver: "test-driver",
                owner: "inst-2",
                observer: observer,
                grace: .milliseconds(200)
            ) { process, _ in
                secondStamp = process.stamp
                throw ExpectedFailure()
            }
        }
        #expect(observer.startedCount == 2)
        #expect(observer.exitedCount == 2)
        #expect(secondStamp?.isAlive == false)
    }

    @Test func appServerLifecycleDefersIdleShutdownWhileOpeningAndCancelsCleanly() async throws {
        let process = try ChildProcess(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        let lifecycle = AppServerLifecycle<DummySession>()

        try await lifecycle.withOpening {
            lifecycle.scheduleIdleShutdownIfEmpty(process: process, delay: .milliseconds(30))
            try? await Task.sleep(for: .milliseconds(80))
            #expect(process.stamp.isAlive)
        }

        lifecycle.scheduleIdleShutdownIfEmpty(process: process, delay: .milliseconds(150))
        lifecycle.cancelIdleShutdown()
        try? await Task.sleep(for: .milliseconds(220))
        #expect(process.stamp.isAlive)

        lifecycle.scheduleIdleShutdownIfEmpty(process: process, delay: .milliseconds(40))
        let exitCode = await process.wait(timeout: .seconds(5))
        #expect(exitCode != nil)
        #expect(!process.stamp.isAlive)
    }

    @Test func ndjsonChannelHandlesChunkedLinesStrictLFStripCRAndTrailingEOF() async throws {
        let traceDir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-ndjson-\(UUID().uuidString.prefix(8))").path
        try FileManager.default.createDirectory(atPath: traceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: traceDir) }

        let trace = ProtocolTrace.open(in: traceDir, driver: "test", owner: "channel")
        let written = OSAllocatedUnfairLock(initialState: [Data]())
        let channel = NDJSONChannel(writer: { data in
            written.withLock { $0.append(data) }
            return true
        }, trace: trace)

        let (stream, continuation) = AsyncStream<Data>.makeStream()
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        let eofCount = OSAllocatedUnfairLock(initialState: 0)
        let done = AsyncStream<Void>.makeStream()

        channel.start(
            input: stream,
            stripCR: true,
            flushTrailingOnEOF: true,
            onLine: { data in
                lines.withLock { $0.append(String(decoding: data, as: UTF8.self)) }
            },
            onEOF: {
                eofCount.withLock { $0 += 1 }
                done.continuation.finish()
            }
        )

        let firstLine = "{\"text\":\"a\u{2028}b\u{2029}c\"}\r\n"
        let firstBytes = Data(firstLine.utf8)
        let splitIndex = firstBytes.count / 2
        continuation.yield(Data(firstBytes[..<splitIndex]))
        continuation.yield(Data(firstBytes[splitIndex...]) + Data("{\"tail\":1}".utf8))
        continuation.finish()

        for await _ in done.stream {}

        #expect(lines.withLock { $0 } == ["{\"text\":\"a\u{2028}b\u{2029}c\"}", "{\"tail\":1}"])
        #expect(eofCount.withLock { $0 } == 1)

        #expect(channel.writeLine(Data("{\"ping\":true}".utf8)))
        #expect(written.withLock { $0 } == [Data("{\"ping\":true}\n".utf8)])
    }

    @Test func pendingRequestTableResolvesFailsTimesOutCancelsAndClosesAll() async throws {
        enum TableError: Error, Equatable {
            case closed
            case timedOut
            case remote
        }

        let table = PendingRequestTable<String>(makeID: { "req-\($0)" }, closedError: { TableError.closed })
        #expect(!table.isClosed)

        let resolved = try await table.send(timeout: .seconds(5), ordered: true, timedOutError: { TableError.timedOut }) { id in
            #expect(id == "req-1")
            let taken = table.take(id)
            #expect(taken?.ordered == true)
            taken?.continuation.resume(returning: ["ok": true])
            return true
        }
        #expect(resolved["ok"]?.bool == true)

        await #expect(throws: TableError.remote) {
            try await table.send(timeout: .seconds(5), timedOutError: { TableError.timedOut }) { id in
                table.fail(id, throwing: TableError.remote)
                return true
            }
        }

        await #expect(throws: TableError.closed) {
            try await table.send(timeout: .seconds(5), timedOutError: { TableError.timedOut }) { _ in
                false
            }
        }

        await #expect(throws: TableError.timedOut) {
            try await table.send(timeout: .milliseconds(40), timedOutError: { TableError.timedOut }) { _ in
                true
            }
        }

        let cancelTask = Task<Void, any Error> {
            _ = try await table.send(timeout: .seconds(5), timedOutError: { TableError.timedOut }) { _ in
                true
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        cancelTask.cancel()
        await #expect(throws: CancellationError.self) {
            try await cancelTask.value
        }

        let inflight = Task<JSONValue, any Error> {
            try await table.send(timeout: .seconds(5), timedOutError: { TableError.timedOut }) { _ in
                true
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        table.closeAll()
        #expect(table.isClosed)
        await #expect(throws: TableError.closed) {
            _ = try await inflight.value
        }

        await #expect(throws: TableError.closed) {
            _ = try await table.send(timeout: .seconds(5), timedOutError: { TableError.timedOut }) { _ in
                true
            }
        }
    }
}
