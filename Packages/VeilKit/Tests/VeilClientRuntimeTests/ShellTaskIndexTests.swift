import Observation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@MainActor @Suite struct ShellTaskIndexTests {
    private final class Flag: @unchecked Sendable { var raised = false }

    private func watch<T>(_ read: @escaping () -> T) -> Flag {
        let flag = Flag()
        withObservationTracking { _ = read() } onChange: { flag.raised = true }
        return flag
    }

    private func makeTask(id: String, stage: VPTaskStage, threadID: String = "",
                          chatID: String = "", msgID: String = "",
                          memberID: String = "", projectID: String = "prj_1",
                          parentID: String = "") -> VPTaskSummary {
        VPTaskSummary.with {
            $0.id = id
            $0.title = "Task \(id)"
            $0.stage = stage
            $0.threadID = threadID
            $0.projectID = projectID
            $0.parentTaskID = parentID
            if !memberID.isEmpty {
                $0.assignee = .with {
                    $0.kind = .member
                    $0.memberID = memberID
                    $0.memberName = "Alex"
                }
            }
            if !chatID.isEmpty {
                $0.source = .with {
                    $0.kind = msgID.isEmpty ? .chatComposer : .chatMessage
                    $0.chatID = chatID
                    $0.messageItemID = msgID
                }
            }
        }
    }

    @Test func secondaryIndexesStayConsistentAcrossSnapshotDeltaAndEviction() {
        let store = ShellStore()
        let t1 = makeTask(id: "tsk_1", stage: .awaitingReview, threadID: "thr_1",
                          chatID: "chat_1", msgID: "itm_1", memberID: "mem_1", projectID: "prj_1")
        let t2 = makeTask(id: "tsk_2", stage: .inProgress, threadID: "thr_2",
                          chatID: "chat_1", memberID: "mem_1", projectID: "prj_1", parentID: "tsk_1")

        store.apply(.with {
            $0.snapshot = .with {
                $0.tasks = [t1, t2]
            }
        }, seq: 1)

        #expect(store.tasks.count == 2)
        #expect(store.awaitingReviewCount == 1)
        #expect(store.task(forThread: "thr_1")?.id == "tsk_1")
        #expect(store.tasks(forChat: "chat_1").count == 2)
        #expect(store.tasks(forSourceMessage: "itm_1").map(\.id) == ["tsk_1"])
        #expect(store.tasks(forMember: "mem_1").count == 2)
        #expect(store.tasks(forProject: "prj_1").count == 2)
        #expect(store.subtasks(of: "tsk_1").map(\.id) == ["tsk_2"])

        // Task delta only invalidates task readers, not thread/project readers.
        let threadsFlag = watch { store.threads }
        let tasksFlag = watch { store.tasks }

        var t2Review = t2
        t2Review.stage = .awaitingReview
        store.apply(.with {
            $0.delta = .with {
                $0.tasks = [t2Review]
            }
        }, seq: 2)

        #expect(tasksFlag.raised)
        #expect(!threadsFlag.raised)
        #expect(store.awaitingReviewCount == 2)

        // Eviction via inactiveTaskIds clears all secondary indexes cleanly.
        store.apply(.with {
            $0.delta = .with {
                $0.inactiveTaskIds = ["tsk_1"]
            }
        }, seq: 3)

        #expect(store.tasks["tsk_1"] == nil)
        #expect(store.task(forThread: "thr_1") == nil)
        #expect(store.tasks(forSourceMessage: "itm_1").isEmpty)
        #expect(store.tasks(forChat: "chat_1").map(\.id) == ["tsk_2"])
        #expect(store.awaitingReviewCount == 1)
    }
}
