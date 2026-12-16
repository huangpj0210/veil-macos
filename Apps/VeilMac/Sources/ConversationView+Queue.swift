import AppKit
import SwiftUI
import Observation
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    var queuedDisplayItems: [QueuedTurnDisplay] {
        store.queuedTurns.map { entry in
            let preview = (entry.item?.text ?? "")
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let routeLabel: String?
            if let current = thread?.selection, entry.turn.selection != current {
                let targetProvider = host.shell.providers[entry.turn.selection.instanceID]
                let formatted = VeilLabels.selectionModel(entry.turn.selection, in: targetProvider)
                routeLabel = formatted.isEmpty ? targetProvider.map(VeilLabels.instance) : formatted
            } else {
                routeLabel = nil
            }
            return QueuedTurnDisplay(
                id: entry.id,
                preview: preview,
                attachmentCount: entry.item?.attachments.count ?? 0,
                routeLabel: routeLabel,
                isCompaction: entry.item?.text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact"
            )
        }
    }
}
