import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

private struct ProjectCommandPreview: View {
    @Environment(\.dismiss) private var dismiss
    let heading: LocalizedStringKey
    let label: LocalizedStringKey
    let directory: String
    let command: String
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(heading).font(.headline)
            Text(verbatim: directory).foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView {
                Text(verbatim: HiddenControlVisuals.visualize(command))
                    .font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(label) { dismiss(); confirm() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20).frame(width: 520, height: 340)
    }
}

struct ProjectSetupControl: View {
    @Environment(HostStore.self) private var host
    let projectID: String
    @State private var config: VPProjectAutomation?
    @State private var confirm = false
    @State private var busy = false

    var body: some View {
        Group {
            if let config, !config.setupScript.isEmpty {
                HStack {
                    Label("project.setup.title", systemImage: "terminal")
                    Spacer()
                    Button(config.setupTrusted ? "project.setup.revoke" : "project.setup.review") {
                        if config.setupTrusted { update(config, trusted: false) }
                        else { confirm = true }
                    }.disabled(busy)
                }
                .sheet(isPresented: $confirm) {
                    ProjectCommandPreview(heading: "project.setup.explain", label: "project.setup.allow",
                                          directory: host.shell.projects[projectID]?.rootPath ?? "", command: config.setupScript) {
                        update(config, trusted: true)
                    }
                }
            }
        }
        .task(id: projectID) { await load() }
    }

    private func update(_ value: VPProjectAutomation, trusted: Bool) {
        busy = true
        Task {
            let _: VPEmpty? = await host.call(.projectSetupTrust, VPProjectSetupTrust.with {
                $0.projectID = projectID
                $0.digest = value.setupDigest
                $0.trusted = trusted
            })
            await load()
            busy = false
        }
    }

    private func load() async {
        config = await host.call(.projectAutomation, VPProjectAutomationRequest.with { $0.projectID = projectID })
    }
}

struct WorkspaceAutomationCard: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let thread: VPThreadSummary
    @State private var actions: [VPProjectAction] = []
    @State private var pending: VPProjectAction?
    @State private var running = false
    @State private var services: [VPLocalService] = []
    @State private var showServices = false
    @State private var refresh = 0

    var body: some View {
        PanelCard(title: "project.tools", floating: true) {
            ForEach(actions, id: \.id) { action in
                Button {
                    pending = action
                } label: {
                    HStack {
                        Image(systemName: "play.circle")
                        Text(verbatim: action.name).lineLimit(1)
                    }
                }.buttonStyle(.plain).disabled(running)
            }
            DisclosureGroup("project.services", isExpanded: $showServices) {
                if services.isEmpty { Text("project.services.empty").foregroundStyle(.secondary) }
                ForEach(services, id: \.self) { service in
                    let url = "http://" + (service.ipv6 ? "[::1]" : "127.0.0.1") + ":\(service.port)"
                    Button {
                        window.openBrowserURL(url, for: thread.id)
                    } label: {
                        HStack {
                            Image(systemName: "globe")
                            Text(verbatim: url).lineLimit(1).truncationMode(.middle)
                        }
                    }.buttonStyle(.plain)
                }
                Button("review.refresh") { refresh &+= 1 }
            }
        }
        .font(.callout)
        .sheet(isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            if let action = pending {
                ProjectCommandPreview(heading: "project.action.explain", label: "project.action.run",
                                      directory: thread.workspacePath, command: action.command) { run(action) }
            }
        }
        .task(id: refresh) {
            guard !thread.projectID.isEmpty else { return }
            let config: VPProjectAutomation? = await host.call(.projectAutomation, VPProjectAutomationRequest.with {
                $0.projectID = thread.projectID
            })
            actions = config?.actions ?? []
        }
        .task(id: "\(showServices)|\(refresh)") {
            guard showServices else { return }
            while !Task.isCancelled {
                let list: VPLocalServiceList? = try? await host.request(.localServices, VPLocalServiceListRequest.with {
                    $0.threadID = thread.id
                })
                guard !Task.isCancelled else { return }
                services = list?.services ?? []
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
        }
    }

    private func run(_ action: VPProjectAction) {
        running = true
        Task {
            defer { running = false }
            let response: VPTerminalOpenResponse? = await host.call(.projectRun, VPProjectRunRequest.with {
                $0.threadID = thread.id
                $0.actionID = action.id
                $0.digest = action.digest
            })
            if let response {
                window.presentTerminal(response.terminal.terminalID, for: thread.id)
            } else { refresh &+= 1 }
        }
    }
}
