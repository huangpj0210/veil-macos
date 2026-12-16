import VeilEngine
import VeilProtocol

/// MA-50/53/54. A snapshot of the caller's authority, taken after applying
/// the current member restrictions. Neither the name nor the handbook grants tools.
struct SessionToolScope: Sendable, Equatable {
    enum Context: Sendable, Equatable {
        case discovery, ordinary, chat(ChatBinding.Kind), memberTask, answer
    }

    let context: Context
    let canDelegate: Bool

    init(_ context: Context, canDelegate: Bool = false) {
        self.context = context
        self.canDelegate = canDelegate
    }

    init(thread: ThreadRecord, turn: TurnRecord) {
        let context: Context
        if thread.delegation?.question == true || turn.role?.member?.actsForItself == false {
            context = .answer
        } else if let chat = thread.chat, turn.role?.member != nil {
            context = .chat(chat.kind)
        } else {
            context = turn.role?.member == nil ? .ordinary : .memberTask
        }
        self.init(context, canDelegate: thread.allowsDelegation(from: turn))
    }

    var isMember: Bool {
        switch context {
        case .chat, .memberTask, .answer: true
        case .ordinary, .discovery: false
        }
    }

    func project(_ tool: HostToolCatalog.Tool) -> HostToolCatalog.Tool? {
        if context == .discovery { return tool }
        if context == .answer { return tool.name == "veil_thread_read" ? tool : nil }
        switch tool.name {
        case "veil_delegate_task":
            guard canDelegate else { return nil }
            switch context {
            case .chat, .memberTask: return HostToolCatalog.chatDelegation
            default: return tool
            }
        case "veil_member_ask":
            guard canDelegate, case .chat = context else { return nil }
        case "veil_memory_write":
            guard case .chat = context else { return nil }
        case "veil_rule_propose":
            guard case let .chat(kind) = context else { return nil }
            if kind == .direct { return HostToolCatalog.directRule }
        default:
            if case .chat = context, VPBuiltinMcpGroup.group(forToolName: tool.name) == .schedules { return nil }
        }
        return tool
    }

    /// A native provider can ask about an internal team operation before the
    /// host sees it. Only the advertised subset has host-side team authorization.
    func collaborationTools(in names: Set<String>) -> Set<String> {
        guard isMember else { return [] }
        return names.intersection(["veil_delegate_task", "veil_task_status", "veil_thread_read",
                                   "veil_member_ask", "veil_memory_write", "veil_rule_propose"])
    }
}
