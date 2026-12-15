import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension TeamPlan.TaskActivity {
    var progressLabel: String? {
        if attention > 0 { return String(localized: "team.task_count.attention \(attention)") }
        if active > 0 { return String(localized: "team.task_count.active \(active)") }
        return nil
    }
}

struct ChatHeader: View {
    @Environment(WindowModel.self) private var window
    @Environment(HostStore.self) private var host
    let chat: VPTeamChat
    let showsDetails: Bool
    let toggleDetails: () -> Void

    private var member: VPTeamMember? { host.team.member(id: chat.memberID) }

    var body: some View {
        let presence = host.shell.threads[chat.id].map(TeamPlan.presence(of:)) ?? .idle
        let tasks = TeamPlan.taskActivityByChat(in: host.shell.threads.values)[chat.id]
        HStack(spacing: 4) {
            Spacer(minLength: 68)
            Button(action: toggleDetails) {
                HStack(spacing: 8) {
                    if let member {
                        MemberAvatarView(member.author, size: 23, active: presence == .working)
                    } else {
                        ChatGroupAvatar(chat: chat, size: 24)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: member?.name ?? chat.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.primaryText)
                        if presence == .needsYou {
                            Text("team.status.needs_you")
                                .foregroundStyle(VeilTheme.warning)
                        } else if let tasks, let label = tasks.progressLabel {
                            Text(verbatim: label)
                                .foregroundStyle(tasks.attention > 0 ? VeilTheme.warning : VeilTheme.chatAccent)
                        } else if let member {
                            Text(verbatim: member.duty.isEmpty ? VeilLabels.selectionModel(member.selection, in: host.shell.providers[member.selection.instanceID]) : member.duty)
                        } else {
                            Text("team.member_count \(chat.memberIds.count + 1)")
                        }
                    }
                    .lineLimit(1)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.chatInk)
                }
                .padding(.leading, 9)
                .padding(.trailing, 16)
                .frame(height: 42)
                .background(VeilTheme.background, in: Capsule())
                .overlay(Capsule(style: .circular).stroke(VeilTheme.border, lineWidth: 0.8))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(Text("team.chat.show_details"))
            Spacer(minLength: 68)
        }
        .frame(height: 56)
        .overlay(alignment: .trailing) {
            HStack(spacing: 4) {
                RoundToolbarButton(icon: "magnifyingglass", help: "menu.find", diameter: 32, action: window.openFind)
                RoundToolbarButton(icon: "sidebar.right", help: showsDetails ? "team.panel.hide" : "team.panel.show",
                                   diameter: 32, selected: showsDetails, action: toggleDetails)
                    .accessibilityAddTraits(showsDetails ? .isSelected : [])
                    .accessibilityIdentifier("team.panel.toggle")
            }
            .padding(.trailing, 10)
        }
        .padding(.horizontal, 10)
        .background(WindowDragArea())
    }
}
