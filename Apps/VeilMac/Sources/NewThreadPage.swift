import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// THR-01 & MAC-15: One creation page for both threads and tasks.
struct LaunchPage: View {
    @Environment(WindowModel.self) private var window
    let initialProject: String?
    let fromHome: Bool

    var body: some View {
        let isTask = window.launchDraft.effectiveIntent == .task
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: isTask ? "checklist" : "square.and.pencil"),
                                title: isTask ? "palette.action.new_task" : "sidebar.new_thread")
            } trailing: { EmptyView() }

            VStack(spacing: 0) {
                Spacer(minLength: 16)
                VStack(alignment: .leading, spacing: 8) {
                    Text(isTask ? "new.task.title" : "new.title")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 16)
                        .accessibilityAddTraits(.isHeader)
                    LaunchComposerView(
                        source: .with { $0.kind = fromHome ? .home : .thread },
                        initialProject: initialProject
                    ) { outcome in
                        // Return to progress only if the user is still in the editor opened from Home.
                        guard case .task = outcome, fromHome,
                              window.route == .compose(projectID: initialProject, fromHome: true),
                              window.back.last == .home else { return }
                        window.homeLaunchConfirmation = outcome
                        window.goBack()
                    }
                    if isTask && fromHome {
                        ViewThatFits(in: .vertical) {
                            GuidedTaskDraft().padding(.top, 8)
                            Color.clear.frame(height: 0)
                        }
                    }
                }
                .frame(maxWidth: VeilTheme.Metrics.conversationMaxWidth)
                Spacer(minLength: 16)
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 72)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A compact selector under the prompt box.
struct Chip: View {
    let icon: String
    let text: String
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 11))
            Text(verbatim: text).font(.system(size: 12.5)).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(VeilTheme.tertiaryText)
        }
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(hovering ? VeilTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: Launch controls


/// The editor and launch parameters share a focus ring on the creation page.
struct LaunchComposerSurface: View {
    let focused: Bool
    @Environment(\.appearsActive) private var active
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let highlighted = focused && active
        let increased = contrast == .increased
        shape.fill(VeilTheme.surfaceRaised)
            .shadow(color: .black.opacity(0.065), radius: 8, y: 3)
            .overlay {
                shape.strokeBorder(highlighted ? VeilTheme.link.opacity(increased ? 1 : 0.56)
                                                : (increased ? VeilTheme.primaryText : VeilTheme.border),
                                   lineWidth: increased ? 2 : 1)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: highlighted)
    }
}

struct LaunchAddProjectButton: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @AppStorage("new.last.project") private var lastProject = ""

    var body: some View {
        Button {
            Task {
                guard let id = await ProjectPicker.choose(host: host) else { return }
                window.launchDraft.selectProject(id)
                lastProject = id
                window.focusComposer()
            }
        } label: {
            Label("guide.project", systemImage: "folder.badge.plus")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.composerSecondaryText)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle())
        .disabled(!host.isConnected)
        .help(Text("guide.project.help"))
    }
}
