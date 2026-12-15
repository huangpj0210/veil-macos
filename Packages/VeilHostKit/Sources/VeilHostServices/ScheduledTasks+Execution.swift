import Foundation
import GRDB
import os
import VeilEngine
import VeilProtocol

extension ScheduledTaskService {

    // MARK: - Execution

    func execute(task initial: VPScheduledTask, manual: Bool) async throws -> (task: VPScheduledTask, threadID: String, turnID: String) {
        guard inFlight.insert(initial.id).inserted else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "status", "reason": "already_executing"])
        }
        defer { inFlight.remove(initial.id) }
        guard var current = try get(id: initial.id) else {
            throw DomainError(VPErrorCode.scheduleNotFound, ["task": initial.id])
        }
        if !manual {
            guard current.status == .active else {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "status"])
            }
        }

        let now = clock()
        let nowMs = VPMap.millis(now)

        // Check linked thread state if one exists.
        var existingThread: ThreadRecord?
        if !current.threadID.isEmpty, let tid = ThreadID(validating: current.threadID) {
            existingThread = await processor.read { $0.threads[tid] }
            if let existingThread {
                if existingThread.lifecycle == .archived {
                    if !manual, var latest = try get(id: initial.id) {
                        latest.status = .paused
                        latest.pauseReason = .threadArchived
                        latest.nextRunAtMs = 0
                        latest.updatedAtMs = nowMs
                        if try save(latest) {
                            broadcast(updated: [latest])
                            wakeScheduler()
                        }
                    }
                    throw DomainError(VPErrorCode.threadArchived, ["thread": current.threadID])
                }
                if !manual && existingThread.pendingRequestCount > 0 {
                    if var latest = try get(id: initial.id) {
                        latest.status = .paused
                        latest.pauseReason = .awaitingUserAction
                        latest.nextRunAtMs = 0
                        latest.updatedAtMs = nowMs
                        if try save(latest) {
                            broadcast(updated: [latest])
                            wakeScheduler()
                        }
                    }
                    throw DomainError(VPErrorCode.threadBusy, ["thread": current.threadID])
                }
            } else {
                // A rule belongs to its chat; it never makes a thread of its own (MA-56).
                if !current.memberID.isEmpty { throw DomainError(VPErrorCode.teamChatNotFound, ["chat": current.threadID]) }
                // Linked thread no longer exists; start a fresh thread on execution.
                current.threadID = ""
            }
        }

        do {
            let dispatched: (threadID: ThreadID, turnID: TurnID)
            var createdThreadSelection: VPModelSelection?
            if let thread = existingThread {
                if current.memberID.isEmpty, !current.selection.instanceID.isEmpty {
                    guard let iid = InstanceID(validating: current.selection.instanceID),
                          let instance = await processor.read({ $0.instances[iid] }) else {
                        throw DomainError(VPErrorCode.providerNotFound, ["instance": current.selection.instanceID])
                    }
                    guard instance.state != .unsupported else {
                        throw DomainError(VPErrorCode.providerUnsupported, ["driver": instance.driver])
                    }
                }
                var message = MessageInput(text: current.instructions)
                // A rule of a team chat speaks as its member, marked as a rule's turn (MA-56).
                if !current.memberID.isEmpty {
                    guard let memberRole else { throw DomainError(VPErrorCode.hostInternal) }
                    message.role = try await memberRole(current.memberID)
                    message.cause = TurnCause(.rule, source: current.id)
                }
                let receipt = try await processor.submit(
                    .sendMessage(threadID: thread.id, message: message, delivery: .queue, route: nil),
                    origin: .system
                )
                guard case let .sent(turnID, _, _) = receipt.result else {
                    throw DomainError(VPErrorCode.hostInternal)
                }
                dispatched = (thread.id, turnID)
            } else {
                let resolved = try await resolveLaunchConfiguration(for: current)
                let spec = NewThread(
                    projectID: resolved.projectID,
                    title: current.name,
                    workMode: .direct,
                    workspaceMode: resolved.workspaceMode,
                    selection: resolved.selection,
                    runtimeMode: resolved.runtimeMode,
                    initialMessage: MessageInput(text: current.instructions)
                )
                let receipt = try await processor.submit(.createThread(spec), origin: .system)
                guard case let .thread(threadID, maybeTurnID) = receipt.result, let turnID = maybeTurnID else {
                    throw DomainError(VPErrorCode.hostInternal)
                }
                createdThreadSelection = VPMap.selection(resolved.selection)
                dispatched = (threadID, turnID)
            }

            // Re-read the latest row so concurrent user updates/pauses/deletes are never overwritten or resurrected.
            guard var latest = try get(id: initial.id) else {
                var fallback = current
                fallback.threadID = dispatched.threadID.rawValue
                if let createdThreadSelection { fallback.selection = createdThreadSelection }
                fallback.lastRunAtMs = nowMs
                fallback.lastTurnID = dispatched.turnID.rawValue
                fallback.lastRunOutcome = .running
                fallback.clearLastError()
                return (fallback, dispatched.threadID.rawValue, dispatched.turnID.rawValue)
            }

            if existingThread == nil {
                latest.threadID = dispatched.threadID.rawValue
                if let createdThreadSelection, latest.selection.instanceID.isEmpty {
                    latest.selection = createdThreadSelection
                }
            } else if current.threadID.isEmpty, latest.threadID == initial.threadID {
                latest.threadID = ""
            }
            latest.lastRunAtMs = nowMs
            latest.lastTurnID = dispatched.turnID.rawValue
            latest.lastRunOutcome = .running
            latest.clearLastError()

            if !manual {
                latest.runCount &+= 1
                if latest.status == .active {
                    if let next = ScheduleRecurrence.nextOccurrence(for: latest.rule, after: now, runCount: latest.runCount) {
                        latest.nextRunAtMs = VPMap.millis(next)
                    } else {
                        latest.status = .completed
                        latest.pauseReason = .unspecified
                        latest.nextRunAtMs = 0
                    }
                }
            } else if latest.status == .active, latest.nextRunAtMs <= nowMs {
                if let next = ScheduleRecurrence.nextOccurrence(for: latest.rule, after: now, runCount: latest.runCount) {
                    latest.nextRunAtMs = VPMap.millis(next)
                }
            }

            latest.updatedAtMs = nowMs
            if try save(latest) {
                broadcast(updated: [latest])
            }
            return (latest, dispatched.threadID.rawValue, dispatched.turnID.rawValue)
        } catch {
            // Any error type must land here: a task whose failure escapes this
            // recovery keeps its past-due nextRunAtMs and the scheduler loop
            // would re-execute it in a tight spin.
            let domainErr = (error as? DomainError) ?? DomainError(VPErrorCode.hostInternal, ["detail": String(describing: error)])
            if !manual, var latest = try? get(id: initial.id) {
                latest.lastRunAtMs = nowMs
                latest.lastRunOutcome = .failed
                latest.lastError = VPMap.error(domainErr)
                // A member who left cannot come back: waiting does not help.
                var pausedTask = false
                if domainErr.code == VPErrorCode.providerNotFound || domainErr.code == VPErrorCode.providerUnsupported
                    || domainErr.code == VPErrorCode.teamMemberNotFound || domainErr.code == VPErrorCode.teamChatNotFound {
                    latest.status = .paused
                    latest.pauseReason = .agentUnavailable
                    latest.nextRunAtMs = 0
                    pausedTask = true
                } else {
                    latest.runCount &+= 1
                    if latest.status == .active {
                        if let next = ScheduleRecurrence.nextOccurrence(for: latest.rule, after: now, runCount: latest.runCount) {
                            latest.nextRunAtMs = VPMap.millis(next)
                        } else {
                            latest.status = .completed
                            latest.nextRunAtMs = 0
                        }
                    }
                }
                latest.updatedAtMs = nowMs
                if (try? save(latest)) == true {
                    broadcast(updated: [latest])
                    if pausedTask { wakeScheduler() }
                }
            }
            throw error
        }
    }

    func resolveLaunchConfiguration(for task: VPScheduledTask) async throws -> (
        projectID: ProjectID?,
        workspaceMode: WorkspaceMode,
        selection: ModelSelection,
        runtimeMode: RuntimeMode
    ) {
        let snapshot = await processor.read { ($0.projects, $0.instances) }
        let projects = snapshot.0
        let instances = snapshot.1

        var projectID: ProjectID?
        var workspaceMode: WorkspaceMode = .scratch
        if !task.projectID.isEmpty, let pid = ProjectID(validating: task.projectID), let project = projects[pid] {
            projectID = pid
            if task.workspaceMode == .worktree && project.git?.isRepository == true {
                workspaceMode = .worktree
            } else {
                workspaceMode = .main
            }
        }

        let chosenInstance: InstanceRecord
        if !task.selection.instanceID.isEmpty {
            guard let iid = InstanceID(validating: task.selection.instanceID),
                  let existing = instances[iid] else {
                throw DomainError(VPErrorCode.providerNotFound, ["instance": task.selection.instanceID])
            }
            guard existing.state != .unsupported else {
                throw DomainError(VPErrorCode.providerUnsupported, ["driver": existing.driver])
            }
            chosenInstance = existing
        } else {
            let runnable = instances.values.filter { $0.state.isRunnable }
            let realRunnable = runnable.filter { !$0.capabilities.isSynthetic }
            let candidates = realRunnable.isEmpty ? runnable : realRunnable
            guard let picked = candidates.sorted(by: { ($0.isDefault ? 0 : 1, $0.driver, $0.id.rawValue) < ($1.isDefault ? 0 : 1, $1.driver, $1.id.rawValue) }).first else {
                throw DomainError(VPErrorCode.providerNotFound, [:])
            }
            chosenInstance = picked
        }

        let modelName: String? = if task.selection.instanceID == chosenInstance.id.rawValue && !task.selection.model.isEmpty {
            task.selection.model
        } else {
            chosenInstance.preferences.defaultModel
                ?? chosenInstance.models.first(where: \.isDefault)?.id
        }
        let options = task.selection.instanceID == chosenInstance.id.rawValue ? task.selection.options : [:]
        let selection = ModelSelection(instance: chosenInstance.id, model: modelName, options: options)

        let desiredMode = VPMap.mode(task.runtimeMode) ?? chosenInstance.preferences.defaultRuntimeMode ?? .autoAcceptEdits
        let effectiveMode = chosenInstance.state.isRunnable
            ? chosenInstance.capabilities.effectiveMode(desiredMode)
            : desiredMode

        return (projectID, workspaceMode, selection, effectiveMode)
    }
}
