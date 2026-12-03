import Foundation
import IDisplayShared

/// The decisions about one press of Start: which status from the helper
/// belongs to it, and when it has waited long enough. Nothing here reads a
/// clock or a file; ControllerModel.refresh() passes both in and acts on
/// the answers.
struct ConnectionAttempt: Equatable, Sendable {
    /// How long an attempt may go without reaching streaming.
    static let timeout: TimeInterval = 15

    /// The user wants a connection, from Start until Stop or a timeout.
    var requested: Bool
    /// When Start was pressed. Nil once the attempt reached streaming or
    /// ended, after which it can no longer time out.
    var startedAt: Date?

    /// The status the views may show, or nil when the helper has nothing
    /// current to say about this attempt.
    ///
    /// `loaded` is only evaluated when a status could be shown, so the
    /// status file is not read while idle.
    func statusToShow(
        loaded: @autoclosure () -> IDisplaySessionStatus?,
        helperIsRunning: Bool,
        now: Date
    ) -> IDisplaySessionStatus? {
        guard helperIsRunning, requested, let status = loaded() else { return nil }
        // The file outlives the helper, so one left by an earlier session
        // would otherwise show as the answer to this Start.
        if let startedAt, !status.wasWritten(atOrAfter: startedAt) { return nil }
        // A streaming status that stopped updating means the helper is
        // stuck or gone; do not show its last numbers as live.
        guard status.isFresh(at: now) else { return nil }
        return status
    }

    /// The error to end the attempt with, or nil while it may keep going.
    func timeoutMessage(showing status: IDisplaySessionStatus?, now: Date) -> String? {
        guard let startedAt, status?.state != .streaming,
              now.timeIntervalSince(startedAt) >= Self.timeout
        else { return nil }
        switch status?.state {
        case .waiting:
            // The helper already said why it waits, for example "Display
            // asleep" or the receiver's own error.
            return status?.message
        case .searching:
            return "No receiver found. Check that the other device is on and connected."
        default:
            return "Connection timed out. Check that the other device is on and connected."
        }
    }
}
