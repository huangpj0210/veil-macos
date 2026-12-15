import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The rules of a chat (MA-56, MA-57): what makes a member speak in it when
/// the user did not. A timed rule runs on a schedule. An event rule runs when
/// the host, asking GitHub with `gh`, finds that a pull request was merged or
/// a workflow run failed. A rule is the user's: a member may propose one, and
/// it starts only when the user confirms it in the conversation.
struct TeamRulesTab: View {
    @Environment(HostStore.self) private var host
    let chat: VPTeamChat
    /// Makes a rule when passed nil, or changes the one passed.
    var edit: (RuleTarget?) -> Void
    @State private var failing = false

    private var timed: [VPScheduledTask] { host.schedules.tasks(forThread: chat.id).filter { !$0.memberID.isEmpty } }
    private var events: [VPEventRule] { host.team.eventRules(in: chat.id) }
    /// Paused because nobody was reading the chat; one click turns them back on.
    private var unattended: Int {
        timed.filter { $0.status == .paused && $0.pauseReason == .unattended }.count
            + events.filter { $0.pauseReason == .unattended }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !timed.isEmpty || !events.isEmpty {
                addMenu.frame(maxWidth: .infinity, alignment: .trailing)
            }
            if unattended > 0 {
                pausedBanner
            }
            if timed.isEmpty && events.isEmpty {
                TeamPanelEmpty(symbol: "calendar.badge.clock", message: "team.rules.empty")
                addMenu.frame(maxWidth: .infinity)
                Divider().padding(.vertical, 6)
            }
            if !timed.isEmpty {
                section("team.rules.timed", count: timed.count)
                ForEach(timed, id: \.id) { rule in
                    timedRow(rule)
                }
            }
            if !events.isEmpty {
                section("team.rules.for_events", count: events.count)
                ForEach(events, id: \.id) { rule in
                    eventRow(rule)
                }
            }
            Text("team.rules.hint")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if chat.kind == .group {
                Text("team.rules.gh_hint")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var pausedBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "pause.circle")
                .font(.system(size: 13))
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text("team.rules.paused_banner")
                    .fixedSize(horizontal: false, vertical: true)
                if failing {
                    Text("team.rule.failed")
                        .foregroundStyle(VeilTheme.danger)
                }
                Button("team.rules.resume_all") { resume() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(host.connection != .connected)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.warning)
        .padding(10)
        .background(VeilTheme.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team.rules.paused")
    }

    private func section(_ title: LocalizedStringKey, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(VeilTheme.tertiaryText)
            Text(verbatim: count.formatted())
                .font(.system(size: 11))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
        .padding(.top, 2)
    }

    private var addMenu: some View {
        Menu {
            Button("team.rules.add_timed") { edit(nil) }
            if chat.kind == .group {
                Button("team.rules.when_pr_merged") { edit(.newEvent(.prMerged)) }
                Button("team.rules.when_ci_failed") { edit(.newEvent(.ciFailed)) }
            }
        } label: {
            Label("team.rules.add", systemImage: "plus")
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .foregroundStyle(VeilTheme.primaryText)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .disabled(host.connection != .connected || host.team.members.isEmpty)
        .accessibilityIdentifier("team.rules.add")
    }

    private func member(_ id: String) -> VPTeamMember? { host.team.member(id: id) }

    /// When a timed rule runs next, why it stopped, or how it ended.
    private func stateText(_ rule: VPScheduledTask) -> String {
        switch rule.status {
        case .active: return ScheduleFormatter.nextRunLine(rule) ?? ScheduleFormatter.statusLabel(rule.status)
        case .paused: return ScheduleFormatter.pauseReasonLabel(rule.pauseReason)
        default: return ScheduleFormatter.statusLabel(rule.status)
        }
    }

    private func timedRow(_ rule: VPScheduledTask) -> some View {
        ruleRow(id: rule.id, member: member(rule.memberID), name: rule.name, when: ScheduleFormatter.cadenceSummary(rule.rule),
                state: stateText(rule), paused: rule.status == .paused) {
            if rule.status == .active {
                Button("team.rules.run_now") { Task { await host.runScheduledTaskNow(id: rule.id) } }
                Button("team.rules.pause") { Task { await host.toggleScheduledTaskPause(rule) } }
            } else {
                Button("team.rules.resume") { Task { await host.toggleScheduledTaskPause(rule) } }
            }
            Button("team.panel.edit") { edit(.timed(rule)) }
            Divider()
            Button("team.rules.delete", role: .destructive) { Task { await host.deleteScheduledTask(id: rule.id) } }
        }
    }

    private func eventRow(_ rule: VPEventRule) -> some View {
        ruleRow(id: rule.id, member: member(rule.memberID), name: rule.name, when: whenText(rule),
                state: RuleText.eventState(rule.pauseReason), paused: rule.pauseReason != .unspecified) {
            Button("team.rules.run_now") { Task { await host.runEventRule(id: rule.id) } }
            if rule.pauseReason == .unspecified {
                Button("team.rules.pause") { setPaused(rule, true) }
            } else {
                Button("team.rules.resume") { setPaused(rule, false) }
            }
            Button("team.panel.edit") { edit(.event(rule)) }
            Divider()
            Button("team.rules.delete", role: .destructive) { Task { await host.deleteEventRule(id: rule.id) } }
        }
    }

    /// One rule: who it is for, what it is called, when it runs, and how it stands.
    private func ruleRow<Actions: View>(id: String, member: VPTeamMember?, name: String, when: String, state: String, paused: Bool,
                                        @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 8) {
            MemberAvatarView(MessageAuthor(name: member?.name ?? "", glyph: member?.avatar ?? "", color: member?.color ?? ""), size: 20)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(paused ? VeilTheme.secondaryText : VeilTheme.primaryText)
                    .lineLimit(2)
                Text(verbatim: when)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: state)
                    .font(.system(size: 11))
                    .foregroundStyle(paused ? VeilTheme.warning : VeilTheme.tertiaryText)
                    .lineLimit(1)
            }
            // The text takes what the row has left, so it wraps only when it must.
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                actions()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("team.rule.menu.\(id)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("team.rule.\(id)")
    }

    /// "When a pull request merges · only main".
    private func whenText(_ rule: VPEventRule) -> String {
        RuleText.when(rule.kind, branch: rule.branch)
    }

    private func setPaused(_ rule: VPEventRule, _ paused: Bool) {
        Task {
            var next = rule
            next.pauseReason = paused ? .user : .unspecified
            _ = try? await host.saveEventRule(next)
        }
    }

    private func resume() {
        Task {
            if await host.resumeRules(in: chat.id) == false { failing = true }
        }
    }
}

/// Makes or changes a rule (MA-56, MA-57): who it is for, what they do each
/// time, and when: on a schedule, or when something happens in the project's
/// repository. Nothing reaches the host until the sheet is saved.
struct RuleEditor: View {
    /// When a rule runs.
    enum When: Hashable {
        case daily
        case weekly
        case event(VPEventKind)
    }

    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let chat: VPTeamChat
    /// The rule to change; nil makes a timed one.
    let target: RuleTarget?

    @State private var name: String
    @State private var instructions: String
    @State private var memberID: String
    @State private var when: When
    @State private var weekdays: Set<UInt32>
    @State private var time: Date
    @State private var branch: String
    @State private var saving = false
    @State private var errorText: String?

    init(chat: VPTeamChat, target: RuleTarget?) {
        self.chat = chat
        self.target = target
        let timed: VPScheduledTask? = if case let .timed(rule) = target { rule } else { nil }
        let event: VPEventRule? = if case let .event(rule) = target { rule } else { nil }
        _name = State(initialValue: timed?.name ?? event?.name ?? "")
        _instructions = State(initialValue: timed?.instructions ?? event?.instruction ?? "")
        _memberID = State(initialValue: timed?.memberID ?? event?.memberID ?? "")
        let starts: When = switch target {
        case let .event(rule): .event(rule.kind)
        case let .newEvent(kind): .event(kind)
        case .timed, .none: timed?.rule.frequency == .weekly ? .weekly : .daily
        }
        _when = State(initialValue: starts)
        _weekdays = State(initialValue: Self.weekdays(of: timed))
        let hour = timed.map { Int($0.rule.hour) } ?? 9
        let minute = timed.map { Int($0.rule.minute) } ?? 0
        _time = State(initialValue: Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date())
        _branch = State(initialValue: event?.branch ?? "")
    }

    private static func weekdays(of rule: VPScheduledTask?) -> Set<UInt32> {
        guard let rule, rule.rule.frequency == .weekly else { return [1, 2, 3, 4, 5] }
        let days = Set(rule.rule.weekdays)
        return days.isEmpty ? [1, 2, 3, 4, 5] : days
    }

    private var members: [VPTeamMember] {
        (chat.kind == .group ? chat.memberIds : [chat.memberID]).compactMap { host.team.member(id: $0) }
    }
    private var event: VPEventKind? { if case let .event(kind) = when { return kind }; return nil }
    private var isNew: Bool {
        switch target {
        case nil, .newEvent: true
        case .timed, .event: false
        }
    }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedInstructions: String { instructions.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBranch: String { branch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !saving && host.connection == .connected && !members.isEmpty && !trimmedName.isEmpty && !trimmedInstructions.isEmpty
            && (event != nil || when != .weekly || !weekdays.isEmpty)
    }
    /// What the form says so far.
    private var cadence: VPScheduleRule {
        var cadence = VPScheduleRule()
        if when == .weekly {
            cadence.frequency = .weekly
            cadence.weekdays = weekdays.sorted()
        } else {
            cadence.frequency = .daily
        }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        cadence.hour = UInt32(parts.hour ?? 9)
        cadence.minute = UInt32(parts.minute ?? 0)
        return cadence
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "team.rule.new_title" : "team.rule.edit_title")
                .font(.title3.weight(.semibold))
            Form {
                Section {
                    TextField("team.rule.name", text: $name, prompt: Text("team.rule.name_placeholder"))
                        .accessibilityIdentifier("team.rule.name")
                }
                Section {
                    Picker("team.panel.member", selection: memberBinding) {
                        ForEach(members, id: \.id) { member in
                            Text(verbatim: member.name).tag(member.id)
                        }
                    }
                    .accessibilityIdentifier("team.rule.member")
                } footer: {
                    Text("team.rule.member_explain")
                }
                Section {
                    whenPicker
                    if when == .weekly {
                        HStack(spacing: 4) {
                            ForEach(Array(UInt32(1)...7), id: \.self) { day in
                                dayButton(day)
                            }
                        }
                    }
                    if event == nil {
                        DatePicker("team.rule.at", selection: $time, displayedComponents: .hourAndMinute)
                            .accessibilityIdentifier("team.rule.at")
                        Text(verbatim: ScheduleFormatter.cadenceSummary(cadence))
                            .font(.callout)
                            .foregroundStyle(VeilTheme.secondaryText)
                    } else {
                        TextField("team.rule.branch", text: $branch, prompt: Text("team.rules.any_branch"))
                            .accessibilityIdentifier("team.rule.branch")
                    }
                } footer: {
                    if event != nil {
                        Text("team.rule.event_explain")
                    }
                }
                Section {
                    TextField("team.rule.instructions", text: $instructions, axis: .vertical)
                        .lineLimit(3...8)
                        .accessibilityIdentifier("team.rule.instructions")
                } footer: {
                    Text(event == nil ? "team.rule.instructions_explain" : "team.rule.event_instructions_explain")
                }
            }
            .formStyle(.grouped)
            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("orchestration.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "team.rule.create" : "orchestration.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .accessibilityIdentifier("team.rule.save")
            }
        }
        .padding(22)
        .frame(width: 480, height: 600)
    }

    private var whenTitle: String {
        switch when {
        case .daily: String(localized: "team.rule.daily")
        case .weekly: String(localized: "team.rule.weekly")
        case let .event(kind): RuleText.when(kind, branch: trimmedBranch)
        }
    }

    /// A group's rules can also wait for what happens in its project's repository.
    /// A rule that exists keeps its kind: the other kind would be another rule.
    @ViewBuilder
    private var whenPicker: some View {
        if case .timed = target {
            LabeledContent("team.rule.every") { Text(verbatim: whenTitle) }
        } else if case .event = target {
            LabeledContent("team.rule.every") { Text(verbatim: whenTitle) }
        } else {
            choices
        }
    }

    private var choices: some View {
        Picker("team.rule.every", selection: $when) {
            Text("team.rule.daily").tag(When.daily)
            Text("team.rule.weekly").tag(When.weekly)
            if chat.kind == .group {
                Text("team.rules.when_pr_merged").tag(When.event(.prMerged))
                Text("team.rules.when_ci_failed").tag(When.event(.ciFailed))
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("team.rule.every")
    }

    private func dayButton(_ day: UInt32) -> some View {
        let on = weekdays.contains(day)
        return Button {
            if on { weekdays.remove(day) } else { weekdays.insert(day) }
        } label: {
            Text(verbatim: ScheduleFormatter.weekdayNarrowLabel(day))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(on ? VeilTheme.accent : VeilTheme.secondaryText)
                .frame(width: 26, height: 24)
                .background(on ? VeilTheme.accent.opacity(0.16) : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("team.rule.weekday.\(day)")
    }

    /// The rule is always for a member of this chat: the first when theirs leaves.
    private var memberBinding: Binding<String> {
        Binding(
            get: { members.contains { $0.id == memberID } ? memberID : members.first?.id ?? "" },
            set: { memberID = $0 }
        )
    }

    private func save() {
        guard canSave else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                let member = memberBinding.wrappedValue
                if let event {
                    try await saveEvent(kind: event, member: member)
                } else {
                    try await saveTimed(member: member)
                }
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = ErrorText.describe(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }

    private func saveTimed(member: String) async throws {
        if case let .timed(existing) = target {
            _ = try await host.updateRule(.with {
                $0.id = existing.id
                $0.name = trimmedName
                $0.instructions = trimmedInstructions
                $0.rule = cadence
            })
        } else {
            _ = try await host.createRule(chatID: chat.id, memberID: member, name: trimmedName,
                                          instructions: trimmedInstructions, cadence: cadence)
        }
    }

    private func saveEvent(kind: VPEventKind, member: String) async throws {
        // An edit starts from what is stored, so it keeps the time the rule was
        // made and any reason it is paused for.
        var rule = VPEventRule()
        if case let .event(existing) = target { rule = existing }
        rule.chatID = chat.id
        rule.memberID = member
        rule.name = trimmedName
        rule.instruction = trimmedInstructions
        rule.kind = kind
        rule.branch = trimmedBranch
        _ = try await host.saveEventRule(rule)
    }
}
