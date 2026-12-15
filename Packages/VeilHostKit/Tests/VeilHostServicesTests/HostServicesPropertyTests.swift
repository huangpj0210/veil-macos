import Darwin
import Foundation
import Testing
@testable import VeilEngine
@testable import VeilHostServices
import VeilProtocol
@testable import VeilProviders
import VeilSystem
import VeilTransport

private struct HostPropRNG: Sendable {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound)
        return range.lowerBound + Int(nextUInt64() % (span &+ 1))
    }
    mutating func nextBool() -> Bool { nextInt(in: 0...1) == 1 }
    mutating func pick<C: RandomAccessCollection>(_ items: C) -> C.Element {
        items[items.index(items.startIndex, offsetBy: nextInt(in: 0...(items.count - 1)))]
    }
}

private enum HostPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0003_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 80,
        generate: (inout HostPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = HostPropRNG(seed: seed)
        for i in 0..<count {
            let sample = generate(&rng)
            if let reason = try check(sample) {
                Issue.record("[\(label)] seed=\(seed) iteration=\(i) sample=\(sample) failure=\(reason)")
                return
            }
        }
    }
    private static func fnv(_ s: String) -> UInt64 {
        s.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
    }
}

private struct StubHarvestDriver: ProviderDriver {
    let kind = "stub-harvest"
    let descriptor = DriverDescriptor(supportsCatalogHarvest: true)
    let result: HarvestResult

    func probe(_ context: ProbeContext) async -> ProbeResult {
        ProbeResult(state: .ready, capabilities: Capabilities())
    }
    func harvestCatalog(_ context: HarvestContext) async -> HarvestResult { result }
    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        throw DomainError(VPErrorCode.providerUnsupported)
    }
}

private final class LockedHostBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

@Suite("HostServicesPropertyTests")
struct HostServicesPropertyTests {
    private struct NoProxySample {
        var upper: String?
        var lower: String?
        var extraKey: String
    }

    // MARK: - BUG-27: Loopback NO_PROXY bypass preserves existing hosts

    @Test("BUG-27: SessionManager.bypassingProxyForLoopback always ensures 127.0.0.1, localhost, ::1 in both NO_PROXY and no_proxy")
    func loopbackProxyBypassPreservesEntries() {
        let pool = ["", "example.com", "10.0.0.0/8, *.corp.local", "localhost,example.org", "  ,  "]
        HostPropCheck.forAll("BUG-27.noProxy", iterations: 100) { rng -> NoProxySample in
            NoProxySample(
                upper: rng.nextBool() ? rng.pick(pool) : nil,
                lower: rng.nextBool() ? rng.pick(pool) : nil,
                extraKey: "HTTP_PROXY"
            )
        } check: { sample in
            var env: [String: String] = [sample.extraKey: "http://127.0.0.1:7890"]
            if let u = sample.upper { env["NO_PROXY"] = u }
            if let l = sample.lower { env["no_proxy"] = l }

            let result = SessionManager.bypassingProxyForLoopback(env)
            for key in ["NO_PROXY", "no_proxy"] {
                let entries = (result[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                for required in ["127.0.0.1", "localhost", "::1"] where !entries.contains(required) {
                    return "\(key) missing \(required): \(result[key] ?? "nil")"
                }
            }
            if let orig = sample.upper {
                for token in orig.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).filter({ !$0.isEmpty }) {
                    if !(result["NO_PROXY"] ?? "").contains(token) {
                        return "NO_PROXY dropped existing entry \(token)"
                    }
                }
            }
            if result[sample.extraKey] != env[sample.extraKey] {
                return "Modified unrelated proxy env key"
            }
            return nil
        }
    }

    // MARK: - BUG-26: CatalogHarvester non-destructive merge on empty results vs notLoggedIn

    @Test("BUG-26: CatalogHarvester preserves prior models on empty/transient failure and clears only on providerNotLoggedIn")
    func catalogHarvesterNonDestructiveMerge() async throws {
        for isAuthFailure in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-harvest-\(UUID().uuidString)").path
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: dir) }

            let instID = InstanceID.make()
            let initialModels = [ModelInfo(id: "m1", displayName: "Model 1"), ModelInfo(id: "m2", displayName: "Model 2")]
            let initialRecord = InstanceRecord(
                id: instID, driver: "stub-harvest", authMode: .vendorCLI, state: .ready,
                capabilities: Capabilities(), models: initialModels
            )
            let stateBox = LockedHostBox([instID: initialRecord])
            let result = HarvestResult(
                models: [],
                error: isAuthFailure
                    ? DomainError(VPErrorCode.providerNotLoggedIn, ["driver": "stub-harvest"])
                    : DomainError(VPErrorCode.providerTurnFailed, ["driver": "stub-harvest"])
            )
            let driver = StubHarvestDriver(result: result)
            let harvester = CatalogHarvester(
                hooks: CatalogHarvester.Hooks(
                    instance: { id in stateBox.withLock { $0[id] } },
                    commit: { updated in stateBox.withLock { $0[updated.id] = updated } },
                    environment: { _ in [:] },
                    observer: NoopProcessObserver()
                ),
                drivers: DriverRegistry([driver]),
                scratchRoot: dir,
                retryInterval: 60,
                emptyRetryInterval: 60
            )
            try? await harvester.refresh(instID)
            let finalRecord = try #require(stateBox.withLock { $0[instID] })
            if isAuthFailure {
                #expect(finalRecord.state == .notLoggedIn)
                #expect(finalRecord.models.isEmpty)
            } else {
                #expect(finalRecord.state == .ready)
                #expect(finalRecord.models == initialModels)
            }
        }
    }

    // MARK: - BUG-37: ProcessLedger rejects invalid PIDs & maintains stamp lifecycle

    @Test("BUG-37: ProcessLedger never accepts invalid PIDs and clears stamps on exit")
    func processLedgerStampTracking() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("veil-ledger-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let store = try EngineStore(path: dir + "/host.sqlite")
        let ledger = ProcessLedger(store: store, bootID: "boot-ledger")
        #expect(!ledger.isTrackedSubprocess(0))
        #expect(!ledger.isTrackedSubprocess(1))
        #expect(!ledger.isTrackedSubprocess(-5))

        let selfPID = getpid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(selfPID, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return
        }
        let stamp = ProcessStamp(pid: selfPID, startSeconds: info.pbi_start_tvsec, startMicros: info.pbi_start_tvusec)
        ledger.started(stamp, kind: "test", owner: "owner-a")
        #expect(ledger.roots(ownedBy: ["owner-a"]).contains(stamp))
        #expect(ledger.isTrackedSubprocess(selfPID))
        ledger.exited(stamp)
        #expect(ledger.roots(ownedBy: ["owner-a"]).isEmpty)
    }

    // MARK: - BUG-39 / INV-27: TerminalRingBuffer differential model oracle

    @Test("BUG-39 / INV-27: TerminalRingBuffer matches bounded exact-suffix oracle across random append/clear sequences")
    func terminalRingBufferOracle() {
        enum Op { case append(Data), clear }
        struct RingSample {
            var maxBytes: Int
            var maxLines: Int
            var ops: [Op]
        }
        HostPropCheck.forAll("BUG-39.ringBuffer", iterations: 80) { rng -> RingSample in
            let maxBytes = rng.pick([256, 320, 512])
            let maxLines = rng.nextInt(in: 1...8)
            let opCount = rng.nextInt(in: 5...25)
            let ops: [Op] = (0..<opCount).map { _ in
                if rng.nextInt(in: 0...9) == 0 {
                    return .clear
                }
                let len = rng.nextInt(in: 0...180)
                var bytes = [UInt8]()
                bytes.reserveCapacity(len)
                for _ in 0..<len {
                    bytes.append(rng.nextInt(in: 0...6) == 0 ? 0x0A : UInt8(rng.nextInt(in: 65...90)))
                }
                return .append(Data(bytes))
            }
            return RingSample(maxBytes: maxBytes, maxLines: maxLines, ops: ops)
        } check: { sample in
            var ring = TerminalRingBuffer(maxBytes: sample.maxBytes, maxLines: sample.maxLines)
            var modelBytes = Data()
            var appendedSinceClear = 0

            func trimOracle() {
                if modelBytes.count > ring.maxBytes {
                    modelBytes = Data(modelBytes.suffix(ring.maxBytes))
                }
                while modelBytes.count(where: { $0 == 0x0A }) > ring.maxLines {
                    if let firstLF = modelBytes.firstIndex(of: 0x0A) {
                        modelBytes = Data(modelBytes[(firstLF + 1)...])
                    } else {
                        break
                    }
                }
            }

            for op in sample.ops {
                switch op {
                case let .append(chunk):
                    ring.append(chunk)
                    modelBytes.append(chunk)
                    appendedSinceClear += chunk.count
                    trimOracle()
                case .clear:
                    ring.clear()
                    modelBytes.removeAll()
                    appendedSinceClear = 0
                }

                let snap = ring.snapshot()
                let expectedLines = modelBytes.count(where: { $0 == 0x0A })
                if ring.count != modelBytes.count {
                    return "count \(ring.count) != oracle \(modelBytes.count)"
                }
                if ring.count > ring.maxBytes {
                    return "count \(ring.count) exceeded maxBytes \(ring.maxBytes)"
                }
                if ring.lineCount != expectedLines || ring.lineCount > ring.maxLines {
                    return "lineCount \(ring.lineCount) mismatch (oracle=\(expectedLines), max=\(ring.maxLines))"
                }
                if snap.data != modelBytes {
                    return "snapshot data (\(snap.data.count)B) != oracle suffix (\(modelBytes.count)B)"
                }
                let expectedTruncated = appendedSinceClear > modelBytes.count
                if snap.truncated != expectedTruncated || ring.truncated != expectedTruncated {
                    return "truncated=\(ring.truncated) expected=\(expectedTruncated)"
                }
            }
            return nil
        }
    }

    // MARK: - BUG-42 / INV-19: ThreadSubscription snapshot respects 100 KB wire budget

    @Test("BUG-42 / INV-19: Initial thread.subscribe wire frame stays within 100 KB budget while paging recovers full timeline")
    func threadSnapshotWireBudgetProperty() async throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(atPath: fixture.directory) }
        try? FileManager.default.removeItem(atPath: fixture.socket)
        defer { try? FileManager.default.removeItem(atPath: fixture.socket) }

        let largeBody = String(repeating: "x", count: 15_000)
        var turnEvents: [ReplayScript.Action] = []
        for idx in 0..<12 {
            turnEvents.append(.message(id: "m-\(idx)", text: largeBody + "-\(idx)"))
        }
        let host = try await fixture.start(script: ReplayScript(turns: [turnEvents]), pace: .zero)
        defer { Task { await host.shutdown() } }

        let client = try await fixture.client()
        defer { client.close() }

        let replayID = try #require(await host.context.processor.read { $0.instances.keys.first?.rawValue })
        let project: VPProjectAddResponse = try await client.call(.projectAdd, VPProjectAddRequest.with {
            $0.path = fixture.directory
            $0.name = "wire"
        })
        let created: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.projectID = project.projectID
            $0.workspaceMode = .main
            $0.selection = .with { $0.instanceID = replayID }
            $0.runtimeMode = .auto
            $0.initialMessage = .with { $0.text = "Go"; $0.clientMessageID = "c-wire" }
        })

        let turn = try #require(TurnID(validating: created.turnID))
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if await host.context.processor.read({ $0.turns[turn]?.status == .completed }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await host.context.processor.read { $0.turns[turn]?.status == .completed })

        let sub = client.subscribe(.threadSubscribe, VPThreadSubscribeRequest.with {
            $0.threadID = created.threadID
            $0.window = 200
        })
        var it = sub.items.makeAsyncIterator()
        let firstItem = try #require(await it.next())
        client.cancel(stream: sub.sid)

        let wireFrame = VPFrame.with {
            $0.streamItem = .with {
                $0.sid = sub.sid
                $0.seq = firstItem.seq
                $0.payload = firstItem.payload
            }
        }
        let encodedBytes = try FrameCodec.encode(wireFrame).count
        #expect(encodedBytes <= 100_000, "Initial snapshot wire frame \(encodedBytes)B exceeded 100 KB budget")
        let snapshot = try VPThreadUpdate(serializedBytes: firstItem.payload).snapshot
        var items = snapshot.items
        var more = snapshot.hasMoreBefore_p
        while more {
            let cursor = try #require(items.first?.ordinal)
            let page: VPThreadPageResponse = try await client.call(.threadPage, VPThreadPageRequest.with {
                $0.threadID = created.threadID
                $0.beforeOrdinal = cursor
                $0.limit = 100
            })
            let earlier = try #require(page.items.first?.ordinal)
            try #require(earlier < cursor)
            items.insert(contentsOf: page.items, at: 0)
            more = page.hasMoreBefore_p
        }
        #expect(items.filter { $0.kind == .assistantMessage }.count == turnEvents.count)
    }
}

private struct NoopProcessObserver: ProcessObserver {
    func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
    func exited(_ stamp: ProcessStamp) {}
    func roots(ownedBy owners: Set<String>) -> Set<ProcessStamp> { [] }
}
