import SwiftUI
import VeilProtocol
import VeilUI

/// Scan and import local CLI conversation history into Veil threads (ONB-18).
struct HistoryImportSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss

    @State private var sessions: [VPImportedSessionCandidate] = []
    @State private var selectedIDs: Set<String> = []
    @State private var scanning = true
    @State private var importing = false
    @State private var importedCount: Int?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("history.import.title")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Spacer()
                Button("action.done") { dismiss() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }

            Text("history.import.subtitle")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)

            if let errorMessage {
                Text(verbatim: errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.danger)
            }

            if let importedCount {
                Label("history.import.success \(importedCount)", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.added)
            }

            if scanning {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else if sessions.isEmpty {
                ContentUnavailableView("history.import.empty", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(sessions, id: \.sessionID) { item in
                    Toggle(isOn: Binding(
                        get: { selectedIDs.contains(item.sessionID) },
                        set: { checked in
                            if checked {
                                selectedIDs.insert(item.sessionID)
                            } else {
                                selectedIDs.remove(item.sessionID)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.title)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text(verbatim: item.source)
                                Text("history.import.messages \(Int(item.messageCount))")
                                if !item.projectPath.isEmpty {
                                    Text(verbatim: item.projectPath)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .listStyle(.inset)
            }

            HStack {
                Button("history.import.rescan") {
                    Task { await scan() }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(scanning || importing)
                Spacer()
                Button("history.import.action \(selectedIDs.count)") {
                    Task { await importSelected() }
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(scanning || importing || selectedIDs.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: 480)
        .task { await scan() }
    }

    private func scan() async {
        scanning = true
        errorMessage = nil
        defer { scanning = false }
        if let response: VPHistoryImportScanResponse = await host.call(.historyImportScan, VPEmpty()) {
            sessions = response.sessions
            selectedIDs = Set(response.sessions.prefix(5).map(\.sessionID))
        }
    }

    private func importSelected() async {
        importing = true
        errorMessage = nil
        defer { importing = false }
        do {
            let response: VPHistoryImportRunResponse = try await host.request(
                .historyImportRun,
                VPHistoryImportRunRequest.with {
                    $0.sessionIds = Array(selectedIDs)
                }
            )
            importedCount = response.importedThreadIds.count
        } catch let error as VPRemoteError {
            errorMessage = ErrorText.describe(error.error)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
