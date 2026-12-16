import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// ChatGPT-style clickable task pill strip displayed at the top of a conversation thread
/// whenever one or more scheduled tasks are linked to that thread.
struct ScheduledTaskThreadBar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String

    private var linkedTasks: [VPScheduledTask] {
        host.schedules.tasks(forThread: threadID)
    }

    var body: some View {
        let tasks = linkedTasks
        if !tasks.isEmpty {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tasks, id: \.id) { task in
                            ThreadScheduledTaskPill(
                                task: task,
                                onEdit: { window.scheduledTaskEditor = .edit(task) },
                                onTogglePause: { Task { _ = await host.toggleScheduledTaskPause(task) } },
                                onRunNow: { Task { _ = await host.runScheduledTaskNow(id: task.id) } },
                                onOpenAll: { window.go(.scheduled) },
                                onDelete: { Task { _ = await host.deleteScheduledTask(id: task.id) } }
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                }
                Rectangle().fill(VeilTheme.separator.opacity(0.65)).frame(height: 1)
            }
            .background(VeilTheme.background)
        }
    }
}

private struct ThreadScheduledTaskPill: View {
    let task: VPScheduledTask
    let onEdit: () -> Void
    let onTogglePause: () -> Void
    let onRunNow: () -> Void
    let onOpenAll: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    private var tint: Color {
        switch task.status {
        case .paused: VeilTheme.warning
        case .completed: VeilTheme.added
        default: VeilTheme.accent
        }
    }

    private var icon: String {
        switch task.status {
        case .paused: "pause.circle.fill"
        case .completed: "checkmark.circle.fill"
        default: NavigationSymbol.scheduled
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onEdit) {
                HStack(spacing: 6) {
                    if task.lastRunOutcome == .running {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(tint)
                    }
                    Text(verbatim: task.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    Text(verbatim: "·")
                        .foregroundStyle(VeilTheme.tertiaryText)
                    Text(verbatim: task.status == .paused ? ScheduleFormatter.pauseReasonLabel(task.pauseReason) : ScheduleFormatter.cadenceSummary(task.rule))
                        .font(.system(size: 11.5))
                        .foregroundStyle(task.status == .paused ? VeilTheme.warning : VeilTheme.secondaryText)
                        .lineLimit(1)
                    if let next = ScheduleFormatter.nextRunLine(task) {
                        Text(verbatim: "·")
                            .foregroundStyle(VeilTheme.tertiaryText)
                        Text(verbatim: next)
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("scheduled.action.edit"))

            Menu {
                Button("scheduled.action.edit", action: onEdit)
                if task.status != .completed {
                    Button(task.status == .paused ? "scheduled.action.resume" : "scheduled.action.pause", action: onTogglePause)
                }
                Button("scheduled.action.run_now", action: onRunNow)
                Button("scheduled.action.view_all", action: onOpenAll)
                Divider()
                Button("scheduled.action.delete", role: .destructive, action: onDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(hovering ? VeilTheme.surfaceRaised : VeilTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(hovering ? VeilTheme.secondaryText.opacity(0.4) : VeilTheme.border))
        .onHover { hovering = $0 }
    }
}
