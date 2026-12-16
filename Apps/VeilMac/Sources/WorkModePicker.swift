import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Shared by the launch composer and top-level threads. Inspecting roles never changes the selection.
struct WorkModePicker<Actions: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false
    @State private var editor: Editor?

    private struct Editor: Identifiable {
        let id = UUID()
        let threadID: String?
    }

    let mode: VPWorkMode
    let selection: VPModelSelection
    let config: VPOrchestratorState?
    var threadID: String? = nil
    var busy = false
    var changing = false
    var taskCount = 0
    var needsAttention = false
    let select: (VPWorkMode) -> Void
    @ViewBuilder var actions: (_ dismiss: @escaping () -> Void) -> Actions

    private var orchestrated: Bool { mode == .orchestrated }
    private var needsSetup: Bool { config?.effective.hasPrimary == false }
    private var overrideID: String? { config?.effective.hasPrimary == true ? threadID : nil }
    private var tint: Color { orchestrated ? VeilTheme.link : VeilTheme.composerSecondaryText }

    var body: some View {
        Button { presented.toggle() } label: {
            HStack(spacing: 5) {
                if changing {
                    ProgressView().controlSize(.mini).frame(width: 16)
                } else {
                    Image(systemName: orchestrated ? "person.3.fill" : "person")
                        .font(.system(size: 11, weight: .medium))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .frame(width: 16)
                }
                Text(orchestrated ? "orchestration.mode" : "orchestration.direct")
                if taskCount > 0 {
                    Text(verbatim: taskCount.formatted()).monospacedDigit()
                    if needsAttention {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(VeilTheme.warning)
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(presented ? 180 : 0))
            }
            .font(.system(size: 12.5, weight: orchestrated ? .medium : .regular))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(orchestrated ? VeilTheme.link.opacity(0.1) : presented ? VeilTheme.rowSelected : .clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: presented)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: orchestrated)
        }
        .buttonStyle(HoverHighlightStyle())
        .fixedSize()
        .disabled(changing)
        .help(Text("orchestration.work_mode"))
        .accessibilityIdentifier("work-mode.picker")
        .popover(isPresented: $presented, arrowEdge: threadID == nil ? .bottom : .top) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("orchestration.work_mode")
                        .font(.system(size: 13, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if !needsSetup {
                        Button(action: configure) {
                            Label(overrideID == nil ? "orchestration.configure" : "orchestration.override",
                                  systemImage: "slider.horizontal.3")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.link)
                                .padding(.horizontal, 6)
                                .frame(height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverHighlightStyle())
                        .accessibilityIdentifier("work-mode.configure")
                    }
                }
                .frame(height: 26)
                .padding(.leading, 10)
                .padding(.trailing, 4)

                WorkModeChoices(mode: mode, selection: selection, config: config, busy: busy,
                                configure: configure) { target in
                    presented = false
                    // Reapplying an edited preset can change the primary without changing modes.
                    if target != mode || (orchestrated && config?.effective.primary != selection) { select(target) }
                }
                if busy {
                    Label("orchestration.work_mode.busy", systemImage: "clock")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .padding(.horizontal, 10).padding(.vertical, 4)
                }
                if threadID != nil {
                    Divider().padding(.vertical, 3)
                    actions { presented = false }
                }
            }
            .lineLimit(nil) // The thread toolbar limits its labels to one line.
            .padding(10)
            .frame(width: 360)
            .foregroundStyle(VeilTheme.primaryText)
            .background(VeilTheme.surfaceRaised)
            .onExitCommand { presented = false }
        }
        .sheet(item: $editor) { OrchestrationEditor(threadID: $0.threadID) }
    }

    private func configure() {
        presented = false
        editor = Editor(threadID: overrideID)
    }
}

/// Keep focus inside the popover's view hierarchy, separate from the prompt editor.
private struct WorkModeChoices: View {
    @Environment(HostStore.self) private var host
    @FocusState private var focused: Bool
    @State private var highlighted: VPWorkMode?
    let mode: VPWorkMode
    let selection: VPModelSelection
    let config: VPOrchestratorState?
    let busy: Bool
    let configure: () -> Void
    let select: (VPWorkMode) -> Void

    private var orchestrated: Bool { mode == .orchestrated }
    private var profile: VPOrchestratorProfile? {
        guard let profile = config?.effective, profile.hasPrimary else { return nil }
        return profile
    }
    private var needsSetup: Bool { config?.effective.hasPrimary == false }
    private var primaryReady: Bool {
        guard let profile else { return false }
        return host.shell.providers[profile.primary.instanceID]?.isReady == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            choice(.direct).background(selectionFill(!orchestrated))
            VStack(alignment: .leading, spacing: 0) {
                choice(.orchestrated)
                if profile != nil, let config {
                    RolePreview(config: config)
                        .padding(.leading, 34).padding(.trailing, 4).padding(.bottom, 5)
                }
            }
            .background(selectionFill(orchestrated))
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.upArrow) {
            if !busy { highlighted = .direct }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if canChoose(.orchestrated) { highlighted = .orchestrated }
            return .handled
        }
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard focused else { return .ignored }
            activate(highlighted ?? (orchestrated ? .orchestrated : .direct))
            return .handled
        }
    }

    private func canChoose(_ target: VPWorkMode) -> Bool {
        if target == .orchestrated && needsSetup { return true }
        return !busy && (target == .direct || primaryReady)
    }

    private func activate(_ target: VPWorkMode) {
        guard canChoose(target) else { return }
        if target == .orchestrated && needsSetup {
            configure()
        } else {
            select(target)
        }
    }

    private func selectionFill(_ selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(selected ? VeilTheme.link.opacity(0.1) : .clear)
    }

    private func choice(_ target: VPWorkMode) -> some View {
        let direct = target == .direct
        let selected = direct ? !orchestrated : orchestrated
        let locked = !canChoose(target)
        return Button { activate(target) } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: direct ? "person" : "person.3.fill")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 22, height: 18)
                    .foregroundStyle(selected ? VeilTheme.link : VeilTheme.composerSecondaryText)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(direct ? "orchestration.direct" : "orchestration.mode")
                            .font(.system(size: 13, weight: .semibold))
                            .fixedSize()
                        if direct {
                            WorkModeModelLabel(selection: selection)
                        } else if let profile, !profile.name.isEmpty {
                            Text(verbatim: profile.name)
                                .foregroundStyle(VeilTheme.composerSecondaryText)
                                .lineLimit(1)
                                .help(Text(verbatim: profile.name))
                        }
                        Spacer(minLength: 0)
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(VeilTheme.link)
                        } else if locked {
                            Image(systemName: "lock").foregroundStyle(VeilTheme.composerSecondaryText)
                        }
                    }
                    .frame(minHeight: 18)
                    Text(direct ? "orchestration.work_mode.direct" : "orchestration.work_mode.orchestrated")
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if !direct { primaryPreview.padding(.top, 4) }
                }
            }
            .font(.system(size: 12))
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, !direct && profile != nil ? 5 : 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 9, disabledOpacity: 1))
        .disabled(locked)
        .overlay {
            if focused && highlighted == target {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(VeilTheme.link, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(direct ? "work-mode.direct" : "work-mode.orchestrated")
    }

    @ViewBuilder
    private var primaryPreview: some View {
        if needsSetup {
            Label("orchestration.work_mode.setup", systemImage: "plus.circle")
                .foregroundStyle(VeilTheme.link)
        } else if let profile, primaryReady {
            HStack(spacing: 8) {
                Text("orchestration.primary").foregroundStyle(VeilTheme.composerSecondaryText)
                WorkModeModelLabel(selection: profile.primary)
            }
        } else {
            Label {
                Text(profile == nil ? "orchestration.work_mode.unavailable" : "orchestration.work_mode.primary_unavailable")
            } icon: {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(VeilTheme.warning)
            }
        }
    }
}

private struct WorkModeModelLabel: View {
    @Environment(HostStore.self) private var host
    let selection: VPModelSelection

    var body: some View {
        let provider = host.shell.providers[selection.instanceID]
        let model = VeilLabels.selectionModel(selection, in: provider)
        let agent = provider.map(VeilLabels.instance) ?? ""
        let title = model.isEmpty ? agent : model
        if !title.isEmpty {
            HStack(spacing: 4) {
                if let provider { AgentLogo(provider.driver, size: 12).accessibilityHidden(true) }
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            }
            .help(Text(verbatim: [agent, model].filter { !$0.isEmpty }.joined(separator: " · ")))
        }
    }
}

/// Keep the compact summary visible and let the user inspect large or custom role sets in place.
private struct RolePreview: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    let config: VPOrchestratorState

    var body: some View {
        let roles = OrchestrationRecommendations.selectable(config)
        let names = roles.map { $0.name.isEmpty ? $0.id : $0.name }
        VStack(alignment: .leading, spacing: 2) {
            if roles.isEmpty {
                Text("orchestration.work_mode.no_roles")
                    .foregroundStyle(VeilTheme.composerSecondaryText)
                    .padding(.horizontal, 7).padding(.vertical, 5)
            } else {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("orchestration.work_mode.roles")
                            .foregroundStyle(VeilTheme.composerSecondaryText)
                            .fixedSize()
                        if expanded {
                            Text(verbatim: roles.count.formatted()).monospacedDigit()
                        } else {
                            Text(verbatim: names.formatted(.list(type: .and, width: .narrow)))
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(VeilTheme.composerSecondaryText)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .padding(.horizontal, 7).padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityIdentifier("work-mode.roles")
                if expanded {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(roles, id: \.id) { role in
                                HStack {
                                    let name = role.name.isEmpty ? role.id : role.name
                                    Text(verbatim: name).lineLimit(1).help(Text(verbatim: name))
                                    Spacer(minLength: 4)
                                    if config.issues[role.id] == "fallback" {
                                        Text("orchestration.fallback")
                                    } else {
                                        WorkModeModelLabel(selection: role.selection)
                                    }
                                }
                                .frame(height: 24)
                                .padding(.horizontal, 7)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(roles.count, 6)) * 24)
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .font(.system(size: 12))
    }
}
