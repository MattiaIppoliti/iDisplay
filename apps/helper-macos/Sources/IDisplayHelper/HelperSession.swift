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

@MainActor
enum HelperDisplayArrangement {
    /// Places `displayID` next to the main display, centered on the shared
    /// edge. `.system` keeps whatever macOS remembers.
    static func apply(_ position: IDisplayDisplayPosition, displayID: CGDirectDisplayID) {
        let mainID = CGMainDisplayID()
        guard position != .system, displayID != mainID else {
            return
        }
        let main = CGDisplayBounds(mainID)
        let own = CGDisplayBounds(displayID)
        let origin = origin(for: position, main: main, own: own)
        guard origin != own.origin else {
            return
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return
        }
        CGConfigureDisplayOrigin(config, displayID, Int32(origin.x), Int32(origin.y))
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        print(
            "iDisplay Helper: placed display id=\(displayID) \(position.rawValue) " +
            "of the main display at \(Int(origin.x)),\(Int(origin.y)) (\(result.rawValue))"
        )
    }

    static func mirrorMacScreen(onto virtualID: CGDirectDisplayID, width: Int, height: Int) throws -> CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            throw IDisplayCaptureError("could not enumerate displays for mirroring")
        }
        let physical = ids.prefix(Int(count)).filter { !IDisplayDisplayIdentity.matches($0) }
        let mainID = CGMainDisplayID()
        guard let source = physical.contains(mainID) ? mainID
                : physical.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? physical.first else {
            throw IDisplayCaptureError("no physical display to mirror")
        }
        let formerMirror = CGDisplayMirrorsDisplay(source)
        let formerMode = CGDisplayCopyDisplayMode(virtualID)
        func matches(_ mode: CGDisplayMode) -> Bool {
            mode.width == width && mode.height == height
                && mode.pixelWidth == width * 2 && mode.pixelHeight == height * 2
        }
        if formerMirror == virtualID, let formerMode, matches(formerMode) { return source }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            throw IDisplayCaptureError("could not begin mirror configuration")
        }
        let modes = CGDisplayCopyAllDisplayModes(virtualID, nil) as? [CGDisplayMode] ?? []
        guard let mode = modes.first(where: matches),
              CGConfigureDisplayWithDisplayMode(config, virtualID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            throw IDisplayCaptureError("receiver's Retina display mode is unavailable")
        }
        let mirror = CGConfigureDisplayMirrorOfDisplay(config, source, virtualID)
        guard mirror == .success else {
            CGCancelDisplayConfiguration(config)
            throw IDisplayCaptureError("macOS rejected mirroring (\(mirror.rawValue))")
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        guard result == .success else {
            throw IDisplayCaptureError("could not activate mirroring (\(result.rawValue))")
        }
        guard CGDisplayMirrorsDisplay(source) == virtualID,
              let activeMode = CGDisplayCopyDisplayMode(virtualID), matches(activeMode) else {
            var rollback: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&rollback) == .success, let rollback {
                if let formerMode {
                    CGConfigureDisplayWithDisplayMode(rollback, virtualID, formerMode, nil)
                }
                CGConfigureDisplayMirrorOfDisplay(rollback, source, formerMirror)
                CGCompleteDisplayConfiguration(rollback, .forSession)
            }
            throw IDisplayCaptureError("macOS did not activate the receiver's Retina mirror mode")
        }
        return source
    }

    static func stopMirroring(_ displayID: CGDirectDisplayID, of virtualID: CGDirectDisplayID) {
        guard CGDisplayMirrorsDisplay(displayID) == virtualID else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        guard CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay) == .success else {
            CGCancelDisplayConfiguration(config)
            return
        }
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    static func origin(
        for position: IDisplayDisplayPosition,
        main: CGRect,
        own: CGRect
    ) -> CGPoint {
        switch position {
        case .system:
            return own.origin
        case .right:
            return CGPoint(x: main.maxX, y: (main.midY - own.height / 2).rounded())
        case .left:
            return CGPoint(x: main.minX - own.width, y: (main.midY - own.height / 2).rounded())
        case .above:
            return CGPoint(x: (main.midX - own.width / 2).rounded(), y: main.minY - own.height)
        case .below:
            return CGPoint(x: (main.midX - own.width / 2).rounded(), y: main.maxY)
        }
    }

    static func selfTest() -> Bool {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let own = CGRect(x: 3000, y: 0, width: 2560, height: 1440)
        return origin(for: .right, main: main, own: own) == CGPoint(x: 1512, y: -229)
            && origin(for: .left, main: main, own: own) == CGPoint(x: -2560, y: -229)
            && origin(for: .above, main: main, own: own) == CGPoint(x: -524, y: -1440)
            && origin(for: .below, main: main, own: own) == CGPoint(x: -524, y: 982)
            && origin(for: .system, main: main, own: own) == own.origin
    }
}

@MainActor
final class HelperDisplaySession {
    private let displayID: CGDirectDisplayID
    private let mirroredDisplayID: CGDirectDisplayID?
    private let keepAwake = HelperKeepAwake()

    init(displayID: CGDirectDisplayID, width: Int, height: Int, settings: IDisplaySettings) throws {
        self.displayID = displayID
        if settings.displayMode == .mirror {
            mirroredDisplayID = try HelperDisplayArrangement.mirrorMacScreen(onto: displayID, width: width, height: height)
        } else {
            mirroredDisplayID = nil
            HelperDisplayArrangement.apply(settings.position, displayID: displayID)
        }
    }

    func apply(_ settings: IDisplaySettings, previous: IDisplaySettings? = nil) {
        if mirroredDisplayID == nil, let previous, settings.position != previous.position {
            HelperDisplayArrangement.apply(settings.position, displayID: displayID)
        }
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
        if let mirroredDisplayID {
            HelperDisplayArrangement.stopMirroring(mirroredDisplayID, of: displayID)
        }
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

/// Samples pointer changes separately from video capture.
@MainActor
final class HelperCursorRelay {
    struct State: Equatable {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
        var visible: Bool
        var type: Int
        var large: Bool
    }

    private let displayID: CGDirectDisplayID
    private let sendsAppearance: Bool
    private let send: (State) -> Void
    private var timer: Timer?
    private var last: State?
    private var typeCache: [String: Int] = [:]
    private var large = false
    private var largeCheckedAt = Date.distantPast

    // Receiver cursor types (display.c): 0 arrow, 1 I-beam, 2 pointing hand,
    // 3 horizontal resize, 4 vertical resize, 6 crosshair.
    private lazy var standardCursors: [(Data, Int)] = [
        (NSCursor.arrow, 0),
        (NSCursor.iBeam, 1),
        (NSCursor.pointingHand, 2),
        (NSCursor.resizeLeftRight, 3),
        (NSCursor.resizeUpDown, 4),
        (NSCursor.crosshair, 6),
    ].compactMap { cursor, type in
        cursor.image.tiffRepresentation.map { ($0, type) }
    }

    init(displayID: CGDirectDisplayID, sendsAppearance: Bool = true, send: @escaping (State) -> Void) {
        self.displayID = displayID
        self.sendsAppearance = sendsAppearance
        self.send = send
    }

    func start() {
        // 120 Hz: the receiver draws the pointer from these packets, so the
        // poll rate is pointer latency. Unchanged positions send nothing.
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        timer.tolerance = 0.001
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard let location = CGEvent(source: nil)?.location else {
            return
        }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width > 0, bounds.height > 0 else {
            return
        }
        let visible = bounds.contains(location)
        if !visible, last?.visible == false { return }
        if visible, sendsAppearance, Date().timeIntervalSince(largeCheckedAt) > 2 {
            largeCheckedAt = Date()
            let size = CFPreferencesCopyAppValue(
                "mouseDriverCursorSize" as CFString,
                "com.apple.universalaccess" as CFString
            ) as? Double
            large = (size ?? 1) >= 1.5
        }

        let state = State(
            x: Int((location.x - bounds.minX).rounded()),
            y: Int((location.y - bounds.minY).rounded()),
            width: Int(bounds.width.rounded()),
            height: Int(bounds.height.rounded()),
            visible: visible,
            type: visible && sendsAppearance ? currentType() : 0,
            large: visible && sendsAppearance && large
        )
        guard state != last else {
            return
        }
        last = state
        send(state)
    }

    private func currentType() -> Int {
        guard let cursor = NSCursor.currentSystem else {
            return 0
        }
        let key = "\(cursor.hotSpot.x),\(cursor.hotSpot.y),\(cursor.image.size.width),\(cursor.image.size.height)"
        if let cached = typeCache[key] {
            return cached
        }
        let data = cursor.image.tiffRepresentation
        let type = standardCursors.first { $0.0 == data }?.1 ?? 0
        typeCache[key] = type
        return type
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

    // 3. A virtual display shaped like the receiver. In mirror mode the
    //    Mac's own screen mirrors it, so the desktop takes the receiver's
    //    exact shape.
    let mirror = settings.displayMode == .mirror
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
    let displaySession = try HelperDisplaySession(displayID: captureDisplayID, width: logical.width, height: logical.height, settings: settings)
    defer { displaySession.finish() }

    // 4. HELLO tells the receiver what is coming; it shows it on its idle
    //    screen and in its status line.
    connection.send(MacReceiverWire.jsonPacket(.hello, [
        "senderName": Host.current().localizedName ?? "Mac",
        "uiLanguage": String((Locale.preferredLanguages.first ?? "en").prefix(2)),
        "capturePreset": "iDisplay",
        "captureSource": mirror ? "mirror" : "extended",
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

    connection.setSpeakerAudioEnabled(settings.macReceiverSpeakerAudioEnabled)
    connection.setKeyboardEnabled(profile.supportsKeyboard == true && settings.macReceiverKeyboardEnabled)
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

    let cursorRelay = HelperCursorRelay(displayID: captureDisplayID) { state in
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
            } else if latest.displayMode != settings.displayMode
                        || latest.codec != settings.codec
                        || latest.allowWiFi != settings.allowWiFi {
                endReason = "settings changed; restarting session"
            } else {
                connection.setSpeakerAudioEnabled(latest.macReceiverSpeakerAudioEnabled)
                connection.setKeyboardEnabled(profile.supportsKeyboard == true && latest.macReceiverKeyboardEnabled)
                displaySession.apply(latest, previous: settings)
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
