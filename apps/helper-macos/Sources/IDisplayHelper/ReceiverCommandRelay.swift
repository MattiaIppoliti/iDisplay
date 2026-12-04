import Foundation
import IDisplayShared

/// Hands the app's receiver commands (IDisplayReceiverCommand) to the session
/// that is streaming. Each session makes one and stops it when it ends, so a
/// command never reaches a receiver that is gone.
@MainActor
final class ReceiverCommandRelay {
    private var observer: NSObjectProtocol?

    init(_ handle: @escaping @MainActor (IDisplayReceiverCommand) -> Void) {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: IDisplayReceiverCommand.notification,
            object: nil,
            queue: .main
        ) { notification in
            guard let command = IDisplayReceiverCommand(userInfo: notification.userInfo) else { return }
            MainActor.assumeIsolated { handle(command) }
        }
    }

    func stop() {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        observer = nil
    }
}

/// Night Shift on the iMac appliance: a warm tint the video worker applies,
/// switched through the daemon's control port. The daemon keeps the state
/// across sessions, so a session starts by asking for it.
@MainActor
final class ApplianceNightShift {
    /// Nil while unknown, and for good when the daemon predates Night Shift.
    private(set) var enabled: Bool?
    private let control: IDisplayControlSender?
    private var queriesLeft = 3
    private var lastQuery = Date.distantPast
    private var generation = 0

    init(videoTarget: String) {
        control = try? IDisplayControlSender(videoTarget: videoTarget)
        refreshIfUnknown()
    }

    /// Asks again while the state is unknown, a few times at most: an old
    /// daemon drops the connection on every query.
    func refreshIfUnknown() {
        guard enabled == nil, queriesLeft > 0,
              Date().timeIntervalSince(lastQuery) >= 5,
              let control else { return }
        queriesLeft -= 1
        lastQuery = Date()
        let asked = generation
        control.queryNightShift { [weak self] state in
            Task { @MainActor in
                guard let self, self.generation == asked, let state else { return }
                self.enabled = state
            }
        }
    }

    func set(_ wanted: Bool) {
        guard let control else { return }
        generation += 1
        let asked = generation
        enabled = wanted
        control.setNightShift(wanted) { [weak self] state in
            Task { @MainActor in
                guard let self, self.generation == asked else { return }
                self.enabled = state
            }
        }
    }
}
