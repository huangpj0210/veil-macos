import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Workspace file browser & lightweight UTF-8 text editor (WS-11).
/// All file listing, reads, and atomic saves go through VP (`file.list`,
/// `file.read`, `file.write`) so the host remains the single source of truth.
struct FilesPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    @Binding var reviewComments: [ReviewComment]
    @State private var commentingLine: DiffLineTarget?
    var isActive: Bool = true
    var initialQuery = ""
    var initialFilePath = ""
    var onConsumeInitialQuery: () -> Void = {}
    var onConsumeInitialFilePath: () -> Void = {}

    @State private var query = ""
    @State private var workspace = ""
    @State private var entriesByDir: [String: [VPFileEntry]] = [:]
    @State private var expandedDirs: Set<String> = []
    @State private var loadingDirs: Set<String> = []
    @State private var searchPaths: [String] = []
    @State private var loadingList = false
    @State private var listFailure: VPVeilError?
    @State private var refreshes = 0

    @State private var selectedPath: String?
    @State private var openedFile: VPFileReadResponse?
    @State private var draftContent = ""
    @State private var isEditing = false
    @State private var editorFocusToken = 0
    @State private var loadingFile = false
    @State private var savingFile = false
    @State private var fileFailure: VPVeilError?
    @State private var conflictError = false
    @State private var savedBadge = false
    @State private var savedBadgeTask: Task<Void, Never>?

    @State private var pendingAction: PendingUnsavedAction?
    @State private var panelWidth: CGFloat = 0
    @State private var svgDisplayMode: SVGDisplayMode = .preview
    @State private var decodedImage: DecodedFileImage?
    @State private var imageZoom: FileImageZoomMode = .fit
    @State private var imageViewportSize: CGSize = .zero
    @State private var draftOwner = UUID()
    @State private var quickLookURL: URL?

    private enum SVGDisplayMode: String {
        case preview
        case source
    }

    private enum PendingUnsavedAction {
        case openFile(String, startEditing: Bool)
        case backToList
        case exitEditMode
        case reloadFile(String)
    }

    private struct FlatTreeRow: Identifiable {
        let entry: VPFileEntry
        let depth: Int
        var id: String { entry.path }
    }

    private var isSplitLayout: Bool { panelWidth >= 560 }

    private var canEditCurrentFile: Bool {
        guard let openedFile else { return false }
        return !openedFile.isBinary && !openedFile.tooLarge && !openedFile.readOnly
    }

    private var isEffectivelyEditing: Bool {
        isEditing && canEditCurrentFile
    }

    private var isDirty: Bool {
        guard let openedFile, !openedFile.isBinary, !openedFile.tooLarge else { return false }
        return draftContent != openedFile.content
    }

    private var isShowingImagePreview: Bool {
        guard let openedFile, !openedFile.tooLarge, openedFile.isImageFile else { return false }
        if openedFile.isSVGImage {
            return svgDisplayMode == .preview
        }
        return openedFile.isBinary
    }

    private var loadKey: String {
        "\(thread.id)|\(query)|\(refreshes)|\(host.connection == .connected)"
    }

    private var flattenedTree: [FlatTreeRow] {
        var rows: [FlatTreeRow] = []
        func append(dir: String, depth: Int) {
            guard let children = entriesByDir[dir] else { return }
            for entry in children {
                rows.append(FlatTreeRow(entry: entry, depth: depth))
                if entry.isDirectory, expandedDirs.contains(entry.path) {
                    append(dir: entry.path, depth: depth + 1)
                }
            }
        }
        append(dir: "", depth: 0)
        return rows
    }

    var body: some View {
        Group {
            if isSplitLayout {
                HStack(spacing: 0) {
                    browserPane
                        .frame(width: 224)
                    Rectangle().fill(VeilTheme.separator).frame(width: 1)
                    editorOrPlaceholderPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if selectedPath != nil {
                editorOrPlaceholderPane
            } else {
                browserPane
            }
        }
        .background(VeilTheme.background)
        .veilQuickLookPreview($quickLookURL)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { panelWidth = $0 }
        .onAppear {
            // Restore first so a deep link to another file goes through the unsaved-changes dialog.
            restoreParkedDraft()
            applyInitialQuery()
            applyInitialFilePath()
        }
        .onChange(of: initialQuery) { applyInitialQuery() }
        .onChange(of: initialFilePath) { applyInitialFilePath() }
        .task(id: loadKey) {
            if !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled else { return }
            }
            await loadBrowser()
        }
        .onDisappear { syncDraftToStore() }
        .onChange(of: draftContent) { syncDraftToStore() }
        .onChange(of: isEditing) { syncDraftToStore() }
        .confirmationDialog(
            "inspector.files.unsaved.title",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("inspector.files.unsaved.save") {
                let action = pendingAction
                pendingAction = nil
                Task {
                    if await saveFile(forceOverwrite: false) {
                        runPendingAction(action)
                    }
                }
            }
            Button("inspector.files.unsaved.discard", role: .destructive) {
                let action = pendingAction
                pendingAction = nil
                discardUnsavedAndRun(action)
            }
            Button("inspector.files.unsaved.cancel", role: .cancel) {
                pendingAction = nil
            }
        } message: {
            switch pendingAction {
            case .exitEditMode:
                Text("inspector.files.unsaved.exit_editing.message")
            case .reloadFile:
                Text("inspector.files.unsaved.reload.message")
            case .openFile, .backToList, nil:
                Text("inspector.files.unsaved.message")
            }
        }
    }

    private var browserPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                TextField("inspector.files.search", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .help(Text("inspector.files.search.clear"))
                }
                if loadingList { ProgressView().controlSize(.mini) }
                ChromeButton("arrow.clockwise", help: "inspector.files.refresh") {
                    refreshes += 1
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
            browserBody
        }
        .background(VeilTheme.background)
    }

    @ViewBuilder private var browserBody: some View {
        if let listFailure {
            ContentUnavailableView {
                Label("inspector.files.unavailable.title", systemImage: "folder")
            } description: {
                Text(verbatim: ErrorText.describe(listFailure))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(18)
        } else if !query.isEmpty {
            if searchPaths.isEmpty, !loadingList {
                InspectorMessage(
                    icon: "folder",
                    title: "inspector.files.empty.title",
                    message: "inspector.files.empty.message"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(searchPaths, id: \.self) { path in
                            SearchFileRow(
                                path: path,
                                workspace: workspace,
                                selected: selectedPath == path,
                                onSelect: { requestOpenFile(path, startEditing: false) },
                                onEdit: { requestOpenFile(path, startEditing: true) },
                                onCopyPath: { copyToPasteboard(path) }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        } else if flattenedTree.isEmpty, !loadingList {
            InspectorMessage(
                icon: "folder",
                title: "inspector.files.empty.title",
                message: "inspector.files.empty.message"
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(flattenedTree) { row in
                        TreeEntryRow(
                            entry: row.entry,
                            depth: row.depth,
                            workspace: workspace,
                            expanded: expandedDirs.contains(row.entry.path),
                            loadingChildren: loadingDirs.contains(row.entry.path),
                            selected: selectedPath == row.entry.path,
                            onActivate: {
                                if row.entry.isDirectory {
                                    toggleDirectory(row.entry.path)
                                } else {
                                    requestOpenFile(row.entry.path, startEditing: false)
                                }
                            },
                            onEdit: {
                                if !row.entry.isDirectory {
                                    requestOpenFile(row.entry.path, startEditing: true)
                                }
                            },
                            onCopyPath: { copyToPasteboard(row.entry.path) }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private var editorOrPlaceholderPane: some View {
        if let selectedPath {
            editorPane(path: selectedPath)
        } else {
            InspectorMessage(
                icon: "doc.text",
                title: "inspector.files.select.title",
                message: "inspector.files.select.message"
            )
        }
    }

    private func editorPane(path: String) -> some View {
        let name = (path as NSString).lastPathComponent
        let parent = (path as NSString).deletingLastPathComponent
        let directory = parent == "." ? "" : parent
        let absolute = (workspace as NSString).appendingPathComponent(path)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !isSplitLayout {
                    ChromeButton("chevron.left", help: "inspector.files.back") {
                        requestBackToList()
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(verbatim: name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                            .lineLimit(1)
                        if isDirty {
                            Circle()
                                .fill(VeilTheme.accent)
                                .frame(width: 6, height: 6)
                                .help(Text("inspector.files.unsaved.badge"))
                        }
                    }
                    if !directory.isEmpty {
                        Text(verbatim: directory)
                            .font(.system(size: 10.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                if loadingFile {
                    ProgressView().controlSize(.mini)
                }

                if let openedFile, openedFile.isSVGImage, !openedFile.tooLarge {
                    Picker("", selection: $svgDisplayMode) {
                        Text("inspector.files.mode.preview").tag(SVGDisplayMode.preview)
                        Text("inspector.files.mode.source").tag(SVGDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .labelsHidden()
                    .fixedSize()
                }

                if isEffectivelyEditing {
                    if isDirty {
                        Button("inspector.files.revert") {
                            revertDraft()
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .disabled(savingFile)
                    }

                    saveButton
                }

                ChromeButton("arrow.clockwise", help: "inspector.files.reload") {
                    requestReloadFile(path)
                }

                if !workspace.isEmpty {
                    ChromeButton("eye", help: "inspector.files.quick_look") {
                        quickLookURL = URL(fileURLWithPath: absolute)
                    }
                }

                Menu {
                    if isShowingImagePreview, let decoded = decodedImage {
                        Button("inspector.files.copy_image") {
                            copyImageToPasteboard(decoded.image)
                        }
                        Divider()
                    }
                    if let openedFile, !openedFile.isBinary, !openedFile.tooLarge {
                        if isEffectivelyEditing {
                            Button("inspector.files.exit_editing") {
                                requestExitEditMode()
                            }
                        } else {
                            Button("inspector.files.enable_editing") {
                                enableEditing()
                            }
                            .disabled(openedFile.readOnly)
                        }
                        Divider()
                    }
                    if !workspace.isEmpty {
                        Button("inspector.files.open") {
                            openExternally(absolute)
                        }
                        Button("inspector.files.reveal") {
                            Finder.reveal(absolute)
                        }
                    }
                    Button("inspector.files.copy_path") {
                        copyToPasteboard(path)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(Text("inspector.files.more"))
                .accessibilityLabel(Text("inspector.files.more"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

            Rectangle().fill(VeilTheme.separator).frame(height: 1)

            if conflictError {
                FilesPanelConflictBanner(
                    savingFile: savingFile,
                    onReload: {
                        conflictError = false
                        Task { await loadFile(path: path, startEditing: isEditing) }
                    },
                    onOverwrite: {
                        Task { await saveFile(forceOverwrite: true) }
                    }
                )
                Rectangle().fill(VeilTheme.separator).frame(height: 1)
            }

            editorContent(path: path, absolute: absolute)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: svgDisplayMode) { _, mode in
                    if mode == .preview, let openedFile, openedFile.isSVGImage {
                        decodedImage = DecodedFileImage.decode(from: openedFile, svgTextOverride: draftContent)
                    }
                }

            if let openedFile {
                Rectangle().fill(VeilTheme.separator).frame(height: 1)
                FilesPanelFooter(
                    file: openedFile,
                    draftContent: draftContent,
                    isShowingImagePreview: isShowingImagePreview,
                    decodedImage: decodedImage,
                    imageViewportSize: imageViewportSize,
                    imageZoom: $imageZoom,
                    isEffectivelyEditing: isEffectivelyEditing,
                    savingFile: savingFile,
                    savedBadge: savedBadge,
                    fileFailure: fileFailure,
                    conflictError: conflictError
                )
            }
        }
        .background(VeilTheme.background)
    }

    @ViewBuilder private var saveButton: some View {
        let base = Button("inspector.files.save") {
            Task { await saveFile(forceOverwrite: false) }
        }
        .buttonStyle(PrimaryCapsuleStyle())
        .disabled(!isDirty || savingFile)
        if isActive {
            base.keyboardShortcut("s", modifiers: .command)
        } else {
            base
        }
    }

    @ViewBuilder private func editorContent(path: String, absolute: String) -> some View {
        if let fileFailure, !conflictError {
            ContentUnavailableView {
                Label("inspector.files.unavailable.title", systemImage: "doc.text")
            } description: {
                Text(verbatim: ErrorText.describe(fileFailure))
            } actions: {
                Button("inspector.files.reload") {
                    Task { await loadFile(path: path, startEditing: isEditing) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(18)
        } else if let openedFile {
            if openedFile.tooLarge {
                let formatted = ByteCountFormatter.string(fromByteCount: Int64(openedFile.sizeBytes), countStyle: .file)
                ContentUnavailableView {
                    Label("inspector.files.too_large.title", systemImage: openedFile.isImageFile ? "photo" : "doc.badge.ellipsis")
                } description: {
                    if openedFile.isImageFile {
                        Text("inspector.files.image.too_large.message \(formatted)")
                    } else {
                        Text("inspector.files.too_large.message \(formatted)")
                    }
                } actions: {
                    if !workspace.isEmpty {
                        Button("inspector.files.open") { openExternally(absolute) }
                        Button("inspector.files.reveal") { Finder.reveal(absolute) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(18)
            } else if isShowingImagePreview {
                if let decoded = decodedImage {
                    FileImagePreviewCanvas(
                        decoded: decoded,
                        zoom: $imageZoom,
                        viewportSize: $imageViewportSize,
                        canOpenExternally: !workspace.isEmpty,
                        onCopyImage: { copyImageToPasteboard(decoded.image) },
                        onOpenExternally: { openExternally(absolute) },
                        onRevealInFinder: { Finder.reveal(absolute) },
                        onCopyPath: { copyToPasteboard(path) }
                    )
                } else {
                    ContentUnavailableView {
                        Label("inspector.files.image.invalid.title", systemImage: "photo.badge.exclamationmark")
                    } description: {
                        Text("inspector.files.image.invalid.message")
                    } actions: {
                        if openedFile.isSVGImage {
                            Button("inspector.files.mode.source") {
                                svgDisplayMode = .source
                            }
                        }
                        if !workspace.isEmpty {
                            Button("inspector.files.open") { openExternally(absolute) }
                            Button("inspector.files.reveal") { Finder.reveal(absolute) }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(18)
                }
            } else if openedFile.isBinary {
                ContentUnavailableView {
                    Label("inspector.files.binary.title", systemImage: "doc.zipper")
                } description: {
                    Text("inspector.files.binary.message")
                } actions: {
                    if !workspace.isEmpty {
                        Button("inspector.files.open") { openExternally(absolute) }
                        Button("inspector.files.reveal") { Finder.reveal(absolute) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(18)
            } else {
                LightweightCodeTextView(
                    text: $draftContent,
                    isEditable: isEffectivelyEditing && !savingFile,
                    focusToken: editorFocusToken,
                    comment: { number, snippet in
                        commentingLine = DiffLineTarget(path: path, side: "new", lineNumber: number, text: snippet)
                    }
                )
                .popover(isPresented: Binding(get: { commentingLine != nil }, set: { if !$0 { commentingLine = nil } })) {
                    if let target = commentingLine {
                        InlineCommentEditor(target: target, reviewComments: $reviewComments) { commentingLine = nil }
                    }
                }
                .onChange(of: path) { commentingLine = nil }
            }
        } else if loadingFile {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            InspectorMessage(
                icon: "doc.text",
                title: "inspector.files.select.title",
                message: "inspector.files.select.message"
            )
        }
    }

    // MARK: Actions

    private func applyInitialQuery() {
        guard !initialQuery.isEmpty else { return }
        if query != initialQuery {
            query = initialQuery
        }
        onConsumeInitialQuery()
    }

    private func applyInitialFilePath() {
        guard !initialFilePath.isEmpty else { return }
        let target = initialFilePath
        onConsumeInitialFilePath()
        requestOpenFile(target, startEditing: false)
    }

    private func enableEditing() {
        guard canEditCurrentFile else { return }
        if openedFile?.isSVGImage == true {
            svgDisplayMode = .source
        }
        isEditing = true
        editorFocusToken += 1
    }

    private func exitEditMode() {
        isEditing = false
        conflictError = false
    }

    private func requestExitEditMode() {
        if isDirty {
            pendingAction = .exitEditMode
            return
        }
        exitEditMode()
    }

    private func requestReloadFile(_ path: String) {
        if isDirty {
            pendingAction = .reloadFile(path)
            return
        }
        Task { await loadFile(path: path, startEditing: isEditing) }
    }

    private func requestOpenFile(_ path: String, startEditing: Bool = false) {
        if selectedPath == path, openedFile != nil {
            if startEditing {
                enableEditing()
            }
            return
        }
        if isDirty {
            pendingAction = .openFile(path, startEditing: startEditing)
            return
        }
        Task { await loadFile(path: path, startEditing: startEditing) }
    }

    private func requestBackToList() {
        if isDirty {
            pendingAction = .backToList
            return
        }
        clearSelection()
    }

    private func runPendingAction(_ action: PendingUnsavedAction?) {
        guard let action else { return }
        switch action {
        case let .openFile(path, startEditing):
            Task { await loadFile(path: path, startEditing: startEditing) }
        case .backToList:
            clearSelection()
        case .exitEditMode:
            exitEditMode()
        case let .reloadFile(path):
            Task { await loadFile(path: path, startEditing: isEditing) }
        }
    }

    private func discardUnsavedAndRun(_ action: PendingUnsavedAction?) {
        revertDraft()
        runPendingAction(action)
    }

    private func clearSelection() {
        if let selectedPath { window.fileDrafts.clear(threadID: thread.id, path: selectedPath, owner: draftOwner) }
        selectedPath = nil
        openedFile = nil
        decodedImage = nil
        imageZoom = .fit
        svgDisplayMode = .preview
        draftContent = ""
        isEditing = false
        fileFailure = nil
        conflictError = false
        savedBadge = false
    }

    private func revertDraft() {
        guard let openedFile else { return }
        draftContent = openedFile.content
        syncDraftToStore()
        if openedFile.isSVGImage {
            decodedImage = DecodedFileImage.decode(from: openedFile, svgTextOverride: openedFile.content)
        }
        fileFailure = nil
        conflictError = false
    }

    /// Mirrors the dirty editing session into the window's store so it
    /// survives the panel being destroyed on thread switches; the entry is
    /// cleared as soon as the session is clean again.
    private func syncDraftToStore() {
        guard let path = selectedPath, let file = openedFile else { return }
        if isDirty {
            window.fileDrafts.park(threadID: thread.id, owner: draftOwner, snapshot: .init(
                path: path, file: file, draft: draftContent,
                isEditing: isEditing, svgSourceMode: svgDisplayMode == .source
            ))
        } else {
            window.fileDrafts.clear(threadID: thread.id, path: path, owner: draftOwner)
        }
    }

    /// Reopens a parked dirty session exactly as it was left. The parked file
    /// snapshot stays the save base, so concurrent disk changes surface as
    /// conflicts instead of silently overwriting.
    private func restoreParkedDraft(path: String? = nil) {
        guard selectedPath == nil, openedFile == nil,
              let snapshot = window.fileDrafts.claim(threadID: thread.id, path: path, owner: draftOwner) else { return }
        selectedPath = snapshot.path
        openedFile = snapshot.file
        draftContent = snapshot.draft
        isEditing = snapshot.isEditing
        svgDisplayMode = snapshot.svgSourceMode ? .source : .preview
        if snapshot.file.isSVGImage {
            decodedImage = DecodedFileImage.decode(from: snapshot.file, svgTextOverride: snapshot.draft)
        }
    }

    private func toggleDirectory(_ path: String) {
        if expandedDirs.contains(path) {
            expandedDirs.remove(path)
            return
        }
        expandedDirs.insert(path)
        if entriesByDir[path] == nil {
            Task { await loadDirectory(path) }
        }
    }

    private func loadBrowser() async {
        loadingList = true
        defer { loadingList = false }
        if !query.isEmpty {
            do {
                let response: VPFileFindResponse = try await host.request(.fileFind, VPFileFindRequest.with {
                    $0.threadID = thread.id
                    $0.query = query
                    $0.limit = 200
                })
                guard !Task.isCancelled else { return }
                searchPaths = response.paths
                workspace = response.workspace
                listFailure = nil
            } catch let error as VPRemoteError {
                guard !Task.isCancelled else { return }
                listFailure = error.error
                searchPaths = []
            } catch {
                guard !Task.isCancelled else { return }
                listFailure = VPVeilError(code: VPErrorCode.connectionClosed)
                searchPaths = []
            }
            return
        }

        await loadDirectory("")
        let dirsToReload = expandedDirs.sorted { $0.count < $1.count }
        for dir in dirsToReload where !Task.isCancelled {
            await loadDirectory(dir)
        }
    }

    private func loadDirectory(_ directory: String) async {
        loadingDirs.insert(directory)
        defer { loadingDirs.remove(directory) }
        do {
            let response: VPFileListResponse = try await host.request(.fileList, VPFileListRequest.with {
                $0.threadID = thread.id
                $0.directory = directory
            })
            guard !Task.isCancelled else { return }
            entriesByDir[directory] = response.entries
            if !response.workspace.isEmpty {
                workspace = response.workspace
            }
            listFailure = nil
        } catch let error as VPRemoteError {
            guard !Task.isCancelled else { return }
            if directory.isEmpty {
                listFailure = error.error
                entriesByDir = [:]
            }
        } catch {
            guard !Task.isCancelled else { return }
            if directory.isEmpty {
                listFailure = VPVeilError(code: VPErrorCode.connectionClosed)
                entriesByDir = [:]
            }
        }
    }

    private func loadFile(path: String, startEditing: Bool) async {
        let wasSameFile = (selectedPath == path)
        let wasEditing = isEditing
        if !wasSameFile {
            clearSelection()
            restoreParkedDraft(path: path)
            if selectedPath != nil { return }
        }
        selectedPath = path
        if !wasSameFile {
            isEditing = false
            imageZoom = .fit
            svgDisplayMode = startEditing ? .source : .preview
        }
        loadingFile = true
        fileFailure = nil
        conflictError = false
        savedBadge = false
        defer { loadingFile = false }

        do {
            let response: VPFileReadResponse = try await host.request(.fileRead, VPFileReadRequest.with {
                $0.threadID = thread.id
                $0.path = path
            })
            guard !Task.isCancelled, selectedPath == path else { return }
            openedFile = response
            draftContent = response.content
            decodedImage = response.tooLarge ? nil : DecodedFileImage.decode(from: response)
            fileFailure = nil
            let editable = startEditing && !response.isBinary && !response.tooLarge && !response.readOnly
            if editable && response.isSVGImage {
                svgDisplayMode = .source
            } else if !wasSameFile {
                svgDisplayMode = .preview
            }
            isEditing = editable
            if editable && (!wasSameFile || !wasEditing) {
                editorFocusToken += 1
            }
        } catch let error as VPRemoteError {
            guard !Task.isCancelled, selectedPath == path else { return }
            openedFile = nil
            decodedImage = nil
            draftContent = ""
            isEditing = false
            fileFailure = error.error
        } catch {
            guard !Task.isCancelled, selectedPath == path else { return }
            openedFile = nil
            decodedImage = nil
            draftContent = ""
            isEditing = false
            fileFailure = VPVeilError(code: VPErrorCode.connectionClosed)
        }
    }

    @discardableResult
    private func saveFile(forceOverwrite: Bool) async -> Bool {
        guard isEffectivelyEditing, let path = selectedPath, let current = openedFile else {
            return false
        }
        let submitted = draftContent
        savingFile = true
        fileFailure = nil
        conflictError = false
        defer { savingFile = false }

        do {
            let response: VPFileWriteResponse = try await host.request(.fileWrite, VPFileWriteRequest.with {
                $0.threadID = thread.id
                $0.path = path
                $0.content = submitted
                if !forceOverwrite {
                    $0.expectedSha256 = current.sha256
                }
            })
            guard selectedPath == path else { return false }
            let updated = VPFileReadResponse.with {
                $0.path = response.path
                $0.content = submitted
                $0.sha256 = response.sha256
                $0.sizeBytes = response.sizeBytes
                $0.modifiedAtMs = response.modifiedAtMs
                $0.isBinary = false
                $0.tooLarge = false
                $0.readOnly = current.readOnly
                $0.mediaType = current.mediaType
            }
            openedFile = updated
            if updated.isSVGImage {
                decodedImage = DecodedFileImage.decode(from: updated, svgTextOverride: draftContent)
            }
            syncDraftToStore()
            guard !isDirty else { return false }
            showSavedBadge()
            return true
        } catch let error as VPRemoteError {
            fileFailure = error.error
            if error.error.code == VPErrorCode.workspaceFileConflict {
                conflictError = true
            }
            return false
        } catch {
            fileFailure = VPVeilError(code: VPErrorCode.connectionClosed)
            return false
        }
    }

    private func showSavedBadge() {
        savedBadgeTask?.cancel()
        savedBadge = true
        savedBadgeTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            savedBadge = false
        }
    }

    private func openExternally(_ absolutePath: String) {
        guard !workspace.isEmpty, FileManager.default.fileExists(atPath: absolutePath) else { return }
        SafeExternalOpen.open(absolutePath)
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyImageToPasteboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }
}
