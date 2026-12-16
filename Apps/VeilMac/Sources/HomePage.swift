import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MAC-22 ~ MAC-30: Single-column centered Home page (maxWidth 880, icon rail only).
/// Displays the summary and creation shortcuts above four stable-ordered sections:
/// Needs You, Awaiting Review, Continue Working, In Progress.
struct HomePage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var stablePlan: HomePlan?
    @AppStorage("guide.checklist") private var showGuide = true
    @AppStorage(MemberGuideProgress.acceptedKey) private var acceptedTask = ""

    private var guiding: Bool { showGuide && acceptedTask.isEmpty }

    private enum SectionAnchor: String {
        case needsYou, awaitingReview, continueWorking, inProgress
    }

    private var currentPlan: HomePlan {
        // ShellStore.model is deliberately observation-ignored. Track the actual inputs,
        // including provider readiness changes with identical provider IDs.
        let shell = host.shell
        _ = shell.hasSnapshot
        _ = shell.providers
        _ = shell.threads
        _ = shell.tasks
        _ = shell.counts
        return HomePlan.build(shell: shell.model, team: host.team.model, previous: stablePlan)
    }

    var body: some View {
        let plan = currentPlan
        let illustrated = !guiding && plan.isAllIdle && host.shell.hasSnapshot
        let recentOnly = !guiding && !plan.continueWorking.isEmpty
            && plan.needsYou.isEmpty && plan.awaitingReview.isEmpty && plan.inProgress.isEmpty
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: NavigationSymbol.home), title: "home.title")
            } trailing: {
                Menu {
                    Button("guide.steps") {
                        showGuide = true
                        acceptedTask = ""
                    }
                    .disabled(guiding)
                    Button("menu.onboarding") {
                        NotificationCenter.default.post(name: .veilShowOnboarding, object: nil)
                    }
                } label: {
                    Label("guide.title", systemImage: "book")
                        .foregroundStyle(VeilTheme.secondaryText)
                        .font(.system(size: 12.5, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        let height = geometry.size.height
                        let idleInset = min(270, max(40, (height - (illustrated ? 390 : 320)) * 0.40))
                        // Reserve room for all five recent threads so updates don't move the header.
                        let recentInset = min(168, max(22, (height - 560) * 0.40))
                        let headerLayout = geometry.size.width < 620
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                            : AnyLayout(HStackLayout(spacing: 16))
                        VStack(alignment: .leading, spacing: recentOnly ? 36 : 24) {
                            headerLayout {
                                headerBlock(plan: plan, proxy: proxy, centered: illustrated)
                                if !illustrated {
                                    if geometry.size.width >= 620 { Spacer(minLength: 0) }
                                    launchActions(plan: plan)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: illustrated ? .center : .leading)

                            if let outcome = window.homeLaunchConfirmation {
                                LaunchConfirmationBar(outcome: outcome) { window.homeLaunchConfirmation = nil }
                            }

                            if !plan.needsYou.isEmpty {
                                needsYouSection(plan.needsYou)
                                    .id(SectionAnchor.needsYou)
                            }
                            if !plan.awaitingReview.isEmpty {
                                awaitingReviewSection(plan.awaitingReview)
                                    .id(SectionAnchor.awaitingReview)
                            }
                            if !plan.continueWorking.isEmpty {
                                continueWorkingSection(plan.continueWorking, expanded: recentOnly)
                                    .id(SectionAnchor.continueWorking)
                            }
                            if !plan.inProgress.isEmpty {
                                inProgressSection(plan.inProgress)
                                    .id(SectionAnchor.inProgress)
                            }
                            if guiding, plan.memberGuide != .loading {
                                HomeMemberGuide(plan: plan) { showGuide = false }
                            } else if illustrated {
                                idleGuide(compact: geometry.size.width < 720)
                            }
                        }
                        .frame(maxWidth: (plan.isAllIdle || recentOnly) ? 780 : 880, alignment: .leading)
                        .padding(.horizontal, 32)
                        .padding(.top, plan.isAllIdle ? idleInset : (recentOnly ? recentInset : 22))
                        .padding(.bottom, 36)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .background(VeilTheme.background)
        .onDisappear { window.homeLaunchConfirmation = nil }
        .onChange(of: plan, initial: true) { stablePlan = plan }
    }

    // MARK: Greeting & Summary Line (MAC-23)

    private func launchActions(plan: HomePlan) -> some View {
        let draft = window.launchDraft
        let resume = draft.hasContent ? draft.effectiveIntent : nil
        let task = Button { window.openLaunchDraft(.task) } label: {
            Label(resume == .task ? "home.resume.task" : "home.new_task", systemImage: "checklist")
        }
        .help(Text("home.guide.task"))
        .accessibilityHint(Text("home.guide.task"))
        .accessibilityIdentifier("home.newTask")
        let thread = Button { window.openLaunchDraft(.thread) } label: {
            Label(resume == .thread ? "home.resume.thread" : "sidebar.new_thread", systemImage: "square.and.pencil")
        }
        .help(Text("home.guide.thread"))
        .accessibilityHint(Text("home.guide.thread"))
        .accessibilityIdentifier("home.newThread")

        // Keep the targets in the same place as progress changes. When the guide
        // already has an action, let it take precedence over starting another task.
        let emphasizeTask = resume == .task || (guiding && resume == nil
            && plan.memberGuide == .chooseMember && draft.assignee?.isMember != true)
        return HStack(spacing: 10) {
            if resume == .thread || (!guiding && resume == nil) {
                thread.buttonStyle(PrimaryCapsuleStyle())
            } else {
                thread.buttonStyle(SecondaryCapsuleStyle())
            }
            if emphasizeTask {
                task.buttonStyle(PrimaryCapsuleStyle())
            } else {
                task.buttonStyle(SecondaryCapsuleStyle())
            }
        }
        .fixedSize()
    }

    private func headerBlock(plan: HomePlan, proxy: ScrollViewProxy, centered: Bool) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 7) {
            Text(greetingKey)
                .font(.system(size: plan.isAllIdle ? 30 : 26, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)

            if plan.needsYouTotal == 0 && plan.awaitingReviewTotal == 0 && plan.inProgressTotal == 0 {
                idleSummary(plan.memberGuide)
                    .font(.system(size: 14))
                    .foregroundStyle(VeilTheme.secondaryText)
            } else {
                HStack(spacing: 8) {
                    if plan.needsYouTotal > 0 {
                        summaryLink("home.summary.needs_you \(plan.needsYouTotal)", tint: VeilTheme.warning) {
                            scrollTo(.needsYou, proxy: proxy)
                        }
                    }
                    if plan.needsYouTotal > 0 && (plan.awaitingReviewTotal > 0 || plan.inProgressTotal > 0) {
                        Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                    }
                    if plan.awaitingReviewTotal > 0 {
                        summaryLink("home.summary.awaiting_review \(plan.awaitingReviewTotal)", tint: VeilTheme.link) {
                            scrollTo(.awaitingReview, proxy: proxy)
                        }
                    }
                    if plan.awaitingReviewTotal > 0 && plan.inProgressTotal > 0 {
                        Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                    }
                    if plan.inProgressTotal > 0 {
                        summaryLink("home.summary.in_progress \(plan.inProgressTotal)", tint: VeilTheme.secondaryText) {
                            scrollTo(.inProgress, proxy: proxy)
                        }
                    }
                }
            }
        }
    }

    private func idleSummary(_ stage: HomePlan.MemberGuide) -> Text {
        guard guiding else { return Text("home.summary.idle") }
        switch stage {
        case .setUpAgent, .createMember:
            return Text("home.summary.setup")
        case .chooseMember:
            if let id = window.launchDraft.assignee?.memberID, let member = host.team.member(id: id),
               TeamPlan.isMemberAvailable(member, providers: host.shell.providers) {
                return Text("home.summary.assigned \(member.name)")
            }
            return Text("home.summary.guide")
        default:
            return Text("home.summary.idle")
        }
    }

    private func summaryLink(_ key: LocalizedStringKey, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(key)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }

    private func scrollTo(_ anchor: SectionAnchor, proxy: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            proxy.scrollTo(anchor, anchor: .top)
        }
    }

    private var greetingKey: LocalizedStringKey {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "home.greeting.morning" }
        if hour < 18 { return "home.greeting.afternoon" }
        return "home.greeting.evening"
    }

    // MARK: Section 1: Needs You (MAC-24)

    private func needsYouSection(_ items: [HomePlan.NeedsYouItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            homeSectionHeader("home.section.needs_you") {
                window.openBoard(activity: .needsYou)
            }
            VStack(spacing: 6) {
                ForEach(items) { item in
                    HomeNeedsYouRow(item: item, store: host.threadStore(for: item.thread.id))
                }
            }
        }
    }

    // MARK: Section 2: Awaiting Review (MAC-25)

    private func awaitingReviewSection(_ tasks: [VPTaskSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            homeSectionHeader("home.section.awaiting_review") {
                window.openBoard()
            }
            VStack(spacing: 6) {
                ForEach(tasks, id: \.id) { task in
                    Button { window.presentedTaskID = task.id } label: {
                        HStack(spacing: 10) {
                            if let member = TaskStageStyle.assigneeMember(for: task, host: host) {
                                MemberAvatarView(member.author, size: 24, animate: false)
                            } else {
                                Image(systemName: "checkmark.seal").foregroundStyle(VeilTheme.link)
                            }
                            Text(verbatim: task.title)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            Text(verbatim: TaskStageStyle.assigneeName(for: task, host: host))
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                            if task.hasCurrentDelivery && task.currentDelivery.changeStats.files > 0 {
                                let stats = task.currentDelivery.changeStats
                                HStack(spacing: 4) {
                                    Text("task.changes.files \(Int(stats.files))")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                    Text(verbatim: "+\(stats.additions)")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(VeilTheme.added)
                                    Text(verbatim: "−\(stats.deletions)")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(VeilTheme.removed)
                                }
                            }
                            if task.hasCurrentDelivery {
                                Text(TaskStageStyle.evidenceLabel(task.currentDelivery.evidenceLevel))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(TaskStageStyle.evidenceTint(task.currentDelivery.evidenceLevel))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(TaskStageStyle.evidenceTint(task.currentDelivery.evidenceLevel).opacity(0.12), in: Capsule())
                            }
                            Text(verbatim: TaskStageStyle.relativeTime(fromMs: task.deliveredAtMs > 0 ? task.deliveredAtMs : task.updatedAtMs))
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .frame(minWidth: 56, alignment: .trailing)
                            Label("task.action.review_delivery", systemImage: "arrow.up.right")
                                .labelStyle(.titleAndIcon)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(VeilTheme.link)
                                .fixedSize()
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: Section 3: Continue Working (MAC-26)

    private func continueWorkingSection(_ threads: [VPThreadSummary], expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            homeSectionHeader("home.section.continue_working") {
                window.showConversations()
            }
            VStack(spacing: 6) {
                ForEach(threads, id: \.id) { thread in
                    let project = host.shell.projects[thread.projectID]
                    Button { window.go(.thread(thread.id)) } label: {
                        HStack(alignment: .center, spacing: 12) {
                            AgentLogo(thread.driver, size: expanded ? 20 : 16)
                                .foregroundStyle(VeilTheme.secondaryText)
                                .frame(width: expanded ? 38 : 30, height: expanded ? 38 : 30)
                                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading, spacing: expanded ? 5 : 3) {
                                HStack(spacing: 6) {
                                    Text(verbatim: VeilLabels.title(thread))
                                        .font(.system(size: expanded ? 15 : 14, weight: .medium))
                                        .foregroundStyle(VeilTheme.primaryText)
                                        .lineLimit(1)
                                    if let project {
                                        Text(verbatim: project.displayName(in: host.shell.projects))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(VeilTheme.secondaryText)
                                            .lineLimit(1)
                                            .help(Text(verbatim: project.rootPath))
                                    }
                                }
                                if !thread.completionSummary.isEmpty {
                                    Text(verbatim: thread.completionSummary)
                                        .font(.system(size: expanded ? 13 : 12))
                                        .foregroundStyle(VeilTheme.secondaryText)
                                        .lineLimit(expanded ? 2 : 1)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(verbatim: TaskStageStyle.relativeTime(fromMs: thread.updatedAtMs))
                                .font(.system(size: 11.5))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .fixedSize()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, expanded ? 14 : 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: Section 4: In Progress (MAC-27)

    private func inProgressSection(_ tasks: [VPTaskSummary]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            homeSectionHeader("home.section.in_progress") {
                window.openBoard()
            }
            VStack(spacing: 6) {
                ForEach(tasks, id: \.id) { task in
                    Button {
                        if !task.threadID.isEmpty { window.go(.thread(task.threadID)) }
                        else { window.presentedTaskID = task.id }
                    } label: {
                        HStack(spacing: 10) {
                            if let member = TaskStageStyle.assigneeMember(for: task, host: host) {
                                MemberAvatarView(member.author, size: 18, animate: false)
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                            Text(verbatim: TaskStageStyle.assigneeName(for: task, host: host))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .frame(minWidth: 64, alignment: .leading)
                            Text(verbatim: task.title)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if task.subtaskTotal > 0 {
                                Text("home.subtask_progress \(Int(task.subtaskDone)) \(Int(task.subtaskTotal))")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            } else if let sub = TaskStageStyle.substateLabel(task.substate) {
                                Text(verbatim: sub)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            Text(verbatim: TaskStageStyle.elapsedText(fromMs: task.startedAtMs > 0 ? task.startedAtMs : task.createdAtMs))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .frame(minWidth: 46, alignment: .trailing)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 42)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: Empty Idle Guide (MAC-29, §1.1)

    private func idleGuide(compact: Bool) -> some View {
        let draft = window.launchDraft
        let resume = draft.hasContent ? draft.effectiveIntent : nil
        let layout = compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 16))
        return layout {
            HomeShortcut(image: "HomeThread", tint: .blue, compact: compact,
                         title: resume == .thread ? "home.resume.thread" : "sidebar.new_thread",
                         detail: "home.guide.thread") {
                window.openLaunchDraft(.thread)
            }
            .accessibilityIdentifier("home.newThread")
            HomeShortcut(image: "HomeTask", tint: .orange, compact: compact,
                         title: resume == .task ? "home.resume.task" : "home.new_task",
                         detail: "home.guide.task") {
                window.openLaunchDraft(.task)
            }
            .accessibilityIdentifier("home.newTask")
            HomeShortcut(image: "ChatWelcome", tint: .purple, compact: compact,
                         title: "team.chats", detail: "home.guide.team") {
                window.go(.chats(chatID: nil))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
    }

    private func homeSectionHeader(_ title: LocalizedStringKey, onAll: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: onAll) {
                HStack(spacing: 3) {
                    Text("home.section.all")
                    Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// MAC-24: Pre-reserved height row for Needs You items with inline quick-approve/decline/reply/retry.
private struct HomeNeedsYouRow: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    let item: HomePlan.NeedsYouItem
    let store: ThreadStore

    @State private var replyText = ""
    @State private var busy = false

    private var openRequest: VPRuntimeRequest? { store.openRequests.first }
    private var quickAction: AttentionRules.QuickAction? {
        openRequest.map { AttentionRules.quickAction(for: $0) }
    }
    private var isFailure: Bool {
        openRequest == nil && [.failed, .limited, .cannotRun, .interrupted].contains(item.thread.status)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isFailure ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                .font(.system(size: 13))
                .foregroundStyle(isFailure ? VeilTheme.danger : VeilTheme.warning)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: requestHeadline)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(verbatim: item.task?.title ?? VeilLabels.title(item.thread))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                    if let task = item.task {
                        Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                        Text(verbatim: TaskStageStyle.assigneeName(for: task, host: host))
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    Text(verbatim: "·").foregroundStyle(VeilTheme.tertiaryText)
                    Text(verbatim: TaskStageStyle.relativeTime(fromMs: item.waitingSinceMs))
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }

            Spacer(minLength: 8)

            inlineControls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    @ViewBuilder
    private var inlineControls: some View {
        if let req = openRequest, let action = quickAction {
            switch action {
            case .approve:
                let decisions = AttentionRules.decisions(for: req)
                HStack(spacing: 6) {
                    Button("request.decline") { respond(req.id, decisions.decline) }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(busy || !host.isConnected)
                    Button("request.approve") { respond(req.id, decisions.accept) }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(busy || !host.isConnected)
                }
            case .reply:
                HStack(spacing: 6) {
                    TextField("home.quick_reply.placeholder", text: $replyText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .onSubmit { submitReply(req) }
                    Button("home.quick_reply.send") { submitReply(req) }
                        .buttonStyle(PrimaryCapsuleStyle())
                        .disabled(busy || !host.isConnected || replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .open:
                Button("home.action.view") { openTarget() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        } else if isFailure {
            HStack(spacing: 6) {
                Button("home.action.view") { openTarget() }
                    .buttonStyle(SecondaryCapsuleStyle())
            }
        } else {
            Button("home.action.view") { openTarget() }
                .buttonStyle(SecondaryCapsuleStyle())
        }
    }

    private var requestHeadline: String {
        if let req = openRequest {
            if !req.command.isEmpty { return req.command }
            if let q = req.questions.first, !q.text.isEmpty { return q.text }
            if !req.reason.isEmpty { return req.reason }
        }
        return VeilLabels.status(item.thread.status)
    }

    private func respond(_ requestID: String, _ decision: VPDecision) {
        busy = true
        Task {
            defer { busy = false }
            _ = await host.respond(request: requestID, decision: decision)
        }
    }

    private func submitReply(_ req: VPRuntimeRequest) {
        let trimmed = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let q = req.questions.first else { return }
        let decision = VPDecision.with {
            $0.kind = .answer
            $0.answers = [.with { $0.questionID = q.id; $0.values = [trimmed] }]
        }
        busy = true
        Task {
            defer { busy = false }
            if await host.respond(request: req.id, decision: decision) {
                replyText = ""
            }
        }
    }

    private func openTarget() {
        if host.team.chat(id: item.thread.id) != nil {
            window.go(.chats(chatID: item.thread.id))
        } else {
            window.go(.thread(item.thread.id))
        }
    }
}

private struct HomeShortcut: View {
    let image: String
    let tint: Color
    let compact: Bool
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let action: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 20))
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        Button(action: action) {
            layout {
                Image(image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: compact ? 84 : 164, height: compact ? 60 : 112)
                    .scaleEffect(hovered && !reduceMotion ? 1.045 : 1)
                    .accessibilityHidden(true)
                VStack(alignment: compact ? .leading : .center, spacing: 8) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(hovered ? tint : VeilTheme.secondaryText)
                            .accessibilityHidden(true)
                    }
                    Text(detail)
                        .frame(maxWidth: compact ? .infinity : 166, alignment: compact ? .leading : .center)
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .foregroundStyle(VeilTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(compact ? .leading : .center)
                .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, compact ? 16 : 28)
            .frame(maxWidth: .infinity, maxHeight: compact ? nil : .infinity, alignment: .top)
            .background(LinearGradient(colors: [tint.opacity(hovered ? 0.16 : 0.09), tint.opacity(0.015)],
                                       startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(hovered ? tint.opacity(0.5) : VeilTheme.border))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
    }
}
