import SwiftUI
import TipKit
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum GuideTopic: String, Sendable {
    case worktree, approval, switching, delegation, pipeline, browser, mobile

    static func inspector(_ tab: InspectorTabContent?) -> Self? {
        switch tab {
        case .browser, .browserOpening: .browser
        case .tool(.devices): .mobile
        case .tool(.pipelines): .pipeline
        default: nil
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .approval: "guide.approval"
        case .worktree: "guide.worktree"
        case .switching: "guide.switching"
        case .delegation: "guide.delegation"
        case .pipeline: "guide.pipeline"
        case .browser: "guide.browser"
        case .mobile: "guide.mobile"
        }
    }

    var message: LocalizedStringKey {
        switch self {
        case .approval: "guide.approval.text"
        case .worktree: "guide.worktree.text"
        case .switching: "guide.switching.text"
        case .delegation: "guide.delegation.text"
        case .pipeline: "guide.pipeline.text"
        case .browser: "guide.browser.text"
        case .mobile: "guide.mobile.text"
        }
    }
}

private struct ContextTip: Tip {
    let topic: GuideTopic
    let revision: Int
    var id: String { "com.veildawn.veil.\(topic.rawValue).\(revision)" }
    var title: Text { Text(topic.title) }
    var message: Text? { Text(topic.message) }
    var options: [any TipOption] { MaxDisplayCount(1) }
}

/// Keep the request dock directly clickable. A transient popover can consume
/// the click intended for the underlying decision button.
struct ApprovalGuide: View {
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0

    var body: some View {
        if !hidden { TipView(ContextTip(topic: .approval, revision: revision)) }
    }
}

private struct GuideModifier: ViewModifier {
    let topic: GuideTopic?
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0
    func body(content: Content) -> some View {
        content.background {
            if let topic, !hidden {
                let tip = ContextTip(topic: topic, revision: revision)
                if #available(macOS 26, *) {
                    Color.clear.popoverTip(tip, isPresented: nil)
                } else {
                    Color.clear.popoverTip(tip, arrowEdge: .top)
                }
            }
        }
    }
}

extension View {
    func guide(_ topic: GuideTopic?) -> some View { modifier(GuideModifier(topic: topic)) }
}

struct GuideSettings: View {
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0
    @AppStorage("guide.checklist") private var checklist = true
    @AppStorage(MemberGuideProgress.acceptedKey) private var acceptedTask = ""
    var body: some View {
        SettingsCard(title: "guide.title", subtitle: "guide.explain", scope: .device) {
            HStack {
                Toggle("guide.tips", isOn: Binding(get: { !hidden }, set: { hidden = !$0 }))
                Toggle("guide.steps", isOn: Binding(
                    get: { checklist && acceptedTask.isEmpty },
                    set: { checklist = $0; if $0 { acceptedTask = "" } }
                ))
                Spacer()
                Button("guide.reset") {
                    revision += 1
                    hidden = false
                    checklist = true
                    acceptedTask = ""
                }
            }
        }
    }
}

enum MemberGuideProgress {
    // Terminal tasks leave the shell. Remember a successful review on this Mac.
    static let acceptedKey = "guide.acceptedMemberTask"
}

/// The thread sidebar links to the same guide and draft instead of keeping its own progress.
struct GettingStarted: View {
    @Environment(WindowModel.self) private var window
    @AppStorage("guide.checklist") private var show = true
    @AppStorage(MemberGuideProgress.acceptedKey) private var acceptedTask = ""

    var body: some View {
        if show && acceptedTask.isEmpty {
            HStack(spacing: 4) {
                Button { window.go(.home) } label: {
                    Label("guide.steps", systemImage: "checklist")
                        .font(.system(size: 12.5, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .contentShape(Rectangle())
                }
                GuideCloseButton { show = false }
            }
            .buttonStyle(HoverHighlightStyle())
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.bottom, 6)
        }
    }
}

struct GuideCloseButton: View {
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .foregroundStyle(VeilTheme.secondaryText)
        .accessibilityLabel(Text("guide.hide"))
        .help(Text("guide.hide"))
    }
}

/// Numbered stages use words as well as colour. Only the current stage has instructions.
struct GuideSteps: View {
    let titles: [LocalizedStringKey]
    let current: Int
    var markCompleted = true

    var body: some View {
        HStack(spacing: 10) {
            ForEach(titles.indices, id: \.self) { index in
                let active = index == current
                let visited = markCompleted && index < current
                if index > 0 {
                    Rectangle().fill(VeilTheme.tick.opacity(0.7))
                        .frame(minWidth: 8, maxWidth: 72, maxHeight: 1)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 7) {
                    ZStack {
                        Circle().fill(active ? VeilTheme.accent : VeilTheme.rowSelected)
                        if visited {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(VeilTheme.link)
                        } else {
                            Text(verbatim: String(index + 1)).font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(active ? Color.white : VeilTheme.secondaryText)
                        }
                    }
                    .frame(width: 21, height: 21)
                    .accessibilityHidden(true)
                    Text(titles[index])
                        .font(.system(size: 13, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? VeilTheme.primaryText : VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .layoutPriority(1)
                .accessibilityElement(children: .combine)
                .accessibilityValue(Text("guide.position \(index + 1) \(titles.count)"))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}

/// One editable example is used in the welcome preview, the final setup step and Home.
struct FirstTaskExample {
    let hasProject: Bool

    var requirements: String {
        hasProject ? String(localized: "guide.sample.project") : String(localized: "guide.sample.scratch")
    }
    var criteria: String {
        hasProject ? String(localized: "guide.sample.project.criteria") : String(localized: "guide.sample.scratch.criteria")
    }

    func fill(_ draft: inout LaunchDraft) {
        draft.fillExample(requirements: requirements, criteria: criteria)
    }
}

struct ExampleRequirements: View {
    let example: FirstTaskExample

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
            line("task.section.requirements", example.requirements)
            line("task.section.criteria", example.criteria)
        }
        .font(.system(size: 13))
    }

    private func line(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(VeilTheme.secondaryText).fixedSize()
            Text(verbatim: value)
                .foregroundStyle(VeilTheme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Uses the real member editor, preset team and availability checks on both entry paths.
/// The four preview faces are templates, never selectable as if they already existed.
struct GuideMemberPicker: View {
    @Environment(HostStore.self) private var host
    var selectedID: String?
    var expanded = false
    let setUpAgent: () -> Void
    let choose: (VPTeamMember) -> Void
    @State private var editor: Editor?
    @State private var creating = false

    private struct Editor: Identifiable {
        var target: MemberEditorTarget = .create
        var template: TeamPresets.Member?
        var agent: VPProviderInstance?
        var id: String { target.id }
    }

    private var presetAvailable: Bool {
        !TeamPlan.teamAgents(Array(host.shell.providers.values)).isEmpty
    }

    var body: some View {
        let members = host.team.members
        Group {
            if !host.team.hasSnapshot {
                ProgressView().controlSize(.small)
            } else if members.isEmpty {
                newTeam
            } else {
                HStack(spacing: 6) {
                    ForEach(members.prefix(4), id: \.id) { member in
                        memberButton(member)
                    }
                    if members.count > 4 {
                        Menu {
                            ForEach(members, id: \.id) { member in
                                Button { pick(member) } label: {
                                    Text(verbatim: member.name)
                                }
                            }
                        } label: { Text("picker.members") }
                        .fixedSize()
                    }
                    Button { editor = Editor() } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                            .frame(width: 30, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .help(Text("team.action.new_member"))
                    .accessibilityLabel(Text("team.action.new_member"))
                }
            }
        }
        .disabled(!host.isConnected || creating)
        .sheet(item: $editor) { edit in
            MemberEditor(target: edit.target, members: host.team.members, template: edit.template,
                         initialSelection: edit.agent.map(AgentsDirectory.defaultSelection) ?? VPModelSelection()) { member in
                if available(member) { choose(member) }
            }
            .environment(host)
        }
    }

    private var newTeam: some View {
        let hasAgent = host.shell.providers.values.contains { $0.isReady && !$0.isSynthetic }
        let replay = host.shell.providers.values.first { $0.isReady && $0.isSynthetic }
        let presets = presetAvailable
        let hint: LocalizedStringKey = if hasAgent {
            presets ? "guide.team.presets" : "guide.team.manual"
        } else {
            replay == nil ? "guide.team.setup" : "guide.team.no_agent"
        }
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ForEach(TeamPresets.all) { preset in
                    Button {
                        editor = Editor(template: preset, agent: hasAgent ? nil : replay)
                    } label: {
                        memberLabel(
                            author: MessageAuthor(name: "", glyph: preset.glyph, color: preset.color),
                            name: String(localized: preset.name), duty: String(localized: preset.duty)
                        )
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .disabled(!hasAgent && replay == nil)
                    .help(Text(hasAgent ? "team.action.new_member" : "guide.practice.help"))
                    .accessibilityHint(Text("team.action.new_member"))
                }
            }
            Divider()
            HStack(spacing: 12) {
                Text(hint)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if creating { ProgressView().controlSize(.small) }
                if hasAgent {
                    Button("team.action.new_member") { editor = Editor() }
                        .buttonStyle(SecondaryCapsuleStyle())
                    if presets {
                        Button("team.welcome.preset", action: createTeam)
                            .buttonStyle(PrimaryCapsuleStyle())
                            .help(Text("team.welcome.preset_explain"))
                    }
                } else {
                    if let replay {
                        Button("guide.practice") {
                            editor = Editor(template: TeamPresets.all.first { $0.id == "tester" }, agent: replay)
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .help(Text("guide.practice.help"))
                    }
                    Button("guide.agent", action: setUpAgent)
                        .buttonStyle(PrimaryCapsuleStyle())
                }
            }
        }
    }

    private func memberButton(_ member: VPTeamMember) -> some View {
        let selected = selectedID == member.id
        let ready = available(member)
        return Button { pick(member) } label: {
            memberLabel(author: member.author, name: member.name, duty: member.duty, ready: ready)
                .background(selected ? VeilTheme.chatSelected : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 9))
        .help(Text(verbatim: member.duty.isEmpty ? member.name : member.name + " · " + member.duty))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("guide.member.\(member.id)")
    }

    /// Give faces room on the idle Home page. The wizard and busy Home use a compact row.
    private func memberLabel(author: MessageAuthor, name: String, duty: String, ready: Bool = true) -> some View {
        let vertical = expanded && (host.team.members.isEmpty || host.team.members.count >= 3)
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 9)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            MemberAvatarView(author, size: expanded ? 48 : 32, animate: false)
            VStack(alignment: vertical ? .center : .leading, spacing: 4) {
                Text(verbatim: name)
                    .font(.system(size: expanded ? 14 : 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                if !ready {
                    Text("guide.member.edit").foregroundStyle(VeilTheme.link)
                } else if !duty.isEmpty {
                    Text(verbatim: duty)
                        .foregroundStyle(VeilTheme.composerSecondaryText)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.system(size: expanded ? 12.5 : 11.5))
            .multilineTextAlignment(vertical ? .center : .leading)
        }
        .frame(maxWidth: .infinity, minHeight: vertical ? 116 : 36, alignment: vertical ? .top : .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, expanded ? 12 : 7)
        .contentShape(Rectangle())
    }

    private func available(_ member: VPTeamMember) -> Bool {
        TeamPlan.isMemberAvailable(member, providers: host.shell.providers)
    }

    private func pick(_ member: VPTeamMember) {
        if available(member) { choose(member) } else { editor = Editor(target: .edit(member)) }
    }

    private func createTeam() {
        guard !creating, host.team.members.isEmpty else { return }
        creating = true
        Task {
            defer { creating = false }
            do { try await host.createPresetTeam() }
            catch let error as VPRemoteError { host.presentedError = error.error }
            catch { host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed) }
        }
    }
}

struct HomeMemberGuide: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: HomePlan
    let close: () -> Void
    @State private var choosing = false

    private var selected: VPTeamMember? {
        guard !choosing, let id = window.launchDraft.assignee?.memberID,
              let member = host.team.member(id: id),
              TeamPlan.isMemberAvailable(member, providers: host.shell.providers) else { return nil }
        return member
    }

    private var index: Int {
        if case .followUp = plan.memberGuide { return 2 }
        return selected == nil ? 0 : 1
    }

    private var finalStage: LocalizedStringKey {
        if case let .followUp(task) = plan.memberGuide, task.stage != .awaitingReview {
            return TaskStageStyle.title(for: task.stage)
        }
        return "guide.review"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                GuideSteps(titles: [host.team.members.isEmpty && index == 0 ? "team.editor.create" : "guide.choose",
                                    "guide.dispatch", finalStage], current: index)
                Spacer(minLength: 0)
                GuideCloseButton(close: close)
            }
            if case let .followUp(task) = plan.memberGuide {
                followUp(task)
            } else if let member = selected {
                prepare(member)
            } else {
                GuideMemberPicker(selectedID: window.launchDraft.assignee?.memberID, expanded: plan.isAllIdle,
                                  setUpAgent: { window.go(.agents) }) { member in
                    window.launchDraft.assignMember(member.id)
                    choosing = false
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 17)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: index)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("guide.steps"))
    }

    private func prepare(_ member: VPTeamMember) -> some View {
        let draft = window.launchDraft
        let example = FirstTaskExample(hasProject: host.shell.projects[draft.projectID] != nil)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                MemberAvatarView(member.author, size: plan.isAllIdle ? 38 : 28, animate: false)
                Text(verbatim: member.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Button("guide.change") { choosing = true }.buttonStyle(.link)
                Spacer(minLength: 4)
                if !draft.hasContent {
                    Button("onboarding.assign.blank") { window.openLaunchDraft() }
                        .buttonStyle(SecondaryCapsuleStyle())
                    Button("guide.fill") {
                        example.fill(&window.launchDraft)
                        window.openLaunchDraft()
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .accessibilityIdentifier("guide.fill")
                }
            }
            if draft.hasContent {
                if !draft.text.isEmpty {
                    Text(verbatim: draft.text)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(2)
                        .foregroundStyle(VeilTheme.primaryText)
                }
                Text("guide.dispatch.hint")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ExampleRequirements(example: example)
            }
        }
    }

    private func followUp(_ task: VPTaskSummary) -> some View {
        let reviewing = task.stage == .awaitingReview
        let blocked = task.stage == .needsYou
        let visible = plan.awaitingReview.contains { $0.id == task.id }
            || plan.needsYou.contains { $0.task?.id == task.id }
            || plan.inProgress.contains { $0.id == task.id }
        return HStack(spacing: 12) {
            Text(reviewing ? "guide.review.hint" : (blocked ? "guide.blocked" : "guide.running"))
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            // A member's delivery can be beyond the capped queue. Only then add a shortcut.
            if !visible {
                Spacer(minLength: 4)
                Button(reviewing ? "task.action.review_delivery" : "task.action.details") {
                    window.presentedTaskID = task.id
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .help(Text(verbatim: task.title))
            }
        }
    }
}

/// The creation page can also be opened before an owner has been chosen.
struct GuidedTaskDraft: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @AppStorage("guide.checklist") private var show = true
    @AppStorage(MemberGuideProgress.acceptedKey) private var acceptedTask = ""

    var body: some View {
        let draft = window.launchDraft
        if show && acceptedTask.isEmpty {
            if let id = draft.assignee?.memberID, let member = host.team.member(id: id),
               TeamPlan.isMemberAvailable(member, providers: host.shell.providers) {
                HStack(spacing: 10) {
                    Label("guide.dispatch.hint", systemImage: "checkmark.seal")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if !draft.hasContent {
                        Spacer(minLength: 4)
                        Button("guide.fill") {
                            FirstTaskExample(hasProject: host.shell.projects[draft.projectID] != nil)
                                .fill(&window.launchDraft)
                            window.focusComposer()
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                }
                .padding(.horizontal, 8)
            } else if !host.team.members.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("onboarding.assign.title")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .padding(.leading, 6)
                    GuideMemberPicker(setUpAgent: { window.go(.agents) }) { member in
                        window.launchDraft.assignMember(member.id)
                        window.focusComposer()
                    }
                }
            }
        }
    }
}

struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    static var version: String {
        let info = Bundle.main.infoDictionary
        return [info?["CFBundleShortVersionString"], info?["CFBundleVersion"]].compactMap { $0 as? String }.joined(separator: ".")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("guide.whatsNew").font(.title2.bold())
            feature(.delegation, icon: "person.3") { openSettings() }
            if let id = window.route.threadID {
                feature(.pipeline, icon: "arrow.triangle.branch") { window.openTool(.pipelines, for: id) }
                feature(.mobile, icon: "iphone") { window.openTool(.devices, for: id) }
            }
            Button("palette.title") { dismiss(); window.showingCommands = true }
            Divider()
            ReleaseCheckRow()
            HStack { Spacer(); Button("palette.close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 475)
    }

    private func feature(_ topic: GuideTopic, icon: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading) {
            Button { dismiss(); action() } label: { Label(topic.title, systemImage: icon) }.buttonStyle(.link)
            Text(topic.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
