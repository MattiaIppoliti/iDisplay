import Foundation
import IDisplayShared
import Testing
@testable import IDisplayController

// Swift Testing instead of XCTest: it ships with both Xcode and the
// Command Line Tools, so `swift test` works on a Mac without Xcode.
struct ControllerPhaseTests {
    private static func status(_ state: IDisplaySessionState) -> IDisplaySessionStatus {
        IDisplaySessionStatus(
            state: state,
            message: "from the helper",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var canCaptureScreen = true
        var connectionError: String?
        var connectionRequested = true
        var helperIsRunning = true
        var status: IDisplaySessionStatus?
        let expected: ControllerPhase
    }

    static let rows: [Row] = [
        // Precedence, highest first. Each row leaves everything below the
        // deciding input in its most "live" value to show that it loses.
        Row(
            testDescription: "no permission beats an error and a live stream",
            canCaptureScreen: false,
            connectionError: "boom",
            status: status(.streaming),
            expected: .permissionNeeded
        ),
        Row(
            testDescription: "no permission, nothing else going on",
            canCaptureScreen: false,
            connectionRequested: false,
            helperIsRunning: false,
            expected: .permissionNeeded
        ),
        Row(
            testDescription: "an error beats a live stream",
            connectionError: "boom",
            status: status(.streaming),
            expected: .failed("boom")
        ),
        Row(
            testDescription: "an error after the connection was stopped",
            connectionError: "Connection timed out.",
            connectionRequested: false,
            helperIsRunning: false,
            expected: .failed("Connection timed out.")
        ),
        Row(
            testDescription: "not requested beats a running helper with a status",
            connectionRequested: false,
            status: status(.streaming),
            expected: .ready
        ),
        Row(
            testDescription: "idle",
            connectionRequested: false,
            helperIsRunning: false,
            expected: .ready
        ),
        Row(
            testDescription: "requested, helper not launched yet",
            helperIsRunning: false,
            expected: .starting
        ),
        Row(
            testDescription: "requested, helper running, nothing reported yet",
            expected: .starting
        ),
        Row(
            testDescription: "a helper that is not running beats a leftover status",
            helperIsRunning: false,
            status: status(.streaming),
            expected: .starting
        ),

        // One phase per state the helper reports, carrying its status.
        Row(testDescription: "searching", status: status(.searching), expected: .searching(status(.searching))),
        Row(testDescription: "connecting", status: status(.connecting), expected: .connecting(status(.connecting))),
        Row(testDescription: "waiting", status: status(.waiting), expected: .waiting(status(.waiting))),
        Row(testDescription: "stopped", status: status(.stopped), expected: .stopped(status(.stopped))),
        Row(testDescription: "streaming", status: status(.streaming), expected: .streaming(status(.streaming))),
    ]

    @Test(arguments: rows)
    func phaseFromTheFiveInputs(row: Row) {
        let phase = ControllerPhase(
            canCaptureScreen: row.canCaptureScreen,
            connectionError: row.connectionError,
            connectionRequested: row.connectionRequested,
            helperIsRunning: row.helperIsRunning,
            status: row.status
        )
        #expect(phase == row.expected)
    }

    // The rows above pick examples; this walks every other combination to
    // show that nothing below a missing permission can change the answer.
    @Test func withoutPermissionNothingElseMatters() {
        let statuses: [IDisplaySessionStatus?] = [
            nil, Self.status(.searching), Self.status(.connecting),
            Self.status(.waiting), Self.status(.stopped), Self.status(.streaming),
        ]
        for error in [nil, "boom"] as [String?] {
            for requested in [false, true] {
                for running in [false, true] {
                    for status in statuses {
                        let phase = ControllerPhase(
                            canCaptureScreen: false,
                            connectionError: error,
                            connectionRequested: requested,
                            helperIsRunning: running,
                            status: status
                        )
                        #expect(phase == .permissionNeeded)
                    }
                }
            }
        }
    }
}
