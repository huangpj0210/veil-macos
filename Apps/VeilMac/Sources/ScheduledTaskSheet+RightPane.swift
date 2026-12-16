import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ScheduledTaskSheet {
    var rightPane: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 18) {
                scheduleSection
                executionContextSection
                upcomingRunsCard
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }

    // MARK: - Schedule Section

    private var scheduleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("scheduled.field.schedule")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text(verbatim: TimeZone.current.identifier)
                    .font(.system(size: 11, weight: .medium).monospaced())
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
            }

            frequencyMatrix

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("scheduled.field.time")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    DatePicker(
                        "scheduled.field.time",
                        selection: $timeOfDay,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                quickTimeRow

                if frequency != .daily {
                    Divider().overlay(VeilTheme.separator.opacity(0.75))

                    switch frequency {
                    case .once:
                        onceDateRow
                    case .weekly:
                        weekdayPickerSection
                    case .monthly:
                        monthDayPickerRow
                    case .annually:
                        annualDatePickerRow
                    case .custom:
                        customRepeatPanel
                    default:
                        EmptyView()
                    }
                }
            }
            .padding(12)
            .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private var frequencyMatrix: some View {
        let items: [(freq: VPScheduleFrequency, title: LocalizedStringKey)] = [
            (.once, LocalizedStringKey("scheduled.freq.once")),
            (.daily, LocalizedStringKey("scheduled.freq.daily")),
            (.weekly, LocalizedStringKey("scheduled.freq.weekly")),
            (.monthly, LocalizedStringKey("scheduled.freq.monthly")),
            (.annually, LocalizedStringKey("scheduled.freq.annually")),
            (.custom, LocalizedStringKey("scheduled.freq.custom")),
        ]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
            ForEach(items, id: \.freq.rawValue) { item in
                let selected = frequency == item.freq
                Button {
                    frequency = item.freq
                } label: {
                    Text(item.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : VeilTheme.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6.5)
                        .background(
                            selected ? VeilTheme.accent : VeilTheme.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(selected ? VeilTheme.accent : VeilTheme.border)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var quickTimeRow: some View {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: timeOfDay)
        return HStack(spacing: 6) {
            ForEach([9, 12, 18, 22], id: \.self) { hour in
                let selected = comps.hour == hour && comps.minute == 0
                Button {
                    timeOfDay = Self.defaultTime(hour: hour, minute: 0)
                } label: {
                    Text(verbatim: Self.quickTimeLabel(hour))
                        .font(.system(size: 12, weight: selected ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(selected ? VeilTheme.accent : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            selected ? VeilTheme.accent.opacity(0.12) : VeilTheme.surface,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(selected ? VeilTheme.accent.opacity(0.45) : VeilTheme.border)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var onceDateRow: some View {
        HStack(spacing: 8) {
            Text("scheduled.field.date")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 8)
            DatePicker(
                "scheduled.field.date",
                selection: $onceDate,
                displayedComponents: .date
            )
            .labelsHidden()
            .controlSize(.small)
        }
    }

    private var weekdayPickerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("scheduled.field.weekdays")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)

                Spacer(minLength: 6)

                Button {
                    weekdays = [1, 2, 3, 4, 5]
                } label: {
                    Text("scheduled.weekdays.workdays")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(weekdays == [1, 2, 3, 4, 5] ? VeilTheme.accent : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                }
                .buttonStyle(.plain)

                Button {
                    weekdays = [6, 7]
                } label: {
                    Text("scheduled.weekdays.weekends")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(weekdays == [6, 7] ? VeilTheme.accent : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
                }
                .buttonStyle(.plain)
            }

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
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(selected ? VeilTheme.accent : VeilTheme.surface, in: Circle())
                            .overlay(Circle().strokeBorder(selected ? VeilTheme.accent : VeilTheme.border))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: ScheduleFormatter.weekdayShortLabel(iso)))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var monthDayPickerRow: some View {
        HStack(spacing: 8) {
            Text("scheduled.field.day_of_month")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 8)
            Picker("scheduled.field.day_of_month", selection: $monthDay) {
                ForEach(1...31, id: \.self) { day in
                    Text(verbatim: "\(day)").tag(day)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 80)
        }
    }

    private var annualDatePickerRow: some View {
        HStack(spacing: 8) {
            Text("scheduled.field.month")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
            Picker("scheduled.field.month", selection: $annualMonth) {
                ForEach(1...12, id: \.self) { m in
                    Text(verbatim: "\(m)").tag(m)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 72)

            Spacer(minLength: 8)

            Text("scheduled.field.day_of_month")
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
            Picker("scheduled.field.day_of_month", selection: $monthDay) {
                ForEach(1...31, id: \.self) { d in
                    Text(verbatim: "\(d)").tag(d)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 72)
        }
    }

    private var customRepeatPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("scheduled.custom.repeat_every")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Stepper(value: $customInterval, in: 1...99) {
                    Text(verbatim: "\(customInterval)")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .frame(minWidth: 22, alignment: .trailing)
                }
                .controlSize(.small)

                Picker("scheduled.custom.unit", selection: $customUnit) {
                    Text("scheduled.unit.day").tag(VPScheduleUnit.day)
                    Text("scheduled.unit.week").tag(VPScheduleUnit.week)
                    Text("scheduled.unit.month").tag(VPScheduleUnit.month)
                    Text("scheduled.unit.year").tag(VPScheduleUnit.year)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 96)
            }

            if customUnit == .week {
                weekdayPickerSection
            } else if customUnit == .month {
                monthDayPickerRow
            } else if customUnit == .year {
                annualDatePickerRow
            }

            HStack(spacing: 8) {
                Toggle(isOn: $useStartAnchor) {
                    Text("scheduled.custom.start_date")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }
                .controlSize(.small)

                Spacer(minLength: 8)

                if useStartAnchor {
                    DatePicker("scheduled.custom.start_date", selection: $startAnchorDate, displayedComponents: .date)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                Text("scheduled.custom.ends")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Picker("scheduled.custom.ends", selection: $endKind) {
                    Text("scheduled.end.never").tag(VPScheduleEndKind.never)
                    Text("scheduled.end.on_date").tag(VPScheduleEndKind.onDate)
                    Text("scheduled.end.after_count").tag(VPScheduleEndKind.afterCount)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 148)
            }

            if endKind == .onDate {
                HStack {
                    Spacer(minLength: 0)
                    DatePicker("scheduled.end.on_date", selection: $endDate, displayedComponents: .date)
                        .labelsHidden()
                        .controlSize(.small)
                }
            } else if endKind == .afterCount {
                HStack {
                    Spacer(minLength: 0)
                    Stepper(value: $maxOccurrences, in: 1...365) {
                        Text("scheduled.end.occurrences \(maxOccurrences)")
                            .font(.system(size: 12).monospacedDigit())
                            .lineLimit(1)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - Execution Context

    private var executionContextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("scheduled.field.execution")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)

            if !linkedThreadID.isEmpty, let threadSummary = host.shell.threads[linkedThreadID] {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Image(systemName: "bubble.left.and.bubble.right")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.accent)
                        Text("scheduled.linked_thread \(VeilLabels.title(threadSummary))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }

                    Divider().overlay(VeilTheme.separator.opacity(0.75))

                    HStack(spacing: 8) {
                        Text("scheduled.keep_in_thread")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Toggle("", isOn: $keepLinkedToThread)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                .padding(12)
                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))
            }

            if linkedThreadID.isEmpty || !keepLinkedToThread {
                VStack(alignment: .leading, spacing: 11) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("scheduled.field.agent_model")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        agentModelMenu
                    }

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("scheduled.field.project")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                            projectPickerMenu
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if project?.isGitRepo == true {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("scheduled.field.workspace")
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                                workspacePickerMenu
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("scheduled.field.runtime_mode")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        runtimeModeSegmentedControl
                    }
                }
                .padding(12)
                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))
            }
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
            fieldMenuLabel(text: label) {
                if let driver = provider?.driver {
                    AgentLogo(driver, size: 13)
                } else {
                    Image(systemName: "cpu")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }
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
                    Text(verbatim: p.displayName(in: host.shell.projects)).tag(p.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            let label = project?.displayName(in: host.shell.projects) ?? String(localized: "new.project.scratch")
            fieldMenuLabel(text: label) {
                Image(systemName: projectID.isEmpty ? "tray" : "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(project.map { Text(verbatim: $0.rootPath) } ?? Text("new.project.scratch"))
    }

    private var workspacePickerMenu: some View {
        Menu {
            Picker(selection: $worktree) {
                Label("new.workspace.main", systemImage: "laptopcomputer").tag(false)
                Label("new.workspace.worktree", systemImage: "arrow.triangle.branch").tag(true)
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            let label = String(localized: worktree ? "new.workspace.worktree" : "new.workspace.main")
            fieldMenuLabel(text: label) {
                Image(systemName: worktree ? "arrow.triangle.branch" : "laptopcomputer")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    private var runtimeModeSegmentedControl: some View {
        HStack(spacing: 4) {
            ForEach(supportedModes, id: \.self) { mode in
                let selected = runtimeMode == mode
                Button {
                    runtimeMode = mode
                } label: {
                    Text(verbatim: VeilLabels.mode(mode))
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : VeilTheme.secondaryText)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(
                            selected ? VeilTheme.accent : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func fieldMenuLabel<Leading: View>(text: String, @ViewBuilder leading: () -> Leading) -> some View {
        HStack(spacing: 7) {
            leading()
            Text(verbatim: text)
                .font(.system(size: 12))
                .foregroundStyle(VeilTheme.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(VeilTheme.tertiaryText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Upcoming Runs Preview Card

    @ViewBuilder
    private var upcomingRunsCard: some View {
        if onceIsInPast {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.warning)
                Text("scheduled.validation.past_time")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.warning)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(VeilTheme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.warning.opacity(0.45)))
        } else {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(VeilTheme.added)
                        .frame(width: 7, height: 7)
                    Text(verbatim: ScheduleFormatter.cadenceSummary(effectiveRule))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text("scheduled.preview.upcoming")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                }

                Divider().overlay(VeilTheme.separator.opacity(0.75))

                if upcomingRuns.isEmpty {
                    Text("scheduled.preview.no_upcoming")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                } else {
                    VStack(spacing: 5) {
                        ForEach(Array(upcomingRuns.enumerated()), id: \.offset) { idx, runDate in
                            let millis = Int64((runDate.timeIntervalSince1970 * 1000).rounded())
                            HStack(spacing: 8) {
                                Text("scheduled.preview.run_index \(idx + 1)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if let formatted = ScheduleFormatter.timestampText(millis: millis) {
                                    Text(verbatim: formatted)
                                        .font(.system(size: 12).monospacedDigit())
                                        .foregroundStyle(VeilTheme.primaryText)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
            .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(VeilTheme.border))
        }
    }

    private static func quickTimeLabel(_ hour: Int) -> String {
        let prefix = hour < 10 ? "0" : ""
        return "\(prefix)\(hour):00"
    }
}
