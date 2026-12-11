/// Every VP operation, with its shape and the device scope it requires (§11.3).
/// The scope is declared here, statically, and checked by the host gateway on
/// every single call; hiding an op from a client is never authorization.
public enum VPOperation: String, CaseIterable, Sendable {
    case hostInfo = "host.info"
    case projectAdd = "project.add"
    case projectList = "project.list"
    case projectUpdate = "project.update"
    case projectDelete = "project.delete"
    case shellSubscribe = "shell.subscribe"
    case threadList = "thread.list"
    case threadCreate = "thread.create"
    case threadSubscribe = "thread.subscribe"
    case threadPage = "thread.page"
    case threadSetLifecycle = "thread.setLifecycle"
    case threadSetSelection = "thread.setSelection"
    case threadMarkReviewed = "thread.markReviewed"
    case threadPromote = "thread.promote"
    case threadFork = "thread.fork"
    case threadRollback = "thread.rollback"
    case turnSend = "turn.send"
    case turnInterrupt = "turn.interrupt"
    case turnCancelQueued = "turn.cancelQueued"
    case requestRespond = "request.respond"
    case itemBody = "item.body"
    case itemOutputSubscribe = "item.output.subscribe"
    case fileFind = "file.find"
    case fileList = "file.list"
    case fileRead = "file.read"
    case fileWrite = "file.write"
    case blobPut = "blob.put"
    case diffRead = "diff.read"
    case gitWhy = "git.why"
    case gitStatus = "git.status"
    case gitCommit = "git.commit"
    case gitPush = "git.push"
    case gitPRCreate = "git.pr.create"
    case workspaceWorktrees = "workspace.worktrees"
    case workspaceCleanup = "workspace.cleanup"
    case waitList = "wait.list"
    case waitCancel = "wait.cancel"
    case windowStatus = "window.status"
    case shareList = "share.list"
    case shareAnswer = "share.answer"
    case taskList = "task.list"
    case taskCreate = "task.create"
    case taskUpdate = "task.update"
    case taskSlots = "task.slots"
    case secretList = "secret.list"
    case secretPut = "secret.put"
    case secretDelete = "secret.delete"
    case providerList = "provider.list"
    case providerCreate = "provider.create"
    case providerUpdate = "provider.update"
    case providerDelete = "provider.delete"
    case providerAPIKeyPut = "provider.apiKey.put"
    case providerAPIKeyDelete = "provider.apiKey.delete"
    case providerUsage = "provider.usage"
    case providerRefresh = "provider.refresh"
    case providerSetupPlan = "provider.setup.plan"
    case providerSetupStart = "provider.setup.start"
    case providerSetupCancel = "provider.setup.cancel"
    case providerSetupInput = "provider.setup.input"
    case providerSetupSubscribe = "provider.setup.subscribe"
    case doctorRun = "doctor.run"
    case environmentList = "provider.environment.list"
    case environmentPut = "provider.environment.put"
    case skillPut = "skill.put"
    case skillDelete = "skill.delete"
    case skillPreview = "skill.preview"
    case skillWorkspaceList = "skill.workspace.list"
    case mcpPut = "mcp.put"
    case mcpDelete = "mcp.delete"
    case mcpTest = "mcp.test"
    case mcpBuiltinPut = "mcp.builtin.put"
    case mcpInboundGet = "mcp.inbound.get"
    case mcpInboundPut = "mcp.inbound.put"
    case mcpInboundRotate = "mcp.inbound.rotate"
    case settingsGet = "settings.get"
    case settingsPut = "settings.put"
    // Live surfaces: the browser (§11.3, browser design §7.2.13).
    case surfaceList = "surface.list"
    case surfacePrewarm = "surface.prewarm"
    case surfaceOpen = "surface.open"
    case surfaceClose = "surface.close"
    case surfaceNavigate = "surface.navigate"
    case surfaceControl = "surface.control"
    case surfaceAdopt = "surface.adopt"
    case surfaceDialog = "surface.dialog"
    case surfaceConfigure = "surface.configure"
    case surfaceSnapshot = "surface.snapshot"
    case surfaceCursorAck = "surface.cursor_ack"
    case surfaceInspectPoint = "surface.inspect_point"
    case surfaceDataList = "surface.data.list"
    case surfaceDataClear = "surface.data.clear"
    /// Media stream: MediaFrame and MediaMeta on the stream's sid, plus StreamItems.
    case surfaceWatch = "surface.watch"
    /// Ordered input stream: the client sends StreamItems (SRF-09: full scope).
    case surfaceInput = "surface.input"
    // Integrated host-owned terminals (WS-06, §9.5, §11.3).
    case terminalList = "terminal.list"
    case terminalOpen = "terminal.open"
    case terminalClose = "terminal.close"
    case terminalResize = "terminal.resize"
    /// Bidirectional credit-controlled byte stream: host sends TerminalOutput, client sends TerminalInput.
    case terminalAttach = "terminal.attach"
    // Host-owned scheduled & recurring tasks.
    case scheduleList = "schedule.list"
    case scheduleCreate = "schedule.create"
    case scheduleUpdate = "schedule.update"
    case scheduleDelete = "schedule.delete"
    case scheduleRun = "schedule.run"
    case scheduleSubscribe = "schedule.subscribe"

    public enum Shape: Sendable { case call, subscription, byteStream }

    public var shape: Shape {
        switch self {
        case .shellSubscribe, .threadSubscribe, .providerSetupSubscribe, .surfaceWatch, .itemOutputSubscribe, .scheduleSubscribe: .subscription
        case .surfaceInput, .terminalAttach: .byteStream
        default: .call
        }
    }

    public var requiredScope: VPScope {
        switch self {
        case .hostInfo, .projectList, .shellSubscribe, .threadList, .threadSubscribe, .threadPage,
             .itemBody, .itemOutputSubscribe, .diffRead, .gitWhy, .gitStatus, .workspaceWorktrees, .waitList, .windowStatus, .shareList, .taskList,
             .providerList, .settingsGet, .providerSetupPlan, .providerSetupSubscribe,
             .surfaceList, .surfaceWatch, .surfaceSnapshot, .surfaceInspectPoint, .surfaceDataList, .fileFind, .fileList, .fileRead,
             .skillWorkspaceList,
             .terminalList, .scheduleList, .scheduleSubscribe:
            .readOnly
        case .requestRespond:
            .approve
        case .environmentList, .skillPreview, .mcpTest, .environmentPut, .skillPut, .skillDelete, .mcpPut, .mcpDelete, .mcpBuiltinPut,
             .mcpInboundGet, .mcpInboundPut, .mcpInboundRotate,
             .projectAdd, .projectUpdate, .projectDelete, .threadCreate, .threadSetLifecycle, .threadSetSelection, .threadMarkReviewed, .threadFork, .threadRollback, .turnSend,
             .turnInterrupt, .turnCancelQueued, .workspaceCleanup, .gitCommit, .gitPush, .gitPRCreate, .waitCancel, .shareAnswer, .taskCreate, .taskUpdate, .taskSlots, .secretList, .secretPut, .secretDelete,
             .providerRefresh, .providerUsage, .providerCreate, .providerUpdate, .providerDelete,
             .providerAPIKeyPut, .providerAPIKeyDelete,
             .doctorRun, .settingsPut, .threadPromote, .providerSetupStart, .providerSetupCancel,
             .providerSetupInput, .blobPut, .fileWrite, .surfacePrewarm, .surfaceOpen, .surfaceClose, .surfaceNavigate, .surfaceControl, .surfaceAdopt,
             .surfaceDialog, .surfaceConfigure, .surfaceCursorAck, .surfaceInput, .surfaceDataClear,
             .terminalOpen, .terminalClose, .terminalResize, .terminalAttach,
             .scheduleCreate, .scheduleUpdate, .scheduleDelete, .scheduleRun:
            .full
        }
    }

    /// Mutating calls must carry a `command_id` so retries are idempotent.
    public var requiresCommandID: Bool {
        switch self {
        case .environmentPut, .skillPut, .skillDelete, .mcpPut, .mcpDelete, .mcpBuiltinPut,
             .mcpInboundPut, .mcpInboundRotate,
             .projectAdd, .projectUpdate, .projectDelete, .threadCreate, .threadSetLifecycle, .threadSetSelection, .threadMarkReviewed, .threadFork, .threadRollback, .turnSend,
             .turnInterrupt, .turnCancelQueued, .requestRespond, .settingsPut, .threadPromote, .workspaceCleanup, .gitCommit, .gitPush, .gitPRCreate, .waitCancel, .shareAnswer,
             .taskCreate, .taskUpdate, .taskSlots, .secretPut, .secretDelete, .providerCreate, .providerUpdate, .providerDelete,
             .providerAPIKeyPut, .providerAPIKeyDelete,
             .providerSetupStart, .providerSetupCancel, .fileWrite, .surfaceDataClear,
             .scheduleCreate, .scheduleUpdate, .scheduleDelete, .scheduleRun:
            true
        default:
            false
        }
    }
}
