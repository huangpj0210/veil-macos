import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Default launcher shown for a New Tab in the right-hand inspector sidebar:
/// a centered search/URL capsule and an "Open" grid of all sidebar apps.
struct InspectorNewTabView: View {
    @Environment(HostStore.self) private var host
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let thread: VPThreadSummary
    let changedFiles: Int
    let runningSubagents: Int
    let openTools: Set<InspectorTool>
    let focusRequest: Int
    let isActive: Bool
    let onOpenTool: (InspectorTool) -> Void
    let onOpenURL: (String) -> Void
    let onOpenURLIncognito: (String) -> Void
    let onOpenBrowser: () -> Void
    let onOpenBrowserIncognito: () -> Void
    let onOpenTerminal: () -> Void
    let onOpenFilesWithQuery: (String) -> Void
    var onOpenFilePath: ((String) -> Void)? = nil

    @State private var query = ""
    @State private var matchedFiles: [String] = []
    @State private var workspaceRoot = ""
    @State private var searchingFiles = false
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func filteredTools(trimmed: String, detectedURL: String?) -> [InspectorTool] {
        guard !trimmed.isEmpty, detectedURL == nil else {
            return InspectorTool.allCases
        }
        return InspectorTool.allCases.filter { tool in
            tool.localizedTitle.localizedCaseInsensitiveContains(trimmed)
                || tool.rawValue.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var searchKey: String {
        "\(thread.id)|\(trimmedQuery)|\(host.connection == .connected)"
    }

    var body: some View {
        let trimmed = trimmedQuery
        let detectedURL = InspectorURLParser.normalize(trimmed)
        let tools = filteredTools(trimmed: trimmed, detectedURL: detectedURL)

        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    searchBar(
                        trimmed: trimmed,
                        detectedURL: detectedURL,
                        filteredTools: tools
                    )
                    if let url = detectedURL {
                        openURLRow(url)
                    } else if !trimmed.isEmpty && !matchedFiles.isEmpty {
                        fileMatchesSection(trimmed: trimmed)
                    }
                    if !tools.isEmpty {
                        appsSection(tools: tools)
                    } else if !trimmed.isEmpty && detectedURL == nil && matchedFiles.isEmpty && !searchingFiles {
                        Text("inspector.new_tab.no_matches")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 8)
                    }
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .center)
            }
            .scrollIndicators(.never)
        }
        .background(VeilTheme.background)
        .onAppear {
            if isActive { searchFocused = true }
        }
        .onChange(of: isActive) { _, nowActive in
            searchFocused = nowActive
        }
        .onChange(of: focusRequest) {
            if isActive { searchFocused = true }
        }
        .task(id: searchKey) {
            await searchFiles(trimmed: trimmed, isURL: detectedURL != nil)
        }
    }

    // MARK: Search / URL Bar

    private func searchBar(
        trimmed: String,
        detectedURL: String?,
        filteredTools: [InspectorTool]
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: detectedURL != nil ? "globe" : "magnifyingglass")
                .font(.system(size: 13.5))
                .foregroundStyle(detectedURL != nil ? VeilTheme.accent : VeilTheme.secondaryText)

            TextField(text: $query, prompt: Text("inspector.new_tab.search_placeholder")) {
                EmptyView()
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .foregroundStyle(VeilTheme.primaryText)
            .focused($searchFocused)
            .onSubmit { submit(trimmed: trimmed, detectedURL: detectedURL, filteredTools: filteredTools) }
            .onExitCommand {
                if !query.isEmpty {
                    query = ""
                    matchedFiles = []
                }
            }
            .accessibilityIdentifier("inspector.new_tab.search")

            if searchingFiles {
                ProgressView().controlSize(.mini)
            }

            if !query.isEmpty {
                Button {
                    query = ""
                    matchedFiles = []
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                .buttonStyle(.plain)
                .help(Text("inspector.new_tab.clear"))
                .accessibilityLabel(Text("inspector.new_tab.clear"))
            }

            if let url = detectedURL {
                Button {
                    onOpenURL(url)
                } label: {
                    Image(systemName: "arrow.right.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(VeilTheme.accent)
                }
                .buttonStyle(.plain)
                .help(Text("inspector.new_tab.open_in_browser"))
                .accessibilityLabel(Text("inspector.new_tab.open_in_browser"))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(searchFocused ? VeilTheme.surfaceRaised : VeilTheme.surface, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    searchFocused ? VeilTheme.accent.opacity(0.6) : VeilTheme.border.opacity(0.45),
                    lineWidth: 1
                )
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: searchFocused)
    }

    private func openURLRow(_ url: String) -> some View {
        HStack(spacing: 8) {
            Button {
                onOpenURL(url)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 13.5))
                        .foregroundStyle(VeilTheme.accent)
                        .frame(width: 20)
                    Text("inspector.new_tab.open_url \(url)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("inspector.new_tab.open_in_browser")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(VeilTheme.border.opacity(0.45), lineWidth: 1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverHighlightStyle())

            if host.isConnected {
                Button {
                    onOpenURLIncognito(url)
                } label: {
                    Label("inspector.new_tab.open_incognito", systemImage: "eye.slash")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(VeilTheme.border.opacity(0.45), lineWidth: 1)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(HoverHighlightStyle())
                .help(Text("browser.incognito.tooltip"))
            }
        }
    }

    // MARK: Workspace Files

    private func fileMatchesSection(trimmed: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("inspector.new_tab.files")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                Button("inspector.new_tab.view_all_files") {
                    onOpenFilesWithQuery(trimmed)
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }

            VStack(spacing: 0) {
                ForEach(matchedFiles.prefix(6), id: \.self) { path in
                    NewTabFileRow(path: path, workspace: workspaceRoot, onSelect: onOpenFilePath.map { action in
                        { action(path) }
                    })
                }
            }
            .padding(.vertical, 4)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(VeilTheme.border.opacity(0.4), lineWidth: 1)
            }
        }
    }

    // MARK: Open Apps Grid

    private func appsSection(tools: [InspectorTool]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("inspector.new_tab.open")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 8)
                if host.isConnected, tools.contains(.browser) {
                    Button {
                        onOpenBrowserIncognito()
                    } label: {
                        Label("inspector.new_tab.open_incognito_browser", systemImage: "eye.slash")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .help(Text("browser.incognito.tooltip"))
                }
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 112, maximum: 148), spacing: 10)],
                spacing: 10
            ) {
                ForEach(tools) { tool in
                    InspectorAppCard(
                        tool: tool,
                        badgeCount: badgeCount(for: tool),
                        isOpen: openTools.contains(tool),
                        reduceMotion: reduceMotion
                    ) {
                        if tool == .browser {
                            onOpenBrowser()
                        } else if tool == .terminal {
                            onOpenTerminal()
                        } else {
                            onOpenTool(tool)
                        }
                    }
                    .contextMenu {
                        if host.isConnected, tool == .browser {
                            Button("browser.open_new_incognito", action: onOpenBrowserIncognito)
                        }
                    }
                }
            }
        }
    }

    private func badgeCount(for tool: InspectorTool) -> Int {
        switch tool {
        case .changes: changedFiles
        case .subagents: runningSubagents
        default: 0
        }
    }

    // MARK: Actions

    private func submit(trimmed: String, detectedURL: String?, filteredTools: [InspectorTool]) {
        if let url = detectedURL {
            onOpenURL(url)
            return
        }
        if filteredTools.count == 1, let single = filteredTools.first {
            if single == .browser {
                onOpenBrowser()
            } else if single == .terminal {
                onOpenTerminal()
            } else {
                onOpenTool(single)
            }
            return
        }
        if !trimmed.isEmpty {
            onOpenFilesWithQuery(trimmed)
        }
    }

    private func searchFiles(trimmed: String, isURL: Bool) async {
        guard !trimmed.isEmpty, !isURL, host.connection == .connected else {
            if !matchedFiles.isEmpty { matchedFiles = [] }
            if searchingFiles { searchingFiles = false }
            return
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        searchingFiles = true
        defer { searchingFiles = false }
        do {
            let response: VPFileFindResponse = try await host.request(.fileFind, VPFileFindRequest.with {
                $0.threadID = thread.id
                $0.query = trimmed
                $0.limit = 6
            })
            guard !Task.isCancelled else { return }
            matchedFiles = response.paths
            workspaceRoot = response.workspace
        } catch {
            guard !Task.isCancelled else { return }
            matchedFiles = []
        }
    }
}

private struct AppCardButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct InspectorAppCard: View {
    let tool: InspectorTool
    let badgeCount: Int
    let isOpen: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: tool.icon)
                        .font(.system(size: 14))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 0)
                    if badgeCount > 0 {
                        Text(badgeCount, format: .number)
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(VeilTheme.link)
                    } else if isOpen {
                        Circle()
                            .fill(VeilTheme.accent.opacity(0.75))
                            .frame(width: 6, height: 6)
                    }
                }
                Spacer(minLength: 0)
                Text(tool.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 82, maxHeight: 82, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(hovering ? VeilTheme.surfaceRaised : VeilTheme.surface)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(VeilTheme.border.opacity(hovering ? 0.7 : 0.4), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppCardButtonStyle(reduceMotion: reduceMotion))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityIdentifier("inspector.launcher.\(tool.rawValue)")
    }
}

private struct NewTabFileRow: View {
    let path: String
    let workspace: String
    var onSelect: (() -> Void)? = nil

    private var absolute: String { (workspace as NSString).appendingPathComponent(path) }
    private var name: String { (path as NSString).lastPathComponent }
    private var directory: String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == "." ? "" : parent
    }

    var body: some View {
        Button {
            if let onSelect {
                onSelect()
            } else {
                openExternally()
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: WorkspaceImageKind.isImagePath(path) ? "photo" : "doc.text")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 17)
                Text(verbatim: name)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                if !directory.isEmpty {
                    Text(verbatim: directory)
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .help(Text(verbatim: path))
        .contextMenu {
            Button("inspector.files.open", action: openExternally)
            Button("inspector.files.reveal") { Finder.reveal(absolute) }
            Button("inspector.files.copy_path") { copy(path) }
        }
    }

    private func openExternally() {
        guard FileManager.default.fileExists(atPath: absolute) else { return }
        SafeExternalOpen.open(absolute)
    }
}
