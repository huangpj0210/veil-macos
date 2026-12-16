import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Use the full workspace until there is something to search or select.
struct TeamWelcomePage<Content: View>: View {
    @Environment(HostStore.self) private var host
    let title: LocalizedStringKey
    let symbol: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            TopBar {
                GlobalPageTitle(image: Image(systemName: symbol), title: title)
            } trailing: { EmptyView() }
            .background(VeilTheme.chatSidebar)

            if host.team.hasSnapshot && host.shell.hasSnapshot {
                GeometryReader { geometry in
                    ScrollView {
                        content
                            .padding(.horizontal, 32)
                            .padding(.vertical, 28)
                            .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(VeilTheme.background)
    }
}

struct ChatWelcome: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.veilFontScale) private var scale
    let startDirect: () -> Void
    let startGroup: () -> Void
    @State private var creating = false

    private var needsMembers: Bool { host.team.model.membersByID.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Image(.chatWelcome)
                .resizable()
                .scaledToFit()
                .frame(width: 270)
                .accessibilityHidden(true)
                .padding(.bottom, 30)

            Text(needsMembers ? "team.chats.welcome" : "team.chats.choose")
                .font(.system(size: 29 * scale, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)
                .accessibilityAddTraits(.isHeader)
            Text(needsMembers ? "team.chats.no_members" : "team.chats.pick")
                .font(.system(size: 15 * scale))
                .foregroundStyle(VeilTheme.chatInk)
                .lineSpacing(4)
                .padding(.top, 10)
                .frame(maxWidth: 460)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { actions }
                VStack(spacing: 10) { actions }
            }
            .padding(.top, 26)
            .disabled(creating || !host.isConnected)
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private var actions: some View {
        if needsMembers {
            Button { window.go(.members) } label: {
                HStack(spacing: 8) {
                    Text("team.chats.go_members")
                    Image(systemName: "arrow.right").accessibilityHidden(true)
                }
            }
            .buttonStyle(WelcomeActionStyle())
            .accessibilityIdentifier("chats.goMembers")
            CreatePresetTeamButton(creating: $creating)
        } else {
            Button(action: startDirect) {
                Label("team.chats.direct", systemImage: "bubble.left.fill")
            }
            .buttonStyle(WelcomeActionStyle())
            .accessibilityIdentifier("chats.newDirect")
            Button(action: startGroup) {
                Label("team.action.new_group", systemImage: "person.2.fill")
            }
            .buttonStyle(WelcomeActionStyle(primary: false))
            .accessibilityIdentifier("chats.newGroup")
        }
    }
}

struct MembersWelcome: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.veilFontScale) private var scale
    let create: (TeamPresets.Member?) -> Void
    @State private var creating = false

    var body: some View {
        let providers = host.shell.providers.values
        let hasAgent = providers.contains { $0.isReady && !$0.isSynthetic }
        let canEdit = hasAgent || providers.contains { $0.isReady }
        let description: LocalizedStringKey = hasAgent ? "team.welcome.body"
            : (canEdit ? "guide.team.no_agent" : "guide.team.setup")
        HStack(spacing: 60) {
            VStack(spacing: 0) {
                Image(.membersWelcome)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 196)
                    .accessibilityHidden(true)
                    .padding(.bottom, 26)
                Text("team.welcome.title")
                    .font(.system(size: 29 * scale, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(description)
                    .font(.system(size: 15 * scale))
                    .foregroundStyle(VeilTheme.chatInk)
                    .lineSpacing(4)
                    .frame(maxWidth: hasAgent ? nil : 270 * scale)
                    .padding(.top, 10)
                if hasAgent {
                    Button { create(nil) } label: {
                        Label("team.action.new_member", systemImage: "person.badge.plus")
                    }
                    .buttonStyle(WelcomeActionStyle())
                    .accessibilityIdentifier("members.new")
                    .padding(.top, 24)
                } else {
                    Button { window.go(.agents) } label: {
                        Label("guide.agent", systemImage: "cpu")
                    }
                    .buttonStyle(WelcomeActionStyle())
                    .padding(.top, 24)
                    if canEdit {
                        Button("guide.practice") { create(nil) }
                            .buttonStyle(.link)
                            .help(Text("guide.practice.help"))
                            .padding(.top, 12)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 340)

            VStack(alignment: .leading, spacing: 4) {
                Text("team.editor.templates")
                    .font(.system(size: 16 * scale, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .accessibilityAddTraits(.isHeader)
                ForEach(TeamPresets.all) { preset in
                    templateRow(preset, canEdit: canEdit)
                }
                CreatePresetTeamButton(creating: $creating, fullWidth: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
            }
            .padding(12)
            .frame(maxWidth: 410)
            .background(VeilTheme.chatSidebar, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(VeilTheme.border))
        }
        .disabled(creating || !host.isConnected)
    }

    private func templateRow(_ preset: TeamPresets.Member, canEdit: Bool) -> some View {
        Button { create(preset) } label: {
            HStack(spacing: 14) {
                MemberAvatarView(MessageAuthor(name: "", glyph: preset.glyph, color: preset.color), size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: String(localized: preset.name))
                        .font(.system(size: 14 * scale, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: String(localized: preset.duty))
                        .font(.system(size: 13 * scale))
                        .foregroundStyle(VeilTheme.chatInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(VeilTheme.chatInk)
                    .accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverHighlightStyle(cornerRadius: 10))
        .disabled(!canEdit)
        .accessibilityHint(Text("team.action.new_member"))
        .accessibilityIdentifier("members.template.\(preset.id)")
    }
}

/// Both entry points create the same four members. Individual role templates
/// always open the editor instead of writing to the host.
private struct CreatePresetTeamButton: View {
    @Environment(HostStore.self) private var host
    @Binding var creating: Bool
    var fullWidth = false

    var body: some View {
        if !TeamPlan.teamAgents(Array(host.shell.providers.values)).isEmpty {
            Button(action: createPresets) {
                HStack(spacing: 8) {
                    if creating {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "person.3.fill").accessibilityHidden(true)
                    }
                    Text("team.welcome.preset")
                }
                .frame(maxWidth: fullWidth ? .infinity : nil)
            }
            .buttonStyle(WelcomeActionStyle(primary: false))
            .help(Text("team.welcome.preset_explain"))
            .accessibilityHint(Text("team.welcome.preset_explain"))
            .accessibilityIdentifier("team.welcome.preset")
        }
    }

    private func createPresets() {
        guard !creating, host.isConnected, host.team.hasSnapshot, host.team.members.isEmpty else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                try await host.createPresetTeam()
            } catch let error as VPRemoteError {
                host.presentedError = error.error
            } catch {
                host.presentedError = VPVeilError(code: VPErrorCode.connectionClosed)
            }
        }
    }
}

private struct WelcomeActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.veilFontScale) private var scale
    @State private var hovered = false
    var primary = true

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        configuration.label
            .font(.system(size: 14 * scale, weight: .medium))
            .padding(.horizontal, 18)
            .frame(minWidth: 136, minHeight: 44)
            .foregroundStyle(primary ? .white : VeilTheme.primaryText)
            .background {
                shape.fill(primary ? VeilTheme.chatSent : VeilTheme.chatReceived)
                    .overlay(shape.fill(.black.opacity(configuration.isPressed ? 0.14 : hovered ? 0.06 : 0)))
            }
            .opacity(isEnabled ? 1 : 0.55)
            .contentShape(shape)
            .onHover { hovered = $0 }
    }
}
