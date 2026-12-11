import Foundation
import IDisplayCapture
import IDisplayShared
import Testing
@testable import IDisplayHelper

struct HelperInterruptionTests {
    @Test func nothingInterruptsAHealthySession() {
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: false, streamError: nil, displayOnline: true
        ) == nil)
    }

    @Test func eachCauseOnItsOwn() {
        #expect(HelperInterruption.current(
            quitRequested: true, isSleeping: false, streamError: nil, displayOnline: true
        ) == .quit)
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: true, streamError: nil, displayOnline: true
        ) == .asleep)
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: false, streamError: "display removed", displayOnline: true
        ) == .captureStopped("display removed"))
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: false, streamError: nil, displayOnline: false
        ) == .displayGone)
    }

    /// Quit beats sleep, sleep beats a stopped capture, and a stopped
    /// capture beats a vanished display.
    @Test func precedence() {
        #expect(HelperInterruption.current(
            quitRequested: true, isSleeping: true, streamError: "x", displayOnline: false
        ) == .quit)
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: true, streamError: "x", displayOnline: false
        ) == .asleep)
        #expect(HelperInterruption.current(
            quitRequested: false, isSleeping: false, streamError: "x", displayOnline: false
        ) == .captureStopped("x"))
    }

    /// Stop Sharing in macOS's menu is the user stopping, not a failed
    /// capture, and it wins over the error ScreenCaptureKit reports with it.
    @Test func stopSharingInMacOSIsAStop() {
        let stopped = HelperInterruption.current(
            quitRequested: false, isSleeping: false, streamError: "userStopped",
            stoppedByUser: true, displayOnline: true
        )
        #expect(stopped == .stoppedFromSystem)
        #expect(stopped?.stopReason == .stopped)
        #expect(MacReceiverSessionEnd(.stoppedFromSystem) == .stoppedByUser)
        #expect(MacReceiverSessionEnd.stoppedByUser.teardownReason == "stopped")
    }

    @Test func messages() {
        #expect(HelperInterruption.quit.message == "helper is quitting")
        #expect(HelperInterruption.asleep.message == "Mac is going to sleep")
        #expect(HelperInterruption.captureStopped("display removed").message
            == "ScreenCaptureKit stopped: display removed")
        #expect(HelperInterruption.displayGone.message == "virtual display terminated by WindowServer")
    }

    /// What the Linux appliance is told. Both capture failures share a reason.
    @Test func applianceStopReasons() {
        #expect(HelperInterruption.quit.stopReason == .quit)
        #expect(HelperInterruption.asleep.stopReason == .asleep)
        #expect(HelperInterruption.captureStopped("x").stopReason == .captureFailed)
        #expect(HelperInterruption.displayGone.stopReason == .captureFailed)
    }
}

struct MacReceiverSessionEndTests {
    /// The reason strings are keys the receiver looks up to pick its message.
    @Test func teardownReasons() {
        #expect(MacReceiverSessionEnd.quit.teardownReason == "quit")
        #expect(MacReceiverSessionEnd.asleep.teardownReason == "asleep")
        #expect(MacReceiverSessionEnd.captureStopped("x").teardownReason == "capture_failed")
        #expect(MacReceiverSessionEnd.displayGone.teardownReason == "capture_failed")
        #expect(MacReceiverSessionEnd.stoppedByUser.teardownReason == "stopped")
        #expect(MacReceiverSessionEnd.qualityChangeFailed("x").teardownReason == "capture_failed")
        // No reason: the receiver gets "" for a settings restart, and
        // nothing at all when the link is already dead.
        #expect(MacReceiverSessionEnd.settingsChanged.teardownReason == nil)
        #expect(MacReceiverSessionEnd.linkFailed("x").teardownReason == nil)
        #expect(MacReceiverSessionEnd.abortedTeardownReason == "capture_failed")
    }

    /// The text that reaches the log and the menu bar.
    @Test func messages() {
        #expect(MacReceiverSessionEnd.quit.message == "helper is quitting")
        #expect(MacReceiverSessionEnd.asleep.message == "Mac is going to sleep")
        #expect(MacReceiverSessionEnd.captureStopped("display removed").message
            == "ScreenCaptureKit stopped: display removed")
        #expect(MacReceiverSessionEnd.displayGone.message == "virtual display terminated by WindowServer")
        #expect(MacReceiverSessionEnd.stoppedByUser.message == "stopped from the menu bar")
        #expect(MacReceiverSessionEnd.settingsChanged.message == "settings changed; restarting session")
        #expect(MacReceiverSessionEnd.linkFailed("send failed: Broken pipe").message == "send failed: Broken pipe")
        #expect(MacReceiverSessionEnd.qualityChangeFailed("HEVC encoder unavailable").message
            == "could not change stream quality: HEVC encoder unavailable")
    }

    @Test func interruptionsMapOneToOne() {
        #expect(MacReceiverSessionEnd(.quit) == .quit)
        #expect(MacReceiverSessionEnd(.asleep) == .asleep)
        #expect(MacReceiverSessionEnd(.captureStopped("x")) == .captureStopped("x"))
        #expect(MacReceiverSessionEnd(.displayGone) == .displayGone)
    }
}

struct MacReceiverSessionEndDecisionTests {
    private let running = IDisplaySettings()

    private func changed(_ change: (inout IDisplaySettings) -> Void) -> IDisplaySettings {
        var settings = running
        change(&settings)
        return settings
    }

    private func decide(
        error: String? = nil,
        interruption: HelperInterruption? = nil,
        latest: IDisplaySettings? = nil
    ) -> MacReceiverSessionEnd? {
        MacReceiverSessionEnd.decide(
            connectionError: error,
            interruption: interruption,
            previous: running,
            latest: latest
        )
    }

    @Test func aQuietTickKeepsTheSessionRunning() {
        #expect(decide() == nil)
        #expect(decide(latest: running) == nil)
    }

    @Test func eachCauseOnItsOwn() {
        #expect(decide(error: "send failed: Broken pipe") == .linkFailed("send failed: Broken pipe"))
        #expect(decide(interruption: .asleep) == .asleep)
        #expect(decide(latest: changed { $0.streamingEnabled = false }) == .stoppedByUser)
        #expect(decide(latest: changed { $0.codec = .h264 }) == .settingsChanged)
        #expect(decide(latest: changed { $0.allowWiFi = true }) == .settingsChanged)
    }

    /// These apply to the running session, so they must not restart it.
    @Test func settingsThatApplyLiveDoNotEndTheSession() {
        #expect(decide(latest: changed { $0.keepAwake = false }) == nil)
        #expect(decide(latest: changed { $0.macReceiverKeyboardEnabled = true }) == nil)
    }

    /// A failed connection beats an interruption, which beats the settings.
    @Test func precedence() {
        let stopped = changed { $0.streamingEnabled = false }
        #expect(decide(error: "end of stream", interruption: .quit, latest: stopped) == .linkFailed("end of stream"))
        #expect(decide(interruption: .quit, latest: stopped) == .quit)
        #expect(decide(interruption: .displayGone, latest: changed { $0.codec = .hevc }) == .displayGone)
        // Stop wins over a restart when one settings read carries both.
        #expect(decide(latest: changed { $0.streamingEnabled = false; $0.codec = .h264 }) == .stoppedByUser)
    }
}
