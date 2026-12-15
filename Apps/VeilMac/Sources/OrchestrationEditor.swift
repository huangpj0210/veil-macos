import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MA-10–17. Keep unsaved edits local. Project overlays are read by veild,
/// and a thread writes only the fields it actually overrides.
struct OrchestrationEditor: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    var threadID: String?
    @State private var source: VPOrchestratorState?
    @State private var draft = VPOrchestratorSettings()
    @State private var index = 0
    @State private var invalidImport = false
    @State private var busy = false
    @State private var testID: String?

    private var providers: [VPProviderInstance] { ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady)) }
    private var isGlobal: Bool { threadID == nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isGlobal ? "orchestration.title" : "orchestration.override").font(.headline)
                Spacer()
                if isGlobal {
                    Menu("orchestration.import") {
                        Button("orchestration.import_file") { loadFile() }
                        Button("orchestration.import_clipboard") { loadClipboard() }
                    }.fixedSize()
                }
                Menu("orchestration.export") {
                    Button("orchestration.export_file") { exportFile() }
                    Button("orchestration.export_clipboard") {
                        guard draft.presets.indices.contains(index), let text = try? draft.presets[index].jsonString() else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }.fixedSize().disabled(!draft.presets.indices.contains(index))
            }.padding()
            Divider()
            if invalidImport {
                Text("orchestration.invalid").foregroundStyle(.red).padding(.top)
            }
            Form {
                if let source {
                    if isGlobal { presetControls }
                    if draft.presets.indices.contains(index) {
                        OrchestrationProfileEditor(profile: $draft.presets[index], providers: providers, global: isGlobal,
                                                   issues: source.issues, testID: $testID)
                        if !source.prompt.isEmpty {
                            DisclosureGroup("orchestration.prompt") {
                                Text(verbatim: source.prompt).font(.callout).textSelection(.enabled)
                            }
                        }
                    } else {
                        Text("orchestration.empty").foregroundStyle(.secondary)
                    }
                }
            }.formStyle(.grouped)
            Divider()
            HStack {
                if !isGlobal {
                    Button("orchestration.reset") { Task { await save(reset: true) } }
                }
                Spacer()
                Button("orchestration.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("orchestration.save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(source == nil || (draft.presets.isEmpty && draft.defaultMode == .orchestrated))
            }.padding()
        }
        .frame(width: 680, height: 610)
        .disabled(busy)
        .task {
            guard let state = await host.orchestration(thread: threadID) else { dismiss(); return }
            source = state
            draft = state.settings
            if isGlobal {
                if draft.presets.isEmpty { recommend(.balanced) }
                index = draft.presets.firstIndex { $0.name == draft.active } ?? 0
            } else {
                draft.presets = [state.effective]
            }
        }
        .confirmationDialog("orchestration.test_warning", isPresented: Binding(
            get: { testID != nil }, set: { if !$0 { testID = nil } }
        ), titleVisibility: .visible) {
            if let id = testID {
                Button("orchestration.test_confirm") { Task { await save(test: id) } }
            }
        }
    }

    private var presetControls: some View {
        Section {
            HStack {
                Picker("orchestration.active", selection: $index) {
                    ForEach(draft.presets.indices, id: \.self) { i in
                        Text(verbatim: draft.presets[i].name).tag(i)
                    }
                }.disabled(draft.presets.isEmpty)
                Menu("orchestration.recommend") {
                    Button("orchestration.balanced") { recommend(.balanced) }
                    Button("orchestration.saving") { recommend(.saving) }
                    Button("orchestration.quality") { recommend(.quality) }
                }.fixedSize()
                Button("orchestration.remove", role: .destructive) {
                    draft.presets.remove(at: index)
                    index = max(0, index - 1)
                    if draft.presets.isEmpty { draft.defaultMode = .direct }
                }.disabled(!draft.presets.indices.contains(index))
            }
            Toggle("orchestration.default", isOn: Binding(
                get: { draft.defaultMode == .orchestrated },
                set: { draft.defaultMode = $0 ? .orchestrated : .direct }
            )).disabled(draft.presets.isEmpty)
        }
    }

    private func recommend(_ strategy: OrchestrationRecommendations.Strategy) {
        let name = switch strategy {
        case .balanced: String(localized: "orchestration.balanced")
        case .saving: String(localized: "orchestration.saving")
        case .quality: String(localized: "orchestration.quality")
        }
        let labels = ["explore": String(localized: "orchestration.explore"), "plan": String(localized: "orchestration.plan"),
                      "code": String(localized: "orchestration.code"), "review": String(localized: "orchestration.review"),
                      "verify": String(localized: "orchestration.verify"), "docs": String(localized: "orchestration.docs"),
                      "utility": String(localized: "orchestration.utility")]
        if let value = OrchestrationRecommendations.profile(strategy, name: name, providers: providers, roleNames: labels) {
            append(value)
        }
    }

    private func append(_ profile: VPOrchestratorProfile) {
        var value = profile
        var suffix = 1
        while draft.presets.contains(where: { $0.name == value.name }) {
            suffix += 1
            value.name = profile.name + " \(suffix)"
        }
        draft.presets.append(value)
        index = draft.presets.count - 1
        invalidImport = false
    }

    private func loadClipboard() {
        importProfileJSON(NSPasteboard.general.string(forType: .string))
    }

    private func loadFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url), data.count <= 262_144 else {
            return
        }
        importProfileJSON(String(data: data, encoding: .utf8))
    }

    private func exportFile() {
        guard draft.presets.indices.contains(index), let data = try? draft.presets[index].jsonUTF8Data() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let safe = draft.presets[index].name.trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = (safe.isEmpty ? "veil-orchestrator" : safe) + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func importProfileJSON(_ text: String?) {
        guard let text, text.utf8.count <= 262_144,
              let profile = try? VPOrchestratorProfile(jsonString: text), profile.hasPrimary, !profile.name.isEmpty,
              profile.roles.count <= 64, Set(profile.roles.map(\.id)).count == profile.roles.count else {
            invalidImport = true
            return
        }
        append(profile)
    }

    private func save(reset: Bool = false, test: String? = nil) async {
        guard let source, !busy else { return }
        busy = true
        defer { busy = false }
        var update = VPOrchestratorPutRequest()
        if let threadID {
            update.threadID = threadID
            if !reset, let profile = draft.presets.first {
                update.profile = OrchestrationOverrides.changes(from: source, to: profile)
            }
        } else {
            draft.active = draft.presets.indices.contains(index) ? draft.presets[index].name : ""
            update.settings = draft
        }
        guard await host.call(.orchestratorPut, update, as: VPEmpty.self) != nil else { return }
        host.orchestrationRevision &+= 1
        if let test {
            let _: VPThreadCreateResponse? = await host.call(.roleTest, VPRoleTestRequest.with {
                $0.scope.threadID = threadID ?? ""
                $0.roleID = test
            })
        }
        dismiss()
    }
}

private struct OrchestrationProfileEditor: View {
    @Binding var profile: VPOrchestratorProfile
    let providers: [VPProviderInstance]
    let global: Bool
    let issues: [String: String]
    @Binding var testID: String?

    var body: some View {
        Section("orchestration.primary") {
            if global { TextField("orchestration.name", text: $profile.name) }
            RoleTargetPicker(selection: $profile.primary, providers: providers.filter { [.http, .stdio].contains($0.capabilities.mcp) })
            TextField("orchestration.instructions", text: $profile.instructions, axis: .vertical).lineLimit(2...6)
        }
        Section("orchestration.limits") {
            Stepper(value: $profile.maxDepth, in: 1...8) {
                LabeledContent("orchestration.depth", value: profile.maxDepth.formatted())
            }
            Stepper(value: $profile.maxFanout, in: 1...32) {
                LabeledContent("orchestration.fanout", value: profile.maxFanout.formatted())
            }
            TextField("orchestration.seconds", value: $profile.maxSeconds, format: .number)
            TextField("orchestration.tokens", value: $profile.maxTokens, format: .number)
        }
        Section("orchestration.roles") {
            ForEach($profile.roles, id: \.id) { $role in
                DisclosureGroup {
                    RoleEditor(role: $role, providers: providers)
                    HStack {
                        if role.workspace != .toolFree {
                            Button("orchestration.test") { testID = role.id }
                        }
                        Spacer()
                        if global {
                            Button("orchestration.remove", role: .destructive) {
                                profile.roles.removeAll { $0.id == role.id }
                            }
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: role.name.isEmpty ? role.id : role.name)
                            Text(verbatim: role.id).foregroundStyle(.secondary).font(.caption.monospaced())
                            Spacer()
                            if let issue = issues[role.id] {
                                let fallbackLabel = resolvedFallbackLabel(for: role)
                                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                    .help(issueTooltip(issue: issue, fallbackLabel: fallbackLabel))
                                if let fallbackLabel {
                                    Text("orchestration.fallback_to \(fallbackLabel)")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                }
                            }
                            Text(verbatim: roleTargetLabel(role.selection)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let summary = roleSummary(for: role) {
                            Text(verbatim: summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            Button("orchestration.add_role") {
                var i = 1
                while profile.roles.contains(where: { $0.id == "role\(i)" }) { i += 1 }
                let target = profile.primary
                profile.roles.append(.with {
                    $0.id = "role\(i)"
                    $0.name = String(localized: "orchestration.new_role")
                    $0.workspace = .worktree
                    $0.ceiling = .supervised
                    $0.maxConcurrent = 1
                    $0.selection = target
                })
            }.disabled(!profile.hasPrimary || profile.roles.count >= 64)
        }
    }

    private func roleTargetLabel(_ selection: VPModelSelection) -> String {
        let provider = providers.first { $0.id == selection.instanceID }
        let agentName = provider.map(VeilLabels.instance) ?? selection.instanceID
        let modelName: String
        if selection.model.isEmpty {
            modelName = provider.flatMap { ModelCatalog.model(of: selection, in: $0).map(VeilLabels.model) }
                ?? String(localized: "orchestration.agent_default")
        } else {
            modelName = provider.flatMap { ModelCatalog.model(of: selection, in: $0).map(VeilLabels.model) } ?? selection.model
        }
        return agentName.isEmpty ? modelName : "\(agentName) · \(modelName)"
    }

    private func resolvedFallbackLabel(for role: VPRoleProfile) -> String? {
        guard let fallback = OrchestrationRecommendations.resolvedFallback(for: role, providers: providers) else { return nil }
        return roleTargetLabel(fallback)
    }

    private func issueTooltip(issue: String, fallbackLabel: String?) -> String {
        let base = issue == "fallback"
            ? String(localized: "orchestration.fallback")
            : VeilLabels.error(VPVeilError(code: issue))
        if let fallbackLabel {
            return "\(base) · \(String(localized: "orchestration.fallback_to \(fallbackLabel)"))"
        }
        return "\(base) · \(String(localized: "orchestration.no_fallback"))"
    }

    private func roleSummary(for role: VPRoleProfile) -> String? {
        switch role.id {
        case "explore": return String(localized: "orchestration.role_desc.explore")
        case "plan": return String(localized: "orchestration.role_desc.plan")
        case "code": return String(localized: "orchestration.role_desc.code")
        case "review": return String(localized: "orchestration.role_desc.review")
        case "verify": return String(localized: "orchestration.role_desc.verify")
        case "docs": return String(localized: "orchestration.role_desc.docs")
        case "utility": return String(localized: "orchestration.role_desc.utility")
        default:
            let trimmed = role.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}

private struct RoleEditor: View {
    @Binding var role: VPRoleProfile
    let providers: [VPProviderInstance]
    var body: some View {
        TextField("orchestration.name", text: $role.name)
        RoleTargetPicker(selection: $role.selection, providers: providers)
        Picker("orchestration.workspace", selection: $role.workspace) {
            Text("orchestration.read").tag(VPRoleWorkspace.readOnly)
            Text("orchestration.shared").tag(VPRoleWorkspace.shared)
            Text("orchestration.worktree").tag(VPRoleWorkspace.worktree)
            Text("orchestration.tool_free").tag(VPRoleWorkspace.toolFree)
        }
        if role.workspace == .readOnly {
            if providers.first(where: { $0.id == role.selection.instanceID })?.capabilities.supervisedReadOnly != true {
                Text("orchestration.read_unavailable").foregroundStyle(.orange)
            }
        } else if role.workspace == .toolFree {
            if role.id == "utility", providers.first(where: { $0.id == role.selection.instanceID })?.capabilities.toolFreeGeneration == true {
                Text("summary.cost").foregroundStyle(.secondary)
            } else {
                Text("summary.no_support").foregroundStyle(.secondary)
            }
        } else {
            Picker("orchestration.ceiling", selection: $role.ceiling) {
                ForEach([VPRuntimeMode.supervised, .autoAcceptEdits, .auto, .fullAccess], id: \.self) { mode in
                    Text(verbatim: VeilLabels.mode(mode)).tag(mode)
                }
            }
        }
        Stepper(value: $role.maxConcurrent, in: 1...16) {
            LabeledContent("orchestration.concurrent", value: role.maxConcurrent.formatted())
        }
        TextField("orchestration.instructions", text: $role.instructions, axis: .vertical).lineLimit(2...6)
        ForEach(role.fallbacks.indices, id: \.self) { i in
            HStack {
                Text(verbatim: "\(i + 1)").monospacedDigit()
                RoleTargetPicker(selection: $role.fallbacks[i], providers: providers)
                Button { role.fallbacks.remove(at: i) } label: { Image(systemName: "minus.circle") }
                    .help(Text("orchestration.remove"))
            }
        }
        Button("orchestration.add_fallback") { role.fallbacks.append(role.selection) }
            .disabled(role.fallbacks.count >= 16)
        Text("orchestration.fallback_explain").font(.caption).foregroundStyle(.secondary)
    }
}

struct RoleTargetPicker: View {
    @Binding var selection: VPModelSelection
    let providers: [VPProviderInstance]
    var provider: VPProviderInstance? { providers.first { $0.id == selection.instanceID } }

    var body: some View {
        VStack {
            Picker("orchestration.agent", selection: Binding(get: { selection.instanceID }, set: { id in
                if let next = providers.first(where: { $0.id == id }) { selection = AgentsDirectory.defaultSelection(for: next) }
            })) {
                if provider == nil { Text(verbatim: selection.instanceID).tag(selection.instanceID) }
                ForEach(providers, id: \.id) { p in Text(verbatim: VeilLabels.instance(p)).tag(p.id) }
            }
            if let provider {
                Picker("orchestration.model", selection: Binding(get: { selection.model }, set: { id in
                    let model = provider.models.first { $0.id == id }
                    selection = ModelCatalog.choose(model, of: provider, from: selection)
                })) {
                    Text("orchestration.agent_default").tag("")
                    ForEach(provider.models.filter { !$0.hidden }, id: \.id) { model in
                        Text(verbatim: VeilLabels.model(model)).tag(model.id)
                    }
                }
                if let model = ModelCatalog.model(of: selection, in: provider), !model.efforts.isEmpty {
                    Picker("orchestration.effort", selection: Binding(get: { selection.options[VPSelectionOption.effort] ?? "" },
                        set: { selection.options[VPSelectionOption.effort] = $0.isEmpty ? nil : $0 })) {
                        Text("orchestration.agent_default").tag("")
                        ForEach(model.efforts, id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                }
            }
        }
    }
}
