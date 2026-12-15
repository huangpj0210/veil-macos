import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol
@testable import VeilSurfaces

private struct SurfPropRNG: Sendable {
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
    mutating func shuffle<T>(_ xs: inout [T]) {
        guard xs.count > 1 else { return }
        for i in stride(from: xs.count - 1, through: 1, by: -1) {
            xs.swapAt(i, nextInt(in: 0...i))
        }
    }
}

private enum SurfPropCheck {
    static let baseSeed: UInt64 = 0x5EED_0004_2026_1212
    static func forAll<T>(
        _ label: String,
        iterations: Int = 80,
        generate: (inout SurfPropRNG) -> T,
        check: (T) throws -> String?
    ) rethrows {
        let seed: UInt64
        if let raw = ProcessInfo.processInfo.environment["VEIL_PROP_SEED"], let p = UInt64(raw) {
            seed = p ^ fnv(label)
        } else {
            seed = baseSeed ^ fnv(label)
        }
        let count = ProcessInfo.processInfo.environment["VEIL_PROP_ITERS"].flatMap(Int.init) ?? iterations
        var rng = SurfPropRNG(seed: seed)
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

@Suite("SurfacesPropertyTests")
struct SurfacesPropertyTests {
    // MARK: - INV-13: Surface Access Monotonicity (host x project cannot widen)

    @Test("INV-13: SurfaceAccessResolution.resolve can only restrict host mode across all combinations")
    func surfaceAccessMonotonicity() {
        let modes: [SurfaceAccessMode] = [.deny, .ask, .allow]
        let rank: [SurfaceAccessMode: Int] = [.deny: 0, .ask: 1, .allow: 2]

        for host in modes {
            for project in ([nil] as [SurfaceAccessMode?]) + modes.map(Optional.some) {
                let res = SurfaceAccessResolution.resolve(host: host, project: project)
                let expectedRank = min(rank[host]!, project.map { rank[$0]! } ?? 2)
                let actualMode: SurfaceAccessMode = switch res {
                case .deny: .deny
                case .ask: .ask
                case .allow: .allow
                }
                #expect(rank[actualMode] == expectedRank, "host=\(host) project=\(String(describing: project)) resolved to \(res)")
            }
        }
    }

    // MARK: - BUG-32: Snapshot quoting safety & sibling reorder detection

    @Test("BUG-32: SnapshotBuilder.quoteIfNeeded escapes control/delimiter injection carriers and SnapshotDiff detects sibling permutations")
    func snapshotQuotingAndDiffPermutation() {
        let carriers: [Character] = ["\n", "\r", "\\", ",", "[", "]", "\"", "\t", "\u{0000}", "\u{001F}", "a", "b", " "]
        SurfPropCheck.forAll("BUG-32.snapshotQuoteAndDiff", iterations: 100) { rng in
            let len = rng.nextInt(in: 0...24)
            let raw = String((0..<len).map { _ in rng.pick(carriers) })
            let nLines = rng.nextInt(in: 2...6)
            var perm = Array(0..<nLines)
            rng.shuffle(&perm)
            return (raw: raw, nLines: nLines, perm: perm)
        } check: { sample in
            let quoted = SnapshotBuilder.quoteIfNeeded(sample.raw)
            if quoted.contains("\n") || quoted.contains("\r") || quoted.contains("\0") {
                return "quoteIfNeeded leaked raw newline/null in \(quoted.debugDescription)"
            }

            let baseLines = (0..<sample.nLines).map { SnapshotLine(depth: 0, key: "k\($0)", text: "button \"Item \($0)\" [ref=e\($0)]") }
            let reorderedLines = sample.perm.map { baseLines[$0] }
            let thread = ThreadID.make()
            _ = thread
            let prev = SnapshotRecord(
                epoch: 1,
                documentKey: "doc-1",
                scope: .viewport,
                detail: .full,
                lines: baseLines,
                fullText: baseLines.map(\.rendered).joined(separator: "\n")
            )
            let same = SnapshotRecord(
                epoch: 1,
                documentKey: "doc-1",
                scope: .viewport,
                detail: .full,
                lines: baseLines,
                fullText: baseLines.map(\.rendered).joined(separator: "\n")
            )
            let moved = SnapshotRecord(
                epoch: 1,
                documentKey: "doc-1",
                scope: .viewport,
                detail: .full,
                lines: reorderedLines,
                fullText: reorderedLines.map(\.rendered).joined(separator: "\n")
            )
            let sameRes = SnapshotDiff.render(previous: prev, current: same, header: "# snapshot")
            if !sameRes.unchanged {
                return "Identical snapshots reported unchanged == false"
            }
            let isIdentity = sample.perm == Array(0..<sample.nLines)
            let movedRes = SnapshotDiff.render(previous: prev, current: moved, header: "# snapshot")
            if !isIdentity && movedRes.unchanged {
                return "Sibling permutation reported unchanged == true"
            }
            return nil
        }
    }

    // MARK: - BUG-34: BrowserSourceLocation workspace path jail

    @Test("BUG-34: BrowserSourceLocation rejects escapes, symlinks outside workspace, dotfiles, control bytes, and zero lines")
    func browserSourceLocationPathJail() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .resolvingSymlinksInPath()
            .appendingPathComponent("veil-srcloc-\(UUID().uuidString)", isDirectory: true)
        let ws = root.appendingPathComponent("ws", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: ws.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ws.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let goodFile = ws.appendingPathComponent("src/App.tsx")
        try "export const x = 1;\n".write(to: goodFile, atomically: true, encoding: .utf8)
        let outsideFile = outside.appendingPathComponent("secret.tsx")
        try "export const secret = 1;\n".write(to: outsideFile, atomically: true, encoding: .utf8)
        let gitFile = ws.appendingPathComponent(".git/config.ts")
        try "//".write(to: gitFile, atomically: true, encoding: .utf8)
        let envFile = ws.appendingPathComponent("src/.env")
        try "SECRET=1".write(to: envFile, atomically: true, encoding: .utf8)
        let escapeSymlink = ws.appendingPathComponent("src/escape.tsx")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideFile)

        let badMarkers = [
            "../outside/secret.tsx:1",
            "src/escape.tsx:1",
            ".git/config.ts:1",
            "src/.env:1",
            "src/App.tsx:0",
            "src/App.tsx:-1",
            "src/App.tsx\n:1",
            "src/App.tsx\0:1",
            outsideFile.path + ":1",
        ]

        SurfPropCheck.forAll("BUG-34.pathJail", iterations: 60) { rng in
            (bad: rng.pick(badMarkers), line: rng.nextInt(in: 1...200), col: rng.nextBool() ? rng.nextInt(in: 1...80) : nil)
        } check: { sample in
            if let leaked = BrowserSourceLocation.resolve(sample.bad, workspace: ws.path) {
                return "BrowserSourceLocation accepted illegal marker '\(sample.bad)' -> '\(leaked)'"
            }
            let goodMarker = sample.col.map { "src/App.tsx:\(sample.line):\($0)" } ?? "src/App.tsx:\(sample.line)"
            let resolved = BrowserSourceLocation.resolve(goodMarker, workspace: ws.path)
            if resolved != goodMarker {
                return "Valid marker '\(goodMarker)' resolved to \(String(describing: resolved))"
            }
            return nil
        }
    }

    // MARK: - BUG-28 & BUG-29 / INV-10 & INV-11: BrowserDecider epoch monotonicity & takeover hard-stop

    @Test("BUG-28 & BUG-29: Human takeover strictly increments epoch and blocks all agent control commands until handBack")
    func browserDeciderTakeoverEpochAndHardStop() throws {
        enum AgentOp: CaseIterable { case acquire, markPage, handoff, finish }
        try SurfPropCheck.forAll("BUG-28_29.browserControl", iterations: 50) { rng in
            (
                agentOp: rng.pick(AgentOp.allCases),
                useHandoffInsteadOfTakeover: rng.nextBool(),
                takeoverCount: rng.nextInt(in: 1...3)
            )
        } check: { sample in
            let now = Date(timeIntervalSince1970: 1_760_000_000)
            var state = EngineState(config: EngineConfig(worktreesRoot: "/tmp/wt", scratchRoot: "/tmp/scratch"), bootID: "property-test")
            let inst = InstanceID.make()
            let seedInst = CommandEnvelope(
                id: CommandID.make(),
                origin: .local,
                issuedAt: now,
                command: .upsertInstances([InstanceRecord(
                    id: inst, driver: "replay", authMode: .vendorCLI, state: .ready,
                    capabilities: Capabilities(permissionModes: [.supervised, .auto]), models: []
                )])
            )
            state = try Decider.decide(seedInst, state: state).state
            let mkThread = CommandEnvelope(
                id: CommandID.make(),
                origin: .local,
                issuedAt: now.addingTimeInterval(1),
                command: .createThread(NewThread(
                    projectID: nil, workspaceMode: .scratch, selection: ModelSelection(instance: inst), runtimeMode: .auto
                ))
            )
            state = try Decider.decide(mkThread, state: state).state
            guard let thread = state.threads.keys.first else { return "Missing thread" }

            // Open an agent page
            let page = SurfaceID.make()
            let openCmd = CommandEnvelope(
                id: CommandID.make(),
                origin: .agent(thread),
                issuedAt: now.addingTimeInterval(2),
                command: .browser(.pageOpened(BrowserPageSeed(id: page, threadID: thread, origin: .agent, url: "https://example.com")))
            )
            state = try Decider.decide(openCmd, state: state).state

            var t = 3.0
            for cycle in 0..<sample.takeoverCount {
                let epochBefore = state.browserSpaces[thread]?.epoch ?? 0
                t += 1
                let holdCmd: BrowserCommand = sample.useHandoffInsteadOfTakeover && cycle == 0
                    ? .handoff(thread: thread, reason: "2FA", note: nil)
                    : .takeover(thread: thread)
                state = try Decider.decide(
                    CommandEnvelope(id: CommandID.make(), origin: .local, issuedAt: now.addingTimeInterval(t), command: .browser(holdCmd)),
                    state: state
                ).state
                let epochHeld = state.browserSpaces[thread]?.epoch ?? 0
                if epochHeld <= epochBefore {
                    return "Epoch did not strictly increment on human control entry (\(epochBefore) -> \(epochHeld))"
                }

                // Agent control operations MUST be rejected while human holds control
                let blockedCmd: BrowserCommand = switch sample.agentOp {
                case .acquire: .acquire(thread: thread)
                case .markPage: .markPage(page: page, mark: .deliverable, ephemeral: false)
                case .handoff: .handoff(thread: thread, reason: "retry", note: nil)
                case .finish: .finish(thread: thread, keep: [], outcome: nil, note: nil)
                }
                do {
                    _ = try Decider.decide(
                        CommandEnvelope(id: CommandID.make(), origin: .agent(thread), issuedAt: now.addingTimeInterval(t + 0.5), command: .browser(blockedCmd)),
                        state: state
                    )
                    return "Agent command \(sample.agentOp) succeeded during human takeover"
                } catch {}

                // HandBack strictly increments epoch again and clears human hold
                t += 1
                state = try Decider.decide(
                    CommandEnvelope(id: CommandID.make(), origin: .local, issuedAt: now.addingTimeInterval(t), command: .browser(.handBack(thread: thread, activePage: page))),
                    state: state
                ).state
                let epochAfter = state.browserSpaces[thread]?.epoch ?? 0
                if epochAfter <= epochHeld {
                    return "Epoch did not strictly increment on handBack (\(epochHeld) -> \(epochAfter))"
                }
            }
            return nil
        }
    }
}
