import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Spacious two-column Create / Edit Scheduled Task sheet with quick templates,
/// full-height prompt editor, visual cadence controls, and live upcoming-run preview.
struct ScheduledTaskSheet: View {
    struct QuickTemplate: Identifiable {
        let id: String
        let pillTitle: LocalizedStringKey
        let taskName: String
        let instructions: String
        let frequency: VPScheduleFrequency
        let hour: Int
        let minute: Int
        let weekdays: Set<UInt32>
    }

    @Environment(HostStore.self) var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss

    let target: ScheduledTaskEditorTarget

    @AppStorage("new.last.project") private var lastProject = ""
    @AppStorage("new.last.instance") private var lastInstance = ""
    @AppStorage("new.last.worktree") private var lastWorktree = false
    @AppStorage("new.last.mode") private var lastMode = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.selection") private var lastSelection = ""

    @State var activeTemplateID = ""
    @State var name = ""
    @State var instructions = ""
    @State var frequency: VPScheduleFrequency = .daily
    @State var timeOfDay = ScheduledTaskSheet.defaultTime(hour: 9, minute: 0)
    @State var onceDate = ScheduledTaskSheet.defaultTomorrow(hour: 9, minute: 0)
    @State var weekdays: Set<UInt32> = [1]
    @State var monthDay: Int = 1
    @State var annualMonth: Int = 1
    @State var customInterval: Int = 1
    @State var customUnit: VPScheduleUnit = .week
    @State var useStartAnchor = false
    @State var startAnchorDate = Date()
    @State var endKind: VPScheduleEndKind = .never
    @State var endDate = Calendar.current.date(byAdding: .month, value: 1, to: Date()) ?? Date()
    @State var maxOccurrences: Int = 10

    @State var linkedThreadID = ""
    @State var keepLinkedToThread = true
    @State var projectID = ""
    @State var worktree = false
    @State var instanceID = ""
    @State var selection = VPModelSelection()
    @State var runtimeMode: VPRuntimeMode = .autoAcceptEdits

    @State private var saving = false
    @State private var initialized = false

    var editingTask: VPScheduledTask? {
        if case let .edit(task) = target { return task }
        return nil
    }

    var projects: [VPProject] {
        host.shell.projects.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    var providers: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
    }
    var provider: VPProviderInstance? { host.shell.providers[instanceID] }
    var project: VPProject? { host.shell.projects[projectID] }
    var supportedModes: [VPRuntimeMode] { provider?.capabilities.permissionModes ?? [.supervised] }

    var effectiveRule: VPScheduleRule {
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

    var upcomingRuns: [Date] {
        let rule = effectiveRule
        var results: [Date] = []
        var cursor = Date()
        for idx in 0..<3 {
            guard let next = ScheduleRecurrence.nextOccurrence(for: rule, after: cursor, runCount: UInt32(idx)) else {
                break
            }
            results.append(next)
            cursor = next
        }
        return results
    }

    var previewNextRun: Date? {
        upcomingRuns.first
    }

    var onceIsInPast: Bool {
        guard frequency == .once else { return false }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        return effectiveRule.startAtMs <= nowMs
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedInstructions: String {
        instructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !saving
            && host.connection == .connected
            && !trimmedName.isEmpty
            && !trimmedInstructions.isEmpty
            && !onceIsInPast
            && previewNextRun != nil
    }

    private var quickTemplates: [QuickTemplate] {
        [
            QuickTemplate(
                id: "health",
                pillTitle: LocalizedStringKey("scheduled.sheet.template.health"),
                taskName: String(localized: "scheduled.template.health.title"),
                instructions: String(localized: "scheduled.template.health.prompt"),
                frequency: .daily,
                hour: 9,
                minute: 0,
                weekdays: weekdays
            ),
            QuickTemplate(
                id: "weekly",
                pillTitle: LocalizedStringKey("scheduled.sheet.template.weekly"),
                taskName: String(localized: "scheduled.template.weekly.title"),
                instructions: String(localized: "scheduled.template.weekly.prompt"),
                frequency: .weekly,
                hour: 17,
                minute: 0,
                weekdays: [5]
            ),
            QuickTemplate(
                id: "todo",
                pillTitle: LocalizedStringKey("scheduled.sheet.template.todo"),
                taskName: String(localized: "scheduled.template.todo.title"),
                instructions: String(localized: "scheduled.template.todo.prompt"),
                frequency: .weekly,
                hour: 10,
                minute: 0,
                weekdays: [1]
            ),
            QuickTemplate(
                id: "once",
                pillTitle: LocalizedStringKey("scheduled.sheet.template.once"),
                taskName: String(localized: "scheduled.template.once.title"),
                instructions: String(localized: "scheduled.template.once.prompt"),
                frequency: .once,
                hour: 10,
                minute: 0,
                weekdays: weekdays
            ),
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(VeilTheme.separator)

            HStack(spacing: 0) {
                leftPane
                    .frame(width: 492)
                    .background(VeilTheme.background)
                Divider().overlay(VeilTheme.separator)
                rightPane
                    .frame(maxWidth: .infinity)
                    .background(VeilTheme.sidebar)
            }
            .frame(maxHeight: .infinity)

            Divider().overlay(VeilTheme.separator)
            footerBar
        }
        .frame(width: 960, height: 660)
        .background(VeilTheme.background)
        .onAppear { populateIfNeeded() }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(VeilTheme.accent.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(VeilTheme.accent.opacity(0.32))
                )
                .frame(width: 34, height: 34)
                .overlay {
                    Image(systemName: NavigationSymbol.scheduled)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(VeilTheme.accent)
                }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(editingTask == nil ? LocalizedStringKey("scheduled.sheet.new_title") : LocalizedStringKey("scheduled.sheet.edit_title"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)

                    if let task = editingTask, task.status == .paused {
                        Text(verbatim: ScheduleFormatter.pauseReasonLabel(task.pauseReason))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VeilTheme.warning)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(VeilTheme.warning.opacity(0.14), in: Capsule())
                            .lineLimit(1)
                    }
                }

                Text("scheduled.sheet.subtitle")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle(cornerRadius: 7))
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(VeilTheme.background)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let task = editingTask {
                if task.status != .completed {
                    Button {
                        Task {
                            saving = true
                            defer { saving = false }
                            if await host.toggleScheduledTaskPause(task) != nil {
                                dismiss()
                            }
                        }
                    } label: {
                        Text(task.status == .paused ? LocalizedStringKey("scheduled.action.resume") : LocalizedStringKey("scheduled.action.pause"))
                            .lineLimit(1)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(saving)
                }

                Button(role: .destructive) {
                    Task {
                        saving = true
                        defer { saving = false }
                        if await host.deleteScheduledTask(id: task.id) {
                            dismiss()
                        }
                    }
                } label: {
                    Text("scheduled.action.delete")
                        .lineLimit(1)
                }
                .buttonStyle(DestructiveCapsuleStyle())
                .disabled(saving)
            } else {
                footerStatusIndicator
            }

            Spacer(minLength: 10)

            Button { dismiss() } label: {
                Text("action.cancel")
                    .lineLimit(1)
            }
            .buttonStyle(SecondaryCapsuleStyle())
            .keyboardShortcut(.cancelAction)

            Button { save() } label: {
                Text(editingTask == nil ? LocalizedStringKey("scheduled.sheet.create") : LocalizedStringKey("scheduled.sheet.save"))
                    .lineLimit(1)
            }
            .buttonStyle(PrimaryCapsuleStyle())
            .disabled(!canSave)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("scheduled.sheet.save")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(VeilTheme.background)
    }

    private var footerStatusIndicator: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(footerDotColor)
                .frame(width: 8, height: 8)
            footerStatusText
                .font(.system(size: 12))
                .foregroundStyle(onceIsInPast ? VeilTheme.warning : VeilTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var footerDotColor: Color {
        if onceIsInPast { return VeilTheme.warning }
        if trimmedName.isEmpty || trimmedInstructions.isEmpty { return VeilTheme.tertiaryText }
        return VeilTheme.added
    }

    @ViewBuilder
    private var footerStatusText: some View {
        if onceIsInPast {
            Text("scheduled.validation.past_time")
        } else if trimmedName.isEmpty {
            Text("scheduled.sheet.ready_hint")
        } else if trimmedInstructions.isEmpty {
            Text("scheduled.sheet.missing_instructions")
        } else if let next = previewNextRun,
                  let nextText = ScheduleFormatter.timestampText(millis: Int64((next.timeIntervalSince1970 * 1000).rounded())) {
            Text("scheduled.preview.next \(nextText)")
        } else {
            Text("scheduled.preview.no_upcoming")
        }
    }

    // MARK: - Left Pane

    private var leftPane: some View {
        VStack(alignment: .leading, spacing: 16) {
            if editingTask == nil {
                quickTemplatesBar
            }
            nameField
            instructionsField
        }
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var quickTemplatesBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("scheduled.sheet.templates")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("scheduled.sheet.templates.hint")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }

            HStack(spacing: 6) {
                ForEach(quickTemplates) { tpl in
                    let isSelected = activeTemplateID == tpl.id
                    Button {
                        applyTemplate(tpl)
                    } label: {
                        Text(tpl.pillTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isSelected ? VeilTheme.accent : VeilTheme.secondaryText)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(isSelected ? VeilTheme.accent.opacity(0.45) : VeilTheme.border)
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var nameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("scheduled.field.name")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(trimmedName.isEmpty ? LocalizedStringKey("scheduled.field.required") : LocalizedStringKey("scheduled.field.filled"))
                    .font(.system(size: 12))
                    .foregroundStyle(trimmedName.isEmpty ? VeilTheme.secondaryText : VeilTheme.added)
                    .lineLimit(1)
            }

            TextField(String(localized: "scheduled.field.name.placeholder"), text: $name)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(VeilTheme.border))
                .accessibilityIdentifier("scheduled.field.name")
        }
    }

    private var instructionsField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("scheduled.field.instructions")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("scheduled.field.char_count \(instructions.count)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }

            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    if instructions.isEmpty {
                        Text("scheduled.field.instructions.placeholder")
                            .font(.system(size: 13))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $instructions)
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.primaryText)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("scheduled.field.instructions")
                }

                Divider().overlay(VeilTheme.separator.opacity(0.8))

                HStack(spacing: 8) {
                    Text("scheduled.field.instructions.hint")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if !instructions.isEmpty {
                        Button {
                            instructions = ""
                            activeTemplateID = ""
                        } label: {
                            Text("scheduled.action.clear")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(VeilTheme.sidebar.opacity(0.65))
            }
            .frame(maxHeight: .infinity)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .frame(maxHeight: .infinity)
    }

    private func applyTemplate(_ tpl: QuickTemplate) {
        activeTemplateID = tpl.id
        name = tpl.taskName
        instructions = tpl.instructions
        frequency = tpl.frequency
        timeOfDay = Self.defaultTime(hour: tpl.hour, minute: tpl.minute)
        weekdays = tpl.weekdays
        if tpl.frequency == .once {
            onceDate = Self.defaultTomorrow(hour: tpl.hour, minute: tpl.minute)
        }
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

    func clampRuntimeMode() {
        let modes = supportedModes
        if !modes.contains(runtimeMode) {
            runtimeMode = modes.contains(.autoAcceptEdits) ? .autoAcceptEdits : (modes.first ?? .supervised)
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        let rule = effectiveRule
        let nameToSave = trimmedName
        let instructionsToSave = trimmedInstructions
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
                req.name = nameToSave
                req.instructions = instructionsToSave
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
                req.name = nameToSave
                req.instructions = instructionsToSave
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

    static func defaultTime(hour: Int, minute: Int) -> Date {
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return Calendar.current.date(from: comps) ?? Date()
    }

    static func defaultTomorrow(hour: Int, minute: Int) -> Date {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: tomorrow)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return Calendar.current.date(from: comps) ?? tomorrow
    }
}
