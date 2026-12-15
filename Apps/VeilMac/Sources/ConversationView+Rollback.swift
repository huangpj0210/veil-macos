import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    func canRollbackTurn(_ turnID: String) -> Bool {
        guard canStartMessage, host.draft(for: store.threadID).attachments.allSatisfy(\.isReady) else { return false }
        return rollbackSupported(turnID)
    }

    private func rollbackSupported(_ turnID: String) -> Bool {
        TurnRollbackPolicy.canRollback(
            turnID: turnID,
            threadID: store.threadID,
            threadSelection: thread?.selection,
            currentProvider: provider,
            providers: host.shell.providers,
            turns: store.turns,
            sessionBoundaryTurnOrdinals: store.timeline.sessionBoundaryTurnOrdinals,
            sessionBoundaryTurnIDs: store.timeline.sessionBoundaryTurnIDs,
            isBusy: canStop
        )
    }

    func rowForkRollbackInfo(_ row: TimelinePresentation.Row) -> (ordinal: UInt64, turnID: String, canRollback: Bool)? {
        guard let ordinal = row.messageOrdinal else { return nil }
        return (ordinal, row.turnID, row.isUserMessage ? canRollbackTurn(row.turnID) : false)
    }

    private func hasFileEditsAtOrAfter(turnID: String) -> Bool {
        guard thread?.isGit(project: project) == true,
              let targetTurn = store.turns[turnID],
              (targetTurn.threadID.isEmpty || targetTurn.threadID == store.threadID) else {
            return false
        }
        return store.turns.values.contains {
            ($0.threadID.isEmpty || $0.threadID == store.threadID)
                && $0.ordinal >= targetTurn.ordinal
                && $0.hasChangeStats && $0.changeStats.files > 0
        }
    }

    func requestEditResend(_ item: VPItem) {
        guard canRollbackTurn(item.turnID) else { return }
        prepareResend(item, editing: true, route: nil)
    }

    func requestRetryTurn(_ turnID: String, route: VPModelSelection?, allowDirectResend: Bool = false) {
        guard canStartMessage, !canStop,
              let item = store.timeline.userMessages.first(where: { $0.turnID == turnID }) else { return }
        prepareResend(item, editing: false, route: route, allowDirectResend: allowDirectResend)
    }

    private func prepareResend(_ item: VPItem, editing: Bool, route: VPModelSelection?, allowDirectResend: Bool = false) {
        preparingRollback = true
        Task {
            defer { preparingRollback = false }
            // A failed body request must never turn a preview into a destructive rollback.
            guard let text = await store.ensureFullText(itemID: item.id),
                  !canStop, host.connection == .connected,
                  host.draft(for: store.threadID).pending == nil,
                  store.model.items[item.id]?.turnID == item.turnID else { return }
            let refs = item.threadRefs.map { id in
                DraftThreadRef(id: id, title: host.shell.threads[id]?.title ?? VeilLabels.string("timeline.thread_ref"))
            }
            let contents = ComposerContents(text: text, attachments: item.attachments, threadRefs: refs, route: route)
            // Capture the original target before rollback removes the turn.
            // Renaming a member must not redirect a retry to the group lead.
            let turn = store.turns[item.turnID]
            let memberID = chat?.isGroup == true && turn?.cause.kind == .mention ? turn?.memberID ?? "" : ""
            let action = editing ? PostRollbackAction.edit(contents) : .retry(contents, memberID: memberID)
            if allowDirectResend, !editing, let turn,
               TurnRollbackPolicy.isWorkspacePreflightFailure(turn) {
                applyPostRollbackAction(action)
                return
            }
            guard rollbackSupported(item.turnID) else {
                if !editing, route != nil || allowDirectResend { applyPostRollbackAction(action) }
                return
            }
            if hasFileEditsAtOrAfter(turnID: item.turnID) {
                postRollbackAction = action
                rollbackRestoreFiles = true
                rollbackTargetTurnID = item.turnID
            } else if await host.rollbackThread(threadID: store.threadID, targetTurnID: item.turnID, restoreFiles: false) != nil {
                applyPostRollbackAction(action)
            }
        }
    }

    private func applyPostRollbackAction(_ action: PostRollbackAction) {
        let draft = host.draft(for: store.threadID)
        switch action {
        case let .edit(contents):
            draft.replacePreservingDraft(contents)
            window.focusComposer()
        case let .retry(contents, memberID):
            if let message = draft.beginSend(threadID: store.threadID, delivery: .queue, resending: contents, memberID: memberID) {
                submit(message)
            } else {
                draft.replacePreservingDraft(contents)
            }
        }
    }

    var rollbackSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("thread.rollback.title").font(.system(size: 15, weight: .semibold))
            Text("thread.rollback.message").font(.system(size: 13)).foregroundStyle(VeilTheme.secondaryText)
            if thread?.isGit(project: project) == true {
                Toggle("thread.rollback.restore_files", isOn: $rollbackRestoreFiles)
                    .font(.system(size: 13))
            }
            HStack {
                Spacer()
                Button("action.cancel") {
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                }
                .buttonStyle(SecondaryCapsuleStyle())
                Button("thread.rollback.confirm", role: .destructive) {
                    guard let turnID = rollbackTargetTurnID, canRollbackTurn(turnID) else { return }
                    preparingRollback = true
                    let restore = rollbackRestoreFiles && (thread?.isGit(project: project) == true)
                    let followUp = postRollbackAction
                    postRollbackAction = nil
                    rollbackTargetTurnID = nil
                    Task {
                        defer { preparingRollback = false }
                        if await host.rollbackThread(threadID: store.threadID, targetTurnID: turnID, restoreFiles: restore) != nil,
                           let followUp {
                            applyPostRollbackAction(followUp)
                        }
                    }
                }
                .buttonStyle(DestructiveCapsuleStyle())
                .disabled(!canStartMessage || canStop)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

}
