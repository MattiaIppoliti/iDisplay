import Foundation
import IDisplayShared
import Testing
@testable import IDisplayController

struct ConnectionAttemptTests {
    /// The moment Start was pressed in these tests, mid-second on purpose:
    /// the status file only keeps whole seconds.
    private static let start = Date(timeIntervalSince1970: 1_800_000_010.6)

    private static func at(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private static func status(
        _ state: IDisplaySessionState,
        message: String = "from the helper",
        updatedAt: TimeInterval
    ) -> IDisplaySessionStatus {
        IDisplaySessionStatus(state: state, message: message, updatedAt: at(updatedAt))
    }

    // MARK: Which status to show

    @Test func showsAStatusWrittenDuringTheAttempt() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let loaded = Self.status(.connecting, updatedAt: 1_800_000_012)
        let shown = attempt.statusToShow(
            loaded: loaded,
            helperIsRunning: true,
            now: Self.at(1_800_000_012.3)
        )
        #expect(shown == loaded)
    }

    @Test func hidesAStatusWrittenBeforeTheAttempt() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let shown = attempt.statusToShow(
            loaded: Self.status(.searching, updatedAt: 1_800_000_009),
            helperIsRunning: true,
            now: Self.at(1_800_000_011)
        )
        #expect(shown == nil)
    }

    // The helper may write 0.2 s after Start and the file then reads 0.6 s
    // before it. That status belongs to this attempt.
    @Test func showsAStatusWrittenInTheSecondTheAttemptStarted() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let loaded = Self.status(.searching, updatedAt: 1_800_000_010)
        let shown = attempt.statusToShow(
            loaded: loaded,
            helperIsRunning: true,
            now: Self.at(1_800_000_011)
        )
        #expect(shown == loaded)
    }

    // Once streaming was reached the model forgets the start time; the
    // status keeps showing however long ago the attempt began.
    @Test func showsAnyFreshStatusOnceTheAttemptHasNoStartTime() {
        let attempt = ConnectionAttempt(requested: true, startedAt: nil)
        let loaded = Self.status(.streaming, updatedAt: 1_800_000_500)
        let shown = attempt.statusToShow(
            loaded: loaded,
            helperIsRunning: true,
            now: Self.at(1_800_000_501)
        )
        #expect(shown == loaded)
    }

    @Test func hidesAStreamingStatusTheHelperStoppedRewriting() {
        let attempt = ConnectionAttempt(requested: true, startedAt: nil)
        let loaded = Self.status(.streaming, updatedAt: 1_800_000_500)
        #expect(
            attempt.statusToShow(loaded: loaded, helperIsRunning: true, now: Self.at(1_800_000_505))
                == loaded
        )
        #expect(
            attempt.statusToShow(loaded: loaded, helperIsRunning: true, now: Self.at(1_800_000_505.5))
                == nil
        )
    }

    @Test func keepsAnOldStatusThatIsNotStreaming() {
        let attempt = ConnectionAttempt(requested: true, startedAt: nil)
        let loaded = Self.status(.waiting, updatedAt: 1_800_000_500)
        #expect(
            attempt.statusToShow(loaded: loaded, helperIsRunning: true, now: Self.at(1_800_000_900))
                == loaded
        )
    }

    @Test func showsNothingWhenTheFileIsMissing() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        #expect(
            attempt.statusToShow(loaded: nil, helperIsRunning: true, now: Self.at(1_800_000_011))
                == nil
        )
    }

    @Test(arguments: [
        (requested: true, helperIsRunning: false),
        (requested: false, helperIsRunning: true),
        (requested: false, helperIsRunning: false),
    ])
    func doesNotReadTheFileUnlessRequestedAndRunning(requested: Bool, helperIsRunning: Bool) {
        let attempt = ConnectionAttempt(requested: requested, startedAt: nil)
        var reads = 0
        func load() -> IDisplaySessionStatus? {
            reads += 1
            return Self.status(.streaming, updatedAt: 1_800_000_011)
        }
        let shown = attempt.statusToShow(
            loaded: load(),
            helperIsRunning: helperIsRunning,
            now: Self.at(1_800_000_011)
        )
        #expect(shown == nil)
        #expect(reads == 0)
    }

    // MARK: Timeout

    private static let timedOut = "Connection timed out. Check that the other device is on and connected."
    private static let notFound = "No receiver found. Check that the other device is on and connected."

    @Test func noTimeoutBeforeFifteenSeconds() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let justBefore = Self.at(1_800_000_025.5)
        #expect(attempt.timeoutMessage(showing: nil, now: justBefore) == nil)
        #expect(
            attempt.timeoutMessage(
                showing: Self.status(.searching, updatedAt: 1_800_000_025), now: justBefore
            ) == nil
        )
        #expect(
            attempt.timeoutMessage(
                showing: Self.status(.waiting, updatedAt: 1_800_000_025), now: justBefore
            ) == nil
        )
    }

    @Test func timesOutAtFifteenSecondsWithNoStatus() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        #expect(attempt.timeoutMessage(showing: nil, now: Self.at(1_800_000_025.6)) == Self.timedOut)
    }

    @Test func timeoutWhileSearchingSaysNoReceiverWasFound() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let searching = Self.status(.searching, updatedAt: 1_800_000_026)
        #expect(attempt.timeoutMessage(showing: searching, now: Self.at(1_800_000_026)) == Self.notFound)
    }

    @Test func timeoutWhileWaitingRepeatsTheHelpersReason() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let waiting = Self.status(.waiting, message: "Display asleep", updatedAt: 1_800_000_026)
        #expect(attempt.timeoutMessage(showing: waiting, now: Self.at(1_800_000_026)) == "Display asleep")
    }

    @Test(arguments: [IDisplaySessionState.connecting, .stopped])
    func timeoutInAnyOtherStateIsGeneric(state: IDisplaySessionState) {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let status = Self.status(state, updatedAt: 1_800_000_026)
        #expect(attempt.timeoutMessage(showing: status, now: Self.at(1_800_000_026)) == Self.timedOut)
    }

    @Test func noTimeoutOnceStreaming() {
        let attempt = ConnectionAttempt(requested: true, startedAt: Self.start)
        let streaming = Self.status(.streaming, updatedAt: 1_800_000_100)
        #expect(attempt.timeoutMessage(showing: streaming, now: Self.at(1_800_000_100)) == nil)
    }

    @Test func noTimeoutWithoutAStartTime() {
        let attempt = ConnectionAttempt(requested: true, startedAt: nil)
        #expect(attempt.timeoutMessage(showing: nil, now: Self.at(1_800_009_999)) == nil)
        #expect(
            attempt.timeoutMessage(
                showing: Self.status(.searching, updatedAt: 1_800_009_999), now: Self.at(1_800_009_999)
            ) == nil
        )
    }
}
