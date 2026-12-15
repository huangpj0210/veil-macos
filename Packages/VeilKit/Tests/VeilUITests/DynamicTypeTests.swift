import SwiftUI
import Testing
@testable import VeilUI

@Suite struct DynamicTypeTests {
    @Test func dynamicTypeMultiplierIsMonotonicAndBounded() {
        let ordered: [DynamicTypeSize] = [
            .xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
            .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
        ]
        let values = ordered.map { VeilDynamicType.multiplier(for: $0) }
        #expect(VeilDynamicType.multiplier(for: .large) == 1.0)
        for index in 1..<values.count {
            #expect(values[index] >= values[index - 1])
        }
        #expect(values.first == 0.85)
        #expect(values.last == 1.55)
    }
}
