import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Creating or changing a member (MA-50). Nothing reaches the host until the
/// member is saved; the form holds plain values so every change shows at once.
struct MemberEditor: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let target: MemberEditorTarget
    let existing: [VPTeamMember]
    let saved: (VPTeamMember) -> Void

    @State private var name: String
    @State private var duty: String
    @State private var handbook: String
    @State private var glyph: String
    @State private var color: String
    @State private var selection: VPModelSelection
    @State private var fallbacks: [VPModelSelection]
    @State private var ceiling: VPRuntimeMode
    @State private var canDelegate: Bool
    @State private var attempt = FormAttempt<VPTeamMember>()
    @State private var uncertainName: String?
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var errorText: String?
    @State private var nameTouched = false

    init(target: MemberEditorTarget, members: [VPTeamMember], template: TeamPresets.Member? = nil,
         initialSelection: VPModelSelection = VPModelSelection(), saved: @escaping (VPTeamMember) -> Void = { _ in }) {
        self.saved = saved
        self.target = target
        existing = members
        switch target {
        case .create:
            let look = MemberLook.fresh(among: members)
            name = template.map { String(localized: $0.name) } ?? ""
            duty = template.map { String(localized: $0.duty) } ?? ""
            handbook = template.map { String(localized: $0.handbook) } ?? ""
            glyph = template?.glyph ?? look.glyph
            color = template?.color ?? look.color
            selection = initialSelection
            fallbacks = []
            ceiling = TeamPlan.presetCeiling
            canDelegate = true
        case let .duplicate(member):
            let look = MemberLook.fresh(among: members)
            name = Self.duplicatedName(from: member.name, existing: members)
            duty = member.duty
            handbook = member.handbook
            glyph = look.glyph
            color = look.color
            selection = member.selection
            fallbacks = member.fallbacks
            ceiling = TeamPlan.memberModes.contains(member.ceiling) ? member.ceiling : .autoAcceptEdits
            canDelegate = member.canDelegate
        case let .edit(member):
            name = member.name
            duty = member.duty
            handbook = member.handbook
            glyph = member.avatar
            color = member.color
            selection = member.selection
            fallbacks = member.fallbacks
            ceiling = TeamPlan.memberModes.contains(member.ceiling) ? member.ceiling : .autoAcceptEdits
            canDelegate = member.canDelegate
        }
    }

    private static func duplicatedName(from original: String, existing: [VPTeamMember]) -> String {
        let suffix = String(localized: "team.member.copy_suffix")
        let base = VPTeamMember.cleanName(original)
        var candidate = String("\(base) \(suffix)".prefix(VPTeamMember.maxNameLength))
        var n = 2
        while TeamPlan.memberNameTaken(candidate, editing: "", members: existing, submitting: false), n < 99 {
            candidate = String("\(base) \(suffix) \(n)".prefix(VPTeamMember.maxNameLength))
            n += 1
        }
        return candidate
    }

    private var isNew: Bool {
        if case .edit = target { return false }
        return true
    }
    private var trimmedName: String { VPTeamMember.cleanName(name) }
    private var trimmedDuty: String { duty.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var providers: [VPProviderInstance] { ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady)) }
    private var provider: VPProviderInstance? { providers.first { $0.id == selection.instanceID } }
    /// The highest mode the member's agent offers at or under the ceiling.
    private var effectiveCeiling: VPRuntimeMode? {
        provider.flatMap { TeamPlan.effectiveCeiling(ceiling, for: $0) }
    }
    private func incompatible(_ pick: VPModelSelection) -> Bool {
        guard let agent = host.shell.providers[pick.instanceID], agent.isReady else { return false }
        return TeamPlan.effectiveCeiling(ceiling, for: agent) == nil
    }
    /// Without host tools a member cannot hand out tasks, ask or take notes.
    private var supportsTools: Bool { provider.map { [.http, .stdio].contains($0.capabilities.mcp) } ?? false }
    private var nameProblem: TeamPlan.MemberNameProblem? {
        TeamPlan.validateMemberName(name, editing: id, members: existing, submitting: saving || uncertainName == trimmedName)
    }
    private var nameInvalid: Bool { nameProblem != nil }
    private var nameProblemKey: LocalizedStringKey? {
        switch nameProblem {
        case .empty: nameTouched ? "team.editor.name_empty" : nil
        case .tooLong: "team.editor.name_too_long"
        case .containsAt: "team.editor.name_contains_at"
        case .taken: "team.editor.name_taken"
        case nil: nil
        }
    }
    private var dutyInvalid: Bool { trimmedDuty.count > VPTeamMember.maxDutyLength }
    private var handbookInvalid: Bool { handbook.utf8.count > VPTeamMember.maxHandbookBytes }
    /// Editing a face on an existing member does not change the assignment.
    /// Its agent may be temporarily offline. The host still validates the record.
    private var appearanceOnly: Bool {
        guard case let .edit(member) = target else { return false }
        return (glyph != member.avatar || color != member.color) && name == member.name
            && duty == member.duty && handbook == member.handbook && selection == member.selection
            && fallbacks == member.fallbacks && ceiling == member.ceiling && canDelegate == member.canDelegate
    }

    private var canSave: Bool {
        guard host.connection == .connected, host.team.hasSnapshot else { return false }
        if appearanceOnly { return true }
        return provider != nil && (effectiveCeiling != nil || !fallbacks.isEmpty) && !fallbacks.contains(where: incompatible)
            && !nameInvalid && !dutyInvalid && !handbookInvalid
    }

    private var id: String {
        if case let .edit(member) = target { return member.id }
        return ""
    }

    private var selectionBinding: Binding<VPModelSelection> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(isNew ? "team.editor.new_title" : "team.editor.edit_title").font(.title3.weight(.semibold))
                Text("team.editor.subtitle").font(.callout).foregroundStyle(.secondary)
                MemberAvatarPicker(glyph: $glyph, color: $color)
                    .disabled(saving)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 10)
            Divider()
            Form {
                if case .create = target {
                    Section("team.editor.templates") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(TeamPresets.templates) { preset in
                                    Button {
                                        applyTemplate(preset)
                                    } label: {
                                        HStack(spacing: 6) {
                                            MemberAvatarView(MessageAuthor(name: "", glyph: preset.glyph, color: preset.color), size: 20)
                                            Text(verbatim: String(localized: preset.name))
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(VeilTheme.primaryText)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(VeilTheme.surface, in: Capsule())
                                        .overlay(Capsule().strokeBorder(VeilTheme.border))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                Section("team.editor.identity") {
                    TextField("team.editor.name", text: $name)
                        .accessibilityIdentifier("team.editor.name")
                        .onChange(of: name) { nameTouched = true }
                    if let key = nameProblemKey {
                        problem(key, when: true)
                    }
                    TextField("team.editor.duty", text: $duty, axis: .vertical)
                        .lineLimit(1...3)
                        .accessibilityIdentifier("team.editor.duty")
                    problem("team.editor.duty_problem", when: dutyInvalid)
                }
                Section("team.editor.runs_on") {
                    RoleTargetPicker(selection: selectionBinding, providers: providers)
                    if provider == nil {
                        Text("team.editor.no_agent").font(.callout).foregroundStyle(VeilTheme.warning)
                    }
                    fallbacksSection
                    Picker("team.editor.ceiling", selection: $ceiling) {
                        ForEach(TeamPlan.memberModes, id: \.self) { mode in
                            Text(verbatim: VeilLabels.mode(mode)).tag(mode)
                        }
                    }
                    if let effectiveCeiling, effectiveCeiling != ceiling {
                        Text("team.editor.ceiling_lowered \(VeilLabels.mode(effectiveCeiling))")
                            .font(.callout)
                            .foregroundStyle(VeilTheme.warning)
                    } else if provider != nil, effectiveCeiling == nil {
                        Text("team.editor.ceiling_unsupported").font(.callout).foregroundStyle(VeilTheme.warning)
                    }
                    Toggle("team.editor.can_delegate", isOn: $canDelegate)
                        .disabled(!supportsTools)
                        .accessibilityIdentifier("team.editor.can_delegate")
                    if !supportsTools {
                        Text("team.editor.no_tools").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    }
                }
                Section {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $handbook)
                            .font(.system(size: 13))
                            .frame(minHeight: 170)
                            .accessibilityIdentifier("team.editor.handbook")
                        if handbook.isEmpty {
                            Text("team.editor.handbook_placeholder")
                                .font(.system(size: 13))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    problem("team.editor.handbook_problem", when: handbookInvalid)
                    if !isNew {
                        Text("team.editor.session_reset").font(.callout).foregroundStyle(VeilTheme.secondaryText)
                    }
                } header: {
                    Text("team.editor.handbook")
                }
            }
            .formStyle(.grouped)
            .disabled(saving)
            if !host.isConnected {
                Label("conversation.offline", systemImage: "bolt.horizontal.circle")
            } else if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if !isNew {
                    Button("team.action.delete_member", role: .destructive) { confirmingDelete = true }
                        .disabled(saving)
                }
                Spacer()
                if saving { ProgressView().controlSize(.small) }
                Button("orchestration.cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                Button(isNew ? "team.editor.create" : "orchestration.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || !canSave)
                    .accessibilityIdentifier("team.editor.save")
            }
            .padding(18)
        }
        .interactiveDismissDisabled(saving)
        .frame(width: 640, height: min(720, (NSScreen.main?.visibleFrame.height ?? 800) - 100))
        .onChange(of: providers.map(\.id), initial: true) {
            if selection.instanceID.isEmpty, let first = TeamPlan.teamAgents(providers).first ?? providers.first {
                selection = AgentsDirectory.defaultSelection(for: first)
            }
        }
        .confirmationDialog("team.member.delete.title", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("team.member.delete.confirm", role: .destructive) {
                Task {
                    if await host.delete(memberID: id) { dismiss() }
                }
            }
        } message: {
            Text("team.member.delete.message")
        }
    }

    // MARK: Parts of the form

    private func problem(_ key: LocalizedStringKey, when shown: Bool) -> some View {
        Group {
            if shown {
                Text(key).font(.callout).foregroundStyle(VeilTheme.danger)
            }
        }
    }

    private func applyTemplate(_ preset: TeamPresets.Member) {
        let baseName = String(localized: preset.name)
        var candidate = baseName
        var n = 2
        while TeamPlan.memberNameTaken(candidate, editing: id, members: existing, submitting: false), n < 99 {
            candidate = String("\(baseName) \(n)".prefix(VPTeamMember.maxNameLength))
            n += 1
        }
        name = candidate
        duty = String(localized: preset.duty)
        handbook = String(localized: preset.handbook)
        glyph = preset.glyph
        color = preset.color
        nameTouched = true
    }

    private var fallbacksSection: some View {
        Group {
            ForEach(Array(fallbacks.enumerated()), id: \.offset) { index, pick in
                let agent = host.shell.providers[pick.instanceID]
                let eff = agent.flatMap { TeamPlan.effectiveCeiling(ceiling, for: $0) }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top) {
                        // The picker can read its binding while the row is being removed.
                        RoleTargetPicker(selection: Binding(get: { fallbacks.indices.contains(index) ? fallbacks[index] : pick },
                                                            set: { if fallbacks.indices.contains(index) { fallbacks[index] = $0 } }),
                                         providers: fallbackProviders(for: index, current: pick))
                        Button { fallbacks.remove(at: index) } label: {
                            Image(systemName: "minus.circle").foregroundStyle(VeilTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .help(Text("team.editor.remove_fallback"))
                    }
                    if let eff {
                        Text("team.editor.fallback_ceiling \(VeilLabels.mode(eff))")
                            .font(.caption)
                            .foregroundStyle(eff != ceiling ? VeilTheme.warning : VeilTheme.secondaryText)
                    } else if incompatible(pick) {
                        problem("team.editor.ceiling_unsupported", when: true)
                    }
                }
            }
            if fallbacks.count < VPTeamMember.maxFallbacks, let spare = spareProvider {
                Button("team.editor.add_fallback") {
                    fallbacks.append(AgentsDirectory.defaultSelection(for: spare))
                }
            }
            Text("team.editor.fallback_explain").font(.callout).foregroundStyle(VeilTheme.secondaryText)
        }
    }

    /// The agents a fallback can be: another agent than the ones already chosen.
    private func fallbackProviders(for index: Int, current: VPModelSelection) -> [VPProviderInstance] {
        let taken = Set(([selection] + fallbacks.enumerated().filter { $0.offset != index }.map(\.element)).compactMap { pick in
            providers.first { $0.id == pick.instanceID }?.driver
        })
        return providers.filter { $0.id == current.instanceID || !taken.contains($0.driver) }
    }

    private var spareProvider: VPProviderInstance? {
        let taken = Set(([selection] + fallbacks).compactMap { pick in providers.first { $0.id == pick.instanceID }?.driver })
        return providers.first { !taken.contains($0.driver) && TeamPlan.effectiveCeiling(ceiling, for: $0) != nil }
    }

    // MARK: Actions

    private func save() {
        guard !saving, canSave else { return }
        var member = VPTeamMember()
        if case let .edit(original) = target { member = original }
        member.avatar = glyph
        member.color = color
        if !appearanceOnly {
            member.name = trimmedName
            member.duty = trimmedDuty
            member.handbook = handbook
            member.selection = selection
            member.fallbacks = fallbacks
            member.ceiling = ceiling
            member.canDelegate = canDelegate && supportsTools
        }
        let commandID = attempt.command(for: member)
        saving = true
        errorText = nil
        Task {
            do {
                saved(try await host.save(member: member, commandID: commandID))
                dismiss()
            } catch let error as VPRemoteError {
                uncertainName = error.error.code == VPErrorCode.connectionClosed ? member.name : nil
                saving = false
                errorText = ErrorText.describe(error.error)
            } catch {
                uncertainName = member.name
                saving = false
                errorText = ErrorText.describe(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
