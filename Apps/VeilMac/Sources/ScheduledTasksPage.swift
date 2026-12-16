import SwiftUI
import UserNotifications
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// ChatGPT-style "Scheduled" hub page: manages active ("Scheduled"), paused, and completed tasks,
/// provides hover pencil/pause/delete actions, starter templates, and first-task notification prompts.
struct ScheduledTasksPage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    private enum FilterTab: String, CaseIterable {
        case all, active, paused, completed
    }

    @State private var filter: FilterTab = .all
    @State private var query = ""
    @State private var pausedExpanded = true
    @State private var completedExpanded = false
    @State private var deletingTask: VPScheduledTask?
    @State private var showingTriggerSheet = false
    @AppStorage("scheduled.project_filter") private var projectFilter = ""
    @AppStorage("scheduled.dismiss_notify_banner") private var dismissedNotifyBanner = false

    private var store: ScheduledTasksStore { host.schedules }

    private func matchesFilters(_ task: VPScheduledTask) -> Bool {
        if !projectFilter.isEmpty, task.projectID != projectFilter {
            return false
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        if task.name.localizedCaseInsensitiveContains(q) { return true }
        if task.instructions.localizedCaseInsensitiveContains(q) { return true }
        if ScheduleFormatter.cadenceSummary(task.rule).localizedCaseInsensitiveContains(q) { return true }
        return false
    }

    private var activeTasks: [VPScheduledTask] { store.activeTasks.filter(matchesFilters) }
    private var pausedTasks: [VPScheduledTask] { store.pausedTasks.filter(matchesFilters) }
    private var completedTasks: [VPScheduledTask] { store.completedTasks.filter(matchesFilters) }
    private var hasAnyTasksOnHost: Bool { !store.allTasks.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: NavigationSymbol.scheduled), title: "scheduled.title")
            } trailing: {
                HStack(spacing: 8) {
                    if !host.shell.projects.isEmpty {
                        projectMenu
                    }
                    Button {
                        showingTriggerSheet = true
                    } label: {
                        Label("scheduled.trigger_event", systemImage: "bolt.horizontal")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                    .accessibilityIdentifier("scheduled.trigger_event")
                    Button {
                        openNewTask()
                    } label: {
                        Label("scheduled.new_task", systemImage: "plus")
                    }
                    .buttonStyle(PrimaryCapsuleStyle())
                    .disabled(host.connection != .connected)
                    .accessibilityIdentifier("scheduled.new_task")
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    pageHeroHeader

                    if shouldShowNotificationBanner {
                        notificationPermissionBanner
                    }

                    if !hasAnyTasksOnHost {
                        emptyStateView
                    } else {
                        filterToolbar
                        tasksContent
                    }
                }
                .frame(maxWidth: 780, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 16)
                .padding(.bottom, 36)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.automatic)
        }
        .onAppear {
            clearStaleProjectFilter()
            host.notifier.refreshAuthorization()
        }
        .onChange(of: host.shell.projects.keys.sorted()) { clearStaleProjectFilter() }
        .alert(
            "scheduled.delete.confirm_title",
            isPresented: Binding(get: { deletingTask != nil }, set: { if !$0 { deletingTask = nil } }),
            presenting: deletingTask
        ) { task in
            Button("scheduled.action.delete", role: .destructive) {
                deletingTask = nil
                Task { _ = await host.deleteScheduledTask(id: task.id) }
            }
            Button("action.cancel", role: .cancel) {
                deletingTask = nil
            }
        } message: { task in
            Text("scheduled.delete.confirm_message \(task.name)")
        }
        .sheet(isPresented: $showingTriggerSheet) {
            TriggerSheet(initialProjectID: projectFilter.isEmpty ? nil : projectFilter)
        }
    }

    // MARK: - Header & Banners

    private var pageHeroHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("scheduled.heading")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text("scheduled.subtitle")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            Spacer(minLength: 12)
        }
    }

    private var shouldShowNotificationBanner: Bool {
        guard !dismissedNotifyBanner else { return false }
        return host.notificationStatus == .notDetermined || host.notificationStatus == .denied
    }

    private var notificationPermissionBanner: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(decorative: "scheduleNotification")
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text("scheduled.notify_banner.title")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("scheduled.notify_banner.desc")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if host.notificationStatus == .notDetermined {
                Button("settings.notifications.enable") {
                    Task { await host.notifier.requestAuthorization() }
                }
                .buttonStyle(SecondaryCapsuleStyle())
            } else if host.notificationStatus == .denied {
                Button("settings.notifications.open_system") {
                    NotificationSettings.openSystemSettings()
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }

            Button {
                dismissedNotifyBanner = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Filter Toolbar

    private var filterToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                filterPill(.all, title: "scheduled.filter.all", count: activeTasks.count + pausedTasks.count + completedTasks.count)
                filterPill(.active, title: "scheduled.section.scheduled", count: activeTasks.count)
                filterPill(.paused, title: "scheduled.section.paused", count: pausedTasks.count)
                filterPill(.completed, title: "scheduled.section.completed", count: completedTasks.count)
            }

            Spacer(minLength: 12)

            mcpSearchField(text: $query, placeholder: "scheduled.search.placeholder")
                .frame(width: 220)
        }
    }

    private func filterPill(_ tab: FilterTab, title: LocalizedStringKey, count: Int) -> some View {
        let selected = filter == tab
        return Button {
            filter = tab
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.tertiaryText)
                }
            }
            .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(selected ? VeilTheme.rowSelected : Color.clear, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? VeilTheme.border : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Sections & Rows

    @ViewBuilder
    private var tasksContent: some View {
        let noMatches = activeTasks.isEmpty && pausedTasks.isEmpty && completedTasks.isEmpty
        if noMatches {
            Text("scheduled.search.no_match")
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 36)
        } else {
            switch filter {
            case .all:
                taskSection(
                    title: "scheduled.section.scheduled",
                    tasks: activeTasks,
                    emptyText: "scheduled.section.scheduled.empty",
                    collapsible: false,
                    expanded: .constant(true)
                )
                if !pausedTasks.isEmpty {
                    taskSection(
                        title: "scheduled.section.paused",
                        tasks: pausedTasks,
                        emptyText: nil,
                        collapsible: true,
                        expanded: $pausedExpanded
                    )
                }
                if !completedTasks.isEmpty {
                    taskSection(
                        title: "scheduled.section.completed",
                        tasks: completedTasks,
                        emptyText: nil,
                        collapsible: true,
                        expanded: $completedExpanded
                    )
                }
            case .active:
                flatTaskList(activeTasks, emptyKey: "scheduled.section.scheduled.empty")
            case .paused:
                flatTaskList(pausedTasks, emptyKey: "scheduled.section.paused.empty")
            case .completed:
                flatTaskList(completedTasks, emptyKey: "scheduled.section.completed.empty")
            }
        }
    }

    private func flatTaskList(_ list: [VPScheduledTask], emptyKey: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if list.isEmpty {
                Text(emptyKey)
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ForEach(list, id: \.id) { task in
                    ScheduledTaskRow(
                        task: task,
                        onOpen: { openTask(task) },
                        onEdit: { window.scheduledTaskEditor = .edit(task) },
                        onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(task) } },
                        onRunNow: { runNow(task) },
                        onDelete: { deletingTask = task }
                    )
                }
            }
        }
    }

    private func taskSection(
        title: LocalizedStringKey,
        tasks: [VPScheduledTask],
        emptyText: LocalizedStringKey?,
        collapsible: Bool,
        expanded: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if collapsible {
                Button {
                    expanded.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Text(verbatim: "\(tasks.count)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .accessibilityAddTraits(.isHeader)
                    if !tasks.isEmpty {
                        Text(verbatim: "\(tasks.count)")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    Spacer()
                }
            }

            if expanded.wrappedValue {
                if tasks.isEmpty, let emptyText {
                    Text(emptyText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 4)
                } else {
                    VStack(spacing: 8) {
                        ForEach(tasks, id: \.id) { task in
                            ScheduledTaskRow(
                                task: task,
                                onOpen: { openTask(task) },
                                onEdit: { window.scheduledTaskEditor = .edit(task) },
                                onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(task) } },
                                onRunNow: { runNow(task) },
                                onDelete: { deletingTask = task }
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Empty State & Starter Templates

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(spacing: 8) {
                Image(decorative: "scheduleCalendar")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 80, height: 80)
                Text("scheduled.empty.title")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("scheduled.empty.description")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 480)
                Button {
                    openNewTask()
                } label: {
                    Label("scheduled.new_task", systemImage: "plus")
                }
                .buttonStyle(PrimaryCapsuleStyle())
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)

            VStack(alignment: .leading, spacing: 10) {
                Text("scheduled.templates.heading")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .accessibilityAddTraits(.isHeader)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                    starterTemplateCard(
                        icon: "scheduleHealth",
                        titleKey: "scheduled.template.health.title",
                        descKey: "scheduled.template.health.desc",
                        promptKey: "scheduled.template.health.prompt",
                        rule: .with { $0.frequency = .daily; $0.hour = 9; $0.minute = 0 }
                    )
                    starterTemplateCard(
                        icon: "scheduleWeekly",
                        titleKey: "scheduled.template.weekly.title",
                        descKey: "scheduled.template.weekly.desc",
                        promptKey: "scheduled.template.weekly.prompt",
                        rule: .with { $0.frequency = .weekly; $0.weekdays = [5]; $0.hour = 17; $0.minute = 0 }
                    )
                    starterTemplateCard(
                        icon: "scheduleTodo",
                        titleKey: "scheduled.template.todo.title",
                        descKey: "scheduled.template.todo.desc",
                        promptKey: "scheduled.template.todo.prompt",
                        rule: .with { $0.frequency = .weekly; $0.weekdays = [1]; $0.hour = 10; $0.minute = 0 }
                    )
                    starterTemplateCard(
                        icon: "scheduleOnce",
                        titleKey: "scheduled.template.once.title",
                        descKey: "scheduled.template.once.desc",
                        promptKey: "scheduled.template.once.prompt",
                        rule: tomorrowOnceRule(hour: 10, minute: 0)
                    )
                }
            }
        }
    }

    private func starterTemplateCard(
        icon: String,
        titleKey: String.LocalizationValue,
        descKey: String.LocalizationValue,
        promptKey: String.LocalizationValue,
        rule: VPScheduleRule
    ) -> some View {
        let title = String(localized: titleKey)
        let desc = String(localized: descKey)
        let prompt = String(localized: promptKey)
        return Button {
            window.scheduledTaskEditor = .create(
                threadID: nil,
                projectID: projectFilter.isEmpty ? nil : projectFilter,
                presetName: title,
                presetInstructions: prompt,
                presetRule: rule
            )
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(decorative: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Spacer(minLength: 0)
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .accessibilityHidden(true)
                }
                Text(verbatim: desc)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Image(systemName: "clock")
                        .accessibilityHidden(true)
                    Text(verbatim: ScheduleFormatter.cadenceSummary(rule))
                }
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.top, 4)
            }
            .multilineTextAlignment(.leading)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(TemplateButtonStyle())
    }

    private struct TemplateButtonStyle: ButtonStyle {
        @State private var hovering = false

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            configuration.label
                .background(configuration.isPressed ? VeilTheme.rowSelected : VeilTheme.surface, in: shape)
                .overlay(shape.strokeBorder(hovering ? VeilTheme.accent : VeilTheme.border))
                .onHover { hovering = $0 }
        }
    }

    // MARK: - Helpers

    private var projectMenu: some View {
        let projects = host.shell.projects.values.sorted {
            $0.displayName(in: host.shell.projects).localizedStandardCompare($1.displayName(in: host.shell.projects)) == .orderedAscending
        }
        let selectedProject = host.shell.projects[projectFilter]
        return Menu {
            Picker(selection: $projectFilter) {
                Text("board.project.all").tag("")
                ForEach(projects, id: \.id) { project in
                    Text(verbatim: project.displayName(in: host.shell.projects)).tag(project.id)
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(
                icon: projectFilter.isEmpty ? "square.stack" : "folder",
                text: selectedProject?.displayName(in: host.shell.projects) ?? String(localized: "board.project.all")
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help(selectedProject.map { Text(verbatim: $0.rootPath) } ?? Text("board.project"))
    }

    private func clearStaleProjectFilter() {
        if !projectFilter.isEmpty, host.shell.hasSnapshot, host.shell.projects[projectFilter] == nil {
            projectFilter = ""
        }
    }

    private func openNewTask() {
        window.scheduledTaskEditor = .create(
            threadID: nil,
            projectID: projectFilter.isEmpty ? nil : projectFilter
        )
    }

    private func openTask(_ task: VPScheduledTask) {
        if !task.threadID.isEmpty {
            window.go(.thread(task.threadID))
        } else {
            window.scheduledTaskEditor = .edit(task)
        }
    }

    private func runNow(_ task: VPScheduledTask) {
        Task {
            if let response = await host.runScheduledTaskNow(id: task.id), !response.threadID.isEmpty {
                window.go(.thread(response.threadID))
            }
        }
    }

    private func tomorrowOnceRule(hour: Int, minute: Int) -> VPScheduleRule {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date().addingTimeInterval(86_400)
        var comps = cal.dateComponents([.year, .month, .day], from: tomorrow)
        comps.hour = hour; comps.minute = minute; comps.second = 0
        let target = cal.date(from: comps) ?? tomorrow
        return .with {
            $0.frequency = .once
            $0.hour = UInt32(hour)
            $0.minute = UInt32(minute)
            $0.startAtMs = Int64((target.timeIntervalSince1970 * 1000).rounded())
        }
    }
}

// MARK: - Individual Task Row (ChatGPT Hover Edit / Pause / Delete Controls)

private struct ScheduledTaskRow: View {
    @Environment(HostStore.self) private var host
    let task: VPScheduledTask
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onTogglePause: () -> Void
    let onRunNow: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    private var iconName: String {
        switch task.status {
        case .paused: "pause.circle.fill"
        case .completed: "checkmark.circle.fill"
        default: NavigationSymbol.scheduled
        }
    }

    private var iconTint: Color {
        switch task.status {
        case .paused: VeilTheme.warning
        case .completed: VeilTheme.added
        default: VeilTheme.accent
        }
    }

    private var providerInstance: VPProviderInstance? {
        if !task.selection.instanceID.isEmpty, let inst = host.shell.providers[task.selection.instanceID] {
            return inst
        }
        if !task.threadID.isEmpty, let thr = host.shell.threads[task.threadID] {
            return host.shell.providers[thr.selection.instanceID]
        }
        return nil
    }

    private var project: VPProject? {
        guard !task.projectID.isEmpty else { return nil }
        return host.shell.projects[task.projectID]
    }

    var body: some View {
        HStack(alignment: .center, spacing: 13) {
            Button(action: onOpen) {
                HStack(alignment: .center, spacing: 13) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(iconTint.opacity(0.12))
                            .frame(width: 38, height: 38)
                        if task.lastRunOutcome == .running {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: iconName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(iconTint)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Text(verbatim: task.name)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)

                            if task.status == .paused {
                                rowBadge(text: ScheduleFormatter.pauseReasonLabel(task.pauseReason), tint: VeilTheme.warning)
                            } else if task.lastRunOutcome == .failed {
                                rowBadge(text: String(localized: "scheduled.badge.last_failed"), tint: VeilTheme.danger)
                            } else if task.lastRunOutcome == .running {
                                rowBadge(text: VeilLabels.string("schedule.status.running"), tint: VeilTheme.badge)
                            }
                        }

                        HStack(spacing: 6) {
                            Text(verbatim: ScheduleFormatter.cadenceSummary(task.rule))
                            if let nextLine = ScheduleFormatter.nextRunLine(task) {
                                Text(verbatim: "·")
                                Text(verbatim: nextLine)
                            } else if let lastLine = ScheduleFormatter.lastRunLine(task) {
                                Text(verbatim: "·")
                                Text(verbatim: lastLine)
                            }
                            if let inst = providerInstance {
                                Text(verbatim: "·")
                                AgentLogo(inst.driver, size: 11)
                                Text(verbatim: VeilLabels.instance(inst))
                            }
                            if let project {
                                Text(verbatim: "·")
                                Text(verbatim: project.displayName(in: host.shell.projects))
                                    .help(Text(verbatim: project.rootPath))
                            }
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)

                        Text(verbatim: task.instructions)
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 2) {
                if hovering {
                    if !task.threadID.isEmpty {
                        rowIconButton(NavigationSymbol.threads, help: "scheduled.action.open_chat", action: onOpen)
                    }
                    rowIconButton("bolt.fill", help: "scheduled.action.run_now", action: onRunNow)
                    rowIconButton("pencil", help: "scheduled.action.edit", action: onEdit)
                    if task.status != .completed {
                        rowIconButton(
                            task.status == .paused ? "play.fill" : "pause.fill",
                            help: task.status == .paused ? "scheduled.action.resume" : "scheduled.action.pause",
                            action: onTogglePause
                        )
                    }
                    rowIconButton("trash", help: "scheduled.action.delete", tint: VeilTheme.danger, action: onDelete)
                }

                Menu {
                    menuActions
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(Text("topbar.actions"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(hovering ? VeilTheme.surfaceRaised : VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hovering ? VeilTheme.secondaryText.opacity(0.4) : VeilTheme.border)
        )
        .onHover { hovering = $0 }
        .contextMenu { menuActions }
    }

    @ViewBuilder
    private var menuActions: some View {
        if !task.threadID.isEmpty {
            Button("scheduled.action.open_chat", action: onOpen)
        }
        Button("scheduled.action.run_now", action: onRunNow)
        Button("scheduled.action.edit", action: onEdit)
        if task.status != .completed {
            Button(task.status == .paused ? "scheduled.action.resume" : "scheduled.action.pause", action: onTogglePause)
        }
        Divider()
        Button("scheduled.action.delete", role: .destructive, action: onDelete)
    }

    private func rowIconButton(_ icon: String, help: LocalizedStringKey, tint: Color = VeilTheme.secondaryText, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 6))
        .help(Text(help))
        .accessibilityLabel(Text(help))
    }

    private func rowBadge(text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}
