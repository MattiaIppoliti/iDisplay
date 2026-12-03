import IDisplayShared

/// What the controller is doing, as far as its views tell it apart.
///
/// The menu, the panel, the sidebar pill and the Display page each word
/// these cases their own way. Which fact wins when several hold at once is
/// decided by the initializer below and nowhere else.
enum ControllerPhase: Equatable, Sendable {
    /// macOS has not granted Screen Recording.
    case permissionNeeded
    /// The last attempt ended with this message, or the settings could not
    /// be saved.
    case failed(String)
    /// Allowed and idle: nobody pressed Start.
    case ready
    /// Start was pressed and the helper has not reported anything yet.
    case starting
    case searching(IDisplaySessionStatus)
    case connecting(IDisplaySessionStatus)
    case waiting(IDisplaySessionStatus)
    /// The helper reports itself stopped while a connection is requested.
    case stopped(IDisplaySessionStatus)
    case streaming(IDisplaySessionStatus)

    init(
        canCaptureScreen: Bool,
        connectionError: String?,
        connectionRequested: Bool,
        helperIsRunning: Bool,
        status: IDisplaySessionStatus?
    ) {
        guard canCaptureScreen else {
            self = .permissionNeeded
            return
        }
        if let connectionError {
            self = .failed(connectionError)
            return
        }
        guard connectionRequested else {
            self = .ready
            return
        }
        guard helperIsRunning, let status else {
            self = .starting
            return
        }
        switch status.state {
        case .searching: self = .searching(status)
        case .connecting: self = .connecting(status)
        case .waiting: self = .waiting(status)
        case .stopped: self = .stopped(status)
        case .streaming: self = .streaming(status)
        }
    }
}
