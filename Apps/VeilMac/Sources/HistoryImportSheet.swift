import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private typealias Candidate = VPImportedSessionCandidate
private typealias Scope = HistoryImportSelection.Scope
private typealias Status = HistoryImportSelection.Status
private typealias SourceFilter = HistoryImportSelection.Filter

private extension Status {
    var label: LocalizedStringKey {
        switch self {
        case .all: "history.import.status"
        case .fresh: "history.import.fresh"
        case .updates: "history.import.updates"
        case .linked: "history.import.linked"
        case .review: "history.import.review"
        }
    }
}

private extension Candidate {
    var statusLabel: Text {
        switch state {
        case .fresh: Text("history.import.fresh")
        case .current: Text("history.import.linked")
        case .update: addedCount > 0 ? Text("history.import.added \(String(addedCount))") : Text("history.import.retitle")
        case .local: Text("history.import.local")
        case .conflict: Text("history.import.conflict")
        case .rewritten: Text("history.import.rewritten")
        case .busy: Text("history.import.busy")
        case .paused: Text("history.import.paused")
        case .missing: Text("history.import.missing")
        case .legacy: Text("history.import.legacy")
        case .ambiguous: Text("history.import.ambiguous")
        default: Text("history.import.invalid")
        }
    }

    var tint: Color {
        switch Status(self) {
        case .review: VeilTheme.warning
        case .updates: VeilTheme.link
        default: VeilTheme.secondaryText
        }
    }
}

private extension HistorySource.Client {
    var label: LocalizedStringKey {
        switch self {
        case .desktop: "history.import.desktop"
        case .cli: "history.import.cli"
        case .other: "history.import.other"
        }
    }

    var symbol: String {
        switch self {
        case .desktop: "display"
        case .cli: "terminal.fill"
        case .other: "ellipsis.circle"
        }
    }
}

private extension HistorySource {
    var name: String { VeilLabels.driver(driver) }
}

private func projectName(_ path: String) -> Text {
    path.isEmpty ? Text("history.import.scratch") : Text(verbatim: (path as NSString).lastPathComponent)
}

private func shortPath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

struct SessionImportIcon: View {
    let size: CGFloat

    var body: some View {
        Image("SessionImport")
            .renderingMode(.original).resizable().interpolation(.high)
            .scaledToFit().frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Project-first import browser shared by the main window and onboarding.
struct HistoryImportSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var picker = HistoryImportSelection()
    @State private var projectSearch = ""
    @State private var expandedID: String?
    @State private var scanning = true
    @State private var importTotal = 0
    var openThread: (String) -> Void = { _ in }
    @State private var autoProjects = Set<String>()
    @State private var configuring = false
    @State private var updated = 0
    @State private var skipped = 0
    @State private var imported = 0
    @State private var errorMessage: String?
    @State private var showDetails = false
    @FocusState private var searchFocused: Bool

    private var ready: Set<String> { Set(host.shell.providers.values.filter(\.isReady).map(\.driver)) }
    private var busy: Bool { scanning || configuring || importTotal > 0 }

    var body: some View {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        let width = min(1100, max(918, screen.width - 100))
        let height = min(720, max(510, screen.height - 104))
        let projects = picker.projects
        let visible = picker.visible
        let drivers = ready
        HStack(spacing: 0) {
            sidebar(projects, drivers: drivers)
                .frame(width: width < 1000 ? 204 : 234)
                .background(VeilTheme.sidebar)
                .disabled(busy)
            VStack(spacing: 0) {
                VStack(spacing: 18) {
                    header
                    sources(compact: width < 1020)
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 16)
                .disabled(busy)
                browser(visible, drivers: drivers)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(busy)
                Rectangle()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.05))
                    .frame(height: 1 / displayScale)
                    .padding(.horizontal, 24)
                    .accessibilityHidden(true)
                footer(drivers: drivers)
            }
            .background(VeilTheme.background)
        }
        .frame(width: width, height: height)
        .accessibilityIdentifier("history.import.browser")
        .interactiveDismissDisabled(importTotal > 0)
        .onChange(of: picker.scope) { expandedID = nil }
        .onChange(of: picker.status) { expandedID = nil }
        .onChange(of: picker.filter) { expandedID = nil }
        .task { await scan() }
    }

    // MARK: Project navigation

    private func sidebar(_ projects: [HistoryImportSelection.Project], drivers: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                SessionImportIcon(size: 38)
                Text("history.import.title").lineLimit(2).minimumScaleFactor(0.86)
            }
            .font(.system(size: 18, weight: .semibold))
            .padding(.horizontal, 17)
            .padding(.top, 21)
            .padding(.bottom, 19)

            VStack(spacing: 3) {
                navigation(.all, icon: "bubble.left.and.bubble.right", title: Text("history.import.everything"),
                           count: picker.sessions.count)
                navigation(.selected, icon: "checkmark.circle", title: Text("history.import.selected"),
                           count: picker.selected.count)
            }
            .padding(.horizontal, 12)
            Spacer().frame(height: 24)

            HStack {
                Text("history.import.projects")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(verbatim: String(projects.count)).monospacedDigit()
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 22)
            .padding(.bottom, 10)

            if projects.count > 6 || !projectSearch.isEmpty {
                ImportSearch(text: $projectSearch, placeholder: "history.import.findProject")
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    let matches = projects.filter { projectSearch.isEmpty || $0.path.localizedStandardContains(projectSearch) }
                    if matches.isEmpty && !projectSearch.isEmpty {
                        Text("history.import.noProject").foregroundStyle(VeilTheme.secondaryText).padding(.vertical, 14)
                    }
                    ForEach(matches) { project in
                        let ids = eligibleIDs(project.sessions, drivers: drivers)
                        let count = project.sessions.filter { picker.selected.contains($0.sessionID) }.count
                        let scope = Scope.project(project.path)
                        let leaf = (project.path as NSString).lastPathComponent
                        let duplicate = !leaf.isEmpty && projects.contains {
                            $0.path != project.path && ($0.path as NSString).lastPathComponent == leaf
                        }
                        ImportProjectRow(
                            title: projectName(project.path), path: project.path, disambiguate: duplicate,
                            count: project.sessions.count, selected: count, active: picker.scope == scope,
                            canSelect: !ids.isEmpty, allSelected: ids.isSubset(of: picker.selected),
                            browse: { picker.browse(scope) }, toggle: { toggle(ids) }
                        )
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            Spacer(minLength: 0)
            HStack {
                Button { Task { await scan() } } label: {
                    Label("history.import.rescan", systemImage: "arrow.clockwise")
                        .padding(.horizontal, 8).frame(height: 30)
                }
                .buttonStyle(HoverHighlightStyle())
                .keyboardShortcut("r", modifiers: .command)
                Spacer()
                Button { showDetails.toggle() } label: {
                    Image(systemName: "info.circle").frame(width: 28, height: 28)
                }
                .buttonStyle(HoverHighlightStyle())
                .accessibilityLabel(Text("history.import.details"))
                .help(Text("history.import.details"))
                .popover(isPresented: $showDetails) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("history.import.details").font(.headline)
                        Text("history.import.scanLimit \(String(HistorySource.scanLimit))")
                        Text("history.import.subtitle")
                        Text("history.import.autoHint")
                    }
                    .lineSpacing(3).padding(18).frame(width: 320)
                }
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .padding(.horizontal, 14).frame(height: 70)
        }
    }

    private func navigation(_ scope: Scope, icon: String, title: Text, count: Int) -> some View {
        Button { picker.browse(scope) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 15)).frame(width: 19)
                title.font(.system(size: 13.5, weight: .medium)).lineLimit(1).minimumScaleFactor(0.80)
                Spacer()
                Text(verbatim: String(count)).monospacedDigit().font(.system(size: 12, weight: .medium))
                    .foregroundStyle(picker.scope == scope ? VeilTheme.link : VeilTheme.secondaryText)
            }
            .foregroundStyle(picker.scope == scope ? VeilTheme.link : VeilTheme.primaryText)
            .padding(.horizontal, 10).frame(height: 36)
            .background(picker.scope == scope ? VeilTheme.badge.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .accessibilityAddTraits(picker.scope == scope ? .isSelected : [])
    }

    // MARK: Session filters

    private var header: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Group {
                    switch picker.scope {
                    case .all: Text("history.import.everything")
                    case .selected: Text("history.import.selected")
                    case let .project(path): projectName(path)
                    }
                }
                .font(.system(size: 22, weight: .semibold)).lineLimit(1)
                Group {
                    if case let .project(path) = picker.scope, !path.isEmpty {
                        Text(verbatim: shortPath(path)).truncationMode(.middle).help(path)
                    } else {
                        Text("history.import.summary \(String(Set(picker.scoped.map(\.projectPath)).count)) \(String(picker.scoped.count))")
                    }
                }
                .font(.system(size: 12.5)).foregroundStyle(VeilTheme.secondaryText).lineLimit(1)
            }
            Spacer(minLength: 0)
            if case let .project(path) = picker.scope, path.hasPrefix("/") {
                Toggle("history.import.auto", isOn: Binding(
                    get: { autoProjects.contains(path) },
                    set: { value in Task { await configure(path, enabled: value) } }
                ))
                .toggleStyle(.switch).controlSize(.small).fixedSize()
                .help(Text("history.import.autoHint"))
            }
            ImportSearch(text: $picker.query, placeholder: "history.import.search")
                .frame(width: 242)
                .focused($searchFocused)
                .background {
                    Button("history.import.search") { searchFocused = true }
                        .keyboardShortcut("f", modifiers: .command).hidden()
                }
        }
    }

    private func sources(compact: Bool) -> some View {
        let items = picker.matching
        let counts = Dictionary(grouping: items, by: SourceFilter.init).mapValues(\.count)
        let showOther = counts[.other] != nil || picker.filter == .other
        let options = [SourceFilter.all] + SourceFilter.primary + (showOther ? [.other] : [])
        return HStack(spacing: 4) {
            ForEach(options, id: \.self) { choice in
                let count = choice == .all ? items.count : counts[choice, default: 0]
                ImportSourceButton(filter: choice, count: count, selected: picker.filter == choice,
                                   compact: compact) {
                    picker.filter = choice
                }
            }
        }
        .padding(4)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    // MARK: Selection and preview

    private func eligibleIDs(_ items: [Candidate], drivers: Set<String>) -> Set<String> {
        Set(items.lazy.filter { $0.canImport(using: drivers) }.map(\.sessionID))
    }

    private func toggle(_ ids: Set<String>) {
        picker.toggle(ids)
        imported = 0
        errorMessage = nil
    }

    @ViewBuilder private func browser(_ visible: [Candidate], drivers: Set<String>) -> some View {
        if scanning {
            ProgressView("history.import.scanning")
        } else if picker.sessions.isEmpty, let errorMessage {
            ContentUnavailableView {
                Label("history.import.failed", systemImage: "exclamationmark.triangle")
            } description: { Text(verbatim: errorMessage) }
        } else if picker.sessions.isEmpty && imported > 0 {
            ContentUnavailableView("history.import.success \(String(imported))", systemImage: "checkmark.circle")
        } else if picker.sessions.isEmpty {
            ContentUnavailableView("history.import.empty", systemImage: "clock.arrow.circlepath")
        } else if picker.scope == .selected && picker.selected.isEmpty {
            ContentUnavailableView {
                Label("history.import.noSelection", systemImage: "checkmark.circle")
            } actions: { Button("history.import.everything") { picker.browse(.all) } }
        } else if visible.isEmpty {
            ContentUnavailableView {
                Label("history.import.noResults", systemImage: "magnifyingglass")
            } actions: {
                Button("history.import.reset") { picker.browse(picker.scope) }
            }
        } else {
            VStack(spacing: 0) {
                tableHeader(eligibleIDs(visible, drivers: drivers))
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visible, id: \.sessionID) { item in
                            ImportSessionRow(
                                item: item, selected: picker.selected.contains(item.sessionID),
                                enabled: item.canImport(using: drivers), expanded: expandedID == item.sessionID,
                                showProject: picker.scope == .all || picker.scope == .selected,
                                toggle: { toggle([item.sessionID]) },
                                open: { dismiss(); openThread(item.threadID) },
                                resolve: { Task { await importSelected(decision: item) } },
                                canBranch: drivers.contains(item.historySource?.driver ?? ""),
                                preview: {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                        expandedID = expandedID == item.sessionID ? nil : item.sessionID
                                    }
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6)
                }
                .id(TablePosition(scope: picker.scope, status: picker.status, filter: picker.filter, query: picker.query, newest: picker.newestFirst))
            }
        }
    }

    private struct TablePosition: Hashable {
        let scope: Scope
        let status: Status
        let filter: SourceFilter
        let query: String
        let newest: Bool
    }

    private func tableHeader(_ ids: Set<String>) -> some View {
        let all = !ids.isEmpty && ids.isSubset(of: picker.selected)
        let some = !picker.selected.isDisjoint(with: ids)
        return HStack(spacing: 14) {
            Button { toggle(ids) } label: {
                HStack(spacing: 12) {
                    ImportCheck(checked: all, mixed: some && !all)
                    Text(all ? "history.import.deselectVisible" : "history.import.selectVisible")
                    Text(verbatim: String(ids.count)).monospacedDigit()
                }
                .frame(height: 32).contentShape(Rectangle())
            }
            .disabled(ids.isEmpty)
            .keyboardShortcut("a", modifiers: .command)
            .accessibilityIdentifier("history.import.toggleVisible")
            Menu {
                let items = picker.filtered
                ForEach(Status.allCases, id: \.self) { status in
                    let count = status == .all ? items.count : items.filter { Status($0) == status }.count
                    Button { picker.status = status } label: {
                        HStack {
                            if picker.status == status { Image(systemName: "checkmark") }
                            Text(status.label)
                            Text(verbatim: String(count))
                        }
                    }
                }
            } label: {
                Label(picker.status.label, systemImage: "line.3.horizontal.decrease.circle")
                    .foregroundStyle(picker.status == .all ? VeilTheme.secondaryText : VeilTheme.link)
            }
            .menuStyle(.borderlessButton).fixedSize()
            Spacer(minLength: 0)
            Text("history.import.client").frame(width: 136, alignment: .leading)
            Text("history.import.messageColumn").frame(width: 56, alignment: .trailing)
            Button { picker.newestFirst.toggle() } label: {
                HStack(spacing: 4) {
                    Text("history.import.updated")
                    Image(systemName: picker.newestFirst ? "arrow.down" : "arrow.up")
                        .font(.system(size: 10, weight: .semibold))
                }
                .frame(width: 110, height: 32, alignment: .trailing).contentShape(Rectangle())
            }
            Color.clear.frame(width: 26, height: 1)
        }
        .padding(.horizontal, 26)
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(VeilTheme.secondaryText)
    }

    // MARK: Batch actions

    private func footer(drivers: Set<String>) -> some View {
        let queued = picker.queued
        let updates = queued.filter { $0.state == .update }.count
        let unavailable = queued.contains { !$0.canImport(using: drivers) }
        return VStack(alignment: .leading, spacing: 0) {
            if let errorMessage, !picker.sessions.isEmpty {
                Text(verbatim: errorMessage).foregroundStyle(VeilTheme.danger).padding(.top, 10)
            } else if unavailable {
                Text("history.import.unavailable").foregroundStyle(VeilTheme.warning).padding(.top, 10)
            }
            HStack(spacing: 12) {
                if importTotal > 0 {
                    ProgressView(value: Double(imported), total: Double(importTotal)).frame(width: 132)
                    Text("history.import.progress \(String(imported)) \(String(importTotal))")
                } else if !queued.isEmpty {
                    Button { picker.browse(.selected) } label: {
                        if updates > 0 {
                            Text("history.import.counts \(String(queued.count - updates)) \(String(updates))")
                                .fontWeight(.medium)
                        } else {
                            Text("history.import.selection \(String(queued.count)) \(String(Set(queued.map(\.projectPath)).count))")
                                .fontWeight(.medium)
                        }
                    }
                    .buttonStyle(.plain)
                    Button("history.import.clear") { toggle(picker.selected) }.buttonStyle(.plain).foregroundStyle(VeilTheme.link)
                } else if imported > 0 && !picker.sessions.isEmpty {
                    Label("history.import.result \(String(imported - updated - skipped)) \(String(updated)) \(String(skipped))",
                          systemImage: skipped > 0 ? "info.circle" : "checkmark.circle.fill")
                        .foregroundStyle(skipped > 0 ? VeilTheme.warning : VeilTheme.added)
                } else if imported == 0 {
                    Text("history.import.hint").foregroundStyle(VeilTheme.secondaryText)
                }
                Spacer(minLength: 8)
                Button { dismiss() } label: {
                    if imported > 0 { Text("action.done") } else { Text("action.cancel") }
                }
                .buttonStyle(ImportActionStyle(primary: false))
                .keyboardShortcut(.cancelAction).disabled(importTotal > 0)
                Button { Task { await importSelected() } } label: {
                    if importTotal > 0 {
                        Text("history.import.running")
                    } else if queued.isEmpty {
                        Text("history.import.title")
                    } else if updates == queued.count {
                        Text("history.import.applyUpdates \(String(updates))")
                    } else if updates > 0 {
                        Text("history.import.apply \(String(queued.count))")
                    } else {
                        Text("history.import.action \(String(queued.count))")
                    }
                }
                .buttonStyle(ImportActionStyle(primary: true)).fixedSize()
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("history.import.submit")
                .disabled(busy || queued.isEmpty || unavailable || !host.isConnected)
            }
            .lineLimit(1).frame(height: 70)
        }
        .padding(.horizontal, 24)
    }

    private func configure(_ path: String, enabled: Bool) async {
        guard !busy else { return }
        configuring = true
        defer { configuring = false }
        do {
            let _: VPEmpty = try await host.request(.historyImportConfigure, VPHistoryImportConfigureRequest.with {
                $0.projectPath = path
                $0.enabled = enabled
            })
            if enabled { autoProjects.insert(path) } else { autoProjects.remove(path) }
            errorMessage = nil
        } catch { report(error) }
    }

    private func reload() async throws {
        let response: VPHistoryImportScanResponse = try await host.request(.historyImportScan, VPEmpty())
        picker.load(response.sessions)
        autoProjects = Set(response.autoUpdateProjects)
    }

    private func scan() async {
        guard importTotal == 0 else { return }
        scanning = true
        errorMessage = nil
        imported = 0
        defer { scanning = false }
        do { try await reload() } catch { report(error) }
    }

    private func importSelected(decision: Candidate? = nil) async {
        guard !busy else { return }
        var pending = decision.map { [$0] } ?? picker.queued
        guard !pending.isEmpty else { return }
        errorMessage = nil
        imported = 0
        updated = 0
        skipped = 0
        importTotal = pending.count
        defer { importTotal = 0 }
        do {
            while !pending.isEmpty {
                let batch = pending.prefix(HistorySource.batchSize)
                let response: VPHistoryImportRunResponse = try await host.request(
                    .historyImportRun, VPHistoryImportRunRequest.with {
                        $0.sessionIds = batch.map(\.sessionID)
                        $0.expectedRevisions = Dictionary(uniqueKeysWithValues: batch.map { ($0.sessionID, $0.revision) })
                        $0.linkLegacy = decision?.state == .legacy
                        $0.keepBoth = decision != nil && decision?.state != .legacy
                    }
                )
                let count = max(Int(response.processedCount), response.importedThreadIds.count)
                picker.didImport(batch.prefix(count).map(\.sessionID))
                imported += count
                skipped += Int(response.skippedCount)
                updated += Int(response.updatedCount)
                if response.hasFailure {
                    errorMessage = ErrorText.describe(response.failure)
                    break
                }
                guard count == batch.count else {
                    errorMessage = String(localized: "history.import.incomplete")
                    break
                }
                pending.removeFirst(count)
            }
        } catch { report(error) }
        do {
            try await reload()
            if picker.visible.isEmpty && picker.status != .all { picker.status = .all }
        } catch { report(error) }
    }

    private func report(_ error: Error) {
        if let remote = error as? VPRemoteError {
            errorMessage = ErrorText.describe(remote.error)
        } else {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: Browser controls

private struct ImportSearch: View {
    @Environment(\.displayScale) private var displayScale
    @Binding var text: String
    let placeholder: LocalizedStringKey
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(VeilTheme.secondaryText)
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundColor(VeilTheme.secondaryText))
                .textFieldStyle(.plain)
                .focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.secondaryText)
                }
                .buttonStyle(.plain).accessibilityLabel(Text("picker.search.clear"))
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).frame(height: 32)
        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(focused ? VeilTheme.accent : VeilTheme.primaryText.opacity(0.10), lineWidth: focused ? 1.5 : 1 / displayScale)
                .allowsHitTesting(false)
        }
    }
}

private struct ImportProjectRow: View {
    let title: Text
    let path: String
    let disambiguate: Bool
    let count: Int
    let selected: Int
    let active: Bool
    let canSelect: Bool
    let allSelected: Bool
    let browse: () -> Void
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Button(action: toggle) {
                Group {
                    if (hovering || selected > 0) && canSelect {
                        ImportCheck(checked: allSelected, mixed: selected > 0 && !allSelected)
                    } else {
                        Image(systemName: active ? "folder.fill" : "folder")
                            .font(.system(size: 15))
                    }
                }
                .frame(width: 20, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSelect)
            .help(Text(allSelected ? "history.import.deselectProject" : "history.import.selectProject"))
            .accessibilityLabel(Text(allSelected ? "history.import.deselectProject" : "history.import.selectProject"))
            .accessibilityValue(title)
            Button(action: browse) {
                HStack(spacing: 5) {
                    VStack(alignment: .leading, spacing: 1) {
                        title.font(.system(size: 13, weight: active ? .semibold : .regular)).lineLimit(1)
                        if disambiguate {
                            Text(verbatim: shortPath((path as NSString).deletingLastPathComponent))
                                .font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(verbatim: selected > 0 && selected < count ? "\(selected)/\(count)" : String(count))
                        .font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle(active || selected > 0 ? VeilTheme.link : VeilTheme.secondaryText)
                }
                .frame(minHeight: disambiguate ? 44 : 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(path)
            .accessibilityAddTraits(active ? .isSelected : [])
        }
        .foregroundStyle(active ? VeilTheme.link : VeilTheme.primaryText)
        .padding(.horizontal, 10)
        .background(active ? VeilTheme.badge.opacity(0.12) : (hovering ? VeilTheme.rowHover : .clear),
                    in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
    }
}

private struct ImportSourceButton: View {
    let filter: SourceFilter
    let count: Int
    let selected: Bool
    let compact: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 6 : 10) {
                if case let .source(source) = filter {
                    AgentLogo(source.driver, size: compact ? 23 : 30)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: source.client.symbol)
                                .symbolRenderingMode(.monochrome)
                                .font(.system(size: compact ? 10 : 12, weight: .bold))
                                .foregroundStyle(source.client == .cli ? VeilTheme.primaryText : VeilTheme.link)
                                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 3))
                                .padding(2)
                                .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 4))
                                .offset(x: 3, y: 2)
                                .accessibilityHidden(true)
                        }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: source.name)
                            .font(.system(size: compact ? 11.5 : 13, weight: .semibold))
                        HStack(spacing: 4) {
                            Text(source.client.label)
                            Text(verbatim: "·")
                            Text(verbatim: String(count)).monospacedDigit()
                        }
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                    }
                } else {
                    Text(filter == .all ? "history.import.all" : "history.import.other")
                        .font(.system(size: 13, weight: .semibold))
                    Text(verbatim: String(count))
                        .font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(selected ? VeilTheme.link : VeilTheme.secondaryText)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, compact ? 6 : 10)
            .frame(maxWidth: SourceFilter.primary.contains(filter) ? .infinity : nil)
            .frame(height: 54)
            .foregroundStyle(selected ? VeilTheme.link : VeilTheme.primaryText)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? VeilTheme.surfaceRaised : hovering ? VeilTheme.rowHover : .clear)
                    .shadow(color: .black.opacity(selected ? 0.12 : 0), radius: 2, y: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ImportCheck: View {
    let checked: Bool
    var mixed = false

    var body: some View {
        ZStack {
            let outline = RoundedRectangle(cornerRadius: 5, style: .continuous)
            if checked || mixed {
                outline.fill(VeilTheme.accent)
                Image(systemName: mixed ? "minus" : "checkmark")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
            } else {
                outline.strokeBorder(VeilTheme.primaryText.opacity(0.30), lineWidth: 1.2)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

private struct ImportSessionRow: View {
    let item: Candidate
    let selected: Bool
    let enabled: Bool
    let expanded: Bool
    let showProject: Bool
    let toggle: () -> Void
    let open: () -> Void
    let resolve: () -> Void
    let canBranch: Bool
    let preview: () -> Void
    @State private var hovering = false

    private var origin: HistorySource? { item.historySource }
    private var opensThread: Bool {
        !item.threadID.isEmpty && [.current, .local, .busy, .paused, .missing].contains(item.state)
    }
    private func activate() {
        if enabled || selected { toggle() }
        else if opensThread { open() }
        else { preview() }
    }
    private var date: Date { Date(timeIntervalSince1970: Double(item.updatedAtMs) / 1000) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Button(action: activate) {
                    HStack(spacing: 14) {
                        HStack(spacing: 12) {
                            if enabled || selected {
                                ImportCheck(checked: selected)
                            } else {
                                Image(systemName: Status(item) == .linked ? "checkmark.circle" : "exclamationmark.circle")
                                    .frame(width: 16).foregroundStyle(item.tint)
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: item.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                secondary
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        HStack(spacing: 9) {
                            AgentLogo(origin?.driver ?? "", size: 22)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: origin?.name ?? "—").font(.system(size: 12.5, weight: .medium))
                                HStack(spacing: 4) {
                                    Image(systemName: origin?.client.symbol ?? "questionmark.circle")
                                    Text((origin?.client ?? .other).label)
                                }
                                .font(.system(size: 11.5)).foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                        .frame(width: 136, alignment: .leading)
                        Text(verbatim: String(item.messageCount))
                            .frame(width: 56, alignment: .trailing)
                        Group {
                            if Calendar.current.isDateInToday(date) {
                                Text(date, format: .dateTime.hour().minute())
                            } else {
                                Text(date, format: .dateTime.month().day().hour().minute())
                            }
                        }
                        .frame(width: 110, alignment: .trailing)
                    }
                    .lineLimit(1).monospacedDigit()
                    .frame(height: 61).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(item.title + (item.projectPath.isEmpty ? "" : "\n" + item.projectPath))
                Button(action: preview) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(expanded ? VeilTheme.link : VeilTheme.secondaryText)
                        .frame(width: 26, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("history.import.preview"))
                .accessibilityLabel(Text("history.import.preview"))
            }
            .font(.system(size: 12.5))
            if expanded { excerpts }
        }
        .padding(.horizontal, 12)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? VeilTheme.badge.opacity(0.10) : hovering || expanded ? VeilTheme.surface : .clear)
        }
        .onHover { hovering = $0 }
    }

    private var secondary: some View {
        HStack(spacing: 6) {
            if item.state == .fresh && !enabled {
                Text("history.import.unavailable").foregroundStyle(VeilTheme.warning)
            } else if item.state != .fresh {
                if opensThread && hovering {
                    Label("history.import.open", systemImage: "arrow.up.right").foregroundStyle(VeilTheme.link).layoutPriority(1)
                } else {
                    item.statusLabel.foregroundStyle(item.tint).fontWeight(.medium).layoutPriority(1)
                }
                Text(verbatim: "·")
            }
            if showProject {
                Image(systemName: "folder")
                projectName(item.projectPath)
            } else if let text = item.preview.last?.text, text != item.title {
                Text(verbatim: text.replacingOccurrences(of: "\n", with: " "))
            } else {
                Text("history.import.messages \(String(item.messageCount))")
            }
        }
    }

    private var excerpts: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if !item.threadID.isEmpty {
                    Button("history.import.open", action: open).buttonStyle(.plain).foregroundStyle(VeilTheme.link)
                }
                Spacer()
                Text(verbatim: shortPath(item.projectPath)).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
            HStack(alignment: .top, spacing: 16) {
                if !item.localPreview.isEmpty {
                    messages(item.localPreview, title: "history.import.inVeil")
                }
                if !item.preview.isEmpty {
                    messages(item.preview, title: item.localPreview.isEmpty ? "history.import.recent" : "history.import.external")
                }
            }
            if [.conflict, .rewritten, .legacy].contains(item.state) {
                HStack(spacing: 12) {
                    let legacy = item.state == .legacy
                    Text(legacy ? "history.import.linkHint" : "history.import.keepHint")
                        .font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
                    Spacer()
                    Button(action: resolve) {
                        Text(legacy ? "history.import.link" : "history.import.keep")
                    }
                    .disabled(!legacy && !canBranch)
                    .help(Text(legacy || canBranch ? "history.import.details" : "history.import.unavailable"))
                }
            }
        }
        .padding(.leading, 28).padding(.trailing, 18).padding(.bottom, 18)
    }

    private func messages(_ list: [VPHistoryImportExcerpt], title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(VeilTheme.secondaryText)
            ForEach(list.indices, id: \.self) { index in
                let message = list[index]
                HStack(alignment: .top, spacing: 10) {
                    if message.fromUser {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 17)).foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 18).accessibilityLabel(Text("history.import.you"))
                    } else {
                        AgentLogo(origin?.driver ?? "", size: 18)
                    }
                    Text(verbatim: message.text).font(.system(size: 13)).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ImportActionStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(primary ? .white : VeilTheme.primaryText)
            .padding(.horizontal, 18).frame(minWidth: primary ? 112 : 72, minHeight: 35)
            .background(primary ? VeilTheme.accent : VeilTheme.surface,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.48)
            .contentShape(Rectangle())
    }
}
