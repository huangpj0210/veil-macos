import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// ChatGPT-style Create / Edit Scheduled Task modal with standard cadences and Custom Repeat controls.
struct ScheduledTaskSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss

    let target: ScheduledTaskEditorTarget

    @AppStorage("new.last.project") private var lastProject = ""
    @AppStorage("new.last.instance") private var lastInstance = ""
    @AppStorage("new.last.worktree") private var lastWorktree = false
    @AppStorage("new.last.mode") private var lastMode = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.selection") private var lastSelection = ""

    @State private var name = ""
    @State private var instructions = ""
    @State private var frequency: VPScheduleFrequency = .daily
    @State private var timeOfDay = ScheduledTaskSheet.defaultTime(hour: 9, minute: 0)
    @State private var onceDate = ScheduledTaskSheet.defaultTomorrow(hour: 9, minute: 0)
    @State private var weekdays: Set<UInt32> = [1]
    @State private var monthDay: Int = 1
    @State private var annualMonth: Int = 1
    @State private var customInterval: Int = 1
    @State private var customUnit: VPScheduleUnit = .week
    @State private var useStartAnchor = false
    @State private var startAnchorDate = Date()
    @State private var endKind: VPScheduleEndKind = .never
    @State private var endDate = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
    @State private var maxOccurrences: Int = 10

    @State private var linkedThreadID = ""
    @State private var keepLinkedToThread = true
    @State private var projectID = ""
    @State private var worktree = false
    @State private var instanceID = ""
    @State private var selection = VPModelSelection()
    @State private var runtimeMode: VPRuntimeMode = .autoAcceptEdits

    @State private var saving = false
    @State private var initialized = false

    private var editingTask: VPScheduledTask? {
        if case let .edit(task) = target { return task }
        return nil
    }

    private var projects: [VPProject] {
        host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var providers: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
    }
    private var provider: VPProviderInstance? { host.shell.providers[instanceID] }
    private var project: VPProject? { host.shell.projects[projectID] }
    private var supportedModes: [VPRuntimeMode] { provider?.capabilities.permissionModes ?? [.supervised] }

    private var effectiveRule: VPScheduleRule {
        let cal = Calendar.current
        let hm = cal.dateComponents([.hour, .minute], from: timeOfDay)
        let hour = UInt32(max(0, min(23, hm.hour ?? 9)))
        let minute = UInt32(max(0, min(59, hm.minute ?? 0)))

        return VPScheduleRule.with {
            $0.frequency = frequency
            $0.hour = hour
            $0.minute = minute
            $0.timezone = TimeZone.current.identifier

            switch frequency {
            case .once:
                var comps = cal.dateComponents([.year, .month, .day], from: onceDate)
                comps.hour = Int(hour)
                comps.minute = Int(minute)
                comps.second = 0
                let targetDate = cal.date(from: comps) ?? onceDate
                $0.startAtMs = Int64((targetDate.timeIntervalSince1970 * 1000).rounded())
                $0.interval = 1
            case .daily:
                $0.interval = 1
                $0.unit = .day
            case .weekly:
                $0.interval = 1
                $0.unit = .week
                $0.weekdays = weekdays.sorted()
            case .monthly:
                $0.interval = 1
                $0.unit = .month
                $0.monthDay = UInt32(max(1, min(31, monthDay)))
            case .annually:
                $0.interval = 1
                $0.unit = .year
                $0.month = UInt32(max(1, min(12, annualMonth)))
                $0.monthDay = UInt32(max(1, min(31, monthDay)))
            case .custom:
                $0.interval = UInt32(max(1, min(365, customInterval)))
                $0.unit = customUnit
                if customUnit == .week {
                    $0.weekdays = weekdays.sorted()
                } else if customUnit == .month {
                    $0.monthDay = UInt32(max(1, min(31, monthDay)))
                } else if customUnit == .year {
                    $0.month = UInt32(max(1, min(12, annualMonth)))
                    $0.monthDay = UInt32(max(1, min(31, monthDay)))
                }
                if useStartAnchor {
                    let startDay = cal.startOfDay(for: startAnchorDate)
                    $0.startAtMs = Int64((startDay.timeIntervalSince1970 * 1000).rounded())
                }
                $0.endKind = endKind
                if endKind == .onDate {
                    var endComps = cal.dateComponents([.year, .month, .day], from: endDate)
                    endComps.hour = 23; endComps.minute = 59; endComps.second = 59
                    let limit = cal.date(from: endComps) ?? endDate
                    $0.endAtMs = Int64((limit.timeIntervalSince1970 * 1000).rounded())
                } else if endKind == .afterCount {
                    $0.maxOccurrences = UInt32(max(1, maxOccurrences))
                }
            default:
                $0.interval = 1
                $0.unit = .day
            }
        }
    }

    private var previewNextRun: Date? {
        ScheduleRecurrence.nextOccurrence(for: effectiveRule, after: Date(), runCount: 0)
    }

    private var onceIsInPast: Bool {
        guard frequency == .once else { return false }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        return effectiveRule.startAtMs <= nowMs
    }

    private var canSave: Bool {
        !saving
            && host.connection == .connected
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !onceIsInPast
            && previewNextRun != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider().overlay(VeilTheme.separator)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    nameField
                    instructionsField
                    scheduleSection
                    executionContextSection
                }
                .padding(20)
            }

            Divider().overlay(VeilTheme.separator)
            footerBar
        }
        .frame(width: 540)
        .frame(minHeight: 480, maxHeight: 680)
        .background(VeilTheme.surface)
        .onAppear { populateIfNeeded() }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "calendar.badge.clock")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.accent)
                Text(editingTask == nil ? "scheduled.sheet.new_title" : "scheduled.sheet.edit_title")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            if let task = editingTask {
                if task.status != .completed {
                    Button(task.status == .paused ? "scheduled.action.resume" : "scheduled.action.pause") {
                        Task {
                            saving = true
                            defer { saving = false }
                            if await host.toggleScheduledTaskPause(task) != nil {
                                dismiss()
                            }
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(saving)
                }
                Button("scheduled.action.delete", role: .destructive) {
                    Task {
                        saving = true
                        defer { saving = false }
                        if await host.deleteScheduledTask(id: task.id) {
                            dismiss()
                        }
                    }
                }
                .buttonStyle(DestructiveCapsuleStyle())
                .disabled(saving)
            }

            Spacer(minLength: 8)

            Button("action.cancel") { dismiss() }
                .buttonStyle(SecondaryCapsuleStyle())
                .keyboardShortcut(.cancelAction)

            Button("scheduled.sheet.save") { save() }
                .buttonStyle(PrimaryCapsuleStyle())
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("scheduled.sheet.save")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Form Fields (ChatGPT Name / Instructions / Schedule)

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("scheduled.field.name")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            TextField(String(localized: "scheduled.field.name.placeholder"), text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
                .accessibilityIdentifier("scheduled.field.name")
        }
    }

    private var instructionsField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("scheduled.field.instructions")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
            ZStack(alignment: .topLeading) {
                if instructions.isEmpty {
                    Text("scheduled.field.instructions.placeholder")
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $instructions)
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.primaryText)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
                    .frame(minHeight: 96, maxHeight: 160)
                    .accessibilityIdentifier("scheduled.field.instructions")
            }
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var scheduleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("scheduled.field.schedule")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Picker("scheduled.field.frequency", selection: $frequency) {
                        Text("scheduled.freq.once").tag(VPScheduleFrequency.once)
                        Text("scheduled.freq.daily").tag(VPScheduleFrequency.daily)
                        Text("scheduled.freq.weekly").tag(VPScheduleFrequency.weekly)
                        Text("scheduled.freq.monthly").tag(VPScheduleFrequency.monthly)
                        Text("scheduled.freq.annually").tag(VPScheduleFrequency.annually)
                        Text("scheduled.freq.custom").tag(VPScheduleFrequency.custom)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 190)

                    if frequency == .once {
                        DatePicker(
                            "scheduled.field.date",
                            selection: $onceDate,
                            displayedComponents: .date
                        )
                        .labelsHidden()
                    }

                    DatePicker(
                        "scheduled.field.time",
                        selection: $timeOfDay,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()

                    Spacer(minLength: 0)
                }

                switch frequency {
                case .weekly:
                    weekdayPickerRow
                case .monthly:
                    monthDayPickerRow
                case .annually:
                    annualDatePickerRow
                case .custom:
                    customRepeatPanel
                default:
                    EmptyView()
                }

                Divider().overlay(VeilTheme.separator.opacity(0.75))

                HStack(spacing: 7) {
                    Image(systemName: onceIsInPast ? "exclamationmark.triangle.fill" : "clock")
                        .font(.system(size: 11.5))
                        .foregroundStyle(onceIsInPast ? VeilTheme.warning : VeilTheme.accent)
                    if onceIsInPast {
                        Text("scheduled.validation.past_time")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.warning)
                    } else {
                        Text(verbatim: ScheduleFormatter.cadenceSummary(effectiveRule))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        if let next = previewNextRun,
                           let nextText = ScheduleFormatter.timestampText(millis: Int64((next.timeIntervalSince1970 * 1000).rounded())) {
                            Text(verbatim: "·")
                                .foregroundStyle(VeilTheme.tertiaryText)
                            Text("scheduled.preview.next \(nextText)")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(12)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var weekdayPickerRow: some View {
        HStack(spacing: 6) {
            ForEach(UInt32(1)...UInt32(7), id: \.self) { iso in
                let selected = weekdays.contains(iso)
                Button {
                    if selected {
                        if weekdays.count > 1 { weekdays.remove(iso) }
                    } else {
                        weekdays.insert(iso)
                    }
                } label: {
                    Text(verbatim: ScheduleFormatter.weekdayNarrowLabel(iso))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : VeilTheme.primaryText)
                        .frame(width: 30, height: 30)
                        .background(selected ? VeilTheme.accent : VeilTheme.surface, in: Circle())
                        .overlay(Circle().strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: ScheduleFormatter.weekdayShortLabel(iso)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private var monthDayPickerRow: some View {
        HStack(spacing: 8) {
            Text("scheduled.field.day_of_month")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Picker("scheduled.field.day_of_month", selection: $monthDay) {
                ForEach(1...31, id: \.self) { day in
                    Text(verbatim: "\(day)").tag(day)
                }
            }
            .labelsHidden()
            .frame(width: 76)
            Spacer(minLength: 0)
        }
    }

    private var annualDatePickerRow: some View {
        HStack(spacing: 10) {
            Text("scheduled.field.month")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Picker("scheduled.field.month", selection: $annualMonth) {
                ForEach(1...12, id: \.self) { m in
                    Text(verbatim: "\(m)").tag(m)
                }
            }
            .labelsHidden()
            .frame(width: 76)

            Text("scheduled.field.day_of_month")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
            Picker("scheduled.field.day_of_month", selection: $monthDay) {
                ForEach(1...31, id: \.self) { d in
                    Text(verbatim: "\(d)").tag(d)
                }
            }
            .labelsHidden()
            .frame(width: 76)

            Spacer(minLength: 0)
        }
    }

    private var customRepeatPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("scheduled.custom.repeat_every")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)

                Stepper(value: $customInterval, in: 1...99) {
                    Text(verbatim: "\(customInterval)")
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .frame(minWidth: 24, alignment: .trailing)
                }

                Picker("scheduled.custom.unit", selection: $customUnit) {
                    Text("scheduled.unit.day").tag(VPScheduleUnit.day)
                    Text("scheduled.unit.week").tag(VPScheduleUnit.week)
                    Text("scheduled.unit.month").tag(VPScheduleUnit.month)
                    Text("scheduled.unit.year").tag(VPScheduleUnit.year)
                }
                .labelsHidden()
                .frame(width: 110)

                Spacer(minLength: 0)
            }

            if customUnit == .week {
                weekdayPickerRow
            } else if customUnit == .month {
                monthDayPickerRow
            } else if customUnit == .year {
                annualDatePickerRow
            }

            HStack(spacing: 8) {
                Toggle("scheduled.custom.start_date", isOn: $useStartAnchor)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                if useStartAnchor {
                    DatePicker("scheduled.custom.start_date", selection: $startAnchorDate, displayedComponents: .date)
                        .labelsHidden()
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Text("scheduled.custom.ends")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                Picker("scheduled.custom.ends", selection: $endKind) {
                    Text("scheduled.end.never").tag(VPScheduleEndKind.never)
                    Text("scheduled.end.on_date").tag(VPScheduleEndKind.onDate)
                    Text("scheduled.end.after_count").tag(VPScheduleEndKind.afterCount)
                }
                .labelsHidden()
                .frame(width: 150)

                if endKind == .onDate {
                    DatePicker("scheduled.end.on_date", selection: $endDate, displayedComponents: .date)
                        .labelsHidden()
                } else if endKind == .afterCount {
                    Stepper(value: $maxOccurrences, in: 1...365) {
                        Text("scheduled.end.occurrences \(maxOccurrences)")
                            .font(.system(size: 12.5).monospacedDigit())
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(10)
        .background(VeilTheme.surface.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Execution Context

    private var executionContextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("scheduled.field.execution")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            VStack(alignment: .leading, spacing: 10) {
                if !linkedThreadID.isEmpty, let threadSummary = host.shell.threads[linkedThreadID] {
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.accent)
                        Text("scheduled.linked_thread \(VeilLabels.title(threadSummary))")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        Toggle("scheduled.keep_in_thread", isOn: $keepLinkedToThread)
                            .font(.system(size: 12))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }

                if linkedThreadID.isEmpty || !keepLinkedToThread {
                    HStack(spacing: 8) {
                        agentModelMenu
                        projectPickerMenu
                        if project?.isGitRepo == true {
                            workspacePickerMenu
                        }
                        permissionModeMenu
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(11)
            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var agentModelMenu: some View {
        Menu {
            ForEach(providers, id: \.id) { inst in
                let visibleModels = inst.models.filter { !$0.hidden }
                if visibleModels.isEmpty {
                    Button {
                        instanceID = inst.id
                        selection = AgentsDirectory.defaultSelection(for: inst)
                        clampRuntimeMode()
                    } label: {
                        Text(verbatim: VeilLabels.instance(inst))
                    }
                } else {
                    Menu(VeilLabels.instance(inst)) {
                        ForEach(visibleModels, id: \.id) { m in
                            Button {
                                instanceID = inst.id
                                selection = .with {
                                    $0.instanceID = inst.id
                                    $0.model = m.id
                                }
                                clampRuntimeMode()
                            } label: {
                                HStack {
                                    Text(verbatim: VeilLabels.model(m))
                                    if selection.instanceID == inst.id && selection.model == m.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            let instLabel = provider.map(VeilLabels.instance) ?? String(localized: "scheduled.agent.auto")
            let modelObj = ModelCatalog.model(of: selection, in: provider)
            let label = modelObj.map { "\(instLabel) · \(VeilLabels.model($0))" } ?? instLabel
            Chip(icon: "cpu", text: label)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var projectPickerMenu: some View {
        Menu {
            Picker(selection: $projectID) {
                Text("new.project.scratch").tag("")
                ForEach(projects, id: \.id) { p in
                    Text(verbatim: p.name).tag(p.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: projectID.isEmpty ? "tray" : "folder", text: project?.name ?? String(localized: "new.project.scratch"))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var workspacePickerMenu: some View {
        Menu {
            Picker(selection: $worktree) {
                Label("new.workspace.main", systemImage: "laptopcomputer").tag(false)
                Label("new.workspace.worktree", systemImage: "arrow.triangle.branch").tag(true)
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(
                icon: worktree ? "arrow.triangle.branch" : "laptopcomputer",
                text: String(localized: worktree ? "new.workspace.worktree" : "new.workspace.main")
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var permissionModeMenu: some View {
        Menu {
            Picker(selection: $runtimeMode) {
                ForEach(supportedModes, id: \.self) { m in
                    Text(verbatim: VeilLabels.mode(m)).tag(m)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: "shield", text: VeilLabels.mode(runtimeMode))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    // MARK: - Populate & Save

    private func populateIfNeeded() {
        guard !initialized else { return }
        initialized = true

        let savedMode = VPRuntimeMode(rawValue: lastMode) ?? .autoAcceptEdits
        let savedSelection = try? VPModelSelection(jsonString: lastSelection)

        switch target {
        case let .create(threadID, initialProject, presetName, presetInstructions, presetRule):
            name = presetName
            instructions = presetInstructions
            if let threadID, !threadID.isEmpty, let thread = host.shell.threads[threadID] {
                linkedThreadID = thread.id
                keepLinkedToThread = true
                projectID = thread.projectID
                worktree = thread.workspaceMode == .worktree
                instanceID = thread.selection.instanceID
                selection = thread.selection
                runtimeMode = thread.runtimeMode
            } else {
                let candidateProject = initialProject ?? (host.shell.projects[lastProject] != nil ? lastProject : (projects.first?.id ?? ""))
                projectID = candidateProject
                let resolved = NewThreadDefaultsResolver.resolve(
                    project: host.shell.projects[candidateProject],
                    providers: providers,
                    lastInstanceID: lastInstance,
                    lastSelection: savedSelection,
                    lastWorktree: lastWorktree,
                    lastMode: savedMode
                )
                instanceID = resolved.instanceID
                selection = resolved.selection
                worktree = resolved.worktree
                runtimeMode = resolved.runtimeMode
            }
            if let presetRule {
                applyRuleToState(presetRule)
            } else {
                let isoToday = ScheduleRecurrence.isoWeekday(fromCalendarWeekday: Calendar.current.component(.weekday, from: Date()))
                weekdays = [isoToday]
                monthDay = Calendar.current.component(.day, from: Date())
                annualMonth = Calendar.current.component(.month, from: Date())
            }

        case let .edit(task):
            name = task.name
            instructions = task.instructions
            linkedThreadID = task.threadID
            keepLinkedToThread = !task.threadID.isEmpty
            projectID = task.projectID
            worktree = task.workspaceMode == .worktree
            if !task.selection.instanceID.isEmpty {
                instanceID = task.selection.instanceID
                selection = task.selection
            } else {
                let resolved = NewThreadDefaultsResolver.resolve(
                    project: host.shell.projects[task.projectID],
                    providers: providers,
                    lastInstanceID: lastInstance,
                    lastSelection: savedSelection,
                    lastWorktree: lastWorktree,
                    lastMode: savedMode
                )
                instanceID = resolved.instanceID
                selection = resolved.selection
            }
            runtimeMode = task.runtimeMode == .unspecified ? .autoAcceptEdits : task.runtimeMode
            applyRuleToState(task.rule)
        }
        clampRuntimeMode()
    }

    private func applyRuleToState(_ rule: VPScheduleRule) {
        frequency = rule.frequency == .unspecified ? .daily : rule.frequency
        timeOfDay = Self.defaultTime(hour: Int(rule.hour), minute: Int(rule.minute))
        if rule.startAtMs > 0 {
            let start = Date(timeIntervalSince1970: Double(rule.startAtMs) / 1000.0)
            if rule.frequency == .once {
                onceDate = start
            } else {
                useStartAnchor = true
                startAnchorDate = start
            }
        }
        if !rule.weekdays.isEmpty {
            weekdays = Set(rule.weekdays)
        } else {
            weekdays = [ScheduleRecurrence.isoWeekday(fromCalendarWeekday: Calendar.current.component(.weekday, from: Date()))]
        }
        monthDay = rule.monthDay > 0 ? Int(rule.monthDay) : Calendar.current.component(.day, from: Date())
        annualMonth = rule.month > 0 ? Int(rule.month) : Calendar.current.component(.month, from: Date())
        customInterval = max(1, Int(rule.interval == 0 ? 1 : rule.interval))
        customUnit = rule.unit == .unspecified ? .week : rule.unit
        endKind = rule.endKind == .unspecified ? .never : rule.endKind
        if rule.endAtMs > 0 {
            endDate = Date(timeIntervalSince1970: Double(rule.endAtMs) / 1000.0)
        }
        if rule.maxOccurrences > 0 {
            maxOccurrences = Int(rule.maxOccurrences)
        }
    }

    private func clampRuntimeMode() {
        let modes = supportedModes
        if !modes.contains(runtimeMode) {
            runtimeMode = modes.contains(.autoAcceptEdits) ? .autoAcceptEdits : (modes.first ?? .supervised)
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        let rule = effectiveRule
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetThread = keepLinkedToThread ? linkedThreadID : ""
        let wsMode: VPWorkspaceMode = projectID.isEmpty ? .scratch : (worktree && project?.isGitRepo == true ? .worktree : .main)
        var chosenSelection = selection
        if chosenSelection.instanceID.isEmpty, !instanceID.isEmpty {
            chosenSelection.instanceID = instanceID
        }

        Task {
            defer { saving = false }
            if let existing = editingTask {
                var req = VPScheduleUpdateRequest()
                req.taskID = existing.id
                req.name = trimmedName
                req.instructions = trimmedInstructions
                req.rule = rule
                req.threadID = targetThread
                req.projectID = projectID
                req.workspaceMode = wsMode
                if !chosenSelection.instanceID.isEmpty {
                    req.selection = chosenSelection
                }
                req.runtimeMode = runtimeMode
                if existing.status == .completed {
                    req.status = .active
                }
                if await host.updateScheduledTask(req) != nil {
                    dismiss()
                }
            } else {
                var req = VPScheduleCreateRequest()
                req.name = trimmedName
                req.instructions = trimmedInstructions
                req.rule = rule
                req.threadID = targetThread
                req.projectID = projectID
                req.workspaceMode = wsMode
                if !chosenSelection.instanceID.isEmpty {
                    req.selection = chosenSelection
                }
                req.runtimeMode = runtimeMode
                if await host.createScheduledTask(req) != nil {
                    dismiss()
                }
            }
        }
    }

    private static func defaultTime(hour: Int, minute: Int) -> Date {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return Calendar.current.date(from: comps) ?? Date()
    }

    private static func defaultTomorrow(hour: Int, minute: Int) -> Date {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: tomorrow)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return Calendar.current.date(from: comps) ?? tomorrow
    }
}
