import Testing
@testable import VeilSystem

@Suite struct LocalServicesTests {
    @Test func onlyLoopbackReachableSocketsOfOwnedProcessesAreOffered() {
        let lines = """
        p31
        tIPv4
        n127.0.0.1:9000
        n*:9000
        n127.0.0.1:0
        n192.168.1.2:9001
        tIPv6
        n[::1]:8000
        p32
        n*:7777
        """
        let ports = LocalServices.parse(lines, owned: [31])
        #expect(ports.map(\.port) == [8000, 9000])
        #expect(ports.map(\.ipv6) == [true, false])
    }
}
