import Observation
import VeilProtocol

/// The shell for views (§16.2). `ShellModel` stays the pure reducer; this store
/// publishes each collection on its own and only when an update touched it, so
/// a thread's status tick does not re-render every view that reads providers or
/// projects, and the reverse.
@MainActor @Observable
public final class ShellStore {
    public private(set) var projects: [String: VPProject] = [:]
    public private(set) var threads: [String: VPThreadSummary] = [:]
    public private(set) var providers: [String: VPProviderInstance] = [:]
    public private(set) var counts = VPCounts()
    public private(set) var setup = VPSetupState()
    public private(set) var hasSnapshot = false
    /// The reduced value, for diffs and plans that compare two shells.
    @ObservationIgnored public private(set) var model = ShellModel()

    public init() {}

    /// The last applied `seq`, for resuming the subscription.
    public var cursor: UInt64 { model.cursor }

    public func apply(_ update: VPShellUpdate, seq: UInt64) {
        let before = model
        model.apply(update, seq: seq)
        guard model != before else { return }
        switch update.kind {
        case .snapshot:
            publish(projects: true, threads: true, providers: true)
        case let .delta(delta):
            publish(projects: !delta.projects.isEmpty || !delta.removedProjectIds.isEmpty,
                    threads: !delta.threads.isEmpty || !delta.inactiveThreadIds.isEmpty,
                    providers: !delta.providers.isEmpty || !delta.removedProviderIds.isEmpty)
        case nil:
            break
        }
    }

    private func publish(projects: Bool, threads: Bool, providers: Bool) {
        if projects, self.projects != model.projects { self.projects = model.projects }
        if threads, self.threads != model.threads { self.threads = model.threads }
        if providers, self.providers != model.providers { self.providers = model.providers }
        if counts != model.counts { counts = model.counts }
        if setup != model.setup { setup = model.setup }
        if hasSnapshot != model.hasSnapshot { hasSnapshot = model.hasSnapshot }
    }

    /// Threads in sidebar order: group, then most recently updated first.
    public func threads(in group: VPThreadGroup) -> [VPThreadSummary] { ShellModel.threads(threads.values, in: group) }

    public var readyProviders: [VPProviderInstance] { ShellModel.ready(providers.values) }
}
