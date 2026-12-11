import Foundation
import os
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
@testable import VeilHostServices

@Suite struct ScheduledTasksEndToEndTests {
    @Test func dueRecurringAndOneTimeTasksExecuteTurnsAndPersistAcrossRestart() async throws {
        let fixture = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }

        let baseDate = Date(timeIntervalSince1970: 1_800_000_000) // fixed anchor
        let clockBox = OSAllocatedUnfairLock(initialState: baseDate)

        var config = fixture.configuration(script: ReplayScript(turns: [[.message(id: "m1", text: "Scheduled summary complete.")]]))
        config.scheduleClock = { clockBox.withLock { $0 } }
        var host: VeilHost? = try await VeilHost.start(config)
        try await host!.probeProviders()
        var client: VPClient? = try await fixture.client()

        // Subscribe to schedule updates to verify snapshot + live deltas.
        let sub = client!.subscribe(.scheduleSubscribe)
        var iterator = sub.items.makeAsyncIterator()
        let firstFrame = try #require(try await iterator.next())
        let initialUpdate = try VPScheduleUpdate(serializedBytes: firstFrame.payload)
        if case let .snapshot(snap) = initialUpdate.kind {
            #expect(snap.tasks.isEmpty)
        } else {
            Issue.record("expected initial snapshot")
        }

        // Create a recurring daily task without an existing thread.
        let createdResp: VPScheduledTaskResponse = try await client!.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "Daily Digest"
            $0.instructions = "Summarize today's repository changes"
            $0.rule = .with {
                $0.frequency = .daily
                $0.hour = 9
                $0.minute = 0
                $0.timezone = "UTC"
            }
        })
        let recurring = createdResp.task
        #expect(recurring.id.hasPrefix("sch_"))
        #expect(recurring.status == .active)
        #expect(recurring.nextRunAtMs > Int64(baseDate.timeIntervalSince1970 * 1000))
        #expect(recurring.threadID.isEmpty)

        // Create a one-time task firing in 60 seconds.
        let onceTargetMs = Int64((baseDate.addingTimeInterval(60).timeIntervalSince1970 * 1000).rounded())
        let onceResp: VPScheduledTaskResponse = try await client!.call(.scheduleCreate, VPScheduleCreateRequest.with {
            $0.name = "One-time Reminder"
            $0.instructions = "Verify deployment tag"
            $0.rule = .with {
                $0.frequency = .once
                $0.startAtMs = onceTargetMs
                $0.timezone = "UTC"
            }
        })
        let onceID = onceResp.task.id
        #expect(onceResp.task.status == .active)

        // Advance clock past both due times (including a 3-day sleep jump to verify single catch-up run).
        let afterThreeDays = Date(timeIntervalSince1970: Double(recurring.nextRunAtMs) / 1000.0 + 3 * 86_400)
        clockBox.withLock { $0 = afterThreeDays }
        await host!.context.scheduledTasks.evaluateDueTasks()

        // Wait briefly for ReplayDriver turns to complete.
        var completedRecurring: VPScheduledTask?
        var completedOnce: VPScheduledTask?
        for _ in 0..<40 {
            let list: VPScheduleListResponse = try await client!.call(.scheduleList, VPScheduleListRequest.with {
                $0.includeCompleted = true
            })
            completedRecurring = list.tasks.first { $0.id == recurring.id }
            completedOnce = list.tasks.first { $0.id == onceID }
            if completedRecurring?.lastRunOutcome == .succeeded && completedOnce?.status == .completed {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let afterRunRecurring = try #require(completedRecurring)
        #expect(afterRunRecurring.runCount == 1)
        #expect(!afterRunRecurring.threadID.isEmpty)
        #expect(afterRunRecurring.lastRunOutcome == .succeeded)
        #expect(afterRunRecurring.nextRunAtMs > Int64(afterThreeDays.timeIntervalSince1970 * 1000))

        let afterRunOnce = try #require(completedOnce)
        #expect(afterRunOnce.status == .completed)
        #expect(afterRunOnce.runCount == 1)
        #expect(afterRunOnce.nextRunAtMs == 0)

        // Second scheduled trigger posts into the SAME linked conversation thread.
        let firstThreadID = afterRunRecurring.threadID
        let secondTriggerDate = Date(timeIntervalSince1970: Double(afterRunRecurring.nextRunAtMs) / 1000.0 + 10)
        clockBox.withLock { $0 = secondTriggerDate }
        await host!.context.scheduledTasks.evaluateDueTasks()

        let listAfterSecond: VPScheduleListResponse = try await client!.call(.scheduleList, VPScheduleListRequest.with {
            $0.includeCompleted = true
        })
        let secondRecurring = try #require(listAfterSecond.tasks.first { $0.id == recurring.id })
        #expect(secondRecurring.runCount == 2)
        #expect(secondRecurring.threadID == firstThreadID)

        // Archiving the linked thread auto-pauses the recurring task.
        let _: VPEmpty = try await client!.call(.threadSetLifecycle, VPThreadSetLifecycleRequest.with {
            $0.threadID = firstThreadID
            $0.lifecycle = .archived
        })
        var autoPaused: VPScheduledTask?
        for _ in 0..<30 {
            let check: VPScheduleListResponse = try await client!.call(.scheduleList, VPScheduleListRequest.with {
                $0.includeCompleted = true
            })
            if let found = check.tasks.first(where: { $0.id == recurring.id }), found.status == .paused {
                autoPaused = found
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        let pausedTask = try #require(autoPaused)
        #expect(pausedTask.status == .paused)
        #expect(pausedTask.pauseReason == .threadArchived)
        #expect(pausedTask.nextRunAtMs == 0)

        // Restart host and verify persisted tasks survive intact.
        client?.close()
        client = nil
        await host?.shutdown()
        host = nil

        host = try await VeilHost.start(config)
        try await host!.probeProviders()
        client = try await fixture.client()
        let persisted: VPScheduleListResponse = try await client!.call(.scheduleList, VPScheduleListRequest.with {
            $0.includeCompleted = true
        })
        #expect(Set(persisted.tasks.map(\.id)) == [recurring.id, onceID])

        client?.close()
        await host?.shutdown()
    }

    @Test func conversationalMCPToolsCreateUpdateListAndDeleteLinkedTasks() async throws {
        let fixture = Fixture()
        defer {
            try? FileManager.default.removeItem(atPath: fixture.directory)
            try? FileManager.default.removeItem(atPath: fixture.socket)
        }
        let host = try await VeilHost.start(fixture.configuration())
        try await host.probeProviders()
        let client = try await fixture.client()

        let providers: VPProviderListResponse = try await client.call(.providerList)
        let replay = try #require(providers.providers.first { $0.driver == "replay" })
        let createdThread: VPThreadCreateResponse = try await client.call(.threadCreate, VPThreadCreateRequest.with {
            $0.workspaceMode = .scratch
            $0.workMode = .direct
            $0.runtimeMode = .autoAcceptEdits
            $0.selection = .with { $0.instanceID = replay.id }
            $0.title = "Chat Thread"
        })
        let threadID = try #require(ThreadID(validating: createdThread.threadID))
        let dispatcher = HostToolDispatcher(
            processor: host.context.processor,
            store: host.context.store,
            taskBoard: host.context.taskBoard,
            shareInbox: host.context.shareInbox,
            waitManager: host.context.waitManager,
            executionWindows: host.context.executionWindows,
            secretService: host.context.secretService,
            scheduledTasks: host.context.scheduledTasks,
            environment: { _ in [:] },
            mcpPort: { 0 },
            observer: NoopProcessObserver()
        )

        let createRes = await dispatcher.call(
            "veil_schedule_create",
            arguments: [
                "name": "Weekday Standup",
                "instructions": "Compile yesterday's commits and open blockers",
                "rrule": "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR;BYHOUR=9;BYMINUTE=15",
            ],
            thread: threadID
        )
        #expect(!createRes.isError)
        let taskID = try #require(createRes.json["task"]?["id"]?.string)
        #expect(createRes.json["task"]?["thread_id"]?.string == threadID.rawValue)

        let pauseRes = await dispatcher.call(
            "veil_schedule_update",
            arguments: [
                "task_id": JSON(taskID),
                "status": "paused",
                "hour": 10,
            ],
            thread: threadID
        )
        #expect(!pauseRes.isError)
        #expect(pauseRes.json["task"]?["status"]?.string == "paused")
        #expect(pauseRes.json["task"]?["hour"]?.int == 10)

        let listRes = await dispatcher.call(
            "veil_schedule_list",
            arguments: ["current_thread_only": true],
            thread: threadID
        )
        #expect(!listRes.isError)
        #expect(listRes.json["tasks"]?.array?.count == 1)

        let delRes = await dispatcher.call(
            "veil_schedule_delete",
            arguments: ["task_id": JSON(taskID)],
            thread: threadID
        )
        #expect(!delRes.isError)

        let afterDel = await dispatcher.call("veil_schedule_list", arguments: [:], thread: threadID)
        #expect(afterDel.json["tasks"]?.array?.isEmpty == true)

        client.close()
        await host.shutdown()
    }
}

private struct NoopProcessObserver: ProcessObserver {
    func started(_ stamp: ProcessStamp, kind: String, owner: String) {}
    func exited(_ stamp: ProcessStamp) {}
}
