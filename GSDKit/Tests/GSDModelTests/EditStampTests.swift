import Foundation
import Testing
@testable import GSDModel

struct EditStampTests {
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private func ms(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded()) }

    @Test func aNewTaskTakesTheClock() {
        #expect(EditStamp.next(after: nil, clock: clock) == clock)
    }

    @Test func anEditOverAnOlderCopyTakesTheClock() {
        #expect(EditStamp.next(after: clock.addingTimeInterval(-60), clock: clock) == clock)
    }

    @Test("an edit over a copy stamped later, or in the same millisecond, lands one millisecond after it",
          arguments: [0, 0.001, 20, EditStamp.maxClockSkew])
    func anEditOverALaterCopyFollowsIt(ahead: TimeInterval) {
        let replaced = clock.addingTimeInterval(ahead)
        #expect(ms(EditStamp.next(after: replaced, clock: clock)) == ms(replaced) + 1)
    }

    @Test func aCopyStampedPastTheSkewLimitIsNotFollowed() {
        let replaced = clock.addingTimeInterval(EditStamp.maxClockSkew + 0.001)
        #expect(EditStamp.next(after: replaced, clock: clock) == clock)
    }
}
