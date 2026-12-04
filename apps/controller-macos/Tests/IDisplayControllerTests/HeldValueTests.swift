import Foundation
import Testing
@testable import IDisplayController

struct HeldValueTests {
    private static let set = Date(timeIntervalSince1970: 1_800_000_000)

    /// A slider value the user just set wins over the status for three
    /// seconds, then the receiver's report takes over again.
    @Test func aChosenValueHoldsForThreeSeconds() {
        let held = HeldValue(0.3, at: Self.set)
        #expect(held.value(at: Self.set) == 0.3)
        #expect(held.value(at: Self.set.addingTimeInterval(2.9)) == 0.3)
        #expect(held.value(at: Self.set.addingTimeInterval(3)) == nil)
    }
}
