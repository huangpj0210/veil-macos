import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

struct PipelineInspector: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    let isGit: Bool
    @State private var profile: VPOrchestratorProfile?
    @State private var launching = false
    @State private var loading = false

    private var runs: [VPThreadSummary] {
        host.shell.threads.values.filter {
            !$0.pipelineTemplate.isEmpty && ($0.parentThreadID == thread.id || $0.id == thread.parentThreadID)
        }.sorted { $0.updatedAtMs > $1.updatedAtMs }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !thread.pipelineTemplate.isEmpty {
                    PipelineResults(thread: thread)
                    if thread.pendingRequests > 0 {
                        RequestDockView(
                            threadID: thread.id, requests: host.threadStore(for: thread.id).openRequests,
                            draftStore: host.requestDrafts,
                            respond: { id, decision in await host.respond(request: id, decision: decision) }
                        )
                    }
                    PipelineControls(thread: thread)
                } else {
                    if isGit && thread.parentThreadID.isEmpty {
                        Button("pipeline.launch") {
                            loading = true
                            Task {
                                profile = await host.orchestration(thread: thread.id)?.effective
                                loading = false
                                launching = profile != nil
                            }
                        }
                        .disabled(loading || thread.status.isActive || thread.status == .queued)
                    } else if runs.isEmpty {
                        Text("pipeline.gitRequired").foregroundStyle(.secondary)
                    }
                    ForEach(runs, id: \.id) { run in
                        Button { window.go(.thread(run.id)) } label: {
                            HStack {
                                Text(verbatim: VeilLabels.title(run)).lineLimit(2)
                                Spacer()
                                Text(verbatim: PipelineLabel.text(run.pipelineStatus))
                                Image(systemName: "chevron.right")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        PipelineResults(thread: run)
                    }
                    if runs.isEmpty && isGit && thread.parentThreadID.isEmpty {
                        Text("pipeline.empty").foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .sheet(isPresented: $launching) {
            if let profile { PipelineLauncher(thread: thread, profile: profile) }
        }
    }
}

private enum PipelineLabel {
    static func text(_ value: String) -> String {
        switch value {
        case "plan-build-review-verify": String(localized: "pipeline.value.plan-build-review-verify")
        case "cross-review": String(localized: "pipeline.value.cross-review")
        case "bug-fix": String(localized: "pipeline.value.bug-fix")
        case "plan": String(localized: "pipeline.value.plan")
        case "approvePlan": String(localized: "pipeline.value.approvePlan")
        case "code": String(localized: "pipeline.value.code")
        case "review": String(localized: "pipeline.value.review")
        case "verify": String(localized: "pipeline.value.verify")
        case "reproduce": String(localized: "pipeline.value.reproduce")
        case "regression": String(localized: "pipeline.value.regression")
        case "delivery": String(localized: "pipeline.value.delivery")
        case "running": String(localized: "pipeline.value.running")
        case "waiting": String(localized: "pipeline.value.waiting")
        case "paused": String(localized: "pipeline.value.paused")
        case "cancelled": String(localized: "pipeline.value.cancelled")
        case "completed": String(localized: "pipeline.value.completed")
        case "complete": String(localized: "pipeline.value.complete")
        case "approve": String(localized: "pipeline.value.approve")
        case "changes": String(localized: "pipeline.value.changes")
        case "pass": String(localized: "pipeline.value.pass")
        case "fail": String(localized: "pipeline.value.fail")
        case "reproduced": String(localized: "pipeline.value.reproduced")
        case "not_reproduced": String(localized: "pipeline.value.not_reproduced")
        default: String(localized: "pipeline.missing")
        }
    }
}

/// A one-run override is never saved back into the active preset.
struct PipelineLauncher: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let thread: VPThreadSummary
    let profile: VPOrchestratorProfile
    @State private var template = "plan-build-review-verify"
    @State private var task = ""
    @State private var rounds: UInt32 = 3
    @State private var overrides: [String: VPModelSelection] = [:]
    @State private var starting = false
    @State private var verify: VPProjectAction?
    @State private var useCommand = false
    @State private var parallelRole = ""
    @State private var customPipelines: [VPCustomPipelineDefinition] = []

    private var selectedCustom: VPCustomPipelineDefinition? {
        customPipelines.first { $0.id == template }
    }

    private var commandEnabled: Bool {
        guard useCommand, verify != nil else { return false }
        if let custom = selectedCustom {
            return custom.stages.contains("verify") || custom.stages.contains("regression")
        }
        return template != "cross-review"
    }

    private var peerOptions: [VPRoleProfile] {
        guard template != "bug-fix", !profile.hasMaxFanout || profile.maxFanout >= 2,
              profile.roles.contains(where: { $0.id == "review" && $0.workspace == .readOnly }) else { return [] }
        return profile.roles.filter { $0.id != "review" && $0.workspace == .readOnly }
    }

    private var keys: [String] {
        if let custom = selectedCustom {
            var seen: Set<String> = []
            var mapped: [String] = []
            for stage in custom.stages {
                let role: String? = switch stage {
                case "plan", "code", "review": stage
                case "verify", "reproduce", "regression": commandEnabled ? nil : "verify"
                default: nil
                }
                if let role, seen.insert(role).inserted { mapped.append(role) }
            }
            if seen.insert("code").inserted { mapped.append("code") }
            return mapped
        }
        switch template {
        case "cross-review": return ["code", "review"]
        case "bug-fix": return ["verify", "code"]
        default: return commandEnabled ? ["plan", "code", "review"] : ["plan", "code", "review", "verify"]
        }
    }

    private var roles: [VPRoleProfile] {
        keys.compactMap { id in
            guard var value = profile.roles.first(where: { $0.id == id }) else { return nil }
            if let selection = overrides[id], selection != value.selection {
                value.selection = selection
                value.fallbacks = []
            }
            return value
        }
    }

    private var sameModel: Bool {
        guard template == "cross-review", roles.count == 2 else { return false }
        let a = roles[0].selection, b = roles[1].selection
        return a.model == b.model && (!a.model.isEmpty || a.instanceID == b.instanceID)
    }

    var body: some View {
        VStack {
            Text("pipeline.start").font(.headline).padding(.top)
            Form {
                Section {
                    Picker("pipeline.template", selection: $template) {
                        ForEach(["plan-build-review-verify", "cross-review", "bug-fix"], id: \.self) { id in
                            Text(verbatim: PipelineLabel.text(id)).tag(id)
                        }
                        ForEach(customPipelines, id: \.id) { spec in
                            Text(verbatim: spec.name).tag(spec.id)
                        }
                    }
                    if let custom = selectedCustom {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: custom.stages.joined(separator: " → "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if !custom.description_p.isEmpty {
                                Text(verbatim: custom.description_p)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    TextField("pipeline.task", text: $task, axis: .vertical).lineLimit(3...8)
                    Stepper(value: $rounds, in: 1...8) {
                        LabeledContent("pipeline.rounds", value: rounds.formatted())
                    }
                    Text("pipeline.detail").foregroundStyle(.secondary)
                }
                if let verify, template != "cross-review" {
                    Section {
                        Toggle("pipeline.verify_command", isOn: $useCommand)
                        if useCommand {
                            Text(verbatim: HiddenControlVisuals.visualize(verify.command))
                                .font(.body.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Text("pipeline.command_warning").foregroundStyle(.orange).font(.callout)
                        }
                    }
                }
                if !peerOptions.isEmpty {
                    Picker("pipeline.parallel", selection: $parallelRole) {
                        Text("pipeline.single").tag("")
                        ForEach(peerOptions, id: \.id) { role in
                            Text(verbatim: role.name.isEmpty ? role.id : role.name).tag(role.id)
                        }
                    }
                }
                Section("pipeline.overrides") {
                    ForEach(roles, id: \.id) { role in
                        LabeledContent {
                            RoleTargetPicker(selection: Binding(get: { overrides[role.id] ?? role.selection },
                                                                set: { overrides[role.id] = $0 }),
                                             providers: ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady)))
                        } label: { Text(verbatim: PipelineLabel.text(role.id)) }
                    }
                    if roles.count != keys.count { Text("pipeline.need_roles").foregroundStyle(.orange) }
                    if sameModel { Text("pipeline.distinct").foregroundStyle(.orange) }
                }
            }.formStyle(.grouped)
            HStack {
                Button("pipeline.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(starting)
                Spacer()
                Button("pipeline.start") { start() }.keyboardShortcut(.defaultAction)
                    .disabled(starting || sameModel || roles.count != keys.count || task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding()
        }
        .frame(width: 530, height: 550)
        .interactiveDismissDisabled(starting)
        .task {
            let query = VPProjectAutomationRequest.with { $0.projectID = thread.projectID }
            async let automationCall: VPProjectAutomation? = host.call(.projectAutomation, query)
            async let customCall: VPCustomPipelineListResponse? = host.call(
                .pipelineCustomList,
                VPCustomPipelineListRequest.with { $0.projectID = thread.projectID }
            )
            let (config, customList) = await (automationCall, customCall)
            verify = config?.actions.first { $0.id == "verify" }
            customPipelines = customList?.pipelines ?? []
        }
    }

    private func start() {
        starting = true
        let request = VPPipelineStartRequest.with {
            $0.threadID = thread.id
            $0.template = template
            $0.task = task
            $0.maxRounds = rounds
            $0.roles = roles
            if commandEnabled, let verify { $0.verifyDigest = verify.digest }
            if !peerOptions.isEmpty { $0.parallelReviewRole = parallelRole }
        }
        Task {
            defer { starting = false }
            if let created: VPThreadCreateResponse = await host.call(.pipelineStart, request) {
                dismiss()
                window.go(.thread(created.threadID))
            }
        }
    }
}

struct PipelineResults: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    @State private var run: VPPipelineState?
    @State private var failed = false
    @State private var refresh = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: PipelineLabel.text(thread.pipelineTemplate)).font(.headline)
            if let run {
                ForEach(Array(run.results.enumerated()), id: \.offset) { _, result in
                    Divider()
                    stage(result.stage, round: result.round, id: result.threadID, verdict: result.verdict)
                    if result.hasExitCode { Text("pipeline.exit \(String(result.exitCode))").font(.caption.monospaced()) }
                    if !result.terminalID.isEmpty { terminalButton(result.terminalID) }
                    if !result.summary.isEmpty {
                        Text(verbatim: HiddenControlVisuals.visualize(result.summary)).textSelection(.enabled)
                    }
                    ForEach(Array(result.findings.enumerated()), id: \.offset) { _, finding in
                        Label { Text(verbatim: HiddenControlVisuals.visualize(finding)).textSelection(.enabled) }
                        icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
                    }
                }
                let ids = (run.activeThreadID.isEmpty ? [] : [run.activeThreadID]) + run.parallelThreadIds
                ForEach(ids, id: \.self) { id in
                    Divider()
                    stage(run.stage, round: run.round, id: id, verdict: "running")
                }
                if !run.activeTerminalID.isEmpty { terminalButton(run.activeTerminalID) }
            }
            if failed {
                HStack {
                    Text("pipeline.failed")
                    Button("pipeline.reload") { refresh += 1 }
                }
            } else if run == nil { ProgressView("pipeline.loading").controlSize(.small) }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding()
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .task(id: "\(thread.id)|\(thread.pipelineStage)|\(thread.pipelineStatus)|\(thread.updatedAtMs)|\(refresh)|\(host.connection == .connected)") {
            guard host.connection == .connected else { return }
            let value: VPPipelineState? = await host.call(.pipelineRead, VPPipelineReadRequest.with { $0.threadID = thread.id })
            guard !Task.isCancelled else { return }
            failed = value == nil
            if let value { run = value }
        }
    }

    private func terminalButton(_ id: String) -> some View {
        Button("pipeline.terminal") { window.presentTerminal(id, for: thread.id) }.buttonStyle(.link)
    }

    private func stage(_ key: String, round: UInt32, id: String, verdict: String) -> some View {
        HStack {
            Text("pipeline.round \(round.formatted())").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: PipelineLabel.text(key)).fontWeight(.medium)
            Text(verbatim: PipelineLabel.text(verdict))
                .foregroundStyle(["changes", "fail", "not_reproduced", ""].contains(verdict) ? Color.orange : Color.secondary)
            Spacer()
            if id != thread.id {
                if let child = host.shell.threads[id] {
                    Text(verbatim: child.roleID).font(.caption).foregroundStyle(.secondary)
                }
                Button("pipeline.open") { window.go(.thread(id)) }.buttonStyle(.link)
            }
        }
    }
}

struct PipelineControls: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    var body: some View {
        HStack {
            Text(verbatim: PipelineLabel.text(thread.pipelineStage)).fontWeight(.medium)
            Text(verbatim: PipelineLabel.text(thread.pipelineStatus)).foregroundStyle(.secondary)
            Spacer()
            if thread.pipelineStatus != "cancelled" {
                Button("pipeline.changes") { window.openTool(.changes, for: thread.id) }
                if thread.pipelineStatus != "completed" {
                    Button("pipeline.stop", role: .destructive) { Task { await host.interrupt(thread: thread.id) } }
                }
            }
        }
        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal).padding(.bottom, 8)
    }
}
