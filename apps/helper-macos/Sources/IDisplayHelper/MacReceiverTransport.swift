import AppKit
import CoreMedia
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import IDisplayCapture
import IDisplayWire
import IDisplayShared
import VideoToolbox
import SystemConfiguration

// The session with an iDisplay Receiver. MacReceiverMessages.swift owns the
// message layouts; this file owns the order they go out in.
//
// The receiver sends DISPLAY_PROFILE as soon as the TCP connection is
// accepted. The sender answers with HELLO, then streams PARAM_SETS before
// every keyframe, FRAME packets in AVCC form, AUDIO_FRAME PCM and a
// HEARTBEAT at least every 10 s (the receiver's idle watchdog).

enum MacReceiverCodec: String, Sendable {
    case h264
    case hevc

    var marker: UInt8 {
        switch self {
        case .h264: return 1
        case .hevc: return 2
        }
    }

    var videoCodecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }

    var displayName: String {
        switch self {
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        }
    }

    /// The H.264 hardware encoders on Macs top out at 4096 pixels wide.
    var maximumWidth: Int {
        switch self {
        case .h264: return 4096
        case .hevc: return 8192
        }
    }
}

/// What one session with a Mac receiver streams and which features it uses.
/// Built once, after the receiver's DISPLAY_PROFILE arrives, from what the
/// receiver said about itself, what it advertised over Bonjour, the link the
/// socket ended up on and the user's codec choice. The session and the
/// connection read their decisions from here.
///
/// Live permissions stay out of it: whether macOS lets the helper post key
/// events is checked where the keyboard is switched on.
struct MacReceiverStreamPlan: Equatable {
    struct Features: Equatable {
        /// Speaker audio. On unless the receiver says it cannot play it.
        var audio: Bool
        var microphone: Bool
        /// Needs a physically connected receiver, like the keyboard.
        var camera: Bool
        /// The receiver draws the Mac's own cursor bitmap.
        var cursorImage: Bool
        /// The receiver has a keyboard to share and the link allows it. The
        /// user's setting and the macOS permission are checked separately.
        var keyboard: Bool
        var sequencedAudio: Bool
        /// Latency probes, and with them stamped keyboard packets.
        var probes: Bool
        var videoSlices: Bool
    }

    struct Encoding: Equatable {
        var width: Int
        var height: Int
        /// Bits per second at `framesPerSecond`.
        var bitrate: Int
        var framesPerSecond: Int
    }

    let codec: MacReceiverCodec
    let features: Features
    let link: IDisplayLinkKind
    /// Pixel size the receiver wants at full quality.
    private let captureWidth: Int
    private let captureHeight: Int

    init(
        profile: MacReceiverDisplayProfile,
        advertised: MacReceiverCandidate,
        link: IDisplayLinkKind,
        preference: IDisplayCodecPreference,
        encoderSupportsHEVC: Bool
    ) {
        // An older receiver leaves the HEVC fields out of its profile; its
        // Bonjour TXT record then decides.
        codec = Self.codec(
            preference: preference,
            hardwareHEVC: profile.supportsHEVCDecode ?? advertised.supportsHEVCDecode,
            softwareHEVC: profile.supportsHEVCSoftwareDecode ?? advertised.supportsHEVCSoftwareDecode,
            encoderSupportsHEVC: encoderSupportsHEVC
        )
        // The input protocol, the camera and the microphone are for a
        // physically connected receiver.
        let wired = link == .thunderbolt
        features = Features(
            audio: profile.supportsAudio != false,
            microphone: profile.supportsMicrophone == true && wired,
            camera: profile.supportsCamera == true && wired,
            cursorImage: profile.supportsCursorImage == true,
            keyboard: profile.supportsKeyboard == true && wired,
            sequencedAudio: profile.supportsSequencedAudio == true,
            probes: profile.supportsProbes == true,
            videoSlices: profile.supportsVideoSlices == true
        )
        self.link = link
        (captureWidth, captureHeight) = profile.capturePixels
    }

    /// Frame size and bitrate for one step of the quality ladder.
    func encoding(at level: MacReceiverQualityLadder.Level) -> Encoding {
        let size = Self.encodeSize(
            width: Int(Double(captureWidth) * level.scale),
            height: Int(Double(captureHeight) * level.scale),
            codec: codec
        )
        let bitrate = Self.bitrate(
            width: size.width,
            height: size.height,
            codec: codec,
            link: link
        ) * level.framesPerSecond / 60
        return Encoding(
            width: size.width,
            height: size.height,
            bitrate: bitrate,
            framesPerSecond: level.framesPerSecond
        )
    }

    static func codec(
        preference: IDisplayCodecPreference,
        hardwareHEVC: Bool,
        softwareHEVC: Bool,
        encoderSupportsHEVC: Bool
    ) -> MacReceiverCodec {
        guard encoderSupportsHEVC else {
            return .h264
        }
        switch preference {
        case .h264:
            return .h264
        case .hevc:
            return hardwareHEVC || softwareHEVC ? .hevc : .h264
        case .automatic:
            // Software HEVC decode of a Retina-sized stream cannot keep 60 fps
            // on the older Macs that lack the hardware decoder.
            return hardwareHEVC ? .hevc : .h264
        }
    }

    /// Fits the receiver's pixel size under the codec limit, keeping the
    /// aspect ratio and even dimensions (4:2:0 chroma needs them).
    static func encodeSize(
        width: Int,
        height: Int,
        codec: MacReceiverCodec
    ) -> (width: Int, height: Int) {
        var outWidth = max(2, width)
        var outHeight = max(2, height)
        if outWidth > codec.maximumWidth {
            outHeight = outHeight * codec.maximumWidth / outWidth
            outWidth = codec.maximumWidth
        }
        return (outWidth & ~1, outHeight & ~1)
    }

    /// Bits per second for 60 fps. Wi-Fi gets a lower ceiling so the link
    /// does not queue whole frames.
    static func bitrate(
        width: Int,
        height: Int,
        codec: MacReceiverCodec,
        link: IDisplayLinkKind
    ) -> Int {
        let bitsPerPixel = codec == .hevc ? 0.07 : 0.1
        let raw = Double(width * height) * 60 * bitsPerPixel
        let ceiling: Double
        switch link {
        case .wifi, .network, .unknown:
            ceiling = 40_000_000
        case .thunderbolt, .usb, .ethernet:
            ceiling = 150_000_000
        }
        return Int(min(ceiling, max(8_000_000, raw)))
    }

    static func selfTest() -> Bool {
        let fiveK = encodeSize(width: 5120, height: 2880, codec: .h264)
        let fiveKHEVC = encodeSize(width: 5120, height: 2880, codec: .hevc)
        let odd = encodeSize(width: 2879, height: 1799, codec: .hevc)
        let profile = MacReceiverDisplayProfile(
            receiverName: "iMac",
            panelWidth: 5120,
            panelHeight: 2880,
            modeWidth: 2560,
            modeHeight: 1440,
            hiDPI: true
        )
        let nonRetina = MacReceiverDisplayProfile(
            panelWidth: 2560,
            panelHeight: 1440,
            modeWidth: 2560,
            modeHeight: 1440,
            hiDPI: false
        )
        let packet = MacReceiverOutbound.parameterSets(
            codec: .hevc,
            sets: [Data([1, 2]), Data([3])]
        ).packet
        return fiveK == (4096, 2304)
            && fiveKHEVC == (5120, 2880)
            && odd == (2878, 1798)
            && profile.logicalSize == (2560, 1440)
            && profile.capturePixels == (5120, 2880)
            && nonRetina.logicalSize == (2560, 1440)
            && codec(preference: .automatic, hardwareHEVC: true, softwareHEVC: false, encoderSupportsHEVC: true) == .hevc
            && codec(preference: .automatic, hardwareHEVC: false, softwareHEVC: true, encoderSupportsHEVC: true) == .h264
            && codec(preference: .hevc, hardwareHEVC: false, softwareHEVC: true, encoderSupportsHEVC: true) == .hevc
            && codec(preference: .hevc, hardwareHEVC: true, softwareHEVC: true, encoderSupportsHEVC: false) == .h264
            && bitrate(width: 5120, height: 2880, codec: .hevc, link: .wifi) == 40_000_000
            && Array(packet) == [0, 0, 0, 14, 0x20, 2, 2, 0, 0, 0, 2, 1, 2, 0, 0, 0, 1, 3]
    }
}

/// Automatic quality: steps resolution and frame rate down while the link
/// drops frames, and back up after a calm stretch. Wireless links start one
/// step down, because Wi-Fi rarely carries a full Retina stream.
struct MacReceiverQualityLadder {
    struct Level: Equatable {
        let scale: Double
        let framesPerSecond: Int
    }

    static let levels = [
        Level(scale: 1, framesPerSecond: 60),
        Level(scale: 0.75, framesPerSecond: 60),
        Level(scale: 0.5, framesPerSecond: 60),
        Level(scale: 0.5, framesPerSecond: 30),
    ]
    /// Share of frames dropped in one sample that counts as congestion.
    static let congestedDropRatio = 0.05
    static let stepDownInterval: TimeInterval = 3
    static let stepUpCalm: TimeInterval = 15

    private(set) var index: Int
    private var lastChange: TimeInterval
    private var calmSince: TimeInterval

    init(link: IDisplayLinkKind, now: TimeInterval) {
        switch link {
        case .wifi, .network, .unknown:
            index = 1
        case .thunderbolt, .usb, .ethernet:
            index = 0
        }
        lastChange = now
        calmSince = now
    }

    var current: Level {
        Self.levels[index]
    }

    /// Returns true when the level changed.
    mutating func update(dropped: UInt64, offered: UInt64, now: TimeInterval) -> Bool {
        let ratio = offered == 0 ? 0 : Double(dropped) / Double(offered)
        if ratio > Self.congestedDropRatio {
            calmSince = now
            guard index < Self.levels.count - 1,
                  now - lastChange >= Self.stepDownInterval else {
                return false
            }
            index += 1
            lastChange = now
            return true
        }
        if dropped > 0 {
            calmSince = now
            return false
        }
        guard index > 0,
              now - calmSince >= Self.stepUpCalm,
              now - lastChange >= Self.stepUpCalm else {
            return false
        }
        index -= 1
        lastChange = now
        calmSince = now
        return true
    }

    static func selfTest() -> Bool {
        var wired = MacReceiverQualityLadder(link: .thunderbolt, now: 0)
        let wifi = MacReceiverQualityLadder(link: .wifi, now: 0)
        guard wired.index == 0, wifi.index == 1 else { return false }
        // Congestion right after start waits for the step-down interval.
        guard !wired.update(dropped: 10, offered: 60, now: 1) else { return false }
        guard wired.update(dropped: 10, offered: 60, now: 4), wired.index == 1 else { return false }
        guard wired.update(dropped: 30, offered: 60, now: 7), wired.index == 2 else { return false }
        // A single drop resets the calm timer without stepping down.
        guard !wired.update(dropped: 1, offered: 60, now: 10), wired.index == 2 else { return false }
        guard !wired.update(dropped: 0, offered: 60, now: 20), wired.index == 2 else { return false }
        guard wired.update(dropped: 0, offered: 60, now: 25), wired.index == 1 else { return false }
        guard !wired.update(dropped: 0, offered: 0, now: 30), wired.index == 1 else { return false }
        guard wired.update(dropped: 0, offered: 0, now: 40), wired.index == 0 else { return false }
        return !wired.update(dropped: 0, offered: 60, now: 100) && wired.index == 0
    }
}

/// The encoder the capture callback feeds. The session swaps it when the
/// quality ladder changes the frame size; frames still in flight at the old
/// size are dropped instead of being fed to the new encoder.
final class MacReceiverEncoderSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var encoder: MacReceiverEncoder?

    init(_ encoder: MacReceiverEncoder) {
        self.encoder = encoder
    }

    var current: MacReceiverEncoder? {
        lock.lock()
        defer { lock.unlock() }
        return encoder
    }

    @discardableResult
    func replace(with next: MacReceiverEncoder?) -> MacReceiverEncoder? {
        lock.lock()
        defer { lock.unlock() }
        let previous = encoder
        encoder = next
        return previous
    }

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime, capturedNanos: UInt64? = nil) {
        guard let encoder = current,
              CVPixelBufferGetWidth(pixelBuffer) == encoder.width,
              CVPixelBufferGetHeight(pixelBuffer) == encoder.height else {
            return
        }
        encoder.encode(pixelBuffer, presentationTime: presentationTime, capturedNanos: capturedNanos)
    }
}

/// A serial writer owns the TCP stream. A reader handles microphone samples,
/// keyboard events, acknowledgments and receiver requests.
final class MacReceiverConnection: IDisplayAudioDestination, @unchecked Sendable {
    let link: IDisplayLinkKind
    let host: String

    private let fd: Int32
    private let sendQueue = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.helper.mac-receiver.send",
        qos: .userInteractive
    )
    private let lock = NSLock()
    private var failure: String?
    private var closed = false
    private var queuedVideoPackets = 0
    private var receiverNeedsKeyframe = false
    /// What the receiver last reported about its panel, or what this side
    /// last asked for, whichever came later.
    private var panelBrightness: Double?
    private var panelNightShift: Bool?
    private var realtime = ReceiverRealtimePackets()
    private var realtimeScheduled = false
    // Negotiated features, set once by start(features:). Until then the
    // connection only reads, and reads nothing stamped.
    private var sequencedAudio = false
    private var supportsSlices = false
    private var supportsProbes = false
    private var probes = [UInt8: ids_latency]()
    /// How old a probed video frame already was when it was queued, in
    /// milliseconds by probe stamp: capture and encoding, which the probe
    /// itself does not see.
    private var videoCaptureAges = [UInt32: Double]()
    private var displayLatency = IDisplayLatencyWindow()
    private var bytesSent: UInt64 = 0
    private var videoFramesSent: UInt64 = 0
    private var videoFramesDropped: UInt64 = 0
    private var lastVolume: Float? = IDisplayAudioDevices.iDisplayOutputVolume
    private var muted = false
    private let keyboard = RemoteKeyboard()
    private var microphone: IDisplayMicrophoneRelay?
    private var camera: IDisplayCameraRelay?
    private var heartbeat: DispatchSourceTimer?

    /// Video packets allowed in the send queue before new frames are dropped.
    static let maximumQueuedVideoPackets = 3

    private init(fd: Int32, host: String, link: IDisplayLinkKind) {
        self.fd = fd
        self.host = host
        self.link = link
    }

    deinit {
        heartbeat?.cancel()
        Darwin.close(fd)
    }

    private struct WiredInterface {
        let name: String
        let link: IDisplayLinkKind
    }

    static func connect(
        to endpoint: MacReceiverEndpoint,
        allowWiFi: Bool,
        timeout: TimeInterval = 3
    ) throws -> MacReceiverConnection {
        var wired: [WiredInterface] = []
        if endpoint.link == .thunderbolt,
           let name = localInterface(prefix: "bridge", linkLocal: true) {
            wired.append(WiredInterface(name: name, link: .thunderbolt))
        }
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        for interface in interfaces {
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let type = SCNetworkInterfaceGetInterfaceType(interface),
                  type as String == kSCNetworkInterfaceTypeEthernet as String,
                  localInterface(prefix: name, linkLocal: false, matchExactly: true) != nil else { continue }
            wired.append(WiredInterface(name: name, link: .ethernet))
        }

        if allowWiFi, wired.isEmpty || endpoint.link == .wifi {
            return try connect(to: endpoint, boundTo: nil, timeout: timeout)
        }
        var lastError: Error = IDisplayCaptureError("no verified wired interface for receiver")
        for interface in wired {
            do {
                return try connect(to: endpoint, boundTo: interface, timeout: timeout)
            } catch {
                lastError = error
            }
        }
        if allowWiFi { return try connect(to: endpoint, boundTo: nil, timeout: timeout) }
        throw lastError
    }

    private static func connect(
        to endpoint: MacReceiverEndpoint,
        boundTo interface: WiredInterface?,
        timeout: TimeInterval
    ) throws -> MacReceiverConnection {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = macReceiverPort.bigEndian
        guard endpoint.host.withCString({ inet_pton(AF_INET, $0, &address.sin_addr) }) == 1 else {
            throw IDisplayCaptureError("invalid receiver address \(endpoint.host)")
        }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw IDisplayCaptureError("socket failed: \(String(cString: strerror(errno)))")
        }
        var keepFD = false
        defer {
            if !keepFD {
                Darwin.close(fd)
            }
        }

        try LinkSocket.configure(fd, profile: .macReceiver)

        if let interface {
            var index = if_nametoindex(interface.name)
            guard index != 0,
                  setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                throw IDisplayCaptureError("cannot bind receiver socket to \(interface.name)")
            }
        }

        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try LinkSocket.connectSocket(fd, to: $0, length: socklen_t(MemoryLayout<sockaddr_in>.size),
                                             target: endpoint.host, timeout: timeout)
            }
        }

        let link = interface?.link ?? connectedLink(fd)
        keepFD = true
        return MacReceiverConnection(fd: fd, host: endpoint.host, link: link)
    }

    /// Reads packets until DISPLAY_PROFILE arrives.
    func readDisplayProfile(timeout: TimeInterval = 5) throws -> MacReceiverDisplayProfile {
        var receiveTimeout = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
        defer {
            var none = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        }

        for _ in 0..<16 {
            switch try readMessage() {
            case .displayProfile(let profile):
                return profile
            case .malformedDisplayProfile(let error):
                throw IDisplayCaptureError("invalid display profile: \(error)")
            default:
                continue
            }
        }
        throw IDisplayCaptureError("receiver sent no display profile")
    }

    /// Starts the reader thread and the heartbeat. Call once, after
    /// `readDisplayProfile` and before anything is sent.
    func start(features: MacReceiverStreamPlan.Features) {
        sequencedAudio = features.sequencedAudio
        supportsProbes = features.probes
        supportsSlices = features.videoSlices
        let thread = Thread { [self] in
            while !isClosed {
                do {
                    switch try readMessage() {
                    case .keyboard(let event, let stamp):
                        // Only a key that took effect is acknowledged.
                        if keyboard.receive(event), let stamp {
                            enqueueRealtime(.keyboardAck(
                                MacReceiverOutbound.probeAck(target: .keyboardEvent, stamp: stamp).packet
                            ))
                        }
                    case .keyframeRequest:
                        lock.lock()
                        receiverNeedsKeyframe = true
                        lock.unlock()
                    case .probeAck(let target, let stamp):
                        recordProbe(target: target, stamp: stamp)
                    case .micFrame(let pcm):
                        lock.lock()
                        let sink = microphone
                        lock.unlock()
                        sink?.write(s16: pcm)
                    case .cameraFrame(let jpeg):
                        lock.lock()
                        let sink = camera
                        lock.unlock()
                        sink?.send(jpeg)
                    case .displayTweaks(let night, let brightness):
                        lock.lock()
                        if let night { panelNightShift = night }
                        if let brightness { panelBrightness = brightness }
                        lock.unlock()
                    case .displayProfile, .malformedDisplayProfile, .ignored:
                        break
                    }
                } catch {
                    fail("receiver closed the connection: \(error)")
                    return
                }
            }
        }
        thread.name = "com.mattiaippoliti.idisplay.helper.mac-receiver.read"
        thread.qualityOfService = .userInteractive
        thread.start()

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let millis = Int(Date().timeIntervalSince1970 * 1000)
            self.enqueueRealtime(.heartbeat(MacReceiverOutbound.heartbeat(milliseconds: millis).packet))
        }
        timer.resume()
        heartbeat = timer
    }

    var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    /// The receiver panel's backlight and Night Shift, nil until the
    /// receiver reports them. A receiver older than the report never does.
    func panelState() -> (brightness: Double?, nightShift: Bool?) {
        lock.lock()
        defer { lock.unlock() }
        return (panelBrightness, panelNightShift)
    }

    /// Sends the change and shows it in `panelState` at once; the receiver's
    /// next report corrects it if the panel did something else.
    func setPanelBrightness(_ level: Double) {
        let clamped = min(1, max(0, level))
        lock.lock()
        panelBrightness = clamped
        lock.unlock()
        send(.brightness(level: clamped))
    }

    func setPanelNightShift(_ enabled: Bool) {
        lock.lock()
        panelNightShift = enabled
        lock.unlock()
        send(.nightShift(enabled))
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// Queues a message behind whatever the writer already holds. Encoding
    /// happens here, on the caller's thread.
    func send(_ message: MacReceiverOutbound) {
        let packet = message.packet
        sendQueue.async { [self] in
            writeNow(packet)
        }
    }

    private static var monotonicMilliseconds: UInt32 {
        UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }

    // Called with lock held at enqueue, so the measurement includes sender backlog.
    private func probeMarker(_ type: MacReceiverPacketType) -> (stamp: UInt32, packet: Data)? {
        guard supportsProbes else { return nil }
        let stamp = ids_probe_start(&probes[type.rawValue, default: ids_latency()], Self.monotonicMilliseconds)
        guard stamp != 0 else { return nil }
        return (stamp, MacReceiverOutbound.probe(target: type, stamp: stamp).packet)
    }

    private func recordProbe(target: UInt8, stamp: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        let now = Self.monotonicMilliseconds
        guard var probe = probes[target],
              ids_probe_echo(&probe, stamp, now) != 0 else { return }
        probes[target] = probe
        // The receiver acknowledges a video probe once it has presented the
        // frame, so queue-to-ack plus the frame's age when queued is the
        // screen-to-screen time. The ack's trip back is left in.
        if target == MacReceiverPacketType.frame.rawValue,
           let age = videoCaptureAges.removeValue(forKey: stamp) {
            displayLatency.add(Double(now &- stamp) + age, at: iDisplayUptimeNanoseconds())
        }
        if probe.acknowledged == 1 || probe.acknowledged % 20 == 0 {
            let name = target == MacReceiverPacketType.frame.rawValue ? "video" :
                (target == MacReceiverPacketType.cursor.rawValue ? "pointer" : "audio")
            print("iDisplay effect+ack \(name): p50=\(ids_probe_percentile(&probe, 50)) ms " +
                  "p95=\(ids_probe_percentile(&probe, 95)) ms samples=\(probe.acknowledged)/\(probe.offered)")
        }
    }

    func sendCursor(_ state: HelperCursorRelay.State) {
        enqueueRealtime(.cursor(MacReceiverOutbound.cursor(state).packet))
    }

    /// What the realtime queue accepts. Cursor, keyboard ack and heartbeat
    /// arrive framed and replace an unsent predecessor. PCM arrives raw,
    /// because the queue assigns its sequence number.
    private enum RealtimeItem {
        case cursor(Data)
        case keyboardAck(Data)
        case heartbeat(Data)
        case pcm(Data)
    }

    private func enqueueRealtime(_ item: RealtimeItem) {
        lock.lock()
        guard !closed, failure == nil else { lock.unlock(); return }
        switch item {
        case .cursor(let packet):
            let marker = probeMarker(.cursor)?.packet
            realtime.cursor = marker.map { $0 + packet } ?? packet
        case .pcm(let pcm):
            let marker = probeMarker(.audioFrame)?.packet
            realtime.addPCM(pcm, sequenced: sequencedAudio, marker: marker)
        case .heartbeat(let packet):
            realtime.heartbeat = packet
        case .keyboardAck(let packet):
            realtime.keyboardAck = packet
        }
        let schedule = !realtimeScheduled
        realtimeScheduled = true
        lock.unlock()
        if schedule {
            sendQueue.async { [self] in
                lock.lock()
                realtimeScheduled = false
                lock.unlock()
                flushRealtime()
            }
        }
    }

    // Only the writer touches the socket. Snapshot a bounded batch so video
    // also makes progress when the audio or pointer source is continuous.
    private func flushRealtime() {
        lock.lock()
        let batch = realtime.take()
        lock.unlock()
        for packet in batch { writeNow(packet) }
    }

    /// Queues one encoded frame. Returns false when the link is already
    /// behind; the caller must then restart from a keyframe.
    func sendVideo(_ output: MacReceiverEncoder.Output) -> Bool {
        lock.lock()
        // Parameter sets travel only with a keyframe, so a frame without
        // them cannot answer the receiver's keyframe request.
        let waitingForKeyframe = receiverNeedsKeyframe && output.parameterSets == nil
        if closed || failure != nil || waitingForKeyframe || queuedVideoPackets >= Self.maximumQueuedVideoPackets {
            videoFramesDropped &+= 1
            lock.unlock()
            return false
        }
        receiverNeedsKeyframe = false
        let probe = probeMarker(.frame)
        let marker = probe?.packet
        if let probe, let capturedNanos = output.capturedNanos {
            // A stamp that is never acknowledged would stay here; they are
            // few (two a second), so start over long before that matters.
            if videoCaptureAges.count >= 64 { videoCaptureAges.removeAll() }
            videoCaptureAges[probe.stamp] =
                (Double(iDisplayUptimeNanoseconds()) - Double(capturedNanos)) / 1_000_000
        }
        queuedVideoPackets += 1
        lock.unlock()

        sendQueue.async { [self] in
            if let parameterSets = output.parameterSets {
                ReceiverPacketWriter.video(parameterSets, slicing: supportsSlices, write: { writeNow($0) }, flushRealtime: flushRealtime)
            }
            // The probe measures the frame, so its marker goes right before it.
            if let marker { writeNow(marker) }
            ReceiverPacketWriter.video(output.frame, slicing: supportsSlices, write: { writeNow($0) }, flushRealtime: flushRealtime)
            lock.lock()
            queuedVideoPackets -= 1
            if !closed, failure == nil { videoFramesSent &+= 1 }
            lock.unlock()
        }
        return true
    }

    func counters() -> (bytes: UInt64, frames: UInt64, dropped: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (bytesSent, videoFramesSent, videoFramesDropped)
    }

    /// Screen to screen, the median of the last few seconds: from the window
    /// server displaying a frame on this Mac to the receiver presenting it.
    /// Nil until a probed frame has been acknowledged, and always nil with
    /// a receiver that does not answer probes.
    func displayLatencyMilliseconds() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return displayLatency.summary(at: iDisplayUptimeNanoseconds())?.median
    }

    /// Smoothed TCP round-trip time from the kernel, in milliseconds.
    func roundTripMilliseconds() -> Double? {
        var info = tcp_connection_info()
        var length = socklen_t(MemoryLayout<tcp_connection_info>.size)
        guard getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &length) == 0 else {
            return nil
        }
        return Double(info.tcpi_srtt)
    }

    /// Sends TEARDOWN (best effort, bounded by SO_SNDTIMEO) and closes.
    /// `reason` picks the message the receiver shows afterwards.
    func close(sendTeardown: Bool, reason: String? = nil) {
        lock.lock()
        let wasClosed = closed
        closed = true
        microphone = nil
        camera = nil
        lock.unlock()
        guard !wasClosed else { return }
        keyboard.stop()

        heartbeat?.cancel()
        if sendTeardown {
            sendQueue.sync {
                writeNow(MacReceiverOutbound.teardown(reason: reason).packet, ignoreClosed: true)
            }
        }
        shutdown(fd, SHUT_RDWR)
    }

    // MARK: IDisplayAudioDestination

    /// The caller decides whether the keyboard may be on (receiver, link,
    /// setting and macOS permission); this applies it and tells the receiver.
    func setKeyboardEnabled(_ enabled: Bool) {
        guard keyboard.setEnabled(enabled) else { return }
        send(.inputControl(keyboard: enabled))
        print("iDisplay Helper: external keyboard forwarding \(enabled ? "enabled" : "disabled")")
    }

    /// Asks the receiver for its microphone and passes what it sends to
    /// `relay`; nil stops it.
    func setMicrophone(_ relay: IDisplayMicrophoneRelay?) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, (relay == nil) != (microphone == nil) else { return }
        microphone = relay
        send(.micControl(enabled: relay != nil))
        print("iDisplay Helper: receiver microphone \(relay != nil ? "on" : "off")")
    }

    func setCamera(_ relay: IDisplayCameraRelay?) {
        lock.lock()
        camera = relay
        lock.unlock()
    }

    func requestCamera(_ enabled: Bool) {
        send(.cameraControl(enabled: enabled))
    }

    func sendAudio(pcm: [UInt8], frameCount: Int, ptsNanos: UInt64) {
        enqueueRealtime(.pcm(Data(pcm)))
    }

    func setVolume(_ scalar: Float) {
        lock.lock()
        lastVolume = min(1, max(0, scalar))
        let level = muted ? 0 : min(1, max(0, scalar))
        lock.unlock()
        send(.volume(level: level))
    }

    func setMute(_ isMuted: Bool) {
        lock.lock()
        muted = isMuted
        let level = isMuted ? 0 : lastVolume
        lock.unlock()
        guard let level else { return }
        send(.volume(level: level))
    }

    // MARK: Private

    private func fail(_ message: String) {
        lock.lock()
        if failure == nil, !closed {
            failure = message
        }
        lock.unlock()
        keyboard.stop()
    }

    private func writeNow(_ packet: Data, ignoreClosed: Bool = false) {
        if !ignoreClosed {
            lock.lock()
            let skip = closed || failure != nil
            lock.unlock()
            if skip { return }
        }
        let ok = packet.withUnsafeBytes { raw -> Bool in
            guard var pointer = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.send(fd, pointer, remaining, 0)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                pointer += written
                remaining -= written
            }
            return true
        }
        if ok {
            lock.lock()
            bytesSent &+= UInt64(packet.count)
            lock.unlock()
        } else {
            fail("send failed: \(String(cString: strerror(errno)))")
        }
    }

    private func readExactly(_ count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let received = buffer.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress! + offset, count - offset, 0)
            }
            if received == 0 {
                throw IDisplayCaptureError("end of stream")
            }
            if received < 0 {
                if errno == EINTR { continue }
                throw IDisplayCaptureError(String(cString: strerror(errno)))
            }
            offset += received
        }
        return buffer
    }

    private func readMessage() throws -> MacReceiverInbound {
        let header = try MacReceiverWire.header(try readExactly(MacReceiverWire.headerSize))
        let payload = header.payloadLength > 0 ? try readExactly(header.payloadLength) : []
        return MacReceiverInbound(type: header.type, payload: Data(payload), stampedKeyboard: supportsProbes)
    }

    private static func connectedLink(_ fd: Int32) -> IDisplayLinkKind {
        var local = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard result == 0 else { return .unknown }
        var entries: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&entries) == 0, let first = entries else { return .unknown }
        defer { freeifaddrs(entries) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        var names = Set<String>()
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == AF_INET else {
                continue
            }
            if address.withMemoryRebound(to: sockaddr_in.self, capacity: 1, {
                $0.pointee.sin_addr.s_addr == local.sin_addr.s_addr
            }) {
                names.insert(String(cString: entry.pointee.ifa_name))
            }
        }
        guard names.count == 1, let name = names.first else { return .unknown }
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        guard let interface = interfaces.first(where: {
            SCNetworkInterfaceGetBSDName($0) as String? == name
        }), let type = SCNetworkInterfaceGetInterfaceType(interface) else { return .unknown }
        if type as String == kSCNetworkInterfaceTypeIEEE80211 as String { return .wifi }
        if type as String == kSCNetworkInterfaceTypeEthernet as String { return .ethernet }
        return .unknown
    }

    /// First IPv4 address on an interface whose name starts with `prefix`.
    static func localInterface(prefix: String, linkLocal: Bool, matchExactly: Bool = false) -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else {
                continue
            }
            let name = String(cString: entry.pointee.ifa_name)
            guard matchExactly ? name == prefix : name.hasPrefix(prefix) else { continue }
            let isLinkLocal = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                (UInt32(bigEndian: $0.pointee.sin_addr.s_addr) >> 16) == 0xA9FE
            }
            if !linkLocal || isLinkLocal {
                return name
            }
        }
        return nil
    }
}

/// Hardware H.264/HEVC encoder producing receiver-ready packets.
final class MacReceiverEncoder: @unchecked Sendable {
    struct Output {
        let isKeyframe: Bool
        /// Framed PARAM_SETS packet. Present on keyframes only, and sent
        /// before `frame`.
        let parameterSets: Data?
        /// Framed FRAME packet.
        let frame: Data
        /// When the window server displayed the picture this frame encodes,
        /// on the clock of `iDisplayUptimeNanoseconds`.
        var capturedNanos: UInt64?
    }

    let codec: MacReceiverCodec
    let width: Int
    let height: Int

    private let session: VTCompressionSession
    private let lock = NSLock()
    private var forceKeyframe = true
    private var waitingForKeyframe = true
    private var encodedFrames: UInt64 = 0
    /// Without low-latency rate control VideoToolbox holds ~300 ms of
    /// frames for lookahead; flushing after each frame cuts that to one
    /// encode (measured on M4 at 5K: 300 ms -> 25-46 ms).
    private let flushesEachFrame: Bool
    /// Returns false when the frame could not be queued; the encoder then
    /// drops every frame up to the next keyframe, which it forces.
    private let onOutput: @Sendable (Output) -> Bool

    init(
        codec: MacReceiverCodec,
        width: Int,
        height: Int,
        bitrate: Int,
        onOutput: @escaping @Sendable (Output) -> Bool
    ) throws {
        self.codec = codec
        self.width = width
        self.height = height
        self.onOutput = onOutput

        var created: VTCompressionSession?
        var status = noErr
        var usesLowLatency = false
        // Low-latency rate control first; older encoders refuse it.
        for lowLatency in [true, false] {
            usesLowLatency = lowLatency
            var specification: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            if lowLatency {
                specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: codec.videoCodecType,
                encoderSpecification: specification as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created
            )
            if status == noErr, created != nil { break }
        }
        guard status == noErr, let created else {
            throw IDisplayCaptureError(
                "\(codec.displayName) encoder unavailable at \(width)x\(height) (status \(status))"
            )
        }
        session = created
        flushesEachFrame = !usesLowLatency

        let profile = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_High_AutoLevel
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: profile,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            let result = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if result != noErr {
                fputs("iDisplay Helper: encoder ignored \(key): \(result)\n", stderr)
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit {
        VTCompressionSessionInvalidate(session)
    }

    /// True when this Mac has a hardware HEVC encoder.
    static func canEncodeHEVC() -> Bool {
        var probe: VTCompressionSession?
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: 1920,
            height: 1080,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &probe
        )
        if let probe {
            VTCompressionSessionInvalidate(probe)
        }
        return status == noErr
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime, capturedNanos: UInt64? = nil) {
        lock.lock()
        let keyframe = forceKeyframe
        forceKeyframe = false
        lock.unlock()

        let frameProperties: CFDictionary? = keyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let codec = self.codec
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            // Rate control skipped this frame. The encoder keeps its own
            // references consistent, so no keyframe is needed (forcing one
            // made frames ~30% larger and slower to decode on the receiver).
            if status == noErr, sampleBuffer == nil { return }
            guard status == noErr,
                  let sampleBuffer,
                  var output = Self.packets(from: sampleBuffer, codec: codec) else {
                self.requestKeyframe()
                return
            }
            output.capturedNanos = capturedNanos
            self.deliver(output)
        }
        if status != noErr {
            requestKeyframe()
        } else if flushesEachFrame {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: presentationTime)
        }
    }

    var framesEncoded: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return encodedFrames
    }

    private func deliver(_ output: Output) {
        lock.lock()
        encodedFrames &+= 1
        let waiting = waitingForKeyframe
        lock.unlock()
        // A P-frame whose reference never reached the receiver would decode
        // as garbage, so after a drop nothing goes out until a keyframe.
        if waiting && !output.isKeyframe {
            requestKeyframe()
            return
        }
        let accepted = onOutput(output)
        lock.lock()
        waitingForKeyframe = !accepted
        if !accepted {
            forceKeyframe = true
        }
        lock.unlock()
    }

    func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    private static func packets(from sampleBuffer: CMSampleBuffer, codec: MacReceiverCodec) -> Output? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        var parameterSetsPacket: Data?
        if isKeyframe {
            guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                return nil
            }
            let sets = parameterSets(format, codec: codec)
            guard !sets.isEmpty else { return nil }
            parameterSetsPacket = MacReceiverOutbound.parameterSets(codec: codec, sets: sets).packet
        }

        // VideoToolbox already emits AVCC: 4-byte big-endian NAL lengths.
        let length = CMBlockBufferGetDataLength(dataBuffer)
        var frame = Data(count: length)
        let copied = frame.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(
                dataBuffer,
                atOffset: 0,
                dataLength: length,
                destination: raw.baseAddress!
            )
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        return Output(
            isKeyframe: isKeyframe,
            parameterSets: parameterSetsPacket,
            frame: MacReceiverOutbound.frame(frame).packet
        )
    }

    private static func parameterSets(_ format: CMFormatDescription, codec: MacReceiverCodec) -> [Data] {
        var count = 0
        var sets: [Data] = []
        var index = 0
        repeat {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            switch codec {
            case .h264:
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
            case .hevc:
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
            }
            guard status == noErr, let pointer else { return [] }
            sets.append(Data(bytes: pointer, count: size))
            index += 1
        } while index < count
        return sets
    }
}
