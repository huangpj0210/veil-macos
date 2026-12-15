import Testing
import VeilProtocol
@testable import VeilHostServices

@Suite struct RoutesTests {
    @Test func everyCallHasExactlyOneRouteAndNoStreamHasOne() {
        // Routing an op twice traps while the table is built, so equality is the whole check.
        let calls = Set(VPOperation.allCases.filter { $0.shape == .call })
        #expect(HostRouter.standard.routedOperations == calls)
    }
}
