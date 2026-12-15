import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct OrchestrationMenu: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.closeTeamTask) private var closeTeamTask
    let thread: VPThreadSummary
    let config: VPOrchestratorState?
    @State private var showingConfig = false
    @State private var showingSideChat = false
    @State private var showingPipeline = false
    @State private var showingUsage = false
    @State private var switched = false

    private var children: [VPThreadSummary] {
        host.shell.threads.values.filter { $0.parentThreadID == thread.id }.sorted { $0.createdAtMs < $1.createdAtMs }
    }

    var body: some View {
        Menu {
            if thread.parentThreadID.isEmpty {
                Button("orchestration.direct") { change(.direct) }
                    .disabled(thread.status.isActive || thread.workMode == .direct)
                Button("orchestration.mode") { change(.orchestrated) }
                    .disabled(thread.status.isActive || config?.effective.hasPrimary != true)
                Button("orchestration.override") { showingConfig = true }
                    .disabled(config?.effective.hasPrimary != true)
                if host.isConnected, host.shell.providers[thread.selection.instanceID]?.capabilities.permissionModes.contains(.supervised) == true {
                    Button("sidechat.ask") { showingSideChat = true }
                }
                if host.isConnected, thread.isGit(project: host.shell.projects[thread.projectID]) {
                    Divider()
                    Button("pipeline.launch") { showingPipeline = true }
                        .disabled(thread.status.isActive || thread.status == .queued || config == nil)
                }
            } else {
                Button("orchestration.parent") {
                    if let closeTeamTask {
                        closeTeamTask()
                    } else if host.team.chat(id: thread.parentThreadID) != nil ||
                                host.shell.threads[thread.parentThreadID].map(TeamPlan.isChat) == true {
                        window.go(.chats(chatID: thread.parentThreadID))
                    } else {
                        window.go(.thread(thread.parentThreadID))
                    }
                }
                if thread.roleID.isEmpty, thread.pipelineTemplate.isEmpty, thread.workspaceMode == .scratch {
                    Button("sidechat.return") {
                        let draft = host.draft(for: thread.parentThreadID)
                        if !draft.threadRefs.contains(where: { $0.id == thread.id }) {
                            draft.threadRefs.append(.init(id: thread.id, title: VeilLabels.title(thread)))
                        }
                        if draft.text.isEmpty { draft.text = String(localized: "sidechat.followup") }
                        window.go(.thread(thread.parentThreadID))
                    }
                }
            }
            if !children.isEmpty {
                Section("orchestration.tasks") {
                    ForEach(children, id: \.id) { child in
                        Button { window.go(.thread(child.id)) } label: {
                            Text(verbatim: [TeamPlan.roleDisplay(for: child, in: host.team.model)?.text ?? "",
                                            VeilLabels.title(child), VeilLabels.status(child.status)]
                                .filter { !$0.isEmpty }
                                .joined(separator: " · "))
                        }
                    }
                    if children.contains(where: { $0.status.isActive }) {
                        Button("orchestration.stop", role: .destructive) { Task { await host.interrupt(thread: thread.id) } }
                    }
                }
            }
            Button("orchestration.usage") { showingUsage = true }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: thread.workMode == .orchestrated ? "person.3.fill" : "person.2")
                if !thread.pipelineTemplate.isEmpty {
                    Text("pipeline.title")
                } else if let role = TeamPlan.roleDisplay(for: thread, in: host.team.model)?.text {
                    Text(verbatim: role)
                    if thread.usedFallback { Text("orchestration.fallback") }
                }
                if !children.isEmpty {
                    Text(verbatim: children.count.formatted()).monospacedDigit()
                    if children.contains(where: { $0.pendingRequests > 0 }) { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                }
            }
            .font(.caption)
        }
        .menuStyle(.button).buttonStyle(HoverHighlightStyle()).menuIndicator(.hidden)
        .fixedSize().help(Text("orchestration.title"))
        .onChange(of: thread.selection) { _, _ in switched = true }
        .guide(switched ? .switching : thread.workMode == .orchestrated ? .delegation : nil)
        .sheet(isPresented: $showingConfig) { OrchestrationEditor(threadID: thread.id) }
        .sheet(isPresented: $showingSideChat) { SideChatSheet(thread: thread) }
        .sheet(isPresented: $showingPipeline) {
            PipelineLauncher(thread: thread, profile: config?.effective ?? .init())
        }
        .sheet(isPresented: $showingUsage) { DelegationReport(thread: thread) }
    }

    private func change(_ mode: VPWorkMode) {
        Task {
            let _: VPEmpty? = await host.call(.threadSetSelection, VPThreadSetSelectionRequest.with {
                $0.threadID = thread.id
                $0.workMode = mode
            })
        }
    }
}

private struct DelegationReport: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary
    @State private var result: VPDelegationList?

    var body: some View {
        VStack {
            HStack {
                Text("orchestration.usage").font(.headline)
                Spacer()
                Button("orchestration.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding()
            List {
                if let result {
                    if !result.children.isEmpty {
                        Section("orchestration.tasks") {
                            ForEach(result.children, id: \.id) { child in
                                Button {
                                    dismiss()
                                    window.go(.thread(child.id))
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            if let role = TeamPlan.roleDisplay(for: child, in: host.team.model)?.text {
                                                Text(verbatim: role).font(.headline)
                                            }
                                            Text(verbatim: child.selection.model.isEmpty ? VeilLabels.driver(child.driver) : child.selection.model)
                                            if child.usedFallback { Text("orchestration.fallback").foregroundStyle(.orange) }
                                            Spacer()
                                            Text(verbatim: VeilLabels.status(child.status))
                                            if let usage = result.childUsage[child.id] {
                                                Text(verbatim: usage.inputTokens.formatted() + " → " + usage.outputTokens.formatted())
                                                    .font(.caption.monospacedDigit())
                                            }
                                            if child.turnStartedAtMs > 0 {
                                                let end = child.turnCompletedAtMs > 0 ? child.turnCompletedAtMs : Int64(Date().timeIntervalSince1970 * 1000)
                                                Text(Duration.milliseconds(max(0, end - child.turnStartedAtMs))
                                                    .formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                                            }
                                        }
                                        Text(verbatim: VeilLabels.title(child)).lineLimit(2).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                    usage("orchestration.thread_usage", result.threadUsage)
                    if !thread.projectID.isEmpty { usage("orchestration.project_usage", result.projectUsage) }
                }
            }
        }.frame(width: 580, height: 440)
        .task {
            result = await host.call(.delegationList, VPDelegationListRequest.with { $0.threadID = thread.id })
        }
    }

    private func usage(_ label: LocalizedStringKey, _ totals: [String: VPUsage]) -> some View {
        Section(label) {
            if totals.isEmpty { Text("orchestration.no_usage").foregroundStyle(.secondary) }
            ForEach(totals.keys.sorted(), id: \.self) { key in
                if let row = totals[key] {
                    LabeledContent {
                        Text(verbatim: row.inputTokens.formatted() + " → " + row.outputTokens.formatted()).monospacedDigit()
                    } label: { Text(verbatim: TeamPlan.roleDisplay(for: key, in: host.team.model)?.text ?? key) }
                }
            }
        }
    }
}

extension TeamPlan.RoleDisplay {
    var text: String {
        switch self {
        case let .role(id): id
        case let .member(name): name
        case .formerMember: String(localized: "team.member.former")
        case .fallbackMember: String(localized: "team.panel.member")
        }
    }
}
