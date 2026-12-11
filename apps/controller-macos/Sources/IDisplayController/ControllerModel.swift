import AppKit
import Combine
import CoreAudio
import CoreGraphics
import Foundation
import IDisplayShared

/// Shared state and actions for the menu bar item and the main window.
/// It edits settings.json, which the helper reads, and polls the
/// status.json the helper writes about once a second.
@MainActor
final class ControllerModel: ObservableObject {
    @Published private(set) var settings: IDisplaySettings
    @Published private(set) var status: IDisplaySessionStatus?
    @Published private(set) var helperIsRunning = false
    @Published private(set) var canCaptureScreen = false
    @Published private(set) var connectionRequested = false
    @Published private(set) var connectionError: String?
    /// Accessibility access, which the external keyboard needs to type on this Mac.
    @Published private(set) var canPostEvents = false
    @Published private(set) var exportingDiagnostics = false
    /// The receiver's display as macOS has it; nil without a session.
    @Published private(set) var display: DisplayState?
    /// The built-in receiver has another Mac's picture on screen.
    @Published var receivesPicture = false
    @Published private(set) var audio = AudioState()
    /// What the user last chose for the receiver panel, shown until the
    /// helper's status catches up (the receiver reports, then the helper
    /// writes, then this model reads: up to about 3 s).
    @Published private var heldBrightness: HeldValue<Double>?
    @Published private var heldNightShift: HeldValue<Bool>?

    let store: IDisplaySharedStore
    let logDirectory: URL
    let updater: SoftwareUpdater
    private let helperRunning: () -> Bool
    private let startHelper: () -> Void
    private let restartHelper: () -> Void
    let log: (String) -> Void
    private var refreshTimer: Timer?
    private var connectionStartedAt: Date?

    init(
        store: IDisplaySharedStore,
        logDirectory: URL,
        helperRunning: @escaping () -> Bool,
        startHelper: @escaping () -> Void,
        restartHelper: @escaping () -> Void,
        log: @escaping (String) -> Void
    ) {
        self.store = store
        self.logDirectory = logDirectory
        self.helperRunning = helperRunning
        self.startHelper = startHelper
        self.restartHelper = restartHelper
        self.log = log
        updater = SoftwareUpdater(installedVersion: Self.version, log: log)
        settings = store.loadSettings()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    func refresh() {
        let now = Date()
        let running = helperRunning()
        let attempt = ConnectionAttempt(requested: connectionRequested, startedAt: connectionStartedAt)
        let next = attempt.statusToShow(loaded: store.loadStatus(), helperIsRunning: running, now: now)
        let loaded = store.loadSettings()
        let capture = CGPreflightScreenCaptureAccess()
        let postEvents = Self.canPostKeyEvents()

        if helperIsRunning != running { helperIsRunning = running }
        if status != next { status = next }
        if settings != loaded { settings = loaded }
        // The helper turns streaming off when the user chooses Stop Sharing
        // in macOS's screen-sharing menu: that is a Stop, here as well.
        if connectionRequested, !loaded.streamingEnabled {
            connectionRequested = false
            connectionStartedAt = nil
            status = nil
        }
        if canCaptureScreen != capture { canCaptureScreen = capture }
        if canPostEvents != postEvents { canPostEvents = postEvents }
        let nextDisplay = IDisplayNativeDisplay.displayID.map(DisplayState.init)
        if display != nextDisplay { display = nextDisplay }
        let nextAudio = AudioState.current()
        if audio != nextAudio { audio = nextAudio }

        if next?.state == .streaming {
            connectionStartedAt = nil
        } else if let message = attempt.timeoutMessage(showing: next, now: now) {
            log("connection timed out: \(message)")
            stopConnection(error: message)
        }
    }

    /// The one reading of the fields above that the views switch on.
    var phase: ControllerPhase {
        ControllerPhase(
            canCaptureScreen: canCaptureScreen,
            connectionError: connectionError,
            connectionRequested: connectionRequested,
            helperIsRunning: helperIsRunning,
            status: status
        )
    }

    /// The phase as it would be with Screen Recording allowed. Only the
    /// sidebar pill's dot reads it: the dot has always kept the colour of
    /// the error or session underneath while its label says "Permission
    /// needed".
    var phaseIgnoringPermission: ControllerPhase {
        ControllerPhase(
            canCaptureScreen: true,
            connectionError: connectionError,
            connectionRequested: connectionRequested,
            helperIsRunning: helperIsRunning,
            status: status
        )
    }

    var isStreaming: Bool {
        status?.state == .streaming
    }

    /// True when macOS made the iDisplay virtual display the main one.
    var iDisplayIsMain: Bool {
        IDisplayDisplayIdentity.matches(CGMainDisplayID())
    }

    // MARK: Settings

    @discardableResult
    func update(_ change: (inout IDisplaySettings) -> Void) -> Bool {
        var next = store.loadSettings()
        change(&next)
        do {
            try store.saveSettings(next)
            settings = next
            DistributedNotificationCenter.default().postNotificationName(
                IDisplaySharedStore.settingsChangedNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return true
        } catch {
            log("could not save settings: \(error)")
            return false
        }
    }

    var streamingActionTitle: String {
        if !canCaptureScreen { return "Allow" }
        return connectionRequested ? "Stop" : "Start"
    }

    func performStreamingAction() {
        if connectionRequested {
            stopConnection()
            return
        }
        let wasAllowed = canCaptureScreen
        let isAllowed = CGPreflightScreenCaptureAccess()
        if wasAllowed != isAllowed {
            canCaptureScreen = isAllowed
            return
        }
        guard isAllowed else {
            if !CGRequestScreenCaptureAccess() {
                openScreenRecordingSettings()
            }
            refresh()
            return
        }
        let startedAt = Date()
        guard update({ $0.streamingEnabled = true }) else {
            connectionError = "Could not save streaming settings."
            return
        }
        connectionError = nil
        status = nil
        connectionStartedAt = startedAt
        connectionRequested = true
        startHelper()
    }

    private func stopConnection(error: String? = nil) {
        connectionStartedAt = nil
        guard update({ $0.streamingEnabled = false }) else {
            connectionError = "Could not stop streaming because the settings could not be saved."
            return
        }
        connectionRequested = false
        status = nil
        connectionError = error
    }

    /// Turning the external keyboard on asks for Accessibility access, which
    /// the helper needs to post its key events.
    func setKeyboardEnabled(_ enabled: Bool) {
        update { $0.macReceiverKeyboardEnabled = enabled }
        if enabled && !Self.canPostKeyEvents() {
            CGRequestPostEventAccess()
        }
    }

    /// CGPreflightPostEventAccess keeps the answer it gave when the process
    /// started, so a grant made in System Settings afterwards went unseen
    /// until iDisplay was reopened. AXIsProcessTrusted follows the
    /// Accessibility switch as it changes, and that switch is the one that
    /// lets iDisplay post key events.
    static func canPostKeyEvents() -> Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    /// The keyboard is on but macOS has not allowed it to type yet.
    var keyboardNeedsAccess: Bool {
        settings.macReceiverKeyboardEnabled && !canPostEvents
    }

    // MARK: macOS display and sound settings

    // These write the same state as System Settings > Displays and > Sound;
    // iDisplay stores none of it.

    func setMirrored(_ mirrored: Bool) {
        guard let id = display?.id else { return }
        if !IDisplayNativeDisplay.setMirrored(mirrored, id) {
            log("could not turn mirroring \(mirrored ? "on" : "off")")
        }
        refresh()
    }

    func place(_ side: IDisplayDisplaySide) {
        guard let id = display?.id else { return }
        if display?.mirrored == true { IDisplayNativeDisplay.setMirrored(false, id) }
        if !IDisplayNativeDisplay.place(side, id) {
            log("could not move the display \(side.rawValue)")
        }
        refresh()
    }

    func setResolution(_ resolution: IDisplayResolution) {
        guard let id = display?.id else { return }
        if !IDisplayNativeDisplay.setResolution(resolution, id) {
            log("could not set \(resolution.label)")
        }
        refresh()
    }

    func setDefaultAudio(_ device: AudioObjectID, _ direction: IDisplayAudioDevices.Direction) {
        if !IDisplayAudioDevices.setDefault(device, direction) {
            log("could not change the default audio device")
        }
        refresh()
    }

    // MARK: Receiver panel and sound

    /// The receiver panel's backlight, 0 to 1; nil when no session streams
    /// or the receiver cannot report it.
    var receiverBrightness: Double? {
        guard isStreaming, let reported = status?.receiverBrightness else { return nil }
        return heldBrightness?.value(at: Date()) ?? reported
    }

    /// Nil when no session streams or the receiver has no Night Shift.
    var receiverNightShift: Bool? {
        guard isStreaming, let reported = status?.receiverNightShift else { return nil }
        return heldNightShift?.value(at: Date()) ?? reported
    }

    func setReceiverBrightness(_ level: Double) {
        heldBrightness = HeldValue(level)
        IDisplayReceiverCommand.brightness(level).post()
    }

    func setReceiverNightShift(_ enabled: Bool) {
        heldNightShift = HeldValue(enabled)
        IDisplayReceiverCommand.nightShift(enabled).post()
        log("receiver Night Shift \(enabled ? "on" : "off")")
    }

    /// The default output's volume. With iDisplay Audio as the output the
    /// helper passes it on to the receiver's speakers.
    func setVolume(_ volume: Float) {
        if IDisplayAudioDevices.setOutputVolume(volume) {
            audio.volume = volume
            // setOutputVolume unmutes when it raises the volume.
            if volume > 0, audio.muted == true { audio.muted = false }
        }
    }

    func setMuted(_ muted: Bool) {
        if IDisplayAudioDevices.setOutputMuted(muted) {
            audio.muted = muted
        } else {
            log("could not \(muted ? "mute" : "unmute") the output")
        }
    }

    func openDisplaySettings() {
        openSettingsPane("com.apple.Displays-Settings.extension")
    }

    func openSoundSettings() {
        openSettingsPane("com.apple.Sound-Settings.extension")
    }

    private func openSettingsPane(_ id: String) {
        if let url = URL(string: "x-apple.systempreferences:\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Actions

    /// Restarts the helper: it ends the session (the receiver is told why),
    /// drops the virtual display and rediscovers every receiver from scratch.
    func repairConnection() {
        guard connectionRequested else {
            performStreamingAction()
            return
        }
        log("repair connection requested")
        restartHelper()
    }

    func openScreenRecordingSettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    func openLogs() {
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(logDirectory)
    }

    /// Moves the menu bar back to a real display when macOS made the iDisplay
    /// display the main one. The main display is the one at origin (0, 0), so
    /// every online display shifts by the chosen display's current origin.
    func useMacScreenAsMain() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            return
        }
        let online = Array(ids.prefix(Int(count)))
        let main = CGMainDisplayID()
        let candidates = online.filter {
            let mirrored = CGDisplayMirrorsDisplay($0)
            return !IDisplayDisplayIdentity.matches($0) && (mirrored == kCGNullDirectDisplay || mirrored == main)
        }
        guard let target = candidates.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? candidates.first else {
            log("no physical display to make main")
            return
        }
        let shift = CGDisplayBounds(target).origin
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return
        }
        let unmirroring = CGDisplayMirrorsDisplay(target) == main
        if unmirroring,
           CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay) != .success {
            CGCancelDisplayConfiguration(config)
            return
        }
        let active = online.filter { $0 != target && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let rightEdge = online.filter { !IDisplayDisplayIdentity.matches($0) }
            .map { CGDisplayBounds($0).maxX }.max() ?? CGDisplayBounds(target).maxX
        for id in active + [target] {
            var origin = CGDisplayBounds(id).origin
            if unmirroring, id == main { origin.x = rightEdge }
            guard CGConfigureDisplayOrigin(config, id, Int32(origin.x - shift.x), Int32(origin.y - shift.y)) == .success else {
                CGCancelDisplayConfiguration(config)
                return
            }
        }
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        guard result == .success, CGMainDisplayID() == target else {
            log("could not make display \(target) main (\(result.rawValue))")
            return
        }
        log("made display \(target) main")
    }

    /// Zips the logs, settings, live status and a short system summary to
    /// the Desktop so a user can attach one file to a bug report.
    func exportDiagnostics() {
        exportingDiagnostics = true
        defer { exportingDiagnostics = false }

        let fm = FileManager.default
        let stamp = ISO8601DateFormatter.string(
            from: Date(),
            timeZone: .current,
            formatOptions: [.withFullDate, .withTime]
        )
        let name = "iDisplay-diagnostics-\(stamp)"
        let staging = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let destination = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(name + ".zip")

        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }

            if fm.fileExists(atPath: logDirectory.path) {
                try fm.copyItem(at: logDirectory, to: staging.appendingPathComponent("Logs"))
            }
            for url in [store.settingsURL, store.statusURL] where fm.fileExists(atPath: url.path) {
                try fm.copyItem(at: url, to: staging.appendingPathComponent(url.lastPathComponent))
            }
            try systemSummary().write(
                to: staging.appendingPathComponent("system.txt"),
                atomically: true,
                encoding: .utf8
            )

            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", staging.path, destination.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                throw NSError(
                    domain: "iDisplay",
                    code: Int(ditto.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: "ditto exited with \(ditto.terminationStatus)"]
                )
            }
            log("diagnostics exported to \(destination.path)")
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            log("diagnostics export failed: \(error)")
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Could not export diagnostics"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func systemSummary() -> String {
        var model = [CChar](repeating: 0, count: 256)
        var size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let info = ProcessInfo.processInfo
        return """
        iDisplay \(Self.version ?? "development build")
        macOS \(info.operatingSystemVersionString)
        Model \(String(cString: model))
        Memory \(info.physicalMemory / 1_073_741_824) GB
        Helper running \(helperRunning())

        """
    }

    static var version: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }
}

/// The receiver's display, read from macOS.
struct DisplayState: Equatable {
    let id: CGDirectDisplayID
    let mirrored: Bool
    /// The main display's edge it touches; nil when mirrored or placed
    /// elsewhere by a drag in Displays settings.
    let side: IDisplayDisplaySide?
    let resolution: IDisplayResolution?
    let resolutions: [IDisplayResolution]

    init(_ id: CGDirectDisplayID) {
        self.id = id
        mirrored = IDisplayNativeDisplay.isMirrored(id)
        side = IDisplayNativeDisplay.side(of: id)
        resolution = IDisplayNativeDisplay.currentResolution(id)
        resolutions = IDisplayNativeDisplay.resolutions(id)
    }
}

/// The Mac's sound devices and defaults, as Sound settings shows them.
struct AudioState: Equatable {
    var outputs: [IDisplayAudioDevice] = []
    var inputs: [IDisplayAudioDevice] = []
    var output: AudioObjectID?
    var input: AudioObjectID?
    /// The default output's volume; nil when it has no volume control.
    var volume: Float?
    /// Nil when the default output cannot mute.
    var muted: Bool?

    static func current() -> AudioState {
        AudioState(
            outputs: IDisplayAudioDevices.devices(.output),
            inputs: IDisplayAudioDevices.devices(.input),
            output: IDisplayAudioDevices.defaultDevice(.output),
            input: IDisplayAudioDevices.defaultDevice(.input),
            volume: IDisplayAudioDevices.outputVolume,
            muted: IDisplayAudioDevices.outputMuted
        )
    }
}

/// A value the user just set, which wins over the reported one for a few
/// seconds so a slider or switch does not jump back while the report is
/// still on its way.
struct HeldValue<Value: Equatable>: Equatable {
    static var holdSeconds: TimeInterval { 3 }

    let value: Value
    let setAt: Date

    init(_ value: Value, at setAt: Date = Date()) {
        self.value = value
        self.setAt = setAt
    }

    /// Nil once the hold has run out.
    func value(at now: Date) -> Value? {
        now.timeIntervalSince(setAt) < Self.holdSeconds ? value : nil
    }
}
