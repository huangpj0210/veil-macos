import AppKit
import Carbon.HIToolbox
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// MAC-05. Register one named system shortcut. No event tap, keystroke
/// monitoring, Accessibility or Input Monitoring permission required.
@MainActor @Observable
final class QuickEntry {
    static let shared = QuickEntry()
    static let key = "veil.quickEntry.shortcut"
    private(set) var unavailable = false
    @ObservationIgnored private var registration: EventHotKeyRef?
    @ObservationIgnored private var handler: EventHandlerRef?
    @ObservationIgnored private weak var host: HostStore?
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var activeOption = ""

    func install(host: HostStore) {
        self.host = host
        configure(UserDefaults.standard.string(forKey: Self.key) ?? "option")
    }

    func configure(_ option: String) {
        guard option != activeOption || unavailable else { return }
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        activeOption = option
        unavailable = false
        guard option != "off" else { return }
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == 0x5645494C, id.id == 1 else { return OSStatus(eventNotHandledErr) }
                Task { @MainActor in QuickEntry.shared.toggle() }
                return noErr
            }, 1, &kind, nil, &handler)
            guard result == noErr else { unavailable = true; return }
        }
        let extra = option == "shift" ? shiftKey : (option == "control" ? controlKey : 0)
        unavailable = RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey | extra),
                                          EventHotKeyID(signature: 0x5645494C, id: 1),
                                          GetApplicationEventTarget(), 0, &registration) != noErr
    }

    func toggle() {
        guard let host else { return }
        if let panel, panel.isKeyWindow && panel.isVisible { panel.orderOut(nil); return }
        let panel = self.panel ?? makePanel(host: host)
        self.panel = panel
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func makePanel(host: HostStore) -> NSPanel {
        let panel = NSPanel(contentRect: .init(x: 0, y: 0, width: 590, height: 208),
                            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: QuickEntryForm(close: { [weak panel] in panel?.orderOut(nil) }).environment(host))
        return panel
    }
}

struct QuickEntrySettings: View {
    @AppStorage(QuickEntry.key) private var option = "option"
    var body: some View {
        SettingsCard(title: "quick.title", subtitle: "quick.explain", scope: .device) {
            HStack {
                Picker("quick.shortcut", selection: $option) {
                    Text("quick.option").tag("option")
                    Text("quick.shift").tag("shift")
                    Text("quick.control").tag("control")
                    Text("shortcut.off").tag("off")
                }.fixedSize()
                if QuickEntry.shared.unavailable { Text("quick.conflict").foregroundStyle(.orange) }
            }
            .onChange(of: option) { _, next in QuickEntry.shared.configure(next) }
        }
    }
}

private struct QuickEntryForm: View {
    @Environment(HostStore.self) private var host
    let close: () -> Void
    @State private var text = ""
    @AppStorage("new.last.instance") private var recent = ""
    @State private var projectID = ""
    @State private var instance = ""
    @State private var busy = false
    @State private var failed = false
    @FocusState private var focus: Bool
    private var providers: [VPProviderInstance] {
        ModelCatalog.ordered(host.shell.providers.values.filter { $0.isReady && $0.capabilities.permissionModes.contains(.supervised) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("quick.title").font(.headline)
                Spacer()
                Text("quick.supervised").font(.caption).foregroundStyle(.secondary)
            }
            TextField("quick.placeholder", text: $text, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...4).font(.title3).focused($focus)
            Spacer(minLength: 0)
            if failed { Text("quick.failed").foregroundStyle(.orange).font(.caption) }
            if providers.isEmpty { Text("quick.missing").foregroundStyle(.secondary).font(.caption) }
            HStack {
                Picker("quick.project", selection: $projectID) {
                    Text("new.project.scratch").tag("")
                    ForEach(host.shell.projects.values.sorted(by: { $0.name < $1.name }), id: \.id) { item in
                        Text(verbatim: item.name).tag(item.id)
                    }
                }.labelsHidden()
                Picker("quick.agent", selection: $instance) {
                    if instance.isEmpty { Text("quick.choose").tag("") }
                    ForEach(providers, id: \.id) { item in Text(verbatim: VeilLabels.instance(item)).tag(item.id) }
                }.labelsHidden()
                Spacer()
                Button("palette.close", action: close).keyboardShortcut(.cancelAction)
                Button("quick.send") { start() }.buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        !providers.contains(where: { $0.id == instance }) || (!projectID.isEmpty && host.shell.projects[projectID] == nil))
            }
        }.padding(20).frame(width: 590, height: 208)
        .onChange(of: providers.map(\.id), initial: true) { _, ids in
            if !ids.contains(instance) { instance = "" }
            if instance.isEmpty {
                if ids.contains(recent) { instance = recent }
                else if ids.count == 1 { instance = ids[0] }
            }
        }
        .onAppear { focus = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if notification.object is NSPanel { focus = true }
        }
    }

    private func start() {
        guard !busy, let provider = providers.first(where: { $0.id == instance }) else { return }
        let request = VPThreadCreateRequest.with {
            $0.projectID = projectID
            $0.workspaceMode = projectID.isEmpty ? .scratch : .main
            $0.workMode = .direct
            $0.runtimeMode = .supervised
            $0.selection = AgentsDirectory.defaultSelection(for: provider)
            $0.initialMessage.text = text
            $0.initialMessage.clientMessageID = UUID().uuidString
        }
        busy = true
        failed = false
        Task {
            defer { busy = false }
            guard let id = await host.createThread(request) else { failed = true; return }
            if text == request.initialMessage.text { text = "" }
            close()
            host.show(thread: id)
        }
    }
}
