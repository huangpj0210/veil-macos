import SwiftUI
import TipKit
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum GuideTopic: String, Sendable {
    case worktree, approval, switching, delegation, pipeline, browser, mobile

    static func inspector(_ tab: InspectorTabContent?) -> Self? {
        switch tab {
        case .browser, .browserOpening: .browser
        case .tool(.devices): .mobile
        case .tool(.pipelines): .pipeline
        default: nil
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .approval: "guide.approval"
        case .worktree: "guide.worktree"
        case .switching: "guide.switching"
        case .delegation: "guide.delegation"
        case .pipeline: "guide.pipeline"
        case .browser: "guide.browser"
        case .mobile: "guide.mobile"
        }
    }

    var message: LocalizedStringKey {
        switch self {
        case .approval: "guide.approval.text"
        case .worktree: "guide.worktree.text"
        case .switching: "guide.switching.text"
        case .delegation: "guide.delegation.text"
        case .pipeline: "guide.pipeline.text"
        case .browser: "guide.browser.text"
        case .mobile: "guide.mobile.text"
        }
    }
}

private struct ContextTip: Tip {
    let topic: GuideTopic
    let revision: Int
    var id: String { "com.veildawn.veil.\(topic.rawValue).\(revision)" }
    var title: Text { Text(topic.title) }
    var message: Text? { Text(topic.message) }
    var options: [any TipOption] { MaxDisplayCount(1) }
}

/// Keep the request dock directly clickable. A transient popover can consume
/// the click intended for the underlying decision button.
struct ApprovalGuide: View {
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0

    var body: some View {
        if !hidden { TipView(ContextTip(topic: .approval, revision: revision)) }
    }
}

private struct GuideModifier: ViewModifier {
    let topic: GuideTopic?
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0
    func body(content: Content) -> some View {
        content.background {
            if let topic, !hidden {
                let tip = ContextTip(topic: topic, revision: revision)
                if #available(macOS 26, *) {
                    Color.clear.popoverTip(tip, isPresented: nil)
                } else {
                    Color.clear.popoverTip(tip, arrowEdge: .top)
                }
            }
        }
    }
}

extension View {
    func guide(_ topic: GuideTopic?) -> some View { modifier(GuideModifier(topic: topic)) }
}

struct GuideSettings: View {
    @AppStorage("guide.hidden") private var hidden = false
    @AppStorage("guide.revision") private var revision = 0
    @AppStorage("guide.checklist") private var checklist = true
    var body: some View {
        SettingsCard(title: "guide.title", subtitle: "guide.explain", scope: .device) {
            HStack {
                Toggle("guide.tips", isOn: Binding(get: { !hidden }, set: { hidden = !$0 }))
                Toggle("guide.steps", isOn: $checklist)
                Spacer()
                Button("guide.reset") { revision += 1; hidden = false; checklist = true }
            }
        }
    }
}

struct GettingStarted: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @AppStorage("guide.checklist") private var show = true
    @AppStorage("guide.started") private var started = false

    var body: some View {
        let hasAgent = host.shell.providers.values.contains { $0.isReady && !$0.isSynthetic }
        let hasProject = !host.shell.projects.isEmpty
        let hasTask = !host.shell.threads.isEmpty
        if show && host.shell.hasSnapshot && !(hasAgent && hasProject && (hasTask || started)) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("guide.steps").font(.headline)
                    Spacer()
                    Button { show = false } label: { Label("palette.close", systemImage: "xmark").labelStyle(.iconOnly) }
                }
                step("guide.agent", done: hasAgent) { window.go(.agents) }
                step("guide.project", done: hasProject) {
                    NotificationCenter.default.post(name: .veilShowOnboarding, object: nil)
                }
                step("guide.firstTask", done: hasTask || started) {
                    window.go(.newThread(projectID: host.shell.projects.values.sorted { $0.name < $1.name }.first?.id))
                }
            }
            .font(.callout).buttonStyle(.plain).padding(10)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            .padding(.horizontal, 9).padding(.bottom, 8)
            .onChange(of: hasTask, initial: true) { _, exists in if exists { started = true } }
        }
    }

    private func step(_ title: LocalizedStringKey, done: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Color.secondary : Color.primary)
        }.disabled(done)
    }
}

struct WhatsNewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    static var version: String {
        let info = Bundle.main.infoDictionary
        return [info?["CFBundleShortVersionString"], info?["CFBundleVersion"]].compactMap { $0 as? String }.joined(separator: ".")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("guide.whatsNew").font(.title2.bold())
            feature(.delegation, icon: "person.3") { openSettings() }
            if let id = window.route.threadID {
                feature(.pipeline, icon: "arrow.triangle.branch") { window.openTool(.pipelines, for: id) }
                feature(.mobile, icon: "iphone") { window.openTool(.devices, for: id) }
            }
            Button("palette.title") { dismiss(); window.showingCommands = true }
            Divider()
            ReleaseCheckRow()
            HStack { Spacer(); Button("palette.close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(24).frame(width: 475)
    }

    private func feature(_ topic: GuideTopic, icon: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading) {
            Button { dismiss(); action() } label: { Label(topic.title, systemImage: icon) }.buttonStyle(.link)
            Text(topic.message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
