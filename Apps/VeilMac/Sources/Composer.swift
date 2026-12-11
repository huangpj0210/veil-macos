import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A file on its way into a message (THR-04): referenced in place when it is
/// in the workspace, otherwise uploaded to the host first.
typealias ComposerAttachment = DraftAttachment

private struct ModelButtonBounds: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// The floating prompt box: text, then a row with attachments, the permission
/// mode, the model picker, and send or stop (THR-03, APR-01, MA-20).
struct ComposerCard<Accessory: View>: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    @Binding var draft: String
    @Binding var attachments: [ComposerAttachment]
    /// `@thread` references on the next message (THR-04).
    @Binding var threadRefs: [ComposerThreadRef]
    /// `@model` one-shot routing for the next message (MA-23); nil keeps the
    /// thread's own selection.
    @Binding var route: VPModelSelection?
    /// Inline diff review comments queued for the next message (WS-04).
    @Binding var reviewComments: [ReviewComment]
    /// `@browser` tab mentions queued for the next message.
    @Binding var browserPageRefs: [DraftBrowserPageRef]
    /// Browser viewer element annotations / image crops queued for the next message.
    @Binding var browserAnnotations: [DraftBrowserAnnotation]
    /// Files inside it are referenced in place rather than uploaded.
    let workspace: String?
    /// The thread the composer writes to: file completion searches its
    /// workspace and it stays out of the thread completion. Nil before the
    /// thread exists, which turns the file section off.
    let fileThreadID: String?
    var projectID: String? = nil
    let placeholder: String
    let provider: VPProviderInstance?
    let mode: VPRuntimeMode
    let selection: VPModelSelection
    /// Picking another agent hands this thread over to it (MA-21); otherwise a new thread.
    let inThread: Bool
    let running: Bool
    var canStop: Bool? = nil
    let enabled: Bool
    @Binding var delivery: VPDelivery
    let focusRequest: Int
    let changeMode: (VPRuntimeMode) -> Void
    let changeSelection: (VPModelSelection) -> Void
    let send: () -> Void
    let stop: () -> Void
    @ViewBuilder let accessory: Accessory
    @State private var height: CGFloat = ComposerTextView.minHeight
    @State private var editorFocused = false
    @State private var picker = PanelPresentation()
    @State private var completion = CompletionModel()
    @State private var completionPanel = PanelPresentation()
    @State private var clickAcceptNonce = 0
    @State private var fileSearch: Task<Void, Never>?
    @State private var workspaceSkills: [VPWorkspaceSkill] = []
    @State private var workspaceSkillsKey = ""
    @State private var workspaceSkillTask: Task<Void, Never>?

    private var effectiveProvider: VPProviderInstance? {
        if let routeID = route?.instanceID, !routeID.isEmpty, let target = host.shell.providers[routeID] {
            return target
        }
        if !selection.instanceID.isEmpty, let target = host.shell.providers[selection.instanceID] {
            return target
        }
        return provider
    }

    private var canSend: Bool {
        enabled && attachments.allSatisfy(\.isReady)
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty || !threadRefs.isEmpty || route != nil || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(attachments) { item in
                            HStack(spacing: 4) {
                                AttachmentChip(name: item.name, isImage: item.isImage, reference: item.attachment?.blobID.isEmpty ?? false)
                                    .opacity(item.isReady ? 1 : 0.5)
                                if !item.isReady { ProgressView().controlSize(.mini) }
                                Button { attachments.removeAll { $0.id == item.id } } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.attachment.remove"))
                            }
                        }
                        ForEach(threadRefs) { ref in
                            HStack(spacing: 4) {
                                RefChip(text: ref.title, icon: "bubble.left.and.bubble.right")
                                Button { threadRefs.removeAll { $0.id == ref.id } } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.chip.remove"))
                            }
                        }
                        if let route {
                            HStack(spacing: 4) {
                                RefChip(text: routeLabel(route), icon: "cpu")
                                Button { self.route = nil } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.chip.remove"))
                            }
                            .help(Text("composer.chip.route"))
                        }
                        ForEach(reviewComments) { comment in
                            HStack(spacing: 4) {
                                RefChip(text: comment.chipLabel, icon: "text.bubble")
                                Button { reviewComments.removeAll { $0.id == comment.id } } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.chip.remove"))
                            }
                            .help(Text(verbatim: comment.body))
                        }
                        ForEach(browserPageRefs) { pageRef in
                            HStack(spacing: 4) {
                                RefChip(text: pageRef.chipLabel, icon: "globe")
                                Button { browserPageRefs.removeAll { $0.id == pageRef.id } } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.chip.remove"))
                            }
                            .help(Text(verbatim: pageRef.url))
                        }
                        ForEach(browserAnnotations) { note in
                            HStack(spacing: 4) {
                                RefChip(text: note.chipLabel, icon: "viewfinder")
                                Button { browserAnnotations.removeAll { $0.id == note.id } } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(VeilTheme.tertiaryText)
                                }
                                .buttonStyle(.plain)
                                .help(Text("composer.chip.remove"))
                            }
                            .help(Text(verbatim: note.note))
                        }
                    }
                }
                .scrollIndicators(.never)
                .fixedSize(horizontal: false, vertical: true)
            }
            ComposerTextView(text: $draft, height: $height, focused: $editorFocused,
                             enabled: enabled,
                             focusRequest: isSecondarySplitPane ? 0 : focusRequest, clickAcceptNonce: clickAcceptNonce, submit: { if canSend { send() } },
                             pasteFiles: { urls in add(urls) },
                             pasteImage: { data in upload(data, name: String(localized: "composer.attachment.pasted_image"), type: .png) },
                             pasteLongText: { text in upload(Data(text.utf8), name: String(localized: "composer.attachment.pasted_text"), type: .plainText) },
                             completionChanged: completionChanged, completionKey: completionKey,
                             completionReplacement: { acceptReplacementText() })
                .frame(height: height)
                .overlay(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text(verbatim: placeholder)
                            .font(.system(size: 14))
                            .foregroundStyle(VeilTheme.composerSecondaryText)
                            .padding(.top, 4)
                            .allowsHitTesting(false)
                    }
                }
            // The editor keeps its identity (and marked text) when controls wrap.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    inputOptions
                    Spacer(minLength: 8)
                    accessory
                    modelButton
                    sendButton
                }
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        inputOptions
                        Spacer(minLength: 4)
                    }
                    HStack(spacing: 8) {
                        modelButton
                        Spacer(minLength: 0)
                        accessory
                        sendButton
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            // Clicking the empty margins focuses the editor, without taking
            // clicks or text selection away from the controls above it.
            ComposerSurface(focused: editorFocused)
                .onTapGesture {
                    if !isSecondarySplitPane {
                        window.focusComposer()
                    }
                }
        }
        // Keep one panel alive when ViewThatFits moves the button to another row.
        .backgroundPreferenceValue(ModelButtonBounds.self) { bounds in
            GeometryReader { geometry in
                if let bounds {
                    let button = geometry[bounds]
                    FloatingPanel(presentation: picker, size: ModelPickerPanel.size, placement: .centeredAbove(minHeight: ModelPickerPanel.minHeight)) {
                        ModelPickerPanel(selection: selection, mode: mode, inThread: inThread, change: changeSelection, changeMode: changeMode,
                                         delivery: showsDelivery ? $delivery : nil,
                                         close: { picker.dismiss(returningFocus: $0) })
                            .environment(host)
                            .environment(window)
                    }
                    .frame(width: button.width, height: button.height)
                    .position(x: button.midX, y: button.midY)
                }
            }
        }
        // The passive `@` completion stays aligned to the whole prompt box.
        .background {
            FloatingPanel(presentation: completionPanel, size: CGSize(width: 340, height: CompletionPanel.height(for: completion)), passive: true) {
                CompletionPanel(model: completion) { index in
                    guard index >= 0, index < completion.items.count else { return }
                    completion.selection = index
                    clickAcceptNonce &+= 1
                }
            }
        }
        .onChange(of: effectiveProvider?.id) {
            if completion.trigger == .slash { refilter(trigger: .slash, query: completion.query ?? "") }
        }
        .onChange(of: effectiveProvider?.slashCommands) {
            if completion.trigger == .slash { refilter(trigger: .slash, query: completion.query ?? "") }
        }
        .onChange(of: host.agentLibrary.catalog.revision) {
            if completion.trigger == .slash { refilter(trigger: .slash, query: completion.query ?? "") }
        }
        .onChange(of: host.agentLibrary.loaded) {
            if completion.trigger == .slash { refilter(trigger: .slash, query: completion.query ?? "") }
        }
        #if DEBUG
        // Screenshots: `-VeilPicker open` opens the model picker at launch.
        .task {
            guard UserDefaults.standard.string(forKey: "VeilPicker") == "open" else { return }
            try? await Task.sleep(for: .seconds(1.5))
            picker.isOpen = true
        }
        #endif
    }

    private var multipleAccounts: Bool {
        guard let driver = provider?.driver else { return false }
        return host.shell.providers.values.filter { $0.driver == driver && $0.isOffered }.count > 1
    }

    private var modelButton: some View {
        ModelPickerButton(provider: provider, selection: selection, presentation: picker, multipleAccounts: multipleAccounts)
            .anchorPreference(key: ModelButtonBounds.self, value: .bounds) { $0 }
    }

    @ViewBuilder private var inputOptions: some View {
        Menu {
            Button("composer.attach") { attachFiles() }
        } label: {
            Image(systemName: "plus").font(.system(size: 14, weight: .regular)).frame(width: 24, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .help(Text("composer.add"))

        ModeMenu(modes: provider?.capabilities.permissionModes ?? [.supervised], mode: mode, support: provider?.capabilities.modeSupport ?? [], change: changeMode)
    }

    /// The queue/steer switch sits in the model picker's footer next to the
    /// fast tier; it only matters while a turn runs and the agent can steer.
    private var showsDelivery: Bool { running && provider?.capabilities.steer == true }

    private var showsStop: Bool { canStop ?? running }
    private var isStopButton: Bool { showsStop && !canSend }

    @ViewBuilder private var sendButton: some View {
        Button(action: isStopButton ? stop : send) {
            Image(systemName: isStopButton ? "stop.fill" : "arrow.up")
                .font(.system(size: isStopButton ? 10 : 13, weight: .bold))
                .foregroundStyle(isStopButton ? VeilTheme.background : .white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .background(
                    isStopButton
                        ? VeilTheme.primaryText
                        : (canSend ? VeilTheme.accent : VeilTheme.tertiaryText),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .disabled(!isStopButton && !canSend)
        .keyboardShortcut(isStopButton ? KeyboardShortcut(".", modifiers: .command) : nil)
        .accessibilityLabel(isStopButton ? Text("composer.stop") : Text("composer.send"))
        .help(isStopButton ? Text("composer.stop.help") : Text("composer.send.help"))
        .background {
            if showsStop && !isStopButton {
                Button("composer.stop", action: stop)
                    .buttonStyle(.plain)
                    .keyboardShortcut(".", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    // MARK: `@`, `/`, and `$` completion (THR-04, THR-10)

    private func completionChanged(_ match: (trigger: CompletionTrigger, query: String)?) {
        completion.trigger = match?.trigger
        completion.query = match?.query
        completion.selection = 0
        guard let match else {
            completion.files = []
            completion.browserPages = []
            completion.threads = []
            completion.models = []
            completion.projectSkills = []
            completion.addedSkills = []
            completion.commands = []
            completionPanel.dismiss()
            return
        }
        completionPanel.isOpen = true
        refilter(trigger: match.trigger, query: match.query)
    }

    private func completionKey(_ key: CompletionKey) -> Bool {
        guard completion.isOpen else { return false }
        switch key {
        case .up: completion.move(-1)
        case .down: completion.move(1)
        case .cancel:
            completionPanel.dismiss()
            completion.trigger = nil
            completion.query = nil
        case .accept:
            return acceptCompletion()
        }
        return true
    }

    /// Threads, models, and slash commands filter locally and immediately;
    /// files ask the host, debounced a little so a fast typist does not fan out searches.
    private func refilter(trigger: CompletionTrigger, query: String) {
        let lowered = query.lowercased()
        if trigger == .slash || trigger == .dollar {
            fileSearch?.cancel()
            completion.files = []
            completion.browserPages = []
            completion.threads = []
            completion.models = []
            if !host.agentLibrary.loaded, host.connection == .connected {
                Task { await host.agentLibrary.load(host) }
            }
            let key = "\(fileThreadID ?? "")|\(projectID ?? "")|\(workspace ?? "")"
            if workspaceSkillsKey != key {
                workspaceSkills = []
                workspaceSkillTask?.cancel()
                if host.connection == .connected, (fileThreadID != nil || projectID != nil) {
                    let tid = fileThreadID
                    let pid = projectID
                    workspaceSkillTask = Task { @MainActor in
                        let fetched = await host.workspaceSkills(threadID: tid, projectID: pid)
                        guard !Task.isCancelled else { return }
                        workspaceSkills = fetched
                        workspaceSkillsKey = key
                        if completion.trigger == trigger, completion.query == query {
                            applySkillCompletion(trigger: trigger, query: query)
                        }
                    }
                } else {
                    workspaceSkillsKey = key
                }
            }
            applySkillCompletion(trigger: trigger, query: query)
            return
        }

        completion.projectSkills = []
        completion.addedSkills = []
        completion.commands = []
        let current = fileThreadID
        completion.threads = host.shell.threads.values
            .filter { $0.id != current && !$0.title.isEmpty }
            .filter { lowered.isEmpty || $0.title.lowercased().contains(lowered) }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(5)
            .map { .thread(id: $0.id, title: $0.title, driver: $0.driver) }
        let providers = host.shell.providers.values.filter(\.isReady)
        if lowered.isEmpty, let provider = providers.first(where: { $0.id == selection.instanceID }) ?? providers.first {
            completion.models = ModelPickerRows.of(provider).prefix(5).map { .model(row: $0) }
        } else {
            completion.models = ModelPickerRows.search(query, in: providers, agentName: VeilLabels.instance, driverName: VeilLabels.driver)
                .prefix(5).map { .model(row: $0) }
        }
        fileSearch?.cancel()
        guard let threadID = fileThreadID else {
            completion.files = []
            completion.browserPages = []
            completion.clamp()
            return
        }
        fileSearch = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            async let filesTask = host.findFiles(thread: threadID, query: query)
            async let pagesTask = host.browserPages(for: threadID)
            let (response, pages) = await (filesTask, pagesTask)
            guard !Task.isCancelled, completion.trigger == .at, completion.query == query else { return }
            if let response {
                completion.files = response.paths
            }
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            completion.browserPages = pages.compactMap { page in
                let label = page.label.isEmpty ? page.surfaceID : page.label
                let title = page.title
                let url = page.url
                if !needle.isEmpty,
                   !label.lowercased().contains(needle),
                   !title.lowercased().contains(needle),
                   !url.lowercased().contains(needle) {
                    return nil
                }
                return .browserPage(surfaceID: page.surfaceID, label: label, title: title, url: url)
            }
            completion.clamp()
        }
    }

    private func applySkillCompletion(trigger: CompletionTrigger, query: String) {
        let resolved = SlashCompletionResolver.resolve(
            trigger: trigger,
            query: query,
            inThread: inThread,
            projectID: projectID,
            provider: effectiveProvider,
            library: host.agentLibrary.catalog,
            libraryLoaded: host.agentLibrary.loaded,
            workspaceSkills: workspaceSkills
        )
        completion.projectSkills = resolved.projectSkills
        completion.addedSkills = resolved.addedSkills
        completion.commands = resolved.commands
        completion.clamp()
    }

    private func acceptReplacementText() -> String {
        guard completion.isOpen, !completion.items.isEmpty,
              case let .command(name, _, _, appendSpace, _) = completion.items[completion.selection] else {
            return ""
        }
        if completion.trigger == .dollar {
            return "$\(name) "
        }
        return "/\(name)" + (appendSpace ? " " : "")
    }

    private func acceptCompletion() -> Bool {
        completion.clamp()
        guard completion.isOpen, !completion.items.isEmpty else { return false }
        switch completion.items[completion.selection] {
        case let .file(path):
            guard let workspace else { return false }
            add([URL(fileURLWithPath: (workspace as NSString).appendingPathComponent(path))])
        case let .thread(id, title, _):
            if !threadRefs.contains(where: { $0.id == id }) { threadRefs.append(ComposerThreadRef(id: id, title: title)) }
        case let .browserPage(surfaceID, label, title, url):
            if !browserPageRefs.contains(where: { $0.surfaceID == surfaceID }) {
                browserPageRefs.append(DraftBrowserPageRef(surfaceID: surfaceID, label: label, title: title, url: url))
            }
        case let .model(row):
            route = ModelCatalog.choose(row.model, of: row.provider, from: selection)
        case .command:
            break
        }
        completionPanel.dismiss()
        completion.trigger = nil
        completion.query = nil
        return true
    }

    private func routeLabel(_ route: VPModelSelection) -> String {
        let provider = host.shell.providers[route.instanceID]
        let driver = provider.map(VeilLabels.instance) ?? ""
        guard let model = ModelCatalog.model(of: route, in: provider) else { return driver }
        return "\(driver) \(model.displayName)".trimmingCharacters(in: .whitespaces)
    }

    private func attachFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let workspace { panel.directoryURL = URL(fileURLWithPath: workspace) }
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }

    /// Workspace files (not images) become references the agent reads in place;
    /// anything else is copied to the host, which keeps it outside the project.
    private func add(_ urls: [URL]) {
        for url in urls where !url.hasDirectoryPath {
            let type = UTType(filenameExtension: url.pathExtension) ?? .data
            let image = type.conforms(to: .image) && provider?.capabilities.imageInput == true
            if let workspace, !image, url.path.hasPrefix(workspace.hasSuffix("/") ? workspace : workspace + "/") {
                attachments.append(ComposerAttachment(name: url.lastPathComponent, isImage: false, attachment: .with {
                    $0.path = url.path
                    $0.fileName = url.lastPathComponent
                    $0.mediaType = type.preferredMIMEType ?? ""
                }))
            } else {
                let name = url.lastPathComponent
                let maxBlobBytes = 6 * 1024 * 1024
                if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxBlobBytes {
                    host.presentAttachmentTooLarge()
                    continue
                }
                Task {
                    guard let data = await Task.detached(priority: .userInitiated, operation: { try? Data(contentsOf: url) }).value else { return }
                    upload(data, name: name, type: type)
                }
            }
        }
    }

    private func upload(_ data: Data, name: String, type: UTType) {
        let image = type.conforms(to: .image) && provider?.capabilities.imageInput == true
        let pending = ComposerAttachment(name: name, isImage: image)
        attachments.append(pending)
        Task {
            // Images go as images only to agents that take image input (PRV-07).
            let mediaType = image ? (type.preferredMIMEType ?? "image/png") : (type.conforms(to: .image) ? "application/octet-stream" : type.preferredMIMEType ?? "")
            guard let uploaded = await host.uploadBlob(name: name, mediaType: mediaType, data: data) else {
                attachments.removeAll { $0.id == pending.id }
                return
            }
            if let index = attachments.firstIndex(where: { $0.id == pending.id }) { attachments[index].attachment = uploaded }
        }
    }
}

/// Keep the material and shadow behind the text view, so changing focus
/// never remounts the editor or animates its selection and completion panels.
private struct ComposerSurface: View {
    let focused: Bool
    @Environment(\.appearsActive) private var active
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VeilTheme.Metrics.composerRadius, style: .continuous)
        let highlighted = focused && active
        let increasedContrast = contrast == .increased
        let dark = scheme == .dark
        Group {
            if reduceTransparency || increasedContrast {
                shape.fill(VeilTheme.surfaceRaised)
            } else if #available(macOS 26, *) {
                shape.fill(VeilTheme.surfaceRaised.opacity(0.5))
                    .glassEffect(.regular, in: shape)
            } else {
                shape.fill(.regularMaterial)
                    .overlay(shape.fill(VeilTheme.surfaceRaised.opacity(0.72)))
            }
        }
        .shadow(color: .black.opacity(dark ? 0.24 : 0.09), radius: 12, y: 4)
        .shadow(color: .black.opacity(dark ? 0.18 : 0.06), radius: 2, y: 1)
        .overlay {
            if highlighted || increasedContrast {
                shape.strokeBorder(highlighted ? VeilTheme.link : VeilTheme.primaryText,
                                   lineWidth: increasedContrast ? 2 : 1)
                    .opacity(increasedContrast ? 1 : 0.48)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: highlighted)
        .contentShape(shape)
    }
}

struct ModeMenu: View {
    let modes: [VPRuntimeMode]
    let mode: VPRuntimeMode
    var support: [VPRuntimeModeSupport] = []
    /// A bordered button with the menu indicator, as in the model picker's footer.
    var bordered = false
    let change: (VPRuntimeMode) -> Void

    private var labelColor: Color {
        if mode == .fullAccess { return VeilTheme.warning }
        return bordered ? VeilTheme.secondaryText : VeilTheme.composerSecondaryText
    }

    var body: some View {
        let menu = Menu {
            ForEach(modes, id: \.self) { item in
                Button { change(item) } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: VeilLabels.mode(item))
                            if let native = support.nativeModeLabel(for: item), native != VeilLabels.mode(item) {
                                Text(verbatim: native).font(.system(size: 11)).foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                    } icon: { Image(systemName: item == mode ? "checkmark" : Self.icon(item)) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: Self.icon(mode)).font(.system(size: 11))
                Text(verbatim: VeilLabels.mode(mode)).font(.system(size: 12.5))
            }
            .foregroundStyle(labelColor)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        Group {
            if bordered {
                menu.buttonStyle(.bordered).menuIndicator(.visible)
            } else {
                menu.buttonStyle(.plain).menuIndicator(.hidden)
            }
        }
        .fixedSize()
        .help(Text("composer.mode"))
    }

    static func icon(_ mode: VPRuntimeMode) -> String {
        switch mode {
        case .autoAcceptEdits: "pencil.and.outline"
        case .auto: "wand.and.stars"
        case .fullAccess: "exclamationmark.shield"
        default: "hand.raised"
        }
    }
}


extension Array where Element == VPRuntimeModeSupport {
    func row(for mode: VPRuntimeMode) -> VPRuntimeModeSupport? {
        first { $0.mode == mode }
    }

    func nativeModeLabel(for mode: VPRuntimeMode) -> String? {
        guard let row = row(for: mode) else { return nil }
        let name = row.nativeName.isEmpty ? row.nativeID : row.nativeName
        return name.isEmpty ? nil : name
    }

    func fallbackMode(for mode: VPRuntimeMode) -> VPRuntimeMode? {
        guard let fallback = row(for: mode)?.fallback, fallback != .unspecified else { return nil }
        return fallback
    }
}

/// The system text view, so input methods compose normally (§19.4). Return
/// sends; Shift- or Option-Return inserts a newline; Return that confirms an
/// input-method candidate never sends.
struct ComposerTextView: NSViewRepresentable {
    /// Three lines of 14 pt text (17 pt each) plus the vertical insets: the
    /// empty prompt box is never a single cramped line.
    static let minHeight: CGFloat = 3 * 17 + 8
    static let maxHeight: CGFloat = 200

    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var focused: Bool
    var enabled: Bool = true
    let focusRequest: Int
    var clickAcceptNonce: Int = 0
    let submit: () -> Void
    var pasteFiles: ([URL]) -> Void = { _ in }
    var pasteImage: (Data) -> Void = { _ in }
    var pasteLongText: (String) -> Void = { _ in }
    /// `@` / `/` completion (THR-04, THR-10): reports the active trigger & query
    /// while live, nil when it ends; keys the panel handles return true.
    var completionChanged: ((CompletionTrigger, String)?) -> Void = { _ in }
    var completionKey: (CompletionKey) -> Bool = { _ in false }
    var completionReplacement: () -> String = { "" }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PastingTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let textView = scroll.documentView as! NSTextView
        textView.delegate = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = .labelColor
        textView.isEditable = enabled
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.string = text
        context.coordinator.textView = textView
        (textView as? PastingTextView)?.paster = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if textView.isEditable != enabled {
            textView.isEditable = enabled
        }
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            coordinator.measure()
            coordinator.updateCompletion()
        }
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            Task { @MainActor in textView.window?.makeFirstResponder(textView) }
        }
        if coordinator.clickAcceptNonce != clickAcceptNonce {
            coordinator.clickAcceptNonce = clickAcceptNonce
            Task { @MainActor in coordinator.acceptSelectedFromPanel() }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate, ComposerPaster {
        var parent: ComposerTextView
        weak var textView: NSTextView?
        var focusRequest = -1
        var clickAcceptNonce = 0

        init(_ parent: ComposerTextView) { self.parent = parent }

        func focusChanged(_ focused: Bool) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.parent.focused = focused
                if !focused {
                    self.completionToken = nil
                    self.lastCompletion = nil
                    self.parent.completionChanged(nil)
                }
            }
        }

        func paste(files: [URL]) { parent.pasteFiles(files) }
        func paste(image: Data) { parent.pasteImage(image) }
        func paste(longText: String) { parent.pasteLongText(longText) }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            measure()
            updateCompletion()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            updateCompletion()
        }

        /// The live `@` token's range in the text view, if any. A token starts
        /// at `@` at the very start or after whitespace and runs to the cursor
        /// without whitespace; anything else is ordinary text (§19.4, THR-04).
        private var completionToken: NSRange?

        func updateCompletion() {
            guard let textView else { return }
            let cursor = textView.selectedRange().location
            let string = textView.string as NSString
            let scanned = !textView.hasMarkedText() ? CompletionTokenScanner.scan(string: string, cursor: cursor) : nil
            completionToken = scanned?.token
            let next: (CompletionTrigger, String)? = scanned.map { ($0.trigger, $0.query) }
            let same = switch (next, lastCompletion) {
            case (.none, .none): true
            case let (.some(a), .some(b)): a.0 == b.0 && a.1 == b.1
            default: false
            }
            guard !same else { return }
            lastCompletion = next
            parent.completionChanged(next)
        }

        private var lastCompletion: (CompletionTrigger, String)?

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if completionToken != nil, !textView.hasMarkedText() {
                switch selector {
                case #selector(NSResponder.moveUp(_:)):
                    if parent.completionKey(.up) { return true }
                case #selector(NSResponder.moveDown(_:)):
                    if parent.completionKey(.down) { return true }
                case #selector(NSResponder.insertTab(_:)):
                    let replacement = parent.completionReplacement()
                    if parent.completionKey(.accept) { acceptCompletion(in: textView, replacement: replacement); return true }
                case #selector(NSResponder.cancelOperation(_:)):
                    if parent.completionKey(.cancel) { return true }
                case #selector(NSResponder.insertNewline(_:)):
                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                    if !flags.contains(.shift), !flags.contains(.option) {
                        let replacement = parent.completionReplacement()
                        if parent.completionKey(.accept) {
                            acceptCompletion(in: textView, replacement: replacement)
                            return true
                        }
                    }
                default:
                    break
                }
            }
            guard selector == #selector(NSResponder.insertNewline(_:)), !textView.hasMarkedText() else { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.submit()
            }
            return true
        }

        /// The panel accepted a row: `@` removes the token (turned into a chip),
        /// while `/` replaces it with the chosen command. Insertion keeps undo intact.
        private func acceptCompletion(in textView: NSTextView, replacement: String) {
            guard let token = completionToken, token.location + token.length <= (textView.string as NSString).length else { return }
            if replacement.hasPrefix("/"), replacement.last?.isWhitespace != true {
                lastCompletion = (.slash, String(replacement.dropFirst()))
            }
            textView.insertText(replacement, replacementRange: token)
        }

        func acceptSelectedFromPanel() {
            guard let textView, completionToken != nil, !textView.hasMarkedText() else { return }
            let replacement = parent.completionReplacement()
            if parent.completionKey(.accept) {
                acceptCompletion(in: textView, replacement: replacement)
            }
        }

        /// Starts at three lines, grows with the text up to about eleven,
        /// then scrolls.
        func measure() {
            guard let textView else { return }
            let width = max(textView.bounds.width, 100)
            let font = textView.font ?? .systemFont(ofSize: 14)
            var string = textView.string.isEmpty ? " " : textView.string
            if string.hasSuffix("\n") { string += " " }
            let bounds = (string as NSString).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                           options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            let natural = ceil(bounds.height) + textView.textContainerInset.height * 2
            let next = min(max(natural, ComposerTextView.minHeight), ComposerTextView.maxHeight)
            textView.enclosingScrollView?.hasVerticalScroller = natural > ComposerTextView.maxHeight
            guard abs(next - parent.height) > 0.5 else { return }
            Task { @MainActor [weak self] in self?.parent.height = next }
        }
    }
}

@MainActor protocol ComposerPaster: AnyObject {
    func focusChanged(_ focused: Bool)
    func measure()
    func paste(files: [URL])
    func paste(image: Data)
    func paste(longText: String)
}

/// Pasted files and images become attachments, and so does text too long to
/// read in the prompt box (THR-04). Everything else pastes as usual.
final class PastingTextView: NSTextView {
    static let longPasteCharacters = 4000
    static let longPasteLines = 80
    weak var paster: ComposerPaster?

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        paster?.focusChanged(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        paster?.focusChanged(false)
        return true
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previousWidth = bounds.width
        super.setFrameSize(newSize)
        if bounds.width != previousWidth, !string.isEmpty { paster?.measure() }
    }

    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        if let paster {
            if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                return paster.paste(files: urls)
            }
            if let png = board.data(forType: .png) ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
                return paster.paste(image: png)
            }
            if let text = board.string(forType: .string),
               text.count > Self.longPasteCharacters || text.split(whereSeparator: \.isNewline).count > Self.longPasteLines {
                return paster.paste(longText: text)
            }
        }
        super.paste(sender)
    }
}


/// A referenced thread or a one-shot model route on the next message (THR-04),
/// styled like the attachment chips.
private struct RefChip: View {
    let text: String
    let icon: String

    var body: some View {
        Label {
            Text(verbatim: text).lineLimit(1).truncationMode(.middle)
        } icon: {
            Image(systemName: icon)
        }
        .font(.system(size: 12))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(VeilTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(VeilTheme.border.opacity(0.6)))
        .frame(maxWidth: 220)
    }
}
