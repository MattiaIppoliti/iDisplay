import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import Network
import ScreenCaptureKit
import IDisplayCapture
import IDisplayShared

private let reconnectFallbackDelay: TimeInterval = 0.5
private let eventFallbackDelay: TimeInterval = 5


private final class TimestampedStdio: @unchecked Sendable {
    private let readFD: Int32
    private let outputHandle: FileHandle
    private let queue = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.helper.timestamped-stdio"
    )
    private var pending = Data()
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withInternetDateTime,
            .withFractionalSeconds,
        ]
        formatter.timeZone = .current
        return formatter
    }()

    private init(readFD: Int32, outputFD: Int32) {
        self.readFD = readFD
        outputHandle = FileHandle(
            fileDescriptor: outputFD,
            closeOnDealloc: true
        )
    }

    static func install() -> TimestampedStdio? {
        let savedStdout = Darwin.dup(STDOUT_FILENO)
        let savedStderr = Darwin.dup(STDERR_FILENO)
        guard savedStdout >= 0, savedStderr >= 0 else {
            if savedStdout >= 0 {
                Darwin.close(savedStdout)
            }
            if savedStderr >= 0 {
                Darwin.close(savedStderr)
            }
            return nil
        }

        var descriptors: [Int32] = [-1, -1]
        let pipeResult: Int32 = descriptors.withUnsafeMutableBufferPointer {
            guard let baseAddress = $0.baseAddress else {
                return Int32(-1)
            }
            return Darwin.pipe(baseAddress)
        }
        guard pipeResult == 0 else {
            Darwin.close(savedStdout)
            Darwin.close(savedStderr)
            return nil
        }

        guard Darwin.dup2(descriptors[1], STDOUT_FILENO) >= 0,
              Darwin.dup2(descriptors[1], STDERR_FILENO) >= 0 else {
            _ = Darwin.dup2(savedStdout, STDOUT_FILENO)
            _ = Darwin.dup2(savedStderr, STDERR_FILENO)
            Darwin.close(descriptors[0])
            Darwin.close(descriptors[1])
            Darwin.close(savedStdout)
            Darwin.close(savedStderr)
            return nil
        }

        Darwin.close(descriptors[1])
        Darwin.close(savedStdout)

        setvbuf(stdout, nil, _IOLBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        let logger = TimestampedStdio(
            readFD: descriptors[0],
            outputFD: savedStderr
        )
        logger.start()
        return logger
    }

    private func start() {
        queue.async { [self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)

            while true {
                let count = buffer.withUnsafeMutableBytes { bytes -> Int in
                    guard let base = bytes.baseAddress else {
                        return 0
                    }
                    return Darwin.read(readFD, base, bytes.count)
                }

                if count > 0 {
                    consume(Data(buffer[..<count]))
                    continue
                }
                if count == 0 {
                    break
                }
                if errno == EINTR {
                    continue
                }
                break
            }

            flushPending()
            Darwin.close(readFD)
            try? outputHandle.close()
        }
    }

    private func consume(_ data: Data) {
        pending.append(data)

        while let newline = pending.firstIndex(of: 0x0a) {
            let line = Data(pending[..<newline])
            writeLine(line)
            pending.removeSubrange(...newline)
        }
    }

    private func flushPending() {
        guard !pending.isEmpty else {
            return
        }
        writeLine(pending)
        pending.removeAll(keepingCapacity: false)
    }

    private func writeLine(_ line: Data) {
        let prefix = formatter.string(from: Date()) + " "
        try? outputHandle.write(contentsOf: Data(prefix.utf8))
        try? outputHandle.write(contentsOf: line)
        try? outputHandle.write(contentsOf: Data([0x0a]))
    }
}


private final class LifecycleChangeMonitor: @unchecked Sendable {
    private let networkMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.helper.network"
    )
    private let condition = NSCondition()
    private var generation: UInt64 = 0
    private var screenSleepObserver: NSObjectProtocol?
    private var screenWakeObserver: NSObjectProtocol?
    private var screenParametersObserver: NSObjectProtocol?

    init() {
        networkMonitor.pathUpdateHandler = { [weak self] _ in
            self?.signal()
        }
        networkMonitor.start(queue: networkQueue)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        screenSleepObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.signal()
        }
        screenWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.signal()
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.signal()
        }
    }

    deinit {
        networkMonitor.cancel()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        if let screenSleepObserver {
            workspaceCenter.removeObserver(screenSleepObserver)
        }
        if let screenWakeObserver {
            workspaceCenter.removeObserver(screenWakeObserver)
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    func signal() {
        condition.lock()
        generation &+= 1
        condition.broadcast()
        condition.unlock()
    }

    func snapshot() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return generation
    }

    func waitForChange(
        after observedGeneration: UInt64,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)

        condition.lock()
        defer { condition.unlock() }
        while generation == observedGeneration {
            if !condition.wait(until: deadline) {
                return false
            }
        }
        return true
    }
}


private struct Options {
    var selfTest = false
    var showHelp = false

    static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()

        for argument in arguments {
            switch argument {
            case "--self-test":
                options.selfTest = true
            case "-h", "--help":
                options.showHelp = true
            default:
                throw IDisplayCaptureError(
                    "unknown argument: \(argument)"
                )
            }
        }

        return options
    }
}

private final class HelperVideoOutput:
    NSObject,
    SCStreamOutput,
    @unchecked Sendable
{
    private let transport: IDisplayAsyncFrameTransport

    init(transport: IDisplayAsyncFrameTransport) {
        self.transport = transport
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard outputType == .screen,
              iDisplayFrameStatus(sampleBuffer) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else {
            return
        }

        let streamPTS =
            CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let hostPTS: CMTime
        if let synchronizationClock = stream.synchronizationClock {
            hostPTS = CMSyncConvertTime(
                streamPTS,
                from: synchronizationClock,
                to: CMClockGetHostTimeClock()
            )
        } else {
            // ScreenCaptureKit normally supplies its synchronization clock.
            // Keep the legacy timestamp as a degraded fallback so video still
            // works if the clock is temporarily unavailable during teardown.
            hostPTS = streamPTS
        }

        let seconds = CMTimeGetSeconds(hostPTS)
        let ptsNanos = seconds.isFinite && seconds >= 0
            ? UInt64((seconds * 1_000_000_000).rounded())
            : 0

        let damageRects = iDisplayFrameDirtyRects(sampleBuffer)
        transport.submit(
            pixelBuffer: pixelBuffer,
            ptsNanos: ptsNanos,
            damageRects: damageRects,
            capturedNanos: iDisplayFrameDisplayNanoseconds(sampleBuffer)
        )
    }

}

final class HelperStreamDelegate:
    NSObject,
    SCStreamDelegate,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var stoppedError: String?
    private var userStopped = false

    var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return stoppedError
    }

    /// The user ended the capture with Stop Sharing in macOS's
    /// screen-sharing menu, rather than ScreenCaptureKit failing.
    var stoppedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return userStopped
    }

    func stream(
        _ stream: SCStream,
        didStopWithError error: Error
    ) {
        let nsError = error as NSError
        lock.lock()
        stoppedError = String(describing: error)
        userStopped = nsError.domain == SCStreamErrorDomain
            && nsError.code == SCStreamError.Code.userStopped.rawValue
        lock.unlock()
    }
}

/// Stop Sharing in macOS means the same as Stop in iDisplay: the session
/// ends and does not reconnect. Without this the main loop saw streaming
/// still on and started a new capture, which brought the sharing back.
func turnStreamingOff(_ store: IDisplaySharedStore) {
    var settings = store.loadSettings()
    guard settings.streamingEnabled else { return }
    settings.streamingEnabled = false
    try? store.saveSettings(settings)
    DistributedNotificationCenter.default().postNotificationName(
        IDisplaySharedStore.settingsChangedNotification, object: nil, userInfo: nil, deliverImmediately: true
    )
}

func helperDisplayConfiguration() -> IDisplayVirtualDisplayConfiguration {
    IDisplayVirtualDisplayConfiguration(
        name: "iMac 5K",
        pixelsPerInch: 245,
        vendorID: IDisplayDisplayIdentity.vendorID,
        productID: IDisplayDisplayIdentity.applianceProductID,
        serialNumber: 1
    )
}


@MainActor
final class HelperDisplayController {
    private var display: IDisplayVirtualDisplay?
    private var configuration: IDisplayVirtualDisplayConfiguration?
    var startsExtended = true

    var retainedDisplayIsSleepingOrInactive: Bool {
        guard let display else {
            return false
        }

        return CGDisplayIsOnline(display.displayID) == 1
            && (
                CGDisplayIsActive(display.displayID) != 1
                || CGDisplayIsAsleep(display.displayID) == 1
            )
    }

    func releaseRetainedDisplay(reason: String) {
        guard let display else {
            return
        }

        print(
            "iDisplay Helper: releasing virtual display " +
            "id=\(display.displayID): \(reason)"
        )
        self.display = nil
        configuration = nil
    }

    func displayForSession(
        configuration wanted: IDisplayVirtualDisplayConfiguration = helperDisplayConfiguration()
    ) async throws -> IDisplayVirtualDisplay {
        // A different receiver needs a display with its own size and
        // identity; reusing the last one would show the wrong shape.
        if display != nil,
           let configuration,
           !Self.sameIdentity(configuration, wanted) {
            releaseRetainedDisplay(reason: "receiver changed to \(wanted.name)")
        }

        if let display {
            if CGDisplayIsOnline(display.displayID) == 1 {
                if CGDisplayIsActive(display.displayID) == 1,
                   CGDisplayIsAsleep(display.displayID) != 1 {
                    print(
                        "iDisplay Helper: reusing virtual display " +
                        "id=\(display.displayID)"
                    )
                    return display
                }

                throw IDisplayCaptureError(
                    "retained virtual display id=\(display.displayID) " +
                    "is asleep/inactive"
                )
            }

            print(
                "iDisplay Helper: retained virtual display " +
                "id=\(display.displayID) went offline; waiting for return"
            )
            do {
                try await display.waitUntilReady(
                    requireConfiguredLogicalSize: false
                )
                print(
                    "iDisplay Helper: retained virtual display " +
                    "id=\(display.displayID) returned; reusing it"
                )
                return display
            } catch {
                print(
                    "iDisplay Helper: retained virtual display " +
                    "id=\(display.displayID) did not return; recreating"
                )
                self.display = nil
                configuration = nil
            }
        }

        let display = try IDisplayVirtualDisplay(
            configuration: wanted
        )
        print("iDisplay Helper: virtual display id=\(display.displayID)")
        try await display.waitUntilReady(
            requireConfiguredLogicalSize: false
        )
        if startsExtended, IDisplayNativeDisplay.isMirrored(display.displayID),
           !IDisplayNativeDisplay.setMirrored(false, display.displayID) {
            throw IDisplayCaptureError("Could not switch the receiver to an extended display")
        }
        startsExtended = false
        await IDisplayDisplayColorProfile.initializeDisplayP3IfNeeded(
            displayID: display.displayID
        )
        let bounds = CGDisplayBounds(display.displayID)
        print(
            "iDisplay Helper: virtual display ready at " +
            "\(Int(bounds.width.rounded()))x" +
            "\(Int(bounds.height.rounded())) logical"
        )
        self.display = display
        configuration = wanted
        return display
    }

    private static func sameIdentity(
        _ lhs: IDisplayVirtualDisplayConfiguration,
        _ rhs: IDisplayVirtualDisplayConfiguration
    ) -> Bool {
        lhs.name == rhs.name
            && lhs.logicalWidth == rhs.logicalWidth
            && lhs.logicalHeight == rhs.logicalHeight
            && lhs.vendorID == rhs.vendorID
            && lhs.productID == rhs.productID
            && lhs.serialNumber == rhs.serialNumber
    }
}

@MainActor
private func runSession(
    target: String,
    settings initialSettings: IDisplaySettings,
    store: IDisplaySharedStore,
    displayController: HelperDisplayController,
    status: HelperStatusReporter,
    sleepWatch: HelperSleepWatch
) async throws {
    var settings = initialSettings
    status.update(IDisplaySessionStatus(
        state: .connecting,
        message: "Connecting to the iMac",
        receiverKind: .linuxAppliance,
        receiverName: "iMac 5K",
        link: .thunderbolt
    ))
    print("iDisplay Helper: connecting to \(target)")
    // The colour depth is fixed for a connection; a change ends the session
    // and the main loop reconnects with the new one.
    let requestedColour = initialSettings.applianceColour
    let preferredFormat: ApplianceFrameFormat = requestedColour == .tenBit ? .rgb10 : .yuv422
    let transport = try await Task.detached {
        try IDisplayAsyncFrameTransport(target: target, preferredFormat: preferredFormat)
    }.value
    let frameFormat = transport.format
    let bitsPerChannel = frameFormat == .rgb10 ? 10 : 8
    print("iDisplay Helper: transport connected, sending \(frameFormat == .rgb10 ? "10-bit RGB" : "8-bit 4:2:2")")

    var stopReason = IDisplayStreamStopReason.captureFailed
    var transportFinished = false
    defer {
        if !transportFinished { _ = transport.finish(reason: stopReason) }
    }
    let display = try await displayController.displayForSession()
    let captureDisplayID = display.displayID
    let displaySession = HelperDisplaySession(displayID: captureDisplayID, settings: settings)
    defer { displaySession.finish() }


    let audioRelay: IDisplayAudioRelay?
    do {
        audioRelay = try IDisplayAudioRelay(videoTarget: target)
    } catch {
        audioRelay = nil
        fputs(
            "iDisplay Helper: iDisplay Audio unavailable: \(error)\n",
            stderr
        )
    }
    defer {
        audioRelay?.stop()
    }

    let brightnessHotkeys: IDisplayBrightnessHotkeys?
    do {
        brightnessHotkeys = try IDisplayBrightnessHotkeys(
            displayID: captureDisplayID,
            videoTarget: target
        )
    } catch {
        brightnessHotkeys = nil
        fputs(
            "iDisplay Helper: brightness hotkeys unavailable: \(error)\n",
            stderr
        )
    }
    defer {
        brightnessHotkeys?.stop()
    }

    // The app's brightness slider and Night Shift switch.
    let nightShift = ApplianceNightShift(videoTarget: target)
    let commandRelay = ReceiverCommandRelay { command in
        switch command {
        case .brightness(let level):
            brightnessHotkeys?.setBrightness(level)
        case .nightShift(let enabled):
            nightShift.set(enabled)
        }
    }
    defer { commandRelay.stop() }

    let scDisplay = try await iDisplayFindScreenCaptureDisplay(
        displayID: captureDisplayID
    )
    print(
        "iDisplay Helper: ScreenCaptureKit display " +
        "id=\(scDisplay.displayID) \(scDisplay.width)x\(scDisplay.height)"
    )

    let filter = SCContentFilter(
        display: scDisplay,
        excludingWindows: []
    )

    let configuration = SCStreamConfiguration()
    configuration.width = 5120
    configuration.height = 2880
    configuration.pixelFormat = frameFormat.capturePixelFormat
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    configuration.queueDepth = 3
    configuration.showsCursor = !transport.supportsCursor
    configuration.capturesAudio = false

    let output = HelperVideoOutput(transport: transport)
    let callbackQueue = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.helper.video",
        qos: .userInteractive
    )
    let streamDelegate = HelperStreamDelegate()
    let stream = SCStream(
        filter: filter,
        configuration: configuration,
        delegate: streamDelegate
    )
    try stream.addStreamOutput(
        output,
        type: .screen,
        sampleHandlerQueue: callbackQueue
    )

    try await stream.startCapture()
    print("iDisplay Helper: streaming \(frameFormat == .rgb10 ? "10-bit RGB/l10r" : "packed 4:2:2/yuvf")")

    let cursorRelay = HelperCursorRelay(displayID: captureDisplayID, sendsAppearance: false) { state in
        let x = UInt32(max(0, state.x) * 5120 / state.width)
        let y = UInt32(max(0, state.y) * 2880 / state.height)
        transport.submitCursor(x: x, y: y, visible: state.visible)
    }
    if transport.supportsCursor { cursorRelay.start() }
    defer { cursorRelay.stop() }

    displaySession.apply(settings)

    var sampler = HelperRateSampler()
    var lastReport = Date.distantPast
    var lastSettingsCheck = Date()
    var sessionEndReason: String?
    while transport.error == nil {
        if let interruption = displaySession.interruption(streamDelegate, isSleeping: sleepWatch.isSleeping) {
            if interruption == .stoppedFromSystem { turnStreamingOff(store) }
            stopReason = interruption.stopReason
            sessionEndReason = interruption.message
            break
        }
        if Date().timeIntervalSince(lastSettingsCheck) >= 1 {
            lastSettingsCheck = Date()
            let latest = store.loadSettings()
            if !latest.streamingEnabled {
                stopReason = .stopped
                sessionEndReason = "stopped from the menu bar"
                break
            }
            if latest.applianceColour != requestedColour {
                stopReason = .restarting
                sessionEndReason = "colour depth changed; reconnecting"
                break
            }
            displaySession.apply(latest)
            settings = latest
        }
        if Date().timeIntervalSince(lastReport) >= 1 {
            lastReport = Date()
            let snapshot = transport.snapshot()
            let rates = sampler.sample(
                frames: UInt64(snapshot.sentFrames),
                bytes: 0
            )
            nightShift.refreshIfUnknown()
            status.update(IDisplaySessionStatus(
                state: .streaming,
                message: "Streaming to the iMac",
                receiverKind: .linuxAppliance,
                receiverName: "iMac 5K",
                link: .thunderbolt,
                codec: frameFormat == .rgb10 ? "RGB" : "4:2:2",
                width: 5120,
                height: 2880,
                framesPerSecond: rates.fps,
                displayLatencyMilliseconds: transport.latency?.screenToScreen.median,
                bitsPerChannel: bitsPerChannel,
                receiverBrightness: brightnessHotkeys?.brightness,
                receiverNightShift: nightShift.enabled
            ))
        }
        try await Task.sleep(for: .milliseconds(250))
    }

    let sessionError =
        transport.error
        ?? sessionEndReason
        ?? "transport stopped"
    do {
        try await stream.stopCapture()
    } catch {
        fputs(
            "iDisplay Helper: capture stop after session end: \(error)\n",
            stderr
        )
    }

    cursorRelay.stop()
    let snapshot = transport.finish(reason: stopReason)
    transportFinished = true
    print(
        "iDisplay Helper: session ended; submitted=\(snapshot.submittedFrames) " +
        "sent=\(snapshot.sentFrames) replaced=\(snapshot.replacedFrames) " +
        "skipped=\(snapshot.skippedFrames)"
    )
    if snapshot.refinedFrames > 0 {
        let refinedFramePixels =
            Double(snapshot.refinedFrames) * 5120.0 * 2880.0
        let candidatePercent =
            Double(snapshot.refinementCandidatePixels) * 100.0
            / refinedFramePixels
        let tileCoveragePercent =
            Double(snapshot.refinementTileCoveragePixels) * 100.0
            / refinedFramePixels
        let refinedPairs =
            Double(snapshot.refinedFrames)
                * 5120.0 * 2880.0 / (frameFormat == .rgb10 ? 1.0 : 2.0)
        let pairChangedPercent =
            Double(snapshot.refinementChangedPairs) * 100.0
            / refinedPairs
        let refinedWireBytes =
            Double(snapshot.refinedFrames)
                * 5120.0 * 2880.0 * (frameFormat == .rgb10 ? 4.0 : 2.0)
        let changedWirePercent =
            Double(snapshot.refinementChangedWireBytes) * 100.0
            / refinedWireBytes
        print(
            String(
                format:
                    "iDisplay Helper: content damage refinement: " +
                    "frames=%d content-skipped=%d " +
                    "candidate=%.1f%% tile-coverage=%.1f%% " +
                    "pair-changed=%.3f%% wire-changed=%.3f%%",
                snapshot.refinedFrames,
                snapshot.contentSkippedFrames,
                candidatePercent,
                tileCoveragePercent,
                pairChangedPercent,
                changedWirePercent
            )
        )
    }

    throw IDisplayCaptureError(sessionError)
}

private func usage() {
    print(
        """
        idisplay-helper

          default              discover _idisplay-5k._tcp (iMac 5K appliance) and
                               _idisplay-rx._tcp (iDisplay Receiver) over Bonjour
          --self-test          validate helper invariants without capture
        """
    )
}

@MainActor
private func selfTest(_ options: Options) -> Bool {
    let displayConfiguration = helperDisplayConfiguration()
    guard reconnectFallbackDelay == 0.5,
          eventFallbackDelay == 5,
          displayConfiguration.vendorID == IDisplayDisplayIdentity.vendorID,
          displayConfiguration.productID == IDisplayDisplayIdentity.applianceProductID,
          displayConfiguration.logicalWidth == 2560,
          displayConfiguration.logicalHeight == 1440,
          IDisplayBrightnessHotkeys.selfTest(),
          IDisplayDisplayColorProfile.selfTest(),
          IDisplayAudioRelay.selfTest(),
          MacReceiverDiscovery.selfTest(),
          MacReceiverStreamPlan.selfTest(),
          MacReceiverWire.keyboardSelfTest(),
          ReceiverPacketWriter.selfTest(),
          HelperCursorRelay.transitionSelfTest(),
          MacReceiverQualityLadder.selfTest(),
          options.selfTest
    else {
        return false
    }

    do {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        guard "fe80::1234".withCString({
            inet_pton(AF_INET6, $0, &address.sin6_addr)
        }) == 1 else {
            return false
        }
        let scopedTarget = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(
                to: sockaddr.self,
                capacity: 1
            ) { socketAddress in
                IDisplaySinkDiscovery.scopedIPv6Target(
                    address: socketAddress,
                    interfaceIndex: 1,
                    port: 59202
                )
            }
        }
        guard let scopedTarget,
              scopedTarget.hasPrefix("[fe80::1234%"),
              scopedTarget.hasSuffix("]:59202") else {
            return false
        }

        guard IDisplaySinkDiscovery.isMonitorLinkInterfaceName("bridge0"),
              !IDisplaySinkDiscovery.isMonitorLinkInterfaceName("en0"),
              !IDisplaySinkDiscovery.isMonitorLinkInterfaceName("bridge100")
        else {
            return false
        }
    } catch {
        return false
    }

    print("iDisplay Helper self-test passed")
    return true
}

@main
struct IDisplayHelper {
    @MainActor
    static func main() {
        let options: Options

        do {
            options = try Options.parse(
                Array(CommandLine.arguments.dropFirst())
            )
        } catch {
            fputs("iDisplay Helper: \(error)\n", stderr)
            usage()
            exit(64)
        }

        if options.showHelp {
            usage()
            return
        }

        if options.selfTest {
            exit(selfTest(options) ? 0 : 1)
        }

        let timestampedStdio = TimestampedStdio.install()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        // DisplayPane relies on NSApplication.run(), not merely
        // finishLaunching().  The real AppKit event loop is required for
        // NSScreen to learn about a CGVirtualDisplay created after launch and
        // for nonactivating NSPanel hover/mouse tracking to work.
        let runtime = Task { @MainActor in
            await run()
        }

        app.run()
        withExtendedLifetime(timestampedStdio) {}
        runtime.cancel()
    }

    @MainActor
    private static func run() async {
        guard CGPreflightScreenCaptureAccess()
                || CGRequestScreenCaptureAccess() else {
            fputs(
                """
                iDisplay Helper requires Screen & System Audio Recording access.
                Enable it in System Settings > Privacy & Security, then relaunch
                the Helper.

                """,
                stderr
            )
            exit(2)
        }

        let lifecycleChanges = LifecycleChangeMonitor()
        let displayController = HelperDisplayController()
        let store = IDisplaySharedStore.currentUser()
        let status = HelperStatusReporter(store: store)
        let sleepWatch = HelperSleepWatch {
            lifecycleChanges.signal()
        }
        HelperQuit.shared.install {
            lifecycleChanges.signal()
        }
        let settingsObserver = DistributedNotificationCenter.default().addObserver(
            forName: IDisplaySharedStore.settingsChangedNotification,
            object: nil,
            queue: nil
        ) { _ in
            lifecycleChanges.signal()
        }
        defer {
            DistributedNotificationCenter.default().removeObserver(settingsObserver)
        }
        let discovery: IDisplaySinkDiscovery
        do {
            discovery = try IDisplaySinkDiscovery(
                onChange: {
                    lifecycleChanges.signal()
                }
            )
            print(
                "iDisplay Helper: browsing Bonjour " +
                "\(IDisplaySinkDiscovery.serviceType)"
            )
        } catch {
            fputs(
                "iDisplay Helper: discovery startup failed: \(error)\n",
                stderr
            )
            exit(3)
        }
        let macDiscovery = MacReceiverDiscovery {
            lifecycleChanges.signal()
        }
        print("iDisplay Helper: browsing Bonjour \(macReceiverServiceType)")

        func waitForChange(after generation: UInt64, timeout: TimeInterval) async -> Bool {
            await Task.detached {
                lifecycleChanges.waitForChange(after: generation, timeout: timeout)
            }.value
        }

        while true {
            if HelperQuit.shared.isRequested {
                try? store.saveStatus(IDisplaySessionStatus(state: .stopped, message: "Stopped"))
                exit(0)
            }
            let observedLifecycle = lifecycleChanges.snapshot()
            let settings = store.loadSettings()

            if !settings.streamingEnabled {
                displayController.startsExtended = true
                displayController.releaseRetainedDisplay(
                    reason: "streaming stopped from the menu bar"
                )
                status.update(IDisplaySessionStatus(
                    state: .stopped,
                    message: "Stopped"
                ))
                _ = await waitForChange(after: observedLifecycle, timeout: eventFallbackDelay)
                continue
            }

            if sleepWatch.isSleeping {
                status.update(IDisplaySessionStatus(
                    state: .waiting,
                    message: "Waiting for the Mac to wake"
                ))
                _ = await waitForChange(after: observedLifecycle, timeout: eventFallbackDelay)
                continue
            }

            // The 5K Linux appliance wins when both kinds of receiver are
            // present: it is the uncompressed path.
            let snapshot = discovery.snapshot()
            if let target = snapshot.target {
                print("iDisplay Helper: discovered sink \(target)")

                if displayController.retainedDisplayIsSleepingOrInactive {
                    print(
                        "iDisplay Helper: retained virtual display is asleep; " +
                        "waiting for lifecycle change"
                    )
                    status.update(IDisplaySessionStatus(
                        state: .waiting,
                        message: "Display asleep",
                        receiverKind: .linuxAppliance,
                        receiverName: "iMac 5K"
                    ))
                    _ = await waitForChange(after: observedLifecycle, timeout: eventFallbackDelay)
                    continue
                }

                let sessionGeneration = lifecycleChanges.snapshot()
                do {
                    try await runSession(
                        target: target,
                        settings: settings,
                        store: store,
                        displayController: displayController,
                        status: status,
                        sleepWatch: sleepWatch
                    )
                } catch {
                    fputs(
                        "iDisplay Helper: session failed: \(error)\n",
                        stderr
                    )
                    status.update(IDisplaySessionStatus(
                        state: .waiting,
                        message: String(describing: error),
                        receiverKind: .linuxAppliance,
                        receiverName: "iMac 5K"
                    ))

                    if displayController.retainedDisplayIsSleepingOrInactive {
                        print(
                            "iDisplay Helper: retained virtual display is asleep; " +
                            "waiting for lifecycle change"
                        )
                        continue
                    }

                    print(
                        "iDisplay Helper: waiting for lifecycle change " +
                        "(\(Int(reconnectFallbackDelay * 1000))ms fallback)"
                    )
                    _ = await waitForChange(after: sessionGeneration, timeout: reconnectFallbackDelay)
                }
                continue
            }

            if let receiver = macDiscovery.bestReceiver(allowWiFi: settings.allowWiFi) {
                print("iDisplay Helper: discovered Mac receiver \(receiver.name)")
                let sessionGeneration = lifecycleChanges.snapshot()
                do {
                    try await runMacReceiverSession(
                        receiver: receiver,
                        settings: settings,
                        store: store,
                        displayController: displayController,
                        status: status,
                        sleepWatch: sleepWatch
                    )
                } catch {
                    fputs(
                        "iDisplay Helper: Mac receiver session ended: \(error)\n",
                        stderr
                    )
                    status.update(IDisplaySessionStatus(
                        state: .waiting,
                        message: String(describing: error),
                        receiverKind: .macReceiver,
                        receiverName: receiver.name
                    ))
                    // Connection failures retry on the slower fallback so a
                    // receiver that refuses us is not hammered.
                    _ = await waitForChange(after: sessionGeneration, timeout: 2)
                }
                continue
            }

            displayController.releaseRetainedDisplay(
                reason: "no receiver available"
            )
            status.update(IDisplaySessionStatus(
                state: .searching,
                message: settings.allowWiFi
                    ? "Looking for a receiver"
                    : "Looking for a receiver on a cable"
            ))
            if let error = snapshot.error {
                fputs(
                    "iDisplay Helper: discovery: \(error)\n",
                    stderr
                )
            }
            let changed = await waitForChange(after: observedLifecycle, timeout: eventFallbackDelay)
            if !changed, discovery.snapshot().target == nil {
                discovery.retryResolution()
            }
        }
    }
}
