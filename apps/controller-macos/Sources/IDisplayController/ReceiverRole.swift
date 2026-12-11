import AppKit
import Combine
import Foundation
import IDisplayShared

// iDisplay.app carries both ends of a session. The Mac where someone presses
// Start sends its picture; a Mac with "Use this Mac as a display" turned on
// shows it. This file decides when this Mac plays the display and runs the
// receiver that does it (Contents/MacOS/idisplay-receiver).

enum ReceiverRole {
    /// A Mac that is sending its own picture is not a display at the same
    /// time: its helper would find the receiver next to it and stream to
    /// itself. Pressing Start pauses the display role, Stop brings it back.
    static func shouldRun(enabled: Bool, sending: Bool) -> Bool {
        enabled && !sending
    }

    static let restartDelay: TimeInterval = 2

    /// The receiver's menu posts this to open the controller's main window.
    static let showMainWindow = Notification.Name("com.mattiaippoliti.idisplay.showMainWindow")
    /// The receiver posts this, with "connected" in its userInfo, when a
    /// sender's picture comes on screen or goes away
    /// (tb_status_menu_report_connected).
    static let receiverState = Notification.Name("com.mattiaippoliti.idisplay.receiverState")
    /// Asks the receiver to post its state again.
    static let receiverStateRequest = Notification.Name("com.mattiaippoliti.idisplay.receiverStateRequest")
    /// Brings the receiver's picture back to the front.
    static let showReceiver = Notification.Name("com.mattiaippoliti.idisplay.showReceiver")

    static var executableURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent("idisplay-receiver")
    }

    /// False for a controller run outside the packaged app (`swift run`).
    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: executableURL.path)
    }
}

/// What the end of a receiver process means to the controller.
enum ReceiverExit: Equatable {
    /// The controller ended it: a session started here, the setting went
    /// off, or iDisplay is quitting.
    case stopped
    /// The receiver left on its own with status 0: the user chose "Stop
    /// Using This Mac as a Display" in its menu or pressed Escape on its
    /// window. The setting goes off with it.
    case userQuit
    /// A crash, or a port that was still taken. Worth another try.
    case failed

    init(stoppedByController: Bool, status: Int32, reason: Process.TerminationReason) {
        if stoppedByController {
            self = .stopped
        } else if reason == .exit, status == 0 {
            self = .userQuit
        } else {
            self = .failed
        }
    }
}

extension ControllerModel {
    var canBeDisplay: Bool { ReceiverRole.isAvailable }

    /// This Mac is waiting for, or showing, another Mac's picture.
    var actsAsDisplay: Bool {
        canBeDisplay && ReceiverRole.shouldRun(
            enabled: settings.receiverEnabled,
            sending: connectionRequested
        )
    }

    func setReceiverEnabled(_ enabled: Bool) {
        update { $0.receiverEnabled = enabled }
    }

    /// The other Mac is streaming to this one: its picture can be brought
    /// back after another app came in front of it.
    var showsSenderPicture: Bool { actsAsDisplay && receivesPicture }

    func showReceiverPicture() {
        DistributedNotificationCenter.default().postNotificationName(
            ReceiverRole.showReceiver, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    /// The part this Mac plays, as the Display page's role picker shows it.
    /// It is the same setting as "Use this Mac as a display".
    var role: DeviceRole {
        canBeDisplay && settings.receiverEnabled ? .display : .sender
    }

    /// Choosing the display role also ends a session this Mac was sending,
    /// so the receiver starts at once instead of after the next Stop.
    func setRole(_ role: DeviceRole) {
        if role == .display, connectionRequested {
            performStreamingAction()
        }
        setReceiverEnabled(role == .display)
    }
}

/// Which end of a session this Mac is: the one sending its screen, or the
/// one showing another Mac's screen.
enum DeviceRole: CaseIterable, Equatable {
    case sender
    case display

    var title: String {
        switch self {
        case .sender: return "Send this screen"
        case .display: return "Be the display"
        }
    }

    var symbol: String {
        switch self {
        case .sender: return "laptopcomputer.and.arrow.down"
        case .display: return "display"
        }
    }
}

/// Runs the receiver while this Mac should be a display.
///
/// The receiver brings its own menu bar item (show, hide, share keyboard,
/// share camera), so the controller's item steps aside while it runs: one
/// iDisplay icon in the menu bar at any time.
@MainActor
final class ReceiverRoleController {
    private let model: ControllerModel
    private let logURL: URL
    private let log: (String) -> Void
    private let runningChanged: (Bool) -> Void

    private var wanted = false
    private var process: Process?
    private var stoppedByController = false
    private var logHandle: FileHandle?
    private var restart: DispatchWorkItem?
    private var subscription: AnyCancellable?
    private var observer: NSObjectProtocol?
    private var stateObserver: NSObjectProtocol?
    private var reportedMissing = false

    init(
        model: ControllerModel,
        logDirectory: URL,
        log: @escaping (String) -> Void,
        runningChanged: @escaping (Bool) -> Void,
        showMainWindow: @escaping () -> Void
    ) {
        self.model = model
        logURL = logDirectory.appendingPathComponent("receiver.log")
        self.log = log
        self.runningChanged = runningChanged

        observer = DistributedNotificationCenter.default().addObserver(
            forName: ReceiverRole.showMainWindow,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { showMainWindow() }
        }
        stateObserver = DistributedNotificationCenter.default().addObserver(
            forName: ReceiverRole.receiverState,
            object: nil,
            queue: .main
        ) { [weak model] note in
            let connected = (note.userInfo?["connected"] as? NSNumber)?.boolValue ?? false
            MainActor.assumeIsolated { model?.receivesPicture = connected }
        }
        // A receiver left running by an earlier controller says where it is.
        DistributedNotificationCenter.default().postNotificationName(
            ReceiverRole.receiverStateRequest, object: nil, userInfo: nil, deliverImmediately: true
        )
        subscription = model.$settings.map(\.receiverEnabled)
            .combineLatest(model.$connectionRequested)
            .map { ReceiverRole.shouldRun(enabled: $0, sending: $1) }
            .removeDuplicates()
            .sink { [weak self] wanted in
                self?.setWanted(wanted)
            }
    }

    /// iDisplay is quitting: the receiver goes with it.
    func shutDown() {
        subscription = nil
        for token in [observer, stateObserver].compactMap({ $0 }) {
            DistributedNotificationCenter.default().removeObserver(token)
        }
        observer = nil
        stateObserver = nil
        setWanted(false)
    }

    private func setWanted(_ wanted: Bool) {
        self.wanted = wanted
        restart?.cancel()
        restart = nil
        if wanted {
            // A receiver that is still on its way out starts its successor
            // from the termination handler, once the port is free.
            if process == nil { start() }
        } else if let process, process.isRunning {
            stoppedByController = true
            log("stopping receiver pid=\(process.processIdentifier)")
            process.terminate()
        }
    }

    private func start() {
        guard wanted, process == nil else { return }
        let executable = ReceiverRole.executableURL
        guard ReceiverRole.isAvailable else {
            if !reportedMissing {
                reportedMissing = true
                log("this build has no receiver at \(executable.path)")
            }
            return
        }
        endReceiversLeftBehind(executable)

        do {
            let fm = FileManager.default
            try fm.createDirectory(
                at: logURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !fm.fileExists(atPath: logURL.path) {
                fm.createFile(atPath: logURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: logURL)
            try handle.seekToEnd()

            let child = Process()
            child.executableURL = executable
            child.currentDirectoryURL = fm.homeDirectoryForCurrentUser
            var environment = ProcessInfo.processInfo.environment
            environment["IDISPLAY_EMBEDDED"] = "1"
            child.environment = environment
            child.standardOutput = handle
            child.standardError = handle
            child.terminationHandler = { [weak self, weak child] finished in
                let status = finished.terminationStatus
                let reason = finished.terminationReason
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let child, self.process === child else { return }
                        self.ended(status: status, reason: reason)
                    }
                }
            }
            try child.run()
            process = child
            logHandle = handle
            stoppedByController = false
            log("receiver started pid=\(child.processIdentifier)")
            runningChanged(true)
        } catch {
            logHandle?.closeFile()
            logHandle = nil
            process = nil
            log("receiver launch failed: \(error)")
            scheduleRestart()
        }
    }

    private func ended(status: Int32, reason: Process.TerminationReason) {
        let exit = ReceiverExit(
            stoppedByController: stoppedByController,
            status: status,
            reason: reason
        )
        process = nil
        stoppedByController = false
        logHandle?.closeFile()
        logHandle = nil
        log("receiver exited status=\(status) reason=\(reason.rawValue)")
        model.receivesPicture = false
        runningChanged(false)

        switch exit {
        case .stopped:
            if wanted { start() }
        case .userQuit:
            model.setReceiverEnabled(false)
        case .failed:
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        guard wanted else { return }
        restart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.restart = nil
            self?.start()
        }
        restart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ReceiverRole.restartDelay, execute: work)
    }

    /// A controller that crashed leaves its receiver running and holding the
    /// port. Ask it to quit; until it has, the new one fails to listen and
    /// is started again `restartDelay` later.
    private func endReceiversLeftBehind(_ executable: URL) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        where app.executableURL?.standardizedFileURL == executable.standardizedFileURL {
            log("ending a receiver left behind pid=\(app.processIdentifier)")
            app.terminate()
        }
    }
}
