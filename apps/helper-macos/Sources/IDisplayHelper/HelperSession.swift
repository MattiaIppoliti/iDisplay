import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import IOKit.pwr_mgt
import IDisplayCapture
import IDisplayShared
import ScreenCaptureKit

/// Writes the live status the menu bar shows. Writes happen off the main
/// thread; a failed write only costs one stale update.
final class HelperStatusReporter: @unchecked Sendable {
    private let store: IDisplaySharedStore
    private let queue = DispatchQueue(label: "com.mattiaippoliti.idisplay.helper.status")
    private let lock = NSLock()
    private var last: IDisplaySessionStatus?

    init(store: IDisplaySharedStore) {
        self.store = store
    }

    func update(_ status: IDisplaySessionStatus) {
        lock.lock()
        // Idle states repeat on every wake-up of the main loop; only rewrite
        // them when they change or have gone stale.
        if let last,
           status.state != .streaming,
           last.state == status.state,
           last.message == status.message,
           status.updatedAt.timeIntervalSince(last.updatedAt) < 30 {
            lock.unlock()
            return
        }
        last = status
        lock.unlock()

        queue.async { [store] in
            try? store.saveStatus(status)
        }
    }
}

/// Keeps the Mac's displays (and so the virtual display) awake while a
/// session streams. Lid-closed operation is decided by macOS clamshell rules
/// (power plus an external display), not by this assertion; whether the
/// virtual display counts as external is untested.
final class HelperKeepAwake {
    private var assertionID: IOPMAssertionID = 0
    private var held = false

    func set(_ enabled: Bool) {
        if enabled == held { return }
        if enabled {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "iDisplay is streaming to an external display" as CFString,
                &assertionID
            )
            held = result == kIOReturnSuccess
        } else {
            IOPMAssertionRelease(assertionID)
            held = false
        }
    }

    deinit {
        set(false)
    }
}

/// Tracks system sleep so a session can send TEARDOWN before the Mac sleeps,
/// and so no new session starts while it is going down.
final class HelperSleepWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var sleeping = false
    private var observers: [NSObjectProtocol] = []

    init(onChange: @escaping @Sendable () -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setSleeping(true)
            onChange()
        })
        observers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.setSleeping(false)
            onChange()
        })
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
    }

    var isSleeping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sleeping
    }

    private func setSleeping(_ value: Bool) {
        lock.lock()
        sleeping = value
        lock.unlock()
    }
}

/// Per-session state the helper owns. Mirroring, arrangement and
/// resolution are macOS's: the user sets them in iDisplay or in System
/// Settings > Displays, and the helper leaves them as they are.
@MainActor
final class HelperDisplaySession {
    private let displayID: CGDirectDisplayID
    private let keepAwake = HelperKeepAwake()

    init(displayID: CGDirectDisplayID, settings: IDisplaySettings) {
        self.displayID = displayID
        keepAwake.set(settings.keepAwake)
    }

    func apply(_ settings: IDisplaySettings) {
        keepAwake.set(settings.keepAwake)
    }

    func interruption(streamError: String?, isSleeping: Bool) -> (IDisplayStreamStopReason, String)? {
        if HelperQuit.shared.isRequested { return (.quit, "helper is quitting") }
        if isSleeping { return (.asleep, "Mac is going to sleep") }
        if let streamError { return (.captureFailed, "ScreenCaptureKit stopped: \(streamError)") }
        if CGDisplayIsOnline(displayID) != 1 {
            return (.captureFailed, "virtual display terminated by WindowServer")
        }
        return nil
    }

    func finish() {
        keepAwake.set(false)
    }
}

/// SIGTERM from the controller (Quit, logout, Repair Connection) ends the
/// current session cleanly, so a Mac receiver can say "iDisplay was quit"
/// instead of waiting for its 10 s idle watchdog.
final class HelperQuit: @unchecked Sendable {
    static let shared = HelperQuit()

    private let lock = NSLock()
    private var requested = false
    private var source: DispatchSourceSignal?

    var isRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    func install(onRequest: @escaping @Sendable () -> Void) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { exit(0) }
            self.lock.lock()
            let first = !self.requested
            self.requested = true
            self.lock.unlock()
            guard first else { exit(0) }
            print("iDisplay Helper: SIGTERM received; ending the session")
            onRequest()
            // The session loop notices within 250 ms; never hang a logout.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                exit(0)
            }
        }
        source.resume()
        self.source = source
    }
}

/// Throughput sampler for the menu bar's live numbers.
struct HelperRateSampler {
    private var lastTime = Date()
    private var lastFrames: UInt64 = 0
    private var lastBytes: UInt64 = 0

    mutating func sample(frames: UInt64, bytes: UInt64) -> (fps: Double, megabits: Double) {
        let now = Date()
        let elapsed = max(0.001, now.timeIntervalSince(lastTime))
        let fps = Double(frames &- lastFrames) / elapsed
        let megabits = Double(bytes &- lastBytes) * 8 / elapsed / 1_000_000
        lastTime = now
        lastFrames = frames
        lastBytes = bytes
        return (fps, megabits)
    }
}

private final class MacReceiverVideoOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let encoder: MacReceiverEncoderSlot

    init(encoder: MacReceiverEncoderSlot) {
        self.encoder = encoder
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              iDisplayFrameStatus(sampleBuffer) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        encoder.encode(
            pixelBuffer,
            presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        )
    }
}

private func stableSerial(_ text: String) -> UInt32 {
    // FNV-1a: the same receiver gets the same serial on every connection, so
    // macOS restores its arrangement and resolution.
    var hash: UInt32 = 0x811C_9DC5
    for byte in text.utf8 {
        hash ^= UInt32(byte)
        hash = hash &* 0x0100_0193
    }
    return hash == 0 ? 1 : hash
}

@MainActor
func runMacReceiverSession(
    receiver: MacReceiverCandidate,
    settings initialSettings: IDisplaySettings,
    store: IDisplaySharedStore,
    displayController: HelperDisplayController,
    status: HelperStatusReporter,
    sleepWatch: HelperSleepWatch
) async throws {
    var settings = initialSettings
    status.update(IDisplaySessionStatus(
        state: .connecting,
        message: "Connecting to \(receiver.name)",
        receiverKind: .macReceiver,
        receiverName: receiver.name
    ))

    // 1. Connect over the fastest allowed link.
    var connection: MacReceiverConnection?
    var connectErrors: [String] = []
    let allowWiFi = settings.allowWiFi
    for endpoint in receiver.preferredEndpoints(allowWiFi: settings.allowWiFi) {
        do {
            connection = try await Task.detached {
                try MacReceiverConnection.connect(to: endpoint, allowWiFi: allowWiFi)
            }.value
            break
        } catch {
            connectErrors.append("\(endpoint.link.displayName) \(endpoint.host): \(error)")
        }
    }
    guard let connection else {
        throw IDisplayCaptureError(
            "could not reach \(receiver.name): " + connectErrors.joined(separator: "; ")
        )
    }
    var sentTeardown = false
    defer {
        connection.close(sendTeardown: !sentTeardown, reason: "capture_failed")
    }
    print(
        "iDisplay Helper: connected to Mac receiver \(receiver.name) at " +
        "\(connection.host) over \(connection.link.displayName)"
    )

    let profile = try await Task.detached {
        try connection.readDisplayProfile()
    }.value
    connection.start()
    let receiverName = profile.receiverName?.isEmpty == false ? profile.receiverName! : receiver.name

    // 2. Pick codec and frame size.
    let encoderSupportsHEVC = MacReceiverEncoder.canEncodeHEVC()
    let codec = MacReceiverStreamPlan.codec(
        preference: settings.codec,
        hardwareHEVC: profile.supportsHEVCDecode ?? receiver.supportsHEVCDecode,
        softwareHEVC: profile.supportsHEVCSoftwareDecode ?? receiver.supportsHEVCSoftwareDecode,
        encoderSupportsHEVC: encoderSupportsHEVC
    )
    let wanted = profile.capturePixels
    var ladder = MacReceiverQualityLadder(
        link: connection.link,
        now: Date().timeIntervalSinceReferenceDate
    )
    func plan(for level: MacReceiverQualityLadder.Level) -> (width: Int, height: Int, bitrate: Int) {
        let size = MacReceiverStreamPlan.encodeSize(
            width: Int(Double(wanted.width) * level.scale),
            height: Int(Double(wanted.height) * level.scale),
            codec: codec
        )
        let bitrate = MacReceiverStreamPlan.bitrate(
            width: size.width,
            height: size.height,
            codec: codec,
            link: connection.link
        ) * level.framesPerSecond / 60
        return (size.width, size.height, bitrate)
    }
    var size = plan(for: ladder.current)
    print(
        "iDisplay Helper: receiver panel \(profile.panelWidth)x\(profile.panelHeight), " +
        "streaming \(codec.displayName) \(size.width)x\(size.height)@\(ladder.current.framesPerSecond) " +
        "at \(size.bitrate / 1_000_000) Mb/s target"
    )

    // 3. A virtual display shaped like the receiver. Whether it extends or
    //    mirrors the Mac's screen, where it sits and its resolution are
    //    whatever macOS has for it (Displays settings or the iDisplay app).
    let logical = profile.logicalSize
    let display = try await displayController.displayForSession(
        configuration: IDisplayVirtualDisplayConfiguration(
            name: receiverName,
            logicalWidth: logical.width,
            logicalHeight: logical.height,
            pixelsPerInch: 218,
            vendorID: IDisplayDisplayIdentity.vendorID,
            productID: IDisplayDisplayIdentity.macReceiverProductID,
            serialNumber: stableSerial(receiver.receiverID ?? receiverName)
        )
    )
    let captureDisplayID = display.displayID
    let displaySession = HelperDisplaySession(displayID: captureDisplayID, settings: settings)
    defer { displaySession.finish() }

    // 4. HELLO tells the receiver what is coming; it shows it on its idle
    //    screen and in its status line.
    connection.send(MacReceiverWire.jsonPacket(.hello, [
        "senderName": Host.current().localizedName ?? "Mac",
        "uiLanguage": String((Locale.preferredLanguages.first ?? "en").prefix(2)),
        "capturePreset": "iDisplay",
        "supportsProbes": profile.supportsProbes == true,
        "supportsKeyframeRequest": true,
        "captureSource": IDisplayNativeDisplay.isMirrored(captureDisplayID) ? "mirror" : "extended",
        "codec": codec.rawValue,
        "captureWidth": size.width,
        "captureHeight": size.height,
    ]))

    func makeEncoder() throws -> MacReceiverEncoder {
        try MacReceiverEncoder(
            codec: codec,
            width: size.width,
            height: size.height,
            bitrate: size.bitrate
        ) { output in
            connection.sendVideo(output.packets)
        }
    }
    let encoderSlot = MacReceiverEncoderSlot(try makeEncoder())
    defer {
        encoderSlot.replace(with: nil)?.finish()
    }

    let keyboardSettings = DispatchQueue(label: "idisplay.keyboard.settings", qos: .userInitiated)
    let refreshKeyboard: @Sendable () -> Void = {
        connection.setKeyboardEnabled(profile.supportsKeyboard == true && store.loadSettings().macReceiverKeyboardEnabled)
    }
    keyboardSettings.async(execute: refreshKeyboard)
    let keyboardObserver = DistributedNotificationCenter.default().addObserver(
        forName: IDisplaySharedStore.settingsChangedNotification, object: nil, queue: nil
    ) { _ in keyboardSettings.async(execute: refreshKeyboard) }
    defer { DistributedNotificationCenter.default().removeObserver(keyboardObserver) }
    let audioRelay: IDisplayAudioRelay?
    if profile.supportsAudio == false {
        audioRelay = nil
    } else {
        do {
            audioRelay = try IDisplayAudioRelay(destination: connection)
        } catch {
            audioRelay = nil
            fputs("iDisplay Helper: speaker relay unavailable: \(error)\n", stderr)
        }
    }
    defer {
        audioRelay?.stop()
    }

    // Listen during the session, and request remote capture only when a client
    // reads the iDisplay input. Apps can select it independently of macOS.
    var microphone: IDisplayMicrophoneRelay?
    func updateMicrophone() {
        guard profile.supportsMicrophone == true else { return }
        if microphone == nil {
            do {
                microphone = try IDisplayMicrophoneRelay()
            } catch {
                fputs("iDisplay Helper: microphone relay unavailable: \(error)\n", stderr)
            }
        }
        let requested = microphone?.inputIsRequested(
            allowLegacyDriver: IDisplayAudioDevices.iDisplayIsDefaultInput
        ) == true
        connection.setMicrophone(requested ? microphone : nil)
    }
    updateMicrophone()
    defer {
        connection.setMicrophone(nil)
        microphone?.stop()
    }

    let camera: IDisplayCameraRelay?
    if profile.supportsCamera == true, connection.link == .thunderbolt {
        camera = IDisplayCameraRelay { [weak connection] requested in
            connection?.requestCamera(requested)
        }
    } else {
        camera = nil
    }
    connection.setCamera(camera)
    camera?.poll()
    defer {
        connection.setCamera(nil)
        camera?.stop()
    }

    // 5. Capture.
    let scDisplay = try await iDisplayFindScreenCaptureDisplay(displayID: captureDisplayID)
    let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
    let configuration = SCStreamConfiguration()
    configuration.width = size.width
    configuration.height = size.height
    configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    configuration.minimumFrameInterval = CMTime(
        value: 1,
        timescale: CMTimeScale(ladder.current.framesPerSecond)
    )
    configuration.queueDepth = 4
    // The receiver draws the pointer from CURSOR packets.
    configuration.showsCursor = false
    configuration.capturesAudio = false

    let output = MacReceiverVideoOutput(encoder: encoderSlot)
    let streamDelegate = HelperStreamDelegate()
    let stream = SCStream(filter: filter, configuration: configuration, delegate: streamDelegate)
    try stream.addStreamOutput(
        output,
        type: .screen,
        sampleHandlerQueue: DispatchQueue(
            label: "com.mattiaippoliti.idisplay.helper.mac-receiver.video",
            qos: .userInteractive
        )
    )
    try await stream.startCapture()
    defer {
        Task { try? await stream.stopCapture() }
    }

    displaySession.apply(settings)

    let cursorRelay = HelperCursorRelay(
        displayID: captureDisplayID,
        sendImage: profile.supportsCursorImage == true ? { connection.send(MacReceiverWire.packet(.cursorImage, $0)) } : nil
    ) { state in
        connection.sendCursor(MacReceiverWire.jsonPacket(.cursor, [
            "x": state.x,
            "y": state.y,
            "width": state.width,
            "height": state.height,
            "visible": state.visible,
            "type": state.type,
            "large": state.large,
        ]))
    }
    cursorRelay.start()
    defer {
        cursorRelay.stop()
    }

    // 6. Run until something ends the session. `teardownReason` picks the
    //    message the receiver shows afterwards.
    var sampler = HelperRateSampler()
    var lastReport = Date.distantPast
    var lastSettingsCheck = Date()
    var endReason: String?
    var teardownReason: String?
    var lastDropped: UInt64 = 0
    var lastFrames: UInt64 = 0
    while endReason == nil {
        try await Task.sleep(for: .milliseconds(250))

        if let error = connection.error {
            endReason = error
        } else if let (reason, message) = displaySession.interruption(
            streamError: streamDelegate.error, isSleeping: sleepWatch.isSleeping
        ) {
            endReason = message
            switch reason {
            case .quit: teardownReason = "quit"
            case .asleep: teardownReason = "asleep"
            case .captureFailed: teardownReason = "capture_failed"
            case .stopped, .restarting: break
            }
        }

        if endReason == nil, Date().timeIntervalSince(lastSettingsCheck) >= 1 {
            lastSettingsCheck = Date()
            let latest = store.loadSettings()
            if !latest.streamingEnabled {
                endReason = "stopped from the menu bar"
                teardownReason = "stopped"
            } else if latest.codec != settings.codec
                        || latest.allowWiFi != settings.allowWiFi {
                endReason = "settings changed; restarting session"
            } else {
                updateMicrophone()
                camera?.poll()
                keyboardSettings.async(execute: refreshKeyboard)
                displaySession.apply(latest)
                settings = latest
            }
        }

        if endReason == nil, Date().timeIntervalSince(lastReport) >= 1 {
            lastReport = Date()
            let counters = connection.counters()
            let rates = sampler.sample(frames: counters.frames, bytes: counters.bytes)

            // Automatic quality from the last second's drops.
            let dropped = counters.dropped &- lastDropped
            let offered = (counters.frames &- lastFrames) &+ dropped
            lastDropped = counters.dropped
            lastFrames = counters.frames
            if ladder.update(dropped: dropped, offered: offered, now: Date().timeIntervalSinceReferenceDate) {
                size = plan(for: ladder.current)
                print(
                    "iDisplay Helper: quality step \(ladder.index): " +
                    "\(size.width)x\(size.height)@\(ladder.current.framesPerSecond) " +
                    "at \(size.bitrate / 1_000_000) Mb/s (dropped \(dropped)/\(offered))"
                )
                do {
                    let next = try makeEncoder()
                    encoderSlot.replace(with: next)?.finish()
                    configuration.width = size.width
                    configuration.height = size.height
                    configuration.minimumFrameInterval = CMTime(
                        value: 1,
                        timescale: CMTimeScale(ladder.current.framesPerSecond)
                    )
                    try await stream.updateConfiguration(configuration)
                } catch {
                    endReason = "could not change stream quality: \(error)"
                    teardownReason = "capture_failed"
                }
            }

            status.update(IDisplaySessionStatus(
                state: .streaming,
                message: "Streaming to \(receiverName)",
                receiverKind: .macReceiver,
                receiverName: receiverName,
                link: connection.link,
                codec: codec.displayName,
                width: size.width,
                height: size.height,
                framesPerSecond: rates.fps,
                megabitsPerSecond: rates.megabits,
                roundTripMilliseconds: connection.roundTripMilliseconds()
            ))
        }
    }

    cursorRelay.stop()
    try? await stream.stopCapture()
    connection.close(sendTeardown: connection.error == nil, reason: teardownReason)
    sentTeardown = true
    let counters = connection.counters()
    print(
        "iDisplay Helper: Mac receiver session ended after \(counters.frames) frames " +
        "(\(counters.bytes / 1_000_000) MB): \(endReason ?? "unknown")"
    )
    throw IDisplayCaptureError(endReason ?? "session ended")
}
