import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// WS-03. Start with the thread checkpoint range. Other
/// sources cover one turn, local edits, the base branch, or one commit.
/// The host computes diffs by file and loads large bodies on request (§9.4).
@MainActor @Observable
final class DiffStore {
    let threadID: String
    var source: VPDiffSource = .thread
    private(set) var supportsThreadDiff = true
    /// Empty: the latest turn, or the newest commit.
    var turnID = ""
    var commit = ""
    private(set) var response: VPDiffReadResponse?
    private(set) var error: VPVeilError?
    private(set) var loading = false
    private(set) var collapsed: Set<String> = []
    @ObservationIgnored private var generation = 0

    init(threadID: String) { self.threadID = threadID }

    var files: [VPDiffFile] { response?.files ?? [] }

    func rows(_ layout: DiffLayout) -> [DiffRow] { DiffRows.rows(files, layout: layout, collapsed: collapsed) }

    func load(host: HostStore) async {
        generation += 1
        let mine = generation
        let query = request(path: "")
        if response?.source != source { response = nil }
        error = nil
        loading = true
        defer { if mine == generation { loading = false } }
        do {
            let result = try await host.readDiff(query)
            guard mine == generation, query == request(path: "") else { return }
            response = result
        } catch let failure as VPRemoteError {
            guard mine == generation, query == request(path: "") else { return }
            if source == .thread, failure.error.code == VPErrorCode.invalidArgument, failure.error.args["field"] == "source" {
                // An older running host can still serve the per-turn view.
                supportsThreadDiff = false
                source = .turn
            } else {
                response = nil
                error = failure.error
            }
        } catch {}
    }

    /// Fetches one omitted file's body and splices it in.
    func loadFile(_ path: String, host: HostStore) async {
        let query = request(path: path)
        let mine = generation
        guard let single = try? await host.readDiff(query), let file = single.files.first,
              mine == generation, query == request(path: path),
              var current = response, let index = current.files.firstIndex(where: { $0.path == path }) else { return }
        current.files[index] = file
        response = current
    }

    func toggle(_ path: String) {
        if collapsed.contains(path) { collapsed.remove(path) } else { collapsed.insert(path) }
    }

    func setAllCollapsed(_ value: Bool) { collapsed = value ? Set(files.map(\.path)) : [] }

    private func request(path: String) -> VPDiffReadRequest {
        .with {
            $0.threadID = threadID
            $0.source = source
            $0.turnID = source == .turn ? turnID : ""
            $0.commit = source == .commit ? commit : ""
            $0.path = path
        }
    }
}

struct ReviewPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(\.openURL) private var openURL
    let thread: VPThreadSummary
    let turns: [VPTurn]
    let fileChanges: Int
    @Binding var reviewComments: [ReviewComment]
    @Binding var focusFilePath: String?
    @Binding var focusTurnID: String?
    var isActive: Bool
    @State private var store: DiffStore
    @State private var refreshes = 0
    @State private var gitStatus: VPGitStatusResponse?
    @State private var gitBusy = false
    @State private var showCommit = false
    @State private var commitMessage = ""
    @State private var stageAll = true
    @State private var showPR = false
    @State private var prTitle = ""
    @State private var prBody = ""
    @State private var prDraft = false
    @State private var commentingLine: DiffLineTarget?
    @State private var commentText = ""
    @AppStorage("review.layout") private var layoutRaw = DiffLayout.unified.rawValue

    init(thread: VPThreadSummary, turns: [VPTurn], fileChanges: Int,
         reviewComments: Binding<[ReviewComment]> = .constant([]),
         focusFilePath: Binding<String?> = .constant(nil),
         focusTurnID: Binding<String?> = .constant(nil),
         isActive: Bool = true) {
        self.thread = thread
        self.turns = turns
        self.fileChanges = fileChanges
        _reviewComments = reviewComments
        _focusFilePath = focusFilePath
        _focusTurnID = focusTurnID
        self.isActive = isActive
        _store = State(initialValue: DiffStore(threadID: thread.id))
    }

    private var layout: DiffLayout { DiffLayout(rawValue: layoutRaw) ?? .unified }
    private var hasBase: Bool { !(host.shell.projects[thread.projectID]?.defaultBranch ?? "").isEmpty }

    /// Changes that should refresh what is shown: the source, the agent
    /// editing files, a turn settling, or an explicit refresh.
    private var reloadKey: String {
        let isLive = thread.status.isActive || turns.contains {
            $0.status == .queued || $0.status == .starting || $0.status == .running || $0.status == .waitingRequest
        }
        let revision = (store.source == .thread && !isLive)
            ? String(turns.lazy.filter(\.hasChangeStats).map(\.ordinal).max() ?? 0)
            : String(fileChanges)
        return [isActive ? "1" : "0", String(store.source.rawValue), store.turnID, store.commit, revision,
                String(thread.turnCompletedAtMs), String(thread.changeStats.files),
                String(thread.changeStats.additions), String(thread.changeStats.deletions),
                String(refreshes)].joined(separator: "|")
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                header(proxy)
                Rectangle().fill(VeilTheme.separator).frame(height: 1)
                sourceControlBar
                Rectangle().fill(VeilTheme.separator).frame(height: 1)
                content
            }
            .onAppear {
                applyFocusedTurn()
                scrollToFocusedFile(proxy)
            }
            .onChange(of: focusTurnID) { applyFocusedTurn() }
            .onChange(of: focusFilePath) { scrollToFocusedFile(proxy) }
            .onChange(of: store.files.map(\.path)) { scrollToFocusedFile(proxy) }
        }
        .background(VeilTheme.background)
        .task(id: reloadKey) {
            guard isActive else { return }
            // Coalesce bursts of edits while the agent works.
            if store.response?.source == store.source { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            await store.load(host: host)
            gitStatus = await host.gitStatus(thread: thread.id, includePR: true)
        }
        .popover(isPresented: Binding(get: { commentingLine != nil }, set: { if !$0 { commentingLine = nil } })) {
            if let target = commentingLine {
                commentPopover(target)
            }
        }
        .onAppear(perform: acknowledge)
        .onChange(of: isActive) { _, nowActive in
            if nowActive { acknowledge() }
        }
        .onChange(of: thread.status) { acknowledge() }
    }

    /// Looking at the review panel is looking at the changes (§5.11).
    private func acknowledge() {
        guard isActive, thread.status == .needsReview else { return }
        Task { await host.markReviewed(thread: thread.id) }
    }

    private func applyFocusedTurn() {
        guard let target = focusTurnID, !target.isEmpty else { return }
        store.source = .turn
        store.turnID = target
        focusTurnID = nil
    }

    private func scrollToFocusedFile(_ proxy: ScrollViewProxy) {
        guard let target = focusFilePath, !target.isEmpty, !store.files.isEmpty else { return }
        let rel = ActivityPathFormatter.relative(target, workspaceRoot: thread.workspacePath)
        guard let index = store.files.firstIndex(where: { file in
            file.path == target || file.path == rel || target.hasSuffix("/" + file.path) || file.path.hasSuffix("/" + rel)
        }) else { return }
        if store.collapsed.contains(store.files[index].path) {
            store.toggle(store.files[index].path)
        }
        withAnimation { proxy.scrollTo("f\(index)", anchor: .top) }
        focusFilePath = nil
    }

    // MARK: Header

    private func header(_ proxy: ScrollViewProxy) -> some View {
        @Bindable var store = store
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Picker("review.title", selection: $store.source) {
                    if store.supportsThreadDiff { Text("review.source.thread").tag(VPDiffSource.thread) }
                    Text("review.source.turn").tag(VPDiffSource.turn)
                    Text("review.source.uncommitted").tag(VPDiffSource.uncommitted)
                    if hasBase { Text("review.source.base").tag(VPDiffSource.base) }
                    Text("review.source.commits").tag(VPDiffSource.commit)
                }
                .pickerStyle(.menu)
                .controlSize(.small)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("review.source")
                if store.loading { ProgressView().controlSize(.mini) }
                Spacer(minLength: 4)
                if store.files.count > 1 { fileMenu(proxy) }
                Picker(selection: $layoutRaw) {
                    Image(systemName: "rectangle.grid.1x2").help(Text("review.layout.unified")).tag(DiffLayout.unified.rawValue)
                    Image(systemName: "rectangle.split.2x1").help(Text("review.layout.split")).tag(DiffLayout.split.rawValue)
                } label: { EmptyView() }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
                .help(Text("review.layout"))
                ChromeButton(store.collapsed.isEmpty ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
                             help: store.collapsed.isEmpty ? "review.collapse_all" : "review.expand_all") {
                    store.setAllCollapsed(store.collapsed.isEmpty)
                }
                .disabled(store.files.isEmpty)
                ChromeButton("arrow.clockwise", help: "review.refresh") { refreshes += 1 }
            }
            let stats = store.response?.stats
            let hasStats = (stats?.files ?? 0) > 0
            if store.source != .thread || hasStats {
                HStack(spacing: 8) {
                    switch store.source {
                    case .turn: turnMenu
                    case .commit: commitMenu
                    case .base:
                        if let ref = store.response?.baseRef, !ref.isEmpty {
                            Label { Text("review.base \(ref)") } icon: { Image(systemName: "arrow.triangle.branch") }
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .lineLimit(1)
                        }
                    default: EmptyView()
                    }
                    if store.source != .thread { Spacer(minLength: 6) }
                    if let stats, stats.files > 0 {
                        Text("review.files \(Int(stats.files))").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                        ChangeCounts(additions: Int(stats.additions), deletions: Int(stats.deletions))
                    }
                    if store.source == .thread { Spacer(minLength: 0) }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func fileMenu(_ proxy: ScrollViewProxy) -> some View {
        Menu {
            ForEach(Array(store.files.enumerated()), id: \.element.path) { index, file in
                Button {
                    if store.collapsed.contains(file.path) { store.toggle(file.path) }
                    proxy.scrollTo("f\(index)", anchor: .top)
                } label: {
                    Text(verbatim: file.path)
                }
            }
        } label: {
            Image(systemName: "list.bullet").font(.system(size: 13)).frame(width: 28, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HoverHighlightStyle())
        .fixedSize()
        .foregroundStyle(VeilTheme.secondaryText)
        .accessibilityLabel(Text("review.jump"))
        .accessibilityIdentifier("review.jump")
        .help(Text("review.jump"))
    }

    private var turnsWithChanges: [VPTurn] { turns.filter(\.hasChangeStats).sorted { $0.ordinal > $1.ordinal } }

    private var turnMenu: some View {
        Menu {
            Button { store.turnID = "" } label: { choice(Text("review.turn.latest"), selected: store.turnID.isEmpty) }
            ForEach(turnsWithChanges, id: \.id) { turn in
                Button { store.turnID = turn.id } label: {
                    let files = String(localized: "review.files \(Int(turn.changeStats.files))")
                    choice(Text("review.turn.row \(Int(turn.ordinal)) \(files)"), selected: store.turnID == turn.id)
                }
            }
        } label: {
            Chip(icon: "clock.arrow.circlepath", text: turnTitle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(Text("review.turn.pick"))
    }

    private var turnTitle: String {
        let shown = store.response?.turnID ?? store.turnID
        guard let turn = turns.first(where: { $0.id == shown }) else { return String(localized: "review.turn.latest") }
        return String(localized: "review.turn \(Int(turn.ordinal))")
    }

    private var commitMenu: some View {
        let commits = store.response?.commits ?? []
        return Menu {
            ForEach(commits, id: \.sha) { commit in
                Button { store.commit = commit.sha } label: {
                    choice(Text(verbatim: "\(commit.sha.prefix(7))  \(commit.subject)"), selected: (store.response?.commit ?? "") == commit.sha)
                }
            }
        } label: {
            Chip(icon: "smallcircle.filled.circle", text: commitTitle(commits))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(commits.isEmpty)
        .help(Text("review.commit.pick"))
    }

    private func commitTitle(_ commits: [VPCommitSummary]) -> String {
        guard let shown = commits.first(where: { $0.sha == store.response?.commit }) else { return String(localized: "review.commit.none") }
        return "\(shown.sha.prefix(7)) \(shown.subject)"
    }

    @ViewBuilder private func choice(_ title: Text, selected: Bool) -> some View {
        if selected { Label { title } icon: { Image(systemName: "checkmark") } } else { title }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if let error = store.error, store.response == nil {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 20)).foregroundStyle(VeilTheme.warning)
                Text(verbatim: ErrorText.describe(error)).font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText)
                    .multilineTextAlignment(.center)
                Button("host.retry") { refreshes += 1 }.buttonStyle(SecondaryCapsuleStyle())
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.response == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.files.isEmpty {
            Text(emptyText).font(.system(size: 12.5)).foregroundStyle(VeilTheme.tertiaryText)
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(store.rows(layout)) { row in
                        DiffRowView(row, toggle: { store.toggle($0) }, load: { path in Task { await store.loadFile(path, host: host) } },
                                    fileMenu: { file in AnyView(FileMenu(path: absolute(file.path))) },
                                    onCommentLine: { target in
                                        commentingLine = target
                                        commentText = ""
                                    })
                            .id(row.id)
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }

    private var emptyText: LocalizedStringKey {
        switch store.source {
        case .thread: "review.empty.thread"
        case .uncommitted: "review.empty.uncommitted"
        case .base: "review.empty.base"
        case .commit: "review.empty.commits"
        default: "review.empty.turn"
        }
    }

    private func absolute(_ path: String) -> String {
        path.hasPrefix("/") || thread.workspacePath.isEmpty ? path : (thread.workspacePath as NSString).appendingPathComponent(path)
    }

    // MARK: Source Control & Inline Comments (WS-04, WS-05)

    private var dirtyCount: Int {
        guard let gitStatus else { return 0 }
        return Int(gitStatus.staged + gitStatus.unstaged + gitStatus.untracked)
    }

    private var sourceControlBar: some View {
        HStack(spacing: 8) {
            if let status = gitStatus {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(VeilTheme.secondaryText)
                    Text(verbatim: status.branch.isEmpty ? "HEAD" : status.branch)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    if status.ahead > 0 || status.behind > 0 {
                        Text(verbatim: "↑\(status.ahead) ↓\(status.behind)")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    if dirtyCount > 0 {
                        Text("review.git.dirty \(dirtyCount)")
                            .font(.system(size: 11))
                            .foregroundStyle(VeilTheme.warning)
                    }
                }
                Spacer(minLength: 4)
                if status.hasPr, !status.pr.url.isEmpty,
                   let url = URL(string: status.pr.url),
                   let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    Button { openURL(url) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.pull").font(.system(size: 10.5))
                            Text(verbatim: "#\(status.pr.number)")
                        }
                        .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .help(Text(verbatim: status.pr.title))
                }
                Button("review.git.commit") {
                    commitMessage = ""
                    stageAll = true
                    showCommit = true
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .disabled(gitBusy || dirtyCount == 0)
                .popover(isPresented: $showCommit) { commitPopover }

                if status.hasRemote_p {
                    Button("review.git.push") { Task { await runPush(setUpstream: !status.hasUpstream_p) } }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(gitBusy)
                    if status.hasGh_p && !status.hasPr {
                        Button("review.git.pr") {
                            prTitle = thread.title.isEmpty ? status.branch : thread.title
                            prBody = ""
                            prDraft = false
                            showPR = true
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(gitBusy)
                        .popover(isPresented: $showPR) { prPopover(base: status.baseBranch) }
                    }
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(VeilTheme.surface)
    }

    private var commitPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("review.git.commit.title").font(.system(size: 13, weight: .semibold))
            TextField("review.git.commit.placeholder", text: $commitMessage)
                .textFieldStyle(.roundedBorder)
                .frame(width: 280)
            Toggle("review.git.stage_all", isOn: $stageAll)
                .font(.system(size: 12))
            HStack {
                Spacer()
                Button("action.cancel") { showCommit = false }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("review.git.commit") {
                    let message = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !message.isEmpty else { return }
                    showCommit = false
                    Task { await runCommit(message: message, stageAll: stageAll) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || gitBusy)
            }
        }
        .padding(14)
    }

    private func prPopover(base: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("review.git.pr.title").font(.system(size: 13, weight: .semibold))
            TextField("review.git.pr.title_placeholder", text: $prTitle)
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
            TextField("review.git.pr.body_placeholder", text: $prBody, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
                .frame(width: 300)
            Toggle("review.git.pr.draft", isOn: $prDraft)
                .font(.system(size: 12))
            HStack {
                Spacer()
                Button("action.cancel") { showPR = false }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("review.git.pr.create") {
                    let title = prTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { return }
                    showPR = false
                    Task { await runCreatePR(title: title, body: prBody, base: base, draft: prDraft) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(prTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || gitBusy)
            }
        }
        .padding(14)
    }

    private func commentPopover(_ target: DiffLineTarget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: target.lineNumber > 0 ? "\(target.path):\(target.lineNumber)" : target.path)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)
            if !target.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: target.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: 300, alignment: .leading)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6))
            }
            TextField("review.comment.placeholder", text: $commentText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .frame(width: 300)
            HStack {
                Spacer()
                Button("action.cancel") { commentingLine = nil }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("review.comment.add") {
                    let trimmed = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    reviewComments.append(ReviewComment(path: target.path, lineNumber: target.lineNumber, side: target.side,
                                                        snippet: target.text, body: trimmed))
                    commentingLine = nil
                    commentText = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }

    private func runCommit(message: String, stageAll: Bool) async {
        gitBusy = true
        defer { gitBusy = false }
        if await host.gitCommit(thread: thread.id, message: message, stageAll: stageAll) != nil {
            refreshes += 1
        }
    }

    private func runPush(setUpstream: Bool) async {
        gitBusy = true
        defer { gitBusy = false }
        if await host.gitPush(thread: thread.id, setUpstream: setUpstream) != nil {
            gitStatus = await host.gitStatus(thread: thread.id, includePR: true)
        }
    }

    private func runCreatePR(title: String, body: String, base: String, draft: Bool) async {
        gitBusy = true
        defer { gitBusy = false }
        if await host.gitCreatePR(thread: thread.id, title: title, body: body, base: base, draft: draft) != nil {
            gitStatus = await host.gitStatus(thread: thread.id, includePR: true)
        }
    }
}

/// Per-file actions in the review: reveal and copy the path.
private struct FileMenu: View {
    let path: String

    var body: some View {
        Menu {
            Button("review.reveal") { Finder.reveal(path) }
                .disabled(!FileManager.default.fileExists(atPath: path))
            Button("review.copy_path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 11)).frame(width: 20, height: 18).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(VeilTheme.secondaryText)
    }
}

extension VPThreadSummary {
    /// Whether the workspace is a git checkout, so there is something to diff.
    func isGit(project: VPProject?) -> Bool {
        workspaceMode == .worktree || (workspaceMode == .main && project?.isGitRepo == true)
    }
}
