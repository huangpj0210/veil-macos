import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Captures the most recent lifecycle change so the user can undo Done/Later/Archive/Pin (THR-06).
struct UndoableLifecycleChange: Identifiable, Equatable {
    let id = UUID()
    let threadID: String
    let title: String
    let previousLifecycle: VPThreadLifecycle
    let previousPinned: Bool
    let newLifecycle: VPThreadLifecycle?
    let newPinned: Bool?

    var descriptionKey: LocalizedStringKey {
        if let newLifecycle {
            switch newLifecycle {
            case .done: return "thread.undo.done \(title)"
            case .later: return "thread.undo.later \(title)"
            case .archived: return "thread.undo.archived \(title)"
            case .active: return "thread.undo.reopened \(title)"
            default: break
            }
        }
        if let newPinned {
            return newPinned ? "thread.undo.pinned \(title)" : "thread.undo.unpinned \(title)"
        }
        return "thread.undo.updated \(title)"
    }
}

/// Non-blocking bottom toast allowing one-click undo after lifecycle changes (THR-06).
struct UndoToastBar: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    var body: some View {
        VStack(spacing: 8) {
            if let accept = host.pendingTaskAcceptUndo {
                HStack(spacing: 10) {
                    Text("task.undo.accepted \(accept.title)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("action.undo") {
                        Task { await host.undoTaskAccept() }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    Button {
                        host.dismissTaskAcceptUndo()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .accessibilityLabel(Text("action.close"))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(VeilTheme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(VeilTheme.border))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let change = host.pendingLifecycleUndo {
                HStack(spacing: 10) {
                    Text(change.descriptionKey)
                        .font(.system(size: 12.5))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("action.undo") {
                        Task {
                            if let threadID = await host.undoLastLifecycleChange(),
                               change.newLifecycle?.dismissesDisplayedThread == true, window.route != .board {
                                window.go(.thread(threadID))
                            }
                        }
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    Button {
                        host.dismissLifecycleUndo()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HoverHighlightStyle())
                    .accessibilityLabel(Text("action.close"))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(VeilTheme.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(VeilTheme.border))
                .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 16)
    }
}

/// Collapsible sidebar section for Done, Snoozed (Later), and Archived threads
/// so any closed thread can be reopened in one click (THR-06).
struct SidebarClosedThreadsSection: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @AppStorage("sidebar.expanded.closed") private var expanded = false
    @State private var closedThreads: [VPThreadSummary] = []
    @State private var loading = false

    var body: some View {
        Group {
            SectionHeader(title: "sidebar.closed", expanded: $expanded) {
                if loading {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                } else if !closedThreads.isEmpty {
                    Text(verbatim: "\(closedThreads.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(VeilTheme.tertiaryText)
                }
            }
            .accessibilityIdentifier("sidebar.closed")
            if expanded {
                if closedThreads.isEmpty, !loading {
                    Text("sidebar.closed.empty")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
                ForEach(closedThreads, id: \.id) { thread in
                    HStack(spacing: 4) {
                        Button { window.go(.thread(thread.id)) } label: {
                            HStack(spacing: 8) {
                                AgentLogo(thread.driver, size: 13)
                                    .frame(width: 18)
                                    .foregroundStyle(VeilTheme.tertiaryText)
                                Text(verbatim: VeilLabels.title(thread))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.leading, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            Task {
                                await host.setLifecycle(thread: thread.id, lifecycle: .active, fallbackSummary: thread)
                                window.go(.thread(thread.id))
                            }
                        } label: {
                            Image(systemName: "arrow.uturn.backward.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverHighlightStyle())
                        .help(Text("thread.action.reopen"))
                        .accessibilityLabel(Text("thread.action.reopen"))
                    }
                    .padding(.trailing, 4)
                    .contextMenu { ThreadActions(thread: thread) }
                }
            }
        }
        .task(id: "\(expanded)|\(host.lifecycleRevision)|\(host.connection == .connected)") {
            guard expanded, host.connection == .connected else { return }
            loading = true
            defer { loading = false }
            closedThreads = await host.loadClosedThreads()
        }
    }
}
