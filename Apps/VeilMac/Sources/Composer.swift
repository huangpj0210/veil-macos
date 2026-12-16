import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A file on its way into a message (THR-04): referenced in place when it is
/// in the workspace, otherwise uploaded to the host first.
typealias ComposerAttachment = DraftAttachment

private enum AttachmentReadError: Error { case unreadable, tooLarge }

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
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    @Binding var draft: String
    @Binding var attachments: [ComposerAttachment]
    /// `@thread` references on the next message (THR-04).
    @Binding var threadRefs: [ComposerThreadRef]
    /// `@model` one-shot routing for the next message (MA-23); nil keeps the
    /// thread's own selection.
    @Binding var roleID: String
    var roles: [VPRoleProfile] = []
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
    /// In a team chat (MA-50) members bring their own model and permission, so
    /// the picker and the mode are not shown, and `@` offers the members first.
    var chat: ThreadChatConfig? = nil
    let placeholder: String
    let provider: VPProviderInstance?
    let mode: VPRuntimeMode
    let selection: VPModelSelection
    /// Picking another agent hands this thread over to it (MA-21); otherwise a new thread.
    let inThread: Bool
    let running: Bool
    var canStop: Bool? = nil
    let enabled: Bool
    var submissionEnabled: Bool = true
    @Binding var delivery: VPDelivery
    let focusRequest: Int
    let changeMode: (VPRuntimeMode) -> Void
    let changeSelection: (VPModelSelection) -> Void
    let send: () -> Void
    var sendBackground: (() -> Void)? = nil
    let stop: () -> Void
    /// Creation-context member assignee & `@member` picker support (MAC-16).
    var selectedMember: VPTeamMember? = nil
    var assignMember: ((VPTeamMember) -> Void)? = nil
    /// Optional pill label on the primary send button (e.g. "Dispatch" in task intent, MAC-18).
    var sendLabel: String? = nil
    /// When embedded, the launch container draws the focus ring around the editor and its controls.
    var embeddedFocus: Binding<Bool>? = nil
    @ViewBuilder let accessory: Accessory
    @State private var emojiTarget = ComposerEmojiTarget()
    @State private var showingEmoji = false
    @State private var height: CGFloat = ComposerTextView.minHeight
    @State private var editorFocused = false
    @State private var isComposing = false
    @State private var picker = PanelPresentation()
    @State private var completion = CompletionModel()
    @State private var completionPanel = PanelPresentation()
    @State private var clickAcceptNonce = 0
    @State private var fileSearch: Task<Void, Never>?
    @State private var workspaceSkills: [VPWorkspaceSkill] = []
    @State private var workspaceSkillsKey = ""
    @State private var workspaceSkillTask: Task<Void, Never>?
    @State private var isDropTargeted = false
    @State private var quickLookURL: URL?
    @State private var localFileURLs: [UUID: URL] = [:]
    @State private var recorder = DesktopRecorder()

    private var effectiveProvider: VPProviderInstance? {
        if let routeID = roles.first(where: { $0.id == roleID })?.selection.instanceID ?? route?.instanceID, !routeID.isEmpty, let target = host.shell.providers[routeID] {
            return target
        }
        if !selection.instanceID.isEmpty, let target = host.shell.providers[selection.instanceID] {
            return target
        }
        return provider
    }

    private var canSend: Bool {
        isEnabled && enabled && submissionEnabled && attachments.allSatisfy(\.isReady)
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: chat == nil ? 8 : 5) {
            if let recordingError = recorder.lastError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(VeilTheme.danger)
                    Text(verbatim: recordingError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.danger)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        recorder.clearError()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(VeilTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if !attachments.isEmpty || !threadRefs.isEmpty || !roleID.isEmpty || route != nil || !reviewComments.isEmpty || !browserPageRefs.isEmpty || !browserAnnotations.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(attachments) { item in
                            let previewURL = previewableURL(for: item)
                            HStack(spacing: 4) {
                                AttachmentChip(name: item.name, isImage: item.isImage, reference: item.attachment?.blobID.isEmpty ?? false)
                                    .opacity(item.isReady ? 1 : 0.5)
                                if let previewURL {
                                    Button { quickLookURL = previewURL } label: {
                                        Image(systemName: "eye").foregroundStyle(VeilTheme.tertiaryText)
                                    }
                                    .buttonStyle(.plain)
                                    .help(Text("inspector.files.quick_look"))
                                    .accessibilityLabel(Text("inspector.files.quick_look"))
                                }
                                if let url = item.failedFile {
                                    Button("conversation.retry") { read(url, into: item) }
                                        .controlSize(.small)
                                        .disabled(host.connection != .connected)
                                } else if !item.isReady {
                                    ProgressView().controlSize(.mini)
                                }
                                Button {
                                    localFileURLs.removeValue(forKey: item.id)
                                    attachments.removeAll { $0.id == item.id }
                                } label: {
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
                        if !roleID.isEmpty {
                            HStack(spacing: 4) {
                                RefChip(text: roles.first(where: { $0.id == roleID && !$0.name.isEmpty })?.name ?? roleID, icon: "person.2")
                                Button { roleID = "" } label: {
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
            if chat != nil {
                editor.padding(.horizontal, 4)
                HStack(spacing: 8) {
                    inputOptions
                    Button {
                        showingEmoji.toggle()
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 15))
                            .foregroundStyle(VeilTheme.chatInk)
                            .frame(width: 24, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
                    .background(ComposerEmojiAnchor(target: emojiTarget))
                    .popover(isPresented: $showingEmoji, arrowEdge: .bottom) {
                        ChatEmojiPicker { emoji in
                            showingEmoji = false
                            emojiTarget.choose(emoji)
                        }
                    }
                    .help(Text("team.chat.emoji"))
                    .accessibilityLabel(Text("team.chat.emoji"))
                    Spacer(minLength: 8)
                    accessory
                    sendButton
                }
            } else {
                editor
                // The editor keeps its identity (and marked text) when controls wrap.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        inputOptions
                        Spacer(minLength: 8)
                        quotaButton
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
                            quotaButton
                            accessory
                            sendButton
                        }
                    }
                }
            }
        }
        .padding(.leading, chat == nil ? 16 : 12)
        .padding(.trailing, chat == nil ? 16 : 10)
        .padding(.vertical, chat == nil ? 12 : 10)
        .background {
            // Clicking the empty margins focuses the editor, without taking
            // clicks or text selection away from the controls above it.
            Group {
                if embeddedFocus != nil {
                    Color.clear.contentShape(Rectangle())
                } else if chat == nil {
                    ComposerSurface(focused: editorFocused)
                } else {
                    ChatComposerSurface(focused: editorFocused)
                }
            }
            .onTapGesture { if !isSecondarySplitPane { window.focusComposer() } }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: VeilTheme.Metrics.composerRadius, style: .continuous)
                    .strokeBorder(VeilTheme.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: ComposerDropHelper.acceptedTypes, isTargeted: $isDropTargeted) { providers in
            ComposerDropHelper.handleDrop(
                providers: providers,
                onFiles: { add($0) },
                onImageData: { data in
                    upload(data, name: String(localized: "composer.attachment.pasted_image"), type: .png)
                }
            )
        }
        .veilQuickLookPreview($quickLookURL)
        .onAppear { consumeQueuedDropsIfNeeded() }
        .onChange(of: editorFocused) { embeddedFocus?.wrappedValue = editorFocused }
        .onChange(of: host.droppedURLsByThread[fileThreadID ?? ""]) { consumeQueuedDropsIfNeeded() }
        // Keep one panel alive when ViewThatFits moves the button to another row.
        .backgroundPreferenceValue(ModelButtonBounds.self) { bounds in
            GeometryReader { geometry in
                if let bounds {
                    let button = geometry[bounds]
                    let anchor = inThread ? button : CGRect(origin: .zero, size: geometry.size)
                    FloatingPanel(presentation: picker, size: ModelPickerPanel.size(inThread: inThread),
                                  placement: inThread ? .centeredAbove(minHeight: ModelPickerPanel.minHeight)
                                                      : .outsideComposer(minHeight: ModelPickerPanel.minHeight)) {
                        ModelPickerPanel(selection: selection, mode: mode, inThread: inThread, change: changeSelection, changeMode: changeMode,
                                         delivery: showsDelivery ? $delivery : nil,
                                         selectedMemberID: selectedMember?.id,
                                         chooseMember: assignMember,
                                         close: { picker.dismiss(returningFocus: $0) })
                            .environment(host)
                            .environment(window)
                    }
                    .frame(width: anchor.width, height: anchor.height)
                    .position(x: anchor.midX, y: anchor.midY)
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
            refilterSlashLikeCompletion()
        }
        .onChange(of: effectiveProvider?.slashCommands) {
            refilterSlashLikeCompletion()
        }
        .onChange(of: host.agentLibrary.catalog.revision) {
            refilterSlashLikeCompletion()
        }
        .onChange(of: host.agentLibrary.loaded) {
            refilterSlashLikeCompletion()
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

    private var editor: some View {
        ComposerTextView(text: $draft, height: $height, focused: $editorFocused, isComposing: $isComposing,
                         minimumHeight: chat == nil ? ComposerTextView.minHeight : 36, enabled: isEnabled && (inThread || enabled),
                         emojiTarget: emojiTarget, focusRequest: isSecondarySplitPane ? 0 : focusRequest, clickAcceptNonce: clickAcceptNonce, submit: { if canSend { send() } },
                         submitBackground: sendBackground.map { bg in { if canSend { bg() } } },
                         pasteFiles: { urls in add(urls) },
                         pasteImage: { data in upload(data, name: String(localized: "composer.attachment.pasted_image"), type: .png) },
                         pasteLongText: { text in upload(Data(text.utf8), name: String(localized: "composer.attachment.pasted_text"), type: .plainText) },
                         completionChanged: completionChanged, completionKey: completionKey,
                         completionReplacement: { acceptReplacementText() })
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if draft.isEmpty && !isComposing {
                    Text(verbatim: placeholder)
                        .font(.system(size: 14))
                        .lineLimit(1)
                        .foregroundStyle(chat == nil ? VeilTheme.composerSecondaryText : VeilTheme.chatInk)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                }
            }
    }

    private var multipleAccounts: Bool {
        guard let driver = provider?.driver else { return false }
        return host.shell.providers.values.filter { $0.driver == driver && $0.isReady }.count > 1
    }

    @ViewBuilder private var quotaButton: some View {
        if inThread, let provider = effectiveProvider, provider.canQueryUsage {
            ComposerQuotaButton(provider: provider)
                .id(provider.id)
        }
    }

    private var modelButton: some View {
        ModelPickerButton(provider: provider, selection: selection, presentation: picker, multipleAccounts: multipleAccounts, selectedMember: selectedMember)
            .disabled(inThread && host.connection != .connected)
            .anchorPreference(key: ModelButtonBounds.self, value: .bounds) { $0 }
    }

    @ViewBuilder private var inputOptions: some View {
        Menu {
            Button("composer.attach") { attachFiles() }
            Divider()
            Button(recorder.isRecording ? "composer.record.stop" : "composer.record.start") {
                Task {
                    await recorder.toggle { url in
                        add([url])
                    }
                }
            }
        } label: {
            Image(systemName: recorder.isRecording ? "record.circle.fill" : "plus")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(recorder.isRecording ? VeilTheme.danger : VeilTheme.composerSecondaryText)
                .frame(width: 24, height: chat == nil ? 28 : 32)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(VeilTheme.composerSecondaryText)
        .help(Text("composer.add"))

        if recorder.isRecording && chat == nil {
            Button {
                Task {
                    await recorder.toggle { url in
                        add([url])
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "stop.circle.fill")
                    Text("composer.record.stop_pill")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeilTheme.danger)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(VeilTheme.danger.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }

        if chat == nil {
            ModeMenu(modes: provider?.capabilities.permissionModes ?? [.supervised], mode: mode, support: provider?.capabilities.modeSupport ?? [], change: changeMode)
                .disabled(inThread && host.connection != .connected)
        }
    }

    /// The queue/steer switch sits in the model picker's footer next to the
    /// fast tier; it only matters while a turn runs and the agent can steer.
    private var showsDelivery: Bool { roleID.isEmpty && route == nil && running && provider?.capabilities.steer == true }

    private var showsStop: Bool { canStop ?? running }
    private var isStopButton: Bool { showsStop && !canSend && attachments.isEmpty && draft.isEmpty }
    private var customSendLabel: String? {
        guard let sendLabel, !sendLabel.isEmpty else { return nil }
        return sendLabel
    }

    @ViewBuilder private var sendButton: some View {
        Button(action: isStopButton ? stop : send) {
            if !isStopButton, let customSendLabel {
                HStack(spacing: 5) {
                    Text(verbatim: customSendLabel)
                        .font(.system(size: 12.5, weight: .semibold))
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(canSend ? VeilTheme.accent : VeilTheme.tertiaryText, in: Capsule())
            } else {
                Image(systemName: isStopButton ? "stop.fill" : "arrow.up")
                    .font(.system(size: isStopButton ? 10 : 13, weight: .bold))
                    .foregroundStyle(isStopButton ? VeilTheme.background : (chat != nil && !canSend ? VeilTheme.chatInk : .white))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: chat == nil ? 28 : 32, height: chat == nil ? 28 : 32)
                    .background(
                        isStopButton
                            ? VeilTheme.primaryText
                            : (chat == nil ? (canSend ? VeilTheme.accent : VeilTheme.tertiaryText) : (canSend ? VeilTheme.chatSent : VeilTheme.surface)),
                        in: Circle()
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!isStopButton && !canSend)
        .keyboardShortcut(isStopButton ? KeyboardShortcut(".", modifiers: .command) : nil)
        .accessibilityLabel(isStopButton ? Text("composer.stop") : (customSendLabel.map { Text(verbatim: $0) } ?? Text("composer.send")))
        .help(isStopButton ? Text("composer.stop.help") : (customSendLabel.map { Text(verbatim: "\($0) (↩)") } ?? Text("composer.send.help")))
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
            completion.members = []
            completion.threads = []
            completion.roles = []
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
    private func refilterSlashLikeCompletion() {
        guard let trigger = completion.trigger, trigger == .slash || trigger == .dollar else { return }
        refilter(trigger: trigger, query: completion.query ?? "")
    }

    private func refilter(trigger: CompletionTrigger, query: String) {
        let lowered = query.lowercased()
        if trigger == .slash || trigger == .dollar {
            fileSearch?.cancel()
            completion.files = []
            completion.browserPages = []
            completion.members = []
            completion.threads = []
            completion.roles = []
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
        let memberPool = chat?.members ?? (assignMember == nil ? [] : host.team.members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        completion.members = memberPool.filter {
            lowered.isEmpty || $0.name.lowercased().contains(lowered) || $0.duty.lowercased().contains(lowered)
        }.prefix(8).map(CompletionItem.member)
        completion.roles = roles.filter {
            $0.workspace != .toolFree && (lowered.isEmpty || $0.id.lowercased().contains(lowered) ||
                $0.name.lowercased().contains(lowered))
        }.prefix(7).map(CompletionItem.role)
        let current = fileThreadID
        completion.threads = host.shell.threads.values
            .filter { $0.id != current && !$0.title.isEmpty }
            .filter { lowered.isEmpty || $0.title.lowercased().contains(lowered) }
            .sorted { $0.updatedAtMs > $1.updatedAtMs }
            .prefix(5)
            .map { .thread(id: $0.id, title: $0.title, driver: $0.driver) }
        completion.models = []
        if chat == nil {
            let providers = host.shell.providers.values.filter(\.isReady)
            if lowered.isEmpty, let provider = providers.first(where: { $0.id == selection.instanceID }) ?? providers.first {
                completion.models = ModelPickerRows.of(provider).prefix(5).map { .model(row: $0) }
            } else {
                completion.models = ModelPickerRows.search(query, in: providers, agentName: VeilLabels.instance, driverName: VeilLabels.driver)
                    .prefix(5).map { .model(row: $0) }
            }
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
        guard completion.isOpen, !completion.items.isEmpty else { return "" }
        let item = completion.items[completion.selection]
        // In creation inputs, picking a member via `@` assigns the executor without keeping `@Name` in text (MAC-16).
        if case let .member(member) = item {
            return assignMember != nil ? "" : "@\(member.name) "
        }
        guard case let .command(name, _, _, appendSpace, _) = item else { return "" }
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
        case let .role(role):
            roleID = role.id
            route = nil
            delivery = .queue
        case let .member(member):
            assignMember?(member)
        case let .model(row):
            roleID = ""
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
                let item = ComposerAttachment(name: url.lastPathComponent, isImage: false, attachment: .with {
                    $0.path = url.path
                    $0.fileName = url.lastPathComponent
                    $0.mediaType = type.preferredMIMEType ?? ""
                })
                localFileURLs[item.id] = url
                attachments.append(item)
            } else {
                let pending = ComposerAttachment(name: url.lastPathComponent, isImage: image)
                localFileURLs[pending.id] = url
                attachments.append(pending)
                read(url, into: pending)
            }
        }
    }

    private func previewableURL(for item: ComposerAttachment) -> URL? {
        if let local = localFileURLs[item.id], FileManager.default.fileExists(atPath: local.path) {
            return local
        }
        if let failed = item.failedFile, FileManager.default.fileExists(atPath: failed.path) {
            return failed
        }
        if let path = item.attachment?.path, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private func consumeQueuedDropsIfNeeded() {
        guard let fileThreadID, !fileThreadID.isEmpty else { return }
        let queued = host.consumeDroppedURLs(for: fileThreadID)
        if !queued.isEmpty {
            add(queued)
        }
    }

    private func markFailed(_ pending: ComposerAttachment, source: URL?) {
        guard let index = attachments.firstIndex(where: { $0.id == pending.id }) else { return }
        if let source { attachments[index].failedFile = source }
        else { attachments.remove(at: index) }
    }

    private func read(_ url: URL, into pending: ComposerAttachment) {
        guard let index = attachments.firstIndex(where: { $0.id == pending.id }) else { return }
        attachments[index].failedFile = nil
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Data, AttachmentReadError> in
                let file = url.resolvingSymlinksInPath()
                guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      info.isRegularFile == true else { return .failure(.unreadable) }
                if let size = info.fileSize, size > 6 * 1024 * 1024 { return .failure(.tooLarge) }
                guard let data = try? Data(contentsOf: file) else { return .failure(.unreadable) }
                return .success(data)
            }.value
            guard attachments.contains(where: { $0.id == pending.id }) else { return }
            switch result {
            case .success(let data):
                upload(data, name: pending.name, type: type, staged: pending, source: url)
            case .failure(let error):
                markFailed(pending, source: url)
                if error == .tooLarge { host.presentAttachmentTooLarge() }
                else { host.presentedError = VPVeilError(code: VPErrorCode.attachmentNotFound) }
            }
        }
    }

    private func upload(_ data: Data, name: String, type: UTType, staged: ComposerAttachment? = nil, source: URL? = nil) {
        let image = type.conforms(to: .image) && provider?.capabilities.imageInput == true
        let pending = staged ?? ComposerAttachment(name: name, isImage: image)
        if staged == nil { attachments.append(pending) }
        Task {
            // Images go as images only to agents that take image input (PRV-07).
            let mediaType = image ? (type.preferredMIMEType ?? "image/png") : (type.conforms(to: .image) ? "application/octet-stream" : type.preferredMIMEType ?? "")
            guard let uploaded = await host.uploadBlob(name: name, mediaType: mediaType, data: data) else {
                markFailed(pending, source: source)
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

private struct ChatEmojiPicker: View {
    let choose: (String?) -> Void
    private static let rows = ["👍👏🙏🤝🙌💪👌❤️", "😀😂🥳😍😎🤔😅😭", "✅🎉🚀🔥💡👀🐛🛠️"]

    var body: some View {
        VStack(spacing: 8) {
            Grid(horizontalSpacing: 2, verticalSpacing: 2) {
                ForEach(Self.rows, id: \.self) { row in
                    GridRow {
                        ForEach(row.map { String($0) }, id: \.self) { emoji in
                            Button { choose(emoji) } label: {
                                Text(verbatim: emoji)
                                    .font(.system(size: 21))
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(Text("team.chat.insert \(emoji)"))
                        }
                    }
                }
            }
            Divider()
            Button { choose(nil) } label: {
                HStack {
                    Label("team.chat.emoji", systemImage: "magnifyingglass")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding(6)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 7))
        .fixedSize()
        .padding(10)
    }
}

/// Shared by task launchers. Home embeds the field in the composer's focus ring.
struct ComposerCriteriaField: View {
    @Binding var text: String
    @Binding var expanded: Bool
    let focus: FocusState<Bool>.Binding
    let embedded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("launch.criteria.label")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer()
                Button {
                    text = ""
                    expanded = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(text.isEmpty ? "action.close" : "launch.criteria.clear"))
                .help(Text(text.isEmpty ? "action.close" : "launch.criteria.clear"))
            }
            TextField("launch.criteria.placeholder", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...4)
                .focused(focus)
                .onAppear { if expanded { focus.wrappedValue = true } }
                .accessibilityLabel(Text("task.section.criteria"))
        }
        .padding(.horizontal, embedded ? 16 : 12)
        .padding(.vertical, embedded ? 12 : 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: embedded ? 0 : 10, style: .continuous))
        .overlay {
            if !embedded { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border) }
        }
        .padding(.horizontal, embedded ? 2 : 0)
    }
}
