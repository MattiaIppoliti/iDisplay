import Testing
@testable import IDisplayHelper

struct LatestWinsMailboxTests {
    @Test func theFirstOfferStartsADrainAndLaterOnesDoNot() {
        let mailbox = LatestWinsMailbox<Int>()
        #expect(mailbox.offer(1) == true)
        #expect(mailbox.offer(2) == false)
        #expect(mailbox.offer(3) == false)
    }

    @Test func aDrainTakesOnlyTheNewestValue() {
        let mailbox = LatestWinsMailbox<Int>()
        _ = mailbox.offer(1)
        _ = mailbox.offer(2)
        _ = mailbox.offer(3)
        #expect(mailbox.take() == 3)
        #expect(mailbox.take() == nil)
    }

    /// A value offered while the drain is sending is picked up by the same
    /// drain, so no second drain may start.
    @Test func aValueOfferedMidDrainBelongsToTheRunningDrain() {
        let mailbox = LatestWinsMailbox<Int>()
        _ = mailbox.offer(1)
        #expect(mailbox.take() == 1)
        #expect(mailbox.offer(2) == false)
        #expect(mailbox.take() == 2)
        #expect(mailbox.take() == nil)
    }

    @Test func anEmptyTakeEndsTheDrainSoTheNextOfferStartsOne() {
        let mailbox = LatestWinsMailbox<Int>()
        _ = mailbox.offer(1)
        #expect(mailbox.take() == 1)
        #expect(mailbox.take() == nil)
        #expect(mailbox.offer(2) == true)
        #expect(mailbox.take() == 2)
    }
}
