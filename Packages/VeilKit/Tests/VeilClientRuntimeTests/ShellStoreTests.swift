import Observation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@MainActor @Suite struct ShellStoreTests {
    private final class Flag: @unchecked Sendable { var raised = false }

    private func watch<T>(_ read: @escaping () -> T) -> Flag {
        let flag = Flag()
        withObservationTracking { _ = read() } onChange: { flag.raised = true }
        return flag
    }

    @Test func aThreadDeltaInvalidatesOnlyThreadReaders() {
        let store = ShellStore()
        store.apply(.with {
            $0.snapshot = .with {
                $0.providers = [.with { $0.id = "pin_1" }]
                $0.projects = [.with { $0.id = "prj_1" }]
                $0.threads = [.with { $0.id = "thr_1" }]
            }
        }, seq: 1)
        let providers = watch { store.providers }
        let projects = watch { store.projects }
        let threads = watch { store.threads }
        store.apply(.with { $0.delta = .with { $0.threads = [.with { $0.id = "thr_1"; $0.title = "Renamed" }] } }, seq: 2)
        #expect(threads.raised)
        #expect(!providers.raised)
        #expect(!projects.raised)
        #expect(store.threads["thr_1"]?.title == "Renamed")
        #expect(store.cursor == 2)
        #expect(store.model.threads == store.threads)
    }

    @Test func anUnchangedDeltaInvalidatesNothing() {
        let store = ShellStore()
        let thread = VPThreadSummary.with { $0.id = "thr_1"; $0.title = "Same" }
        store.apply(.with { $0.snapshot = .with { $0.threads = [thread] } }, seq: 1)
        let threads = watch { store.threads }
        store.apply(.with { $0.delta = .with { $0.threads = [thread] } }, seq: 0)
        #expect(!threads.raised)
    }
}
