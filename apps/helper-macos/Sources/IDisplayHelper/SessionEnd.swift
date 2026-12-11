import Foundation
import IDisplayCapture
import IDisplayShared

/// Something outside a session that ends it. Both session kinds poll for it;
/// each translates it into its own receiver's vocabulary.
enum HelperInterruption: Equatable {
    case quit
    case asleep
    /// The user chose Stop Sharing in macOS's screen-sharing menu.
    case stoppedFromSystem
    /// ScreenCaptureKit stopped the stream, with its error.
    case captureStopped(String)
    /// WindowServer removed the virtual display.
    case displayGone

    /// The first that applies wins: a quit request, then sleep, then a
    /// stopped capture (the user's Stop Sharing before any other error),
    /// then a display that is no longer online.
    static func current(
        quitRequested: Bool,
        isSleeping: Bool,
        streamError: String?,
        stoppedByUser: Bool = false,
        displayOnline: Bool
    ) -> HelperInterruption? {
        if quitRequested { return .quit }
        if isSleeping { return .asleep }
        if stoppedByUser { return .stoppedFromSystem }
        if let streamError { return .captureStopped(streamError) }
        if !displayOnline { return .displayGone }
        return nil
    }

    var message: String {
        switch self {
        case .quit: return "helper is quitting"
        case .asleep: return "Mac is going to sleep"
        case .stoppedFromSystem: return "stopped with Stop Sharing in macOS"
        case .captureStopped(let error): return "ScreenCaptureKit stopped: \(error)"
        case .displayGone: return "virtual display terminated by WindowServer"
        }
    }

    /// The Linux appliance's stop reason.
    var stopReason: IDisplayStreamStopReason {
        switch self {
        case .quit: return .quit
        case .asleep: return .asleep
        case .stoppedFromSystem: return .stopped
        case .captureStopped, .displayGone: return .captureFailed
        }
    }
}

/// Why a Mac receiver session ended. Owns the two things that follow from
/// it: the reason TEARDOWN carries, which picks the message the receiver
/// shows, and the text for the log and the menu bar.
enum MacReceiverSessionEnd: Equatable {
    case quit
    case asleep
    case captureStopped(String)
    case displayGone
    case stoppedByUser
    /// Codec or Wi-Fi setting changed; the main loop starts a new session.
    case settingsChanged
    /// The connection failed, with its error. No TEARDOWN can be sent.
    case linkFailed(String)
    /// The quality ladder could not switch encoder or capture size.
    case qualityChangeFailed(String)

    /// TEARDOWN reason for a session cut short by a thrown error, before
    /// the loop could decide anything.
    static let abortedTeardownReason = "capture_failed"

    /// One of the keys the iDisplay Receiver knows (asleep, stopped, quit,
    /// capture_failed), or nil for none. A settings change sends none, so
    /// the receiver gets an empty reason.
    var teardownReason: String? {
        switch self {
        case .quit: return "quit"
        case .asleep: return "asleep"
        case .captureStopped, .displayGone, .qualityChangeFailed: return "capture_failed"
        case .stoppedByUser: return "stopped"
        case .settingsChanged, .linkFailed: return nil
        }
    }

    var message: String {
        switch self {
        case .quit: return HelperInterruption.quit.message
        case .asleep: return HelperInterruption.asleep.message
        case .captureStopped(let error): return HelperInterruption.captureStopped(error).message
        case .displayGone: return HelperInterruption.displayGone.message
        case .stoppedByUser: return "stopped from the menu bar"
        case .settingsChanged: return "settings changed; restarting session"
        case .linkFailed(let error): return error
        case .qualityChangeFailed(let error): return "could not change stream quality: \(error)"
        }
    }

    init(_ interruption: HelperInterruption) {
        switch interruption {
        case .quit: self = .quit
        case .asleep: self = .asleep
        case .stoppedFromSystem: self = .stoppedByUser
        case .captureStopped(let error): self = .captureStopped(error)
        case .displayGone: self = .displayGone
        }
    }

    /// Decides whether the session ends on this tick. A failed connection
    /// beats an interruption, which beats a settings change. `latest` is nil
    /// on ticks that did not re-read the settings.
    static func decide(
        connectionError: String?,
        interruption: HelperInterruption?,
        previous: IDisplaySettings,
        latest: IDisplaySettings?
    ) -> MacReceiverSessionEnd? {
        if let connectionError { return .linkFailed(connectionError) }
        if let interruption { return MacReceiverSessionEnd(interruption) }
        guard let latest else { return nil }
        if !latest.streamingEnabled { return .stoppedByUser }
        // These two need a new connection or a new encoder; every other
        // setting is applied to the running session.
        if latest.codec != previous.codec || latest.allowWiFi != previous.allowWiFi {
            return .settingsChanged
        }
        return nil
    }
}
