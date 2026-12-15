import SwiftUI
import VeilProtocol
import VeilUI

/// Context for the conversation. The right sidebar owns the changes view.
struct RightPanel: View {
    @Environment(HostStore.self) private var host
    let thread: VPThreadSummary
    let items: [VPItem]
    let project: VPProject?
    @State private var allSources = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            cards
            ScrollView { cards }
                .scrollIndicators(.never)
        }
    }

    private var cards: some View {
        VStack(spacing: 12) {
            workspace
            if host.isConnected, !thread.workspacePath.isEmpty {
                WorkspaceAutomationCard(thread: thread).id(thread.id)
            }
            if !thread.workspaceOverlaps.isEmpty || thread.overlapScanPartial {
                WorkspaceOverlapCard(thread: thread)
            }
            sources
        }
        .padding(.leading, 12)
        .padding(.trailing, 16)
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    private var location: String {
        let name = project?.name ?? (thread.workspacePath as NSString).lastPathComponent
        return thread.branch.isEmpty ? name : "\(name) · \(thread.branch)"
    }

    // MARK: Sources

    private var sourceEntries: [(icon: String, text: String)] {
        var seen: Set<String> = []
        var entries: [(String, String)] = []
        for item in items {
            switch item.kind {
            case .webSearch:
                if let detail = item.webSearchDetail, seen.insert("web:\(detail)").inserted { entries.append(("globe", detail)) }
            case .toolCall where !item.toolCall.hasSubagent:
                let source = ToolCallPresentation.sourceEntry(for: item.toolCall)
                if seen.insert(source.key).inserted { entries.append((source.icon, source.label)) }
            default:
                break
            }
        }
        return entries
    }

    private var sources: some View {
        PanelCard(title: "panel.sources", floating: true) {
            let entries = sourceEntries
            if entries.isEmpty {
                Text("panel.sources.none").font(.system(size: 12)).foregroundStyle(VeilTheme.secondaryText)
            }
            ForEach(Array(entries.prefix(allSources ? entries.count : 4).enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.icon).font(.system(size: 11)).foregroundStyle(VeilTheme.secondaryText).frame(width: 16)
                    Text(verbatim: entry.text).font(.system(size: 12.5)).foregroundStyle(VeilTheme.primaryText).lineLimit(1).truncationMode(.middle)
                }
            }
            if entries.count > 4 {
                MoreButton(expanded: $allSources, count: entries.count)
            }
        }
    }

    // MARK: Workspace

    private var workspace: some View {
        PanelCard(title: "panel.workspace", floating: true) {
            if !location.isEmpty {
                Row(icon: thread.branch.isEmpty ? "folder" : "arrow.triangle.branch", text: location)
            }
            let selectedProvider = host.shell.providers[thread.selection.instanceID]
            let agentName = selectedProvider.map(VeilLabels.instance) ?? VeilLabels.driver(thread.driver)
            let modelName = VeilLabels.selectionModel(thread.selection, in: selectedProvider)
            Row(agent: selectedProvider?.driver ?? thread.driver, text: [agentName, modelName].filter { !$0.isEmpty }.joined(separator: " · "))
            Row(icon: ModeMenu.icon(thread.runtimeMode), text: VeilLabels.mode(thread.runtimeMode))
            Row(icon: thread.workspaceMode == .worktree ? "arrow.triangle.branch" : "laptopcomputer", text: workspaceKind)
            if !thread.workspacePath.isEmpty {
                Text(verbatim: (thread.workspacePath as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var workspaceKind: String {
        switch thread.workspaceMode {
        case .worktree: String(localized: "panel.workspace.worktree")
        case .scratch: String(localized: "panel.workspace.scratch")
        default: String(localized: "panel.workspace.main")
        }
    }

    /// A symbol and a line of text; `agent` shows that agent's mark instead.
    private struct Row: View {
        var icon = ""
        var agent: String?
        let text: String

        var body: some View {
            HStack(spacing: 8) {
                Group {
                    if let agent { AgentLogo(agent, size: 13) } else { Image(systemName: icon).font(.system(size: 11)) }
                }
                .foregroundStyle(VeilTheme.secondaryText)
                .frame(width: 16)
                Text(verbatim: text).font(.system(size: 12.5)).foregroundStyle(VeilTheme.primaryText).lineLimit(1)
            }
        }
    }
}

/// Non-Git workspaces have agent-reported edits but no checkpoint diff.
/// Preserve first-seen order and count each reported path once.
struct ReportedFileChange {
    let path: String
    var additions = 0
    var deletions = 0

    static func collect(_ items: [VPItem]) -> [Self] {
        var files: [Self] = []
        var indices: [String: Int] = [:]
        for item in items where item.isAppliedFileChange {
            for change in item.fileChanges where !change.path.isEmpty {
                let index = indices[change.path] ?? files.count
                if index == files.count {
                    indices[change.path] = index
                    files.append(Self(path: change.path))
                }
                files[index].additions += Int(change.additions)
                files[index].deletions += Int(change.deletions)
            }
        }
        return files
    }
}

struct ReportedChanges: View {
    let thread: VPThreadSummary
    let files: [ReportedFileChange]

    var body: some View {
        ScrollView {
            PanelCard(title: "panel.reported_changes") {
                ForEach(files, id: \.path) { file in
                    Button { Finder.reveal(absolute(file.path)) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text").font(.system(size: 11)).foregroundStyle(VeilTheme.tertiaryText)
                            Text(verbatim: relative(file.path)).font(.system(size: 12)).foregroundStyle(VeilTheme.primaryText)
                                .lineLimit(1).truncationMode(.head)
                            Spacer(minLength: 6)
                            ChangeCounts(additions: file.additions, deletions: file.deletions)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text(verbatim: absolute(file.path)))
                }
            }
            .padding(12)
        }
    }

    private func absolute(_ path: String) -> String {
        path.hasPrefix("/") || thread.workspacePath.isEmpty ? path : (thread.workspacePath as NSString).appendingPathComponent(path)
    }

    private func relative(_ path: String) -> String {
        let root = thread.workspacePath.hasSuffix("/") ? thread.workspacePath : thread.workspacePath + "/"
        return !thread.workspacePath.isEmpty && path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
    }
}

struct PanelCard<Content: View>: View {
    let title: LocalizedStringKey
    var floating = false
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if floating {
                FloatingCardSurface()
            } else {
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.cardRadius, style: .continuous)
                    .fill(VeilTheme.surface)
            }
        }
    }
}

struct FloatingCardSurface: View {
    var cornerRadius: CGFloat = VeilTheme.Metrics.cardRadius
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let dark = scheme == .dark
        Group {
            if reduceTransparency || contrast == .increased {
                shape.fill(VeilTheme.surfaceRaised)
            } else if #available(macOS 26, *) {
                shape.fill(VeilTheme.surfaceRaised.opacity(0.65))
                    .glassEffect(.regular, in: shape)
            } else {
                shape.fill(.regularMaterial)
                    .overlay(shape.fill(VeilTheme.surfaceRaised.opacity(0.75)))
            }
        }
        .shadow(color: .black.opacity(dark ? 0.24 : 0.09), radius: 12, y: 4)
        .shadow(color: .black.opacity(dark ? 0.18 : 0.06), radius: 2, y: 1)
        .contentShape(shape)
    }
}

struct MoreButton: View {
    @Binding var expanded: Bool
    let count: Int

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.up" : "ellipsis").font(.system(size: 10)).frame(width: 16)
                Text(expanded ? "panel.show_less" : "panel.show_all \(count)").font(.system(size: 12))
            }
            .foregroundStyle(VeilTheme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
