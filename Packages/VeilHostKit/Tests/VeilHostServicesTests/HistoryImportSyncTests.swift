import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

@Suite("Linked history import")
struct HistoryImportSyncTests {
    private struct Sandbox: Sendable {
        let fixture = Fixture()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var directory: URL { home.appendingPathComponent(".codex/sessions") }
        var project: String { home.appendingPathComponent("repo").path }
        var file: URL { directory.appendingPathComponent("main.jsonl") }

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        }

        func remove() {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }

        func start() async throws -> VeilHost {
            let script = ReplayScript(turns: [[.message(id: "m", text: "Local response")]])
            return try await fixture.start(others: [ReplayDriver(script: script, pace: .milliseconds(20), kind: "codex")])
        }

        func write(_ lines: [String], id: String = "s", cli: Bool = true, path: URL? = nil, tail: String = "") throws {
            let meta = #"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(project)","source":"\#(cli ? "cli" : "desktop")"}}"#
            let rows = lines.enumerated().map { index, text in
                let type = index.isMultiple(of: 2) ? "user_message" : "agent_message"
                return #"{"type":"event_msg","payload":{"type":"\#(type)","message":"\#(text)"}}"#
            }
            try Data((([meta] + rows).joined(separator: "\n") + tail).utf8).write(to: path ?? file, options: .atomic)
        }

        func scan(_ host: VeilHost, preview: Bool = false) async throws -> VPImportedSessionCandidate {
            let response = await host.context.scanHistoryImport(homeDirectory: home.path, includePreview: preview)
            return try #require(response.sessions.first)
        }

        @discardableResult
        func run(_ host: VeilHost, item: VPImportedSessionCandidate? = nil, keep: Bool = false,
                 link: Bool = false) async throws -> VPHistoryImportRunResponse {
            let request = VPHistoryImportRunRequest.with {
                $0.sessionIds = [item?.sessionID ?? "s"]
                if let item { $0.expectedRevisions = [item.sessionID: item.revision] }
                $0.keepBoth = keep
                $0.linkLegacy = link
            }
            return try await host.context.runHistoryImport(request, commandID: CommandID.make().rawValue,
                                                           origin: .local, homeDirectory: home.path)
        }

        func text(_ host: VeilHost, _ id: ThreadID) throws -> [String] {
            try host.context.store.items(in: id, before: nil, limit: 100, maxTextBytes: 100_000).items.map(\.text)
        }
    }

    @Test func concurrentImportsAndRestartOnlyAppendNewRows() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let original = (0..<30).map { "row-\($0)" } + [String(repeating: "a", count: 13_000)]
        try box.write(original)
        let host = try await box.start()
        async let first = box.run(host)
        async let retry = box.run(host)
        let responses = try await [first, retry]
        #expect(responses.map(\.skippedCount).sorted() == [0, 1])
        let id = try #require(responses.flatMap(\.importedThreadIds).first.flatMap(ThreadID.init(validating:)))
        #expect(try box.text(host, id) == original)
        _ = try await host.context.processor.submit(.renameThread(threadID: id, title: "Mine"), origin: .local)
        _ = try await host.context.processor.submit(.setLifecycle(threadID: id, lifecycle: nil, pinned: true), origin: .local)
        await host.shutdown()
        let next = try await box.start()
        #expect(try await box.scan(next).state == .current)
        #expect(try await box.run(next).skippedCount == 1)
        try box.write(original + ["more", "last"], tail: "\n{\"type\":")
        let update = try await box.scan(next)
        #expect(update.state == .update && update.addedCount == 2)
        let result = try await box.run(next, item: update)
        #expect(result.updatedCount == 1 && result.importedThreadIds == [id.rawValue])
        #expect(try box.text(next, id) == original + ["more", "last"])
        #expect(try await box.run(next, item: update).skippedCount == 1)
        let thread = try #require(await next.context.processor.read { $0.threads[id] })
        #expect(thread.title == "Mine" && thread.pinned)
        #expect(thread.importedThroughOrdinal == 33)
        #expect(try next.context.store.turns(in: id).isEmpty)
        await next.shutdown()
    }

    @Test func optInUpdatesOnlyLinkedProjectAndRespectsArchiveAndMissingSource() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.write(["before"])
        let host = try await box.start()
        let result = try await box.run(host)
        let id = try #require(result.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        try box.write(["before", "more"])
        await host.context.syncHistoryProjects(homeDirectory: box.home.path)
        #expect(try box.text(host, id) == ["before"])
        try await host.context.configureHistory(.with { $0.projectPath = box.project; $0.enabled = true })
        await host.shutdown()
        let next = try await box.start()
        let unrelated = box.directory.appendingPathComponent("other.jsonl")
        try box.write(["before", "more"], id: "other", path: unrelated)
        await next.context.syncHistoryProjects(homeDirectory: box.home.path)
        #expect(try box.text(next, id) == ["before", "more"])
        #expect(await next.context.processor.read { $0.threads.count } == 1)
        try FileManager.default.removeItem(at: unrelated)
        _ = try await next.context.processor.submit(.setLifecycle(threadID: id, lifecycle: .archived, pinned: nil), origin: .local)
        try box.write(["before", "more", "ignored"])
        await next.context.syncHistoryProjects(homeDirectory: box.home.path)
        #expect(try await box.scan(next).state == .paused)
        #expect(try await box.run(next).skippedCount == 1)
        try FileManager.default.removeItem(at: box.file)
        #expect(try await box.scan(next).state == .missing)
        #expect(try box.text(next, id) == ["before", "more"])
        await next.shutdown()
    }

    @Test func rewrittenHistoryNeedsExplicitFreshDecision() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.write(["A", "B"])
        let host = try await box.start()
        let result = try await box.run(host)
        let original = try #require(result.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        try box.write(["A"])
        let stale = try await box.scan(host)
        #expect(stale.state == .rewritten)
        #expect(try await box.run(host).skippedCount == 1)
        try box.write(["replacement", "B"])
        #expect(try await box.run(host, item: stale, keep: true).skippedCount == 1)
        let changed = try await box.scan(host, preview: true)
        #expect(changed.localPreview.map(\.text) == ["A", "B"])
        #expect(try await box.scan(host).localPreview.isEmpty)
        let copy = try await box.run(host, item: changed, keep: true)
        let branch = try #require(copy.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        #expect(try box.text(host, original) == ["A", "B"])
        #expect(try box.text(host, branch) == ["replacement", "B"])
        #expect(try await box.run(host, item: changed, keep: true).skippedCount == 1)
        try box.write(["replacement", "B", "more"])
        #expect(try await box.run(host).importedThreadIds == [branch.rawValue])
        #expect(try box.text(host, original) == ["A", "B"])
        await host.shutdown()
    }

    @Test func localContinuationCanForkExactlyAtTheImportedBoundary() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        try box.write(["initial", "answer"])
        let host = try await box.start()
        let result = try await box.run(host)
        let source = try #require(result.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        _ = try await host.context.processor.submit(.sendMessage(threadID: source, message: .init(text: "Local"),
                                                                  delivery: .queue, route: nil), origin: .local)
        for _ in 0..<300 {
            if try await box.scan(host).state == .local { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await box.scan(host).state == .local)
        let old = try box.text(host, source)
        try box.write(["initial", "answer", "Remote"])
        let conflict = try await box.scan(host, preview: true)
        #expect(conflict.state == .conflict && conflict.addedCount == 1)
        #expect(try await box.run(host).skippedCount == 1)
        let result2 = try await box.run(host, item: conflict, keep: true)
        let branch = try #require(result2.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        #expect(try box.text(host, branch) == ["initial", "answer", "Remote"])
        #expect(try box.text(host, source) == old)
        let record = await host.context.processor.read { $0.threads[branch] }
        #expect(record?.forkedFromThreadID == source && record?.forkedUpToOrdinal == 2)
        #expect(try await box.scan(host).state == .current)
        let send = try await host.context.processor.submit(.sendMessage(threadID: branch, message: .init(text: "Continue"),
                                                                         delivery: .queue, route: nil), origin: .local)
        guard case let .sent(turnID, _, _) = send.result else { throw CancellationError() }
        let marker = try #require(try host.context.store.turns(in: branch).first?.handoffItemID)
        let spec = HandoffSpec(itemID: marker, afterOrdinal: 0, beforeOrdinal: 100, fromDriver: "codex", toDriver: "codex",
                               resumed: false, afterTurnOrdinal: 0)
        let handedOff = try host.context.store.handoffItems(in: branch, for: turnID, spec: spec, limit: 10, maxTextBytes: 4096)
        #expect(handedOff.items.map(\.text) == ["initial", "answer", "Remote"])
        await host.shutdown()
    }

    @Test func mirrorCopiesAndDistinctIDs() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let host = try await box.start()
        try box.write(["A"])
        let result = try await box.run(host)
        try box.write(["A", "B"], cli: false, path: box.directory.appendingPathComponent("mirror.jsonl"))
        let mirror = try await box.scan(host)
        #expect(mirror.state == .update)
        #expect(try await box.run(host).importedThreadIds == result.importedThreadIds)
        try box.write(["A", "B"], id: "different", path: box.directory.appendingPathComponent("other.jsonl"))
        let scan = await host.context.scanHistoryImport(homeDirectory: box.home.path)
        #expect(scan.sessions.count == 2)
        #expect(scan.sessions.filter { $0.state == .fresh }.count == 1)
        await host.shutdown()
    }

    @Test func oldImportsRequireConfirmationAndRecognizeClippedRows() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let host = try await box.start()
        let instance = try #require(await host.context.processor.read { $0.instances.values.first { $0.driver == "codex" } })
        let selection = ModelSelection(instance: instance.id, model: instance.preferences.defaultModel)
        var spec = NewThread(projectID: nil, title: "Old title", workspaceMode: .scratch, selection: selection)
        let long = String(repeating: "x", count: 13_000)
        spec.importedHistory = [.init(speaker: .user, text: String(long.prefix(11_998))), .init(speaker: .assistant, text: "ok")]
        let receipt = try await host.context.processor.submit(.createThread(spec), origin: .local)
        guard case let .thread(id, _) = receipt.result else { throw CancellationError() }
        try box.write(["first", "second", long, "ok", "new"])
        let match = try await box.scan(host, preview: true)
        #expect(match.state == .legacy && match.threadID == id.rawValue && match.addedCount == 1)
        #expect(try await box.run(host).skippedCount == 1)
        #expect(try await box.run(host, item: match, link: true).updatedCount == 1)
        #expect(try box.text(host, id) == spec.importedHistory.map(\.text) + ["new"])
        #expect(try await box.scan(host).state == .current)
        #expect(await host.context.processor.read { $0.threads.count } == 1)
        await host.shutdown()
    }

    @Test func rollbackAndMalformedMiddleNeverGetAppended() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let host = try await box.start()
        let original = ["first", "second", "third", "last"]
        try box.write(original)
        let response = try await box.run(host)
        let id = try #require(response.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        try box.write(original, tail: """

        {"type":"event_msg","payload":{"type":"thread_rolled_back","num_turns":1}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Instead"}}
        """)
        let rollback = try await box.scan(host)
        #expect(rollback.state == .rewritten && rollback.messageCount == 3)
        try box.write(original, tail: "\n{invalid\n" + #"{"type":"event_msg","payload":{"type":"agent_message","message":"missing gap"}}"#)
        #expect(try await box.scan(host).state == .incomplete)
        #expect(try await box.run(host).skippedCount == 1)
        #expect(try box.text(host, id) == original)
        await host.shutdown()
    }

    @Test func activeTurnProtectsTheImportedPrefix() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let script = ReplayScript(turns: [[.question(id: "q", text: "hold", options: ["a", "b"])]])
        let host = try await box.fixture.start(others: [ReplayDriver(script: script, kind: "codex")])
        try box.write(["start"])
        let response = try await box.run(host)
        let id = try #require(response.importedThreadIds.first.flatMap(ThreadID.init(validating:)))
        try box.write(["start", "external"])
        let update = try await box.scan(host)
        #expect(update.state == .update)
        _ = try await host.context.processor.submit(.sendMessage(threadID: id, message: .init(text: "Local"),
                                                                  delivery: .queue, route: nil), origin: .local)
        #expect(try await box.scan(host).state == .busy)
        #expect(try await box.run(host, item: update).skippedCount == 1)
        #expect(try !box.text(host, id).contains("external"))
        await host.shutdown()
    }

    @Test func claudeDesktopResumeAndRewindDoNotMixBranches() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let base = box.home.appendingPathComponent(".claude/projects/repo")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent("log.jsonl")
        let original = """
        {"type":"user","entrypoint":"cli","sessionId":"c","uuid":"a","message":{"content":"A"}}
        {"type":"assistant","uuid":"b","parentUuid":"a","message":{"content":"B"}}
        """
        try Data(original.utf8).write(to: file)
        let host = try await box.fixture.start(others: [ReplayDriver(kind: "claude")])
        let initial = try await box.scan(host)
        #expect(initial.source == "claude_cli")
        let result = try await box.run(host, item: initial)
        let resumed = original + """

        {"type":"user","entrypoint":"claude-desktop","sessionId":"c","uuid":"c","parentUuid":"b","message":{"content":"C"}}
        {"type":"assistant","uuid":"d","parentUuid":"c","message":{"content":"D"}}
        {"type":"assistant","uuid":"d","parentUuid":"c","message":{"content":"D"}}
        """
        try Data(resumed.utf8).write(to: file)
        let desktop = try await box.scan(host)
        #expect(desktop.source == "claude_desktop" && desktop.state == .update && desktop.addedCount == 2)
        #expect(try await box.run(host, item: desktop).importedThreadIds == result.importedThreadIds)
        let rewound = resumed + """

        {"type":"user","uuid":"e","parentUuid":"b","message":{"content":"E"}}
        """
        try Data(rewound.utf8).write(to: file)
        let rewritten = try await box.scan(host, preview: true)
        #expect(rewritten.state == .rewritten)
        #expect(rewritten.preview.map(\.text) == ["A", "B", "E"])
        #expect(rewritten.localPreview.map(\.text) == ["B", "C", "D"])
        await host.shutdown()
    }

    @Test func aVanishedOrStaleSelectionDoesNotBlockAnotherSession() async throws {
        let box = try Sandbox()
        defer { box.remove() }
        let host = try await box.start()
        try box.write(["old"])
        let gone = box.directory.appendingPathComponent("gone.jsonl")
        try box.write(["gone"], id: "gone", path: gone)
        try box.write(["ok"], id: "ok", path: box.directory.appendingPathComponent("ok.jsonl"))
        let scan = await host.context.scanHistoryImport(homeDirectory: box.home.path)
        let request = VPHistoryImportRunRequest.with {
            $0.sessionIds = scan.sessions.map(\.sessionID)
            $0.expectedRevisions = Dictionary(uniqueKeysWithValues: scan.sessions.map { ($0.sessionID, $0.revision) })
        }
        try FileManager.default.removeItem(at: gone)
        try box.write(["changed"])
        let result = try await host.context.runHistoryImport(request, commandID: CommandID.make().rawValue,
                                                              origin: .local, homeDirectory: box.home.path)
        #expect(result.processedCount == 3 && result.skippedCount == 2 && result.importedThreadIds.count == 1)
        #expect(await host.context.processor.read { $0.threads.values.first?.title } == "ok")
        await host.shutdown()
    }
}
