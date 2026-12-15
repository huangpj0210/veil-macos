import Foundation
import Testing
@testable import VeilEngine

@Suite struct TimelineWindowTests {
    @Test func nestedForkWindowsRespectCutoffsAndKeepLiveChildrenFirst() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        var h = Harness()
        let project = try h.addProject(git: false)
        let (id, _) = try h.createThread(project: project, message: nil)
        var root = h.thread(id)
        root.nextItemOrdinal = 6
        var middle = root
        middle.id = .make()
        middle.forkedFromThreadID = root.id
        middle.forkedUpToOrdinal = 3
        middle.nextItemOrdinal = 8
        var leaf = middle
        leaf.id = .make()
        leaf.forkedFromThreadID = middle.id
        leaf.forkedUpToOrdinal = 5
        leaf.nextItemOrdinal = 10

        try store.pool.write { db in
            func add(_ thread: ThreadRecord, _ ordinal: UInt64, _ text: String, live: Bool = false, child: Bool = false) throws {
                var item = ItemRecord(id: .make(), threadID: thread.id, ordinal: ordinal,
                                      kind: child ? .toolCall : (ordinal == 1 ? .userMessage : .assistantMessage),
                                      status: live ? .inProgress : .completed, textLength: text.utf8.count,
                                      createdAt: thread.createdAt, updatedAt: thread.updatedAt)
                if child {
                    item.toolCall = ToolCallDetails(tool: "spawnAgent")
                    item.toolCall?.subagent = NativeSubagent(driver: "codex", name: text)
                }
                try EngineStore.project(.item(item), into: db)
                try EngineStore.project(.text(.init(itemID: item.id, threadID: thread.id, text: text, replace: false)), into: db)
            }
            for thread in [root, middle, leaf] { try EngineStore.project(.thread(thread), into: db) }
            try add(root, 1, "original")
            try add(root, 2, "root child", live: true, child: true)
            try add(root, 3, "match root", live: true)
            try add(root, 4, "excluded child", child: true)
            try add(root, 5, "match excluded")
            try add(middle, 4, "middle child", child: true)
            try add(middle, 5, "match middle")
            try add(middle, 6, "excluded child", live: true, child: true)
            try add(middle, 7, "match excluded")
            try add(leaf, 6, "live child", live: true, child: true)
            try add(leaf, 7, "done child", child: true)
            try add(leaf, 8, "match leaf")
            try add(leaf, 9, "还在输出", live: true)
        }

        let snapshot = try #require(try store.threadSnapshot(leaf.id, window: 2, maxTextBytes: 6))
        #expect(snapshot.items.map(\.text) == ["match ", "还在输出"])
        #expect(snapshot.items.map(\.truncated) == [true, false])
        #expect(snapshot.hasMoreBefore)
        #expect(snapshot.earlierTools.map(\.ordinal) == [6, 7, 4, 2])
        #expect(snapshot.earlierTools.map(\.status) == [.inProgress, .completed, .completed, .interrupted])

        let page = try store.threadPage(in: leaf.id, before: 8, limit: 5, maxTextBytes: 100)
        #expect(page.items.map(\.text) == ["match root", "middle child", "match middle", "live child", "done child"])
        #expect(page.items.first?.item.status == .completed)
        #expect(page.hasMore)
        let oldest = try store.items(in: leaf.id, before: 3, limit: 2, maxTextBytes: 100)
        #expect(oldest.items.map(\.text) == ["original", "root child"])
        #expect(!oldest.hasMore)
        #expect(try store.firstUserMessage(in: leaf.id, within: 1) == "original")
        #expect(try store.items(in: leaf.id, before: 0, limit: 2, maxTextBytes: 100).items.isEmpty)
        let results = try store.readTimeline(in: leaf.id, afterOrdinal: 2, beforeOrdinal: 8, query: "match")
        #expect(results.items.map(\.text) == ["match root", "match middle"])
        let bounded = try store.readTimeline(in: leaf.id, afterOrdinal: 3, beforeOrdinal: 6, limit: 1)
        #expect(bounded.items.map(\.text) == ["match middle"])
        #expect(bounded.hasMore)
    }

    @Test func freshHandoffKeepsInheritedAndLateOutputWithoutQueuedPrompts() throws {
        var h = Harness()
        let project = try h.addProject(git: false)
        let (parent, _) = try h.createThread(project: project, message: "parent")
        let created = try h.run(.createThread(NewThread(projectID: project, workspaceMode: .main,
            selection: .init(instance: h.codex), initialMessage: .init(text: "local"), forkedFromThreadID: parent)))
        guard case let .thread(fork, first?) = created.result else { Issue.record("missing fork"); return }
        guard case let .startTurn(initial)? = h.takeOutbox().last else { Issue.record("missing start"); return }
        let source = try #require(initial.handoff)
        try h.agent(fork, first, .turnStarted(nativeTurnID: "one"))
        try h.run(.setSelection(threadID: fork, selection: .init(instance: h.kiro), runtimeMode: nil, workMode: nil))
        try h.run(.sendMessage(threadID: fork, message: .init(text: "current"), delivery: .queue, route: nil))
        try h.run(.sendMessage(threadID: fork, message: .init(text: "future"), delivery: .queue, route: nil))
        try h.agent(fork, first, .textDelta(nativeItemID: "result", kind: .assistantMessage, text: "late"), .turnCompleted(.completed))
        guard case let .startTurn(next)? = h.takeOutbox().last else { Issue.record("missing next turn"); return }
        let handoff = try #require(next.handoff)
        #expect(handoff.sourceThreadID == nil && !handoff.resumed)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try EngineStore(path: directory.appendingPathComponent("host.sqlite").path)
        try store.pool.write { db in
            for event in h.events { try EngineStore.project(event, into: db) }
        }
        let inherited = try store.handoffItems(in: fork, for: first, spec: source, limit: 10, maxTextBytes: 100)
        #expect(inherited.items.map(\.text) == ["parent"])
        let fresh = try store.handoffItems(in: fork, for: next.turnID, spec: handoff, limit: 10, maxTextBytes: 100)
        #expect(fresh.items.filter { $0.item.kind != .agentSwitch }.map(\.text) == ["parent", "local", "late"])
    }
}
