import Foundation
import Testing
@testable import IDisplayController

struct ReceiverRoleTests {
    /// One Mac is never both ends: its helper would find the receiver next
    /// to it and stream to itself.
    @Test func aMacIsADisplayOnlyWhileItIsNotSending() {
        #expect(ReceiverRole.shouldRun(enabled: true, sending: false))
        #expect(!ReceiverRole.shouldRun(enabled: true, sending: true))
        #expect(!ReceiverRole.shouldRun(enabled: false, sending: false))
        #expect(!ReceiverRole.shouldRun(enabled: false, sending: true))
    }

    /// The receiver also exits with status 0 after the controller's SIGTERM,
    /// so who asked decides what a clean exit means.
    @Test func aCleanExitTheControllerDidNotAskForIsTheUserQuitting() {
        #expect(ReceiverExit(stoppedByController: false, status: 0, reason: .exit) == .userQuit)
        #expect(ReceiverExit(stoppedByController: true, status: 0, reason: .exit) == .stopped)
        #expect(ReceiverExit(stoppedByController: true, status: 15, reason: .uncaughtSignal) == .stopped)
    }

    @Test func anythingElseIsWorthAnotherTry() {
        // tb_net_listen failed: the port was still taken.
        #expect(ReceiverExit(stoppedByController: false, status: 1, reason: .exit) == .failed)
        #expect(ReceiverExit(stoppedByController: false, status: 11, reason: .uncaughtSignal) == .failed)
        // A signal number of 0 is not a clean exit.
        #expect(ReceiverExit(stoppedByController: false, status: 0, reason: .uncaughtSignal) == .failed)
    }

    /// The picker offers both ends, sender first, each with its own label.
    @Test func thePickerOffersBothEnds() {
        #expect(DeviceRole.allCases == [.sender, .display])
        #expect(Set(DeviceRole.allCases.map(\.title)).count == 2)
    }

    @Test func aControllerOutsideTheAppHasNoReceiver() {
        // The test runner is not iDisplay.app.
        #expect(!ReceiverRole.isAvailable)
        #expect(ReceiverRole.executableURL.lastPathComponent == "idisplay-receiver")
    }
}
