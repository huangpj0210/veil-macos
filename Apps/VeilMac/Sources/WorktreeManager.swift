import SwiftUI
import VeilProtocol
import VeilUI

struct CleanupPolicyCard: View {
    let settings: VPHostSettings
    let save: (VPHostSettings) -> Void

    var body: some View {
        SettingsCard(title: "trees.cleanup", subtitle: "trees.cleanup_policy", scope: .host) {
            Toggle("trees.auto", isOn: Binding(get: { settings.cleanupMergedWorktrees }, set: { next in
                var update = settings
                update.cleanupMergedWorktrees = next
                save(update)
            }))
        }
    }
}

struct WorktreeManagerButton: View {
    let projectID: String
    @State private var showing = false
    var body: some View {
        Button("trees.manage") { showing = true }
            .buttonStyle(SecondaryCapsuleStyle())
            .sheet(isPresented: $showing) { WorktreeManager(projectID: projectID) }
    }
}

struct WorktreeManager: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let projectID: String
    @State private var listing: VPWorkspaceWorktreesResponse?
    @State private var verify: VPProjectAction?
    @State private var queue: [String] = []
    @State private var publish = false
    @State private var running = false
    @State private var confirming = false
    @State private var cleaning = ""
    @State private var results = [VPIntegrationResult]()

    private struct QueueRow: Identifiable {
        struct ID: Hashable { let threadID: String }
        let index: Int
        let tree: VPWorktreeInfo
        var id: ID { ID(threadID: tree.threadID) }
    }

    private struct ResultRow: Identifiable {
        struct ID: Hashable { let threadID: String }
        let result: VPIntegrationResult
        var id: ID { ID(threadID: result.threadID) }
    }

    private var members: [VPWorktreeInfo] {
        listing?.worktrees.filter { !$0.isMain && !$0.threadID.isEmpty } ?? []
    }

    private var selected: [VPWorktreeInfo] {
        queue.compactMap { id in members.first { $0.threadID == id } }
    }

    private var queueRows: [QueueRow] {
        selected.enumerated().map { QueueRow(index: $0.offset, tree: $0.element) }
    }

    private var resultRows: [ResultRow] {
        results.map { ResultRow(result: $0) }
    }

    var body: some View {
        VStack {
            HStack {
                Text("trees.manage").font(.headline)
                Spacer()
                Button("trees.refresh") { Task { await load() } }.disabled(running)
                Button("orchestration.done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(running)
            }.padding()
            if running { ProgressView().controlSize(.small) }
            List {
                if let listing {
                    Section {
                        LabeledContent("trees.base", value: listing.baseline)
                        if members.isEmpty { Text("trees.empty").foregroundStyle(.secondary) }
                        ForEach(members, id: \.threadID) { tree in member(tree) }
                    }
                    if !members.isEmpty && listing.baselineHead.isEmpty { Text("trees.clean_base").foregroundStyle(.orange) }
                    if let verify {
                        Section("trees.queue") {
                            Text("trees.instructions").foregroundStyle(.secondary)
                            ForEach(queueRows) { row in
                                HStack {
                                    Text(verbatim: (row.index + 1).formatted()).monospacedDigit()
                                    Text(verbatim: row.tree.branch)
                                    Spacer()
                                    Button { queue.swapAt(row.index, row.index - 1) } label: { Image(systemName: "arrow.up") }
                                        .disabled(row.index == 0).help(Text("trees.earlier"))
                                    Button { queue.swapAt(row.index, row.index + 1) } label: { Image(systemName: "arrow.down") }
                                        .disabled(row.index >= queue.count - 1).help(Text("trees.later"))
                                }.buttonStyle(.borderless)
                            }
                            Text(verbatim: HiddenControlVisuals.visualize(verify.command))
                                .font(.body.monospaced()).textSelection(.enabled)
                            Toggle("trees.publish", isOn: $publish)
                            Text(publish ? "trees.publish_warning" : "trees.merge_warning").foregroundStyle(.orange)
                            Button("trees.run") { confirming = true }
                                .disabled(queue.isEmpty || queue.count > 32 || selected.count != queue.count)
                        }
                    } else {
                        Text("trees.no_verify").foregroundStyle(.secondary)
                    }
                }
                if !results.isEmpty {
                    Section("trees.results") {
                        ForEach(resultRows) { row in
                            let result = row.result
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(verbatim: result.threadID).font(.caption.monospaced())
                                    Spacer()
                                    Text(verbatim: label(result.step))
                                        .foregroundStyle(result.step == "done" ? Color.green : Color.orange)
                                }
                                if result.hasExitCode { Text("pipeline.exit \(String(result.exitCode))") }
                                ForEach(result.conflicts, id: \.self) { Text(verbatim: HiddenControlVisuals.visualize($0)) }
                                if !result.pullRequestURL.isEmpty { Text(verbatim: result.pullRequestURL) }
                                if !result.recoveryRef.isEmpty { Text(verbatim: result.recoveryRef).font(.caption.monospaced()) }
                            }.textSelection(.enabled)
                        }
                    }
                }
            }.disabled(running)
        }
        .frame(width: 595, height: 560)
        .task { await load() }
        .interactiveDismissDisabled(running)
        .confirmationDialog("trees.confirm", isPresented: $confirming, titleVisibility: .visible) {
            Button(publish ? "trees.push" : "trees.merge") { Task { await integrate() } }
        } message: { Text(publish ? "trees.publish_warning" : "trees.merge_warning") }
        .confirmationDialog("trees.clean_confirm", isPresented: Binding(get: { !cleaning.isEmpty }, set: { if !$0 { cleaning = "" } }),
                            titleVisibility: .visible, presenting: cleaning) { id in
            Button("trees.remove", role: .destructive) { Task { await remove(id) } }
        } message: { id in
            Text(verbatim: members.first(where: { $0.threadID == id })?.branch ?? "")
        }
    }

    private func member(_ tree: VPWorktreeInfo) -> some View {
        HStack {
            if tree.canIntegrate && verify != nil {
                Toggle(isOn: Binding(get: { queue.contains(tree.threadID) }, set: { add in
                    queue.removeAll { $0 == tree.threadID }
                    if add { queue.append(tree.threadID) }
                })) { Text("trees.queue") }.labelsHidden().toggleStyle(.checkbox)
            }
            VStack(alignment: .leading) {
                Text(verbatim: tree.branch).fontWeight(.medium)
                Text(verbatim: tree.path).lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if tree.dirty { Text("trees.dirty").font(.caption).foregroundStyle(.orange) }
            if tree.hasAllocatedBytes {
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: tree.allocatedBytes), countStyle: .file))
            }
            if tree.mergedAndClean {
                Button("trees.remove") { cleaning = tree.threadID }.buttonStyle(.borderless)
            }
        }
    }

    private func label(_ step: String) -> String {
        switch step {
        case "done": String(localized: "trees.completed")
        case "rebase": String(localized: "trees.rebase_failed")
        case "verify": String(localized: "trees.verify_failed")
        case "push": String(localized: "trees.push_failed")
        case "pr": String(localized: "trees.pr_failed")
        case "merge": String(localized: "trees.merge_failed")
        default: String(localized: "trees.changed")
        }
    }

    private func load() async {
        running = true
        defer { running = false }
        queue = []
        let query = VPWorkspaceWorktreesRequest.with { $0.projectID = projectID; $0.includeMaintenance = true }
        listing = await host.call(.workspaceWorktrees, query)
        let config: VPProjectAutomation? = await host.call(.projectAutomation, VPProjectAutomationRequest.with { $0.projectID = projectID })
        verify = config?.actions.first { $0.id == "verify" }
    }

    private func remove(_ id: String) async {
        guard !running && !id.isEmpty else { return }
        running = true
        let input = VPWorkspaceCleanupRequest.with { $0.threadID = id; $0.onlyMerged = true; $0.deleteBranch = true }
        let _: VPWorkspaceCleanupResponse? = await host.call(.workspaceCleanup, input)
        await load()
    }

    private func integrate() async {
        guard !running, let listing, let verify, !selected.isEmpty else { return }
        running = true
        let input = VPWorkspaceIntegrateRequest.with {
            $0.projectID = projectID
            $0.baseline = listing.baseline
            $0.baselineHead = listing.baselineHead
            $0.draftPullRequests = publish
            $0.verifyDigest = verify.digest
            $0.targets = selected.map { tree in .with { $0.threadID = tree.threadID; $0.head = tree.head } }
        }
        let response: VPWorkspaceIntegrateResponse? = await host.call(.workspaceIntegrate, input)
        results = response?.results ?? []
        if response != nil { host.taskRevision &+= 1 }
        await load()
    }
}
