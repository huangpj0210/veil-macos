import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// 5-column responsive Board Tasks view (MA-81 ~ MA-85).
/// Columns: Todo, In Progress, Needs You, Awaiting Review, Done (with expandable Cancelled footer).
struct TaskBoardView: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    @Binding var projectFilter: String
    @Binding var selectedTaskID: String?
    @AppStorage("board.task.assignee") private var assigneeFilter = ""
    @AppStorage("board.task.query") private var searchQuery = ""

    @State private var terminalTasks: [VPTaskSummary] = []
    @State private var showNewTaskSheet = false
    @State private var showCancelled = false
    @State private var manuallyExpanded: Set<TaskBoardColumn> = []
    @State private var archivingDone = false
    @State private var createdTaskNotice: CreatedTaskNotice?

    private struct CreatedTaskNotice: Equatable {
        let taskID: String
        let projectID: String
        let assigneeName: String
        let started: Bool
    }

    private var filter: TaskBoardFilter {
        TaskBoardFilter(projectID: projectFilter, assigneeFilter: assigneeFilter, query: searchQuery)
    }

    private var plan: TaskPlan {
        TaskPlan.build(
            activeTasks: Array(host.shell.tasks.values),
            terminalTasks: terminalTasks,
            filter: filter
        )
    }

    private var activeTaskSignature: String {
        host.shell.tasks.values.map { "\($0.id):\($0.stage.rawValue):\($0.updatedAtMs)" }.sorted().joined(separator: "|")
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar

            if let createdTaskNotice {
                createdTaskBanner(createdTaskNotice)
            }

            GeometryReader { geometry in
                let detailWidth: CGFloat = 420
                let layout = TaskBoardLayout.compute(
                    availableWidth: geometry.size.width,
                    hasSelectedDetail: selectedTaskID != nil,
                    detailWidth: detailWidth
                )
                let currentPlan = plan
                ZStack(alignment: .trailing) {
                    HStack(spacing: 0) {
                        GeometryReader { board in
                            boardColumns(plan: currentPlan, layout: layout, width: board.size.width, height: board.size.height)
                        }

                        if layout.showsSideBySideDetail, let taskID = selectedTaskID {
                            Divider()
                            TaskDetailView(
                                taskID: taskID,
                                presentation: .sidePanel,
                                onClose: { selectedTaskID = nil },
                                onOpenTask: { selectedTaskID = $0 }
                            )
                            .frame(width: detailWidth)
                            .frame(maxHeight: .infinity)
                        }
                    }

                    // Narrow-window overlay drawer (MA-85).
                    if !layout.showsSideBySideDetail, let taskID = selectedTaskID {
                        Color.black.opacity(0.18)
                            .ignoresSafeArea()
                            .onTapGesture { selectedTaskID = nil }
                        TaskDetailView(
                            taskID: taskID,
                            presentation: .sidePanel,
                            onClose: { selectedTaskID = nil },
                            onOpenTask: { selectedTaskID = $0 }
                        )
                        .frame(width: min(460, max(340, geometry.size.width - 40)))
                        .frame(maxHeight: .infinity)
                        .background(VeilTheme.background)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(VeilTheme.separator).frame(width: 1)
                        }
                        .shadow(color: .black.opacity(0.22), radius: 18, x: -4)
                        .transition(.move(edge: .trailing))
                    }
                }
            }
        }
        .onAppear { applyPendingMemberFilter() }
        .onChange(of: window.boardMemberFilterID) { applyPendingMemberFilter() }
        .onChange(of: projectFilter) {
            selectedTaskID = nil
            showCancelled = false
            manuallyExpanded.removeAll()
            createdTaskNotice = nil
        }
        .onChange(of: assigneeFilter) {
            createdTaskNotice = nil
            reconcileSelectionForFilterChange()
        }
        .onChange(of: searchQuery) {
            createdTaskNotice = nil
            reconcileSelectionForFilterChange()
        }
        .onChange(of: showNewTaskSheet) { _, isPresented in
            if isPresented {
                createdTaskNotice = nil
            }
        }
        .task(id: "\(host.connection)-\(host.taskRevision)-\(activeTaskSignature)") {
            await loadTerminalTasks()
        }
        .sheet(isPresented: $showNewTaskSheet) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("board.new_task.title")
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Button { showNewTaskSheet = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(HoverHighlightStyle())
                }
                LaunchComposerView(
                    source: .with { $0.kind = .board },
                    initialProject: projectFilter.isEmpty ? nil : projectFilter,
                    forceTaskIntent: true,
                    defaultSaveAsTodo: true
                ) { outcome in
                    if case let .task(taskID, _, assigneeName, started) = outcome {
                        let resolvedProjectID = host.shell.tasks[taskID]?.projectID ?? window.launchDraft.projectID
                        createdTaskNotice = CreatedTaskNotice(
                            taskID: taskID,
                            projectID: resolvedProjectID,
                            assigneeName: assigneeName,
                            started: started
                        )
                    }
                    showNewTaskSheet = false
                }
            }
            .padding(20)
            .frame(width: 620)
            .environment(host)
            .environment(window)
        }
    }

    // MARK: Filter Bar (MA-83)

    private var filterBar: some View {
        HStack(spacing: 8) {
            assigneeMenu
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
                TextField("board.search.placeholder", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(width: 200, height: 26)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(VeilTheme.border))

            if !assigneeFilter.isEmpty || !searchQuery.isEmpty {
                Button("board.filter.clear") {
                    assigneeFilter = ""
                    searchQuery = ""
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.accent)
            }

            Spacer(minLength: 0)

            Button {
                showNewTaskSheet = true
            } label: {
                Label("board.new_task", systemImage: "plus")
            }
            .buttonStyle(PrimaryCapsuleStyle())
            .disabled(!host.isConnected)
        }
        .padding(.horizontal, TaskBoardLayout.gutter)
        .padding(.vertical, 8)
    }

    private func createdTaskBanner(_ notice: CreatedTaskNotice) -> some View {
        let projectName = projectDisplayName(for: notice.projectID)
        return HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(VeilTheme.added)
            if notice.started {
                Text("launch.dispatched \(notice.assigneeName)")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
            } else {
                Text("launch.saved_todo")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
            }
            Text(verbatim: "·")
                .foregroundStyle(VeilTheme.tertiaryText)
            HStack(spacing: 4) {
                Image(systemName: notice.projectID.isEmpty ? "tray" : "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(verbatim: projectName)
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button("task.action.details") {
                createdTaskNotice = nil
                window.presentedTaskID = notice.taskID
            }
            .buttonStyle(SecondaryCapsuleStyle())
            Button {
                createdTaskNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("action.close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
        .padding(.horizontal, TaskBoardLayout.gutter)
        .padding(.bottom, 6)
    }

    private func projectDisplayName(for projectID: String) -> String {
        if !projectID.isEmpty, let project = host.shell.projects[projectID] {
            return project.displayName(in: host.shell.projects)
        }
        return String(localized: "new.project.scratch")
    }

    private var assigneeMenu: some View {
        let members = host.team.members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let providers = ModelCatalog.ordered(host.shell.providers.values.filter(\.isReady))
        return Menu {
            Picker(selection: $assigneeFilter) {
                Text("board.assignee.all").tag("")
                if !members.isEmpty {
                    Divider()
                    ForEach(members, id: \.id) { m in
                        Text(verbatim: m.name).tag("member:\(m.id)")
                    }
                }
                if !providers.isEmpty {
                    Divider()
                    ForEach(providers, id: \.id) { p in
                        Text(verbatim: VeilLabels.instance(p)).tag("agent:\(p.id)")
                    }
                }
            } label: { EmptyView() }
            .pickerStyle(.inline)
        } label: {
            Chip(icon: "person", text: assigneeLabel)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var assigneeLabel: String {
        if assigneeFilter.hasPrefix("member:") {
            let id = String(assigneeFilter.dropFirst("member:".count))
            return host.team.member(id: id)?.name ?? String(localized: "board.assignee.all")
        }
        if assigneeFilter.hasPrefix("agent:") {
            let id = String(assigneeFilter.dropFirst("agent:".count))
            return host.shell.providers[id].map(VeilLabels.instance) ?? String(localized: "board.assignee.all")
        }
        return String(localized: "board.assignee.all")
    }

    // MARK: Columns & Responsive Strips (MA-81, MA-85)

    @ViewBuilder
    private func boardColumns(plan: TaskPlan, layout: TaskBoardLayout, width: CGFloat, height: CGFloat) -> some View {
        let content = HStack(alignment: .top, spacing: TaskBoardLayout.columnGap) {
            ForEach(TaskBoardColumn.allCases) { column in
                let isCollapsed = layout.collapsedColumns.contains(column) && !manuallyExpanded.contains(column)
                let tasks = plan.tasks(in: column)
                if isCollapsed {
                    collapsedStrip(column: column, count: tasks.count)
                } else {
                    expandedColumn(column: column, tasks: tasks, cancelled: column == .done ? plan.cancelled : [], canCollapse: layout.collapsedColumns.contains(column))
                }
            }
        }
        .padding(.horizontal, TaskBoardLayout.gutter)
        .padding(.top, 4)
        .padding(.bottom, TaskBoardLayout.gutter)

        if layout.requiresHorizontalScroll || !manuallyExpanded.isEmpty {
            ScrollView(.horizontal) {
                content.frame(minWidth: width, minHeight: height, maxHeight: height, alignment: .topLeading)
            }
            .scrollIndicators(.automatic)
        } else {
            content.frame(width: width, height: height, alignment: .topLeading)
        }
    }

    private func collapsedStrip(column: TaskBoardColumn, count: Int) -> some View {
        Button {
            manuallyExpanded.insert(column)
        } label: {
            VStack(spacing: 10) {
                Circle().fill(columnTint(column)).frame(width: 7, height: 7)
                Text(verbatim: "\(count)")
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                Text(columnTitle(column))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize()
                    .rotationEffect(.degrees(-90))
                    .frame(width: 24, height: 86)
                Spacer()
            }
            .padding(.vertical, 12)
            .frame(width: TaskBoardLayout.collapsedStripWidth)
            .frame(maxHeight: .infinity)
            .background(VeilTheme.sidebar, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(columnTitle(column)))
    }

    private func expandedColumn(column: TaskBoardColumn, tasks: [VPTaskSummary], cancelled: [VPTaskSummary], canCollapse: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(columnTint(column)).frame(width: 7, height: 7)
                Text(columnTitle(column))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Text(verbatim: "\(tasks.count)")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 0)
                if column == .todo {
                    Button { showNewTaskSheet = true } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .help(Text("board.new_task"))
                    .accessibilityLabel(Text("board.new_task"))
                } else if column == .done, !tasks.isEmpty {
                    Button("board.archive_all_done") {
                        archiveAllDone(tasks)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .disabled(archivingDone || !host.isConnected)
                }
                if canCollapse {
                    Button { manuallyExpanded.remove(column) } label: {
                        Image(systemName: "arrow.right.to.line.compact")
                            .font(.system(size: 10.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(height: 28)
            .padding(.horizontal, 8)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            ScrollView {
                LazyVStack(spacing: 8) {
                    if tasks.isEmpty && cancelled.isEmpty {
                        Text(columnEmpty(column))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    ForEach(tasks, id: \.id) { task in
                        TaskCardView(task: task, selected: selectedTaskID == task.id) {
                            selectedTaskID = task.id
                        }
                    }
                    if column == .done, !cancelled.isEmpty {
                        DisclosureGroup(isExpanded: $showCancelled) {
                            VStack(spacing: 8) {
                                ForEach(cancelled, id: \.id) { task in
                                    TaskCardView(task: task, selected: selectedTaskID == task.id) {
                                        selectedTaskID = task.id
                                    }
                                    .opacity(0.75)
                                }
                            }
                            .padding(.top, 6)
                        } label: {
                            Text("board.done.cancelled_count \(cancelled.count)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 8)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.automatic)
        }
        .padding(8)
        .frame(minWidth: TaskBoardLayout.minColumnWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VeilTheme.sidebar, in: RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous))
    }

    // MARK: Data Loading & Actions

    private func applyPendingMemberFilter() {
        if let memberID = window.boardMemberFilterID, !memberID.isEmpty {
            assigneeFilter = "member:\(memberID)"
            window.boardMemberFilterID = nil
        }
    }

    private func reconcileSelectionForFilterChange() {
        guard let selectedTaskID else { return }
        let currentPlan = plan
        let matchesFilter = TaskBoardColumn.allCases.contains { column in
            currentPlan.tasks(in: column).contains { $0.id == selectedTaskID }
        } || currentPlan.cancelled.contains { $0.id == selectedTaskID }
        if !matchesFilter {
            self.selectedTaskID = nil
        }
    }

    private func loadTerminalTasks() async {
        guard host.connection == .connected, !Task.isCancelled else { return }
        let res = await host.listTasks(VPTaskListRequest.with {
            $0.onlyTerminal = true
            $0.limit = 100
        })
        guard !Task.isCancelled else { return }
        if let res {
            terminalTasks = res.tasks
        }
    }

    private func archiveAllDone(_ tasks: [VPTaskSummary]) {
        guard !archivingDone else { return }
        archivingDone = true
        Task {
            defer { archivingDone = false }
            for task in tasks where !task.archived {
                _ = await host.archiveTask(id: task.id)
            }
            await loadTerminalTasks()
        }
    }

    private func columnTitle(_ column: TaskBoardColumn) -> LocalizedStringKey {
        switch column {
        case .todo: "task.stage.todo"
        case .inProgress: "task.stage.in_progress"
        case .needsYou: "task.stage.needs_you"
        case .awaitingReview: "task.stage.awaiting_review"
        case .done: "task.stage.done"
        }
    }

    private func columnEmpty(_ column: TaskBoardColumn) -> LocalizedStringKey {
        switch column {
        case .todo: "board.task.empty.todo"
        case .inProgress: "board.task.empty.in_progress"
        case .needsYou: "board.task.empty.needs_you"
        case .awaitingReview: "board.task.empty.awaiting_review"
        case .done: "board.task.empty.done"
        }
    }

    private func columnTint(_ column: TaskBoardColumn) -> Color {
        switch column {
        case .todo: VeilTheme.secondaryText
        case .inProgress: VeilTheme.accent
        case .needsYou: VeilTheme.warning
        case .awaitingReview: VeilTheme.badge
        case .done: VeilTheme.added
        }
    }
}
