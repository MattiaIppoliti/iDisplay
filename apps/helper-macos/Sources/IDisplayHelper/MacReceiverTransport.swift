import CoreMedia
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import IDisplayCapture
import IDisplayShared
import VideoToolbox
import SystemConfiguration

// Sender side of the TargetBridge wire protocol spoken by the iDisplay
// Receiver (apps/receiver-macos/TBReceiverC/src/proto.h):
//
//   [4 bytes BE length][1 byte type][payload], length counts type + payload.
//
// The receiver sends DISPLAY_PROFILE as soon as the TCP connection is
// accepted. The sender answers with HELLO, then streams PARAM_SETS before
// every keyframe, FRAME packets in AVCC form, AUDIO_FRAME PCM and a
// HEARTBEAT at least every 10 s (the receiver's idle watchdog).

enum MacReceiverPacketType: UInt8 {
    case hello = 0x10
    case displayProfile = 0x11
    case paramSets = 0x20
    case frame = 0x21
    case audioFrame = 0x23
    case heartbeat = 0x30
    case teardown = 0x31
    case cursor = 0x32
    case inputControl = 0x34
    case volume = 0x37
    case keyboardEvent = 0x39
}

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

enum MacReceiverWire {
    static let headerSize = 5
    /// The receiver rejects packets above 64 MiB (net.c).
    static let maximumPacketLength = 64 * 1024 * 1024

    static func packet(_ type: MacReceiverPacketType, _ payload: Data) -> Data {
        var data = Data(capacity: headerSize + payload.count)
        appendUInt32BE(&data, UInt32(payload.count + 1))
        data.append(type.rawValue)
        data.append(payload)
        return data
    }

    static func jsonPacket(_ type: MacReceiverPacketType, _ object: [String: Any]) -> Data {
        let payload = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )) ?? Data("{}".utf8)
        return packet(type, payload)
    }

    static func parameterSetsPacket(codec: MacReceiverCodec, sets: [Data]) -> Data {
        var payload = Data()
        payload.append(codec.marker)
        payload.append(UInt8(min(sets.count, 255)))
        for set in sets.prefix(255) {
            appendUInt32BE(&payload, UInt32(set.count))
            payload.append(set)
        }
        return packet(.paramSets, payload)
    }

    static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    static func readUInt32BE(_ bytes: [UInt8], offset: Int = 0) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    static func keyboardPayload(_ payload: Data) -> (action: UInt8, key: CGKeyCode, modifiers: UInt8)? {
        // [action (up, down, repeat, release all), key code, modifiers]
        guard payload.count == 3 else { return nil }
        let bytes = Array(payload)
        guard bytes[0] <= 3, bytes[1] <= 127, bytes[2] <= 31 else { return nil }
        return (bytes[0], CGKeyCode(bytes[1]), bytes[2])
    }

    static func keyboardSelfTest() -> Bool {
        // Matches the Receiver's TB_PKT_KEYBOARD_EVENT packet for Shift+A.
        let packet = Data([0, 0, 0, 4, 0x39, 1, 0, 1])
        guard self.packet(.keyboardEvent, Data([1, 0, 1])) == packet,
              let key = keyboardPayload(packet.dropFirst(headerSize)),
              key.action == 1, key.key == 0, key.modifiers == 1 else { return false }
        return keyboardPayload(Data([1, 0])) == nil
            && keyboardPayload(Data([4, 0, 0])) == nil
            && keyboardPayload(Data([1, 128, 0])) == nil
            && keyboardPayload(Data([1, 0, 32])) == nil
    }
}

/// The receiver's DISPLAY_PROFILE JSON (send_display_profile in main.c).
struct MacReceiverDisplayProfile: Decodable, Equatable, Sendable {
    var receiverName: String?
    var panelWidth: Int
    var panelHeight: Int
    var modeWidth: Int?
    var modeHeight: Int?
    var hiDPI: Bool?
    var captureWidth: Int?
    var captureHeight: Int?
    var supportsHEVCDecode: Bool?
    var supportsHEVCSoftwareDecode: Bool?
    var supportsKeyboard: Bool?
    var supportsAudio: Bool?

    /// Logical (points) size for the virtual display. A Retina receiver
    /// reports its current HiDPI mode; a non-Retina one reports raw pixels,
    /// which become a 1x-looking logical size backed by a 2x canvas.
    var logicalSize: (width: Int, height: Int) {
        if hiDPI == true, let modeWidth, let modeHeight, modeWidth > 0, modeHeight > 0 {
            return (modeWidth, modeHeight)
        }
        if panelWidth > 3840 {
            return (panelWidth / 2, panelHeight / 2)
        }
        return (panelWidth, panelHeight)
    }

    /// Pixel size the receiver wants frames in.
    var capturePixels: (width: Int, height: Int) {
        let width = (captureWidth ?? 0) > 0 ? captureWidth! : panelWidth
        let height = (captureHeight ?? 0) > 0 ? captureHeight! : panelHeight
        return (width, height)
    }
}

enum MacReceiverStreamPlan {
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
        let packet = MacReceiverWire.parameterSetsPacket(
            codec: .hevc,
            sets: [Data([1, 2]), Data([3])]
        )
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

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        guard let encoder = current,
              CVPixelBufferGetWidth(pixelBuffer) == encoder.width,
              CVPixelBufferGetHeight(pixelBuffer) == encoder.height else {
            return
        }
        encoder.encode(pixelBuffer, presentationTime: presentationTime)
    }
}

/// One TCP connection to a iDisplay Receiver. Sends run on a serial queue;
/// a reader thread drains whatever the receiver sends (input events,
/// clipboard) and notices when the peer goes away.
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
    private var pendingCursor: Data?
    private var bytesSent: UInt64 = 0
    private var videoFramesSent: UInt64 = 0
    private var videoFramesDropped: UInt64 = 0
    private var lastVolume: Float = 1
    private var muted = false
    private var speakerAudioEnabled = true
    private var keyboardEnabled = false
    private let keyboardSource = CGEventSource(stateID: .privateState)
    private var pressedKeys: Set<CGKeyCode> = []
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

        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // Small on purpose: bytes parked in the kernel are latency the drop
        // logic in sendVideo cannot see. 4 MB was ~0.5 s of video at 61 Mb/s;
        // 512 KB still covers Thunderbolt's bandwidth-delay product.
        var sendBuffer: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))

        if let interface {
            var index = if_nametoindex(interface.name)
            guard index != 0,
                  setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
                throw IDisplayCaptureError("cannot bind receiver socket to \(interface.name)")
            }
        }

        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS else {
                throw IDisplayCaptureError(
                    "connect \(endpoint.host) failed: \(String(cString: strerror(errno)))"
                )
            }
            var pollFD = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pollFD, 1, Int32(timeout * 1000))
            guard ready == 1 else {
                throw IDisplayCaptureError("connect \(endpoint.host) timed out")
            }
            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
            guard socketError == 0 else {
                throw IDisplayCaptureError(
                    "connect \(endpoint.host) failed: \(String(cString: strerror(socketError)))"
                )
            }
        }
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)

        // A receiver that stops reading must not wedge the send queue forever.
        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        let link = interface?.link ?? connectedLink(fd)
        keepFD = true
        return MacReceiverConnection(fd: fd, host: endpoint.host, link: link)
    }

    /// Reads packets until DISPLAY_PROFILE arrives, then starts the reader
    /// thread and the heartbeat.
    func readDisplayProfile(timeout: TimeInterval = 5) throws -> MacReceiverDisplayProfile {
        var receiveTimeout = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
        defer {
            var none = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        }

        for _ in 0..<16 {
            let (type, payload) = try readPacket()
            guard type == MacReceiverPacketType.displayProfile.rawValue else {
                continue
            }
            do {
                return try JSONDecoder().decode(MacReceiverDisplayProfile.self, from: payload)
            } catch {
                throw IDisplayCaptureError("invalid display profile: \(error)")
            }
        }
        throw IDisplayCaptureError("receiver sent no display profile")
    }

    func start() {
        let thread = Thread { [self] in
            while !isClosed {
                do {
                    let (type, payload) = try readPacket()
                    if type == MacReceiverPacketType.keyboardEvent.rawValue {
                        receiveKeyboardEvent(payload)
                    }
                } catch {
                    fail("receiver closed the connection: \(error)")
                    return
                }
            }
        }
        thread.name = "com.mattiaippoliti.idisplay.helper.mac-receiver.read"
        thread.start()

        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let millis = Int(Date().timeIntervalSince1970 * 1000)
            self.writeNow(MacReceiverWire.jsonPacket(.heartbeat, ["timestamp": millis]))
        }
        timer.resume()
        heartbeat = timer
    }

    var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func send(_ packet: Data) {
        sendQueue.async { [self] in
            writeNow(packet)
        }
    }

    func sendCursor(_ packet: Data) {
        lock.lock()
        let needsWrite = pendingCursor == nil
        pendingCursor = packet
        lock.unlock()
        guard needsWrite else { return }
        sendQueue.async { [self] in
            lock.lock()
            let newest = pendingCursor
            pendingCursor = nil
            lock.unlock()
            if let newest { writeNow(newest) }
        }
    }

    /// Queues an encoded video packet. Returns false when the link is
    /// already behind; the caller must then restart from a keyframe.
    func sendVideo(_ packets: [Data]) -> Bool {
        lock.lock()
        if closed || failure != nil || queuedVideoPackets >= Self.maximumQueuedVideoPackets {
            videoFramesDropped &+= 1
            lock.unlock()
            return false
        }
        queuedVideoPackets += 1
        lock.unlock()

        sendQueue.async { [self] in
            for packet in packets {
                writeNow(packet)
            }
            lock.lock()
            queuedVideoPackets -= 1
            videoFramesSent &+= 1
            lock.unlock()
        }
        return true
    }

    func counters() -> (bytes: UInt64, frames: UInt64, dropped: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (bytesSent, videoFramesSent, videoFramesDropped)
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
    /// `reason` is one of the keys the iDisplay Receiver knows (asleep,
    /// stopped, quit, capture_failed); it shows a matching message.
    func close(sendTeardown: Bool, reason: String? = nil) {
        lock.lock()
        let wasClosed = closed
        closed = true
        keyboardEnabled = false
        releaseKeyboardLocked()
        lock.unlock()
        guard !wasClosed else { return }

        heartbeat?.cancel()
        if sendTeardown {
            sendQueue.sync {
                writeNow(
                    MacReceiverWire.jsonPacket(.teardown, ["reason": reason ?? ""]),
                    ignoreClosed: true
                )
            }
        }
        shutdown(fd, SHUT_RDWR)
    }

    // MARK: IDisplayAudioDestination

    func setSpeakerAudioEnabled(_ enabled: Bool) {
        lock.lock()
        speakerAudioEnabled = enabled
        lock.unlock()
    }

    func setKeyboardEnabled(_ requested: Bool) {
        // The input protocol is for a physically connected receiver.
        let enabled = requested && link == .thunderbolt && CGPreflightPostEventAccess()
        lock.lock()
        defer { lock.unlock() }
        guard !closed, enabled != keyboardEnabled else { return }
        keyboardEnabled = enabled
        if !enabled { releaseKeyboardLocked() }
        send(MacReceiverWire.jsonPacket(.inputControl, ["mode": enabled ? "keyboardOnly" : "off"]))
        print("iDisplay Helper: external keyboard forwarding \(enabled ? "enabled" : "disabled")")
    }

    private func receiveKeyboardEvent(_ payload: Data) {
        guard let (action, key, modifiers) = MacReceiverWire.keyboardPayload(payload) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard keyboardEnabled, !closed else { return }
        if action == 3 {
            releaseKeyboardLocked()
            return
        }
        let down = action != 0
        guard let event = CGEvent(keyboardEventSource: keyboardSource, virtualKey: key, keyDown: down)
        else { return }
        if action == 2 && !pressedKeys.contains(key) { return }
        if down {
            pressedKeys.insert(key)
        } else if pressedKeys.remove(key) == nil {
            return
        }
        event.flags = []
        let flags: [CGEventFlags] = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskAlphaShift]
        for (index, flag) in flags.enumerated() where modifiers & (1 << index) != 0 {
            event.flags.insert(flag)
        }
        // A real keyboard reports Command, Shift, Option, Control and Caps
        // Lock as flag changes, not key presses; hotkey apps such as Raycast
        // track modifiers through those events.
        if (0x36...0x3E).contains(key) {
            event.type = .flagsChanged
        }
        event.setIntegerValueField(.keyboardEventAutorepeat, value: action == 2 ? 1 : 0)
        event.post(tap: .cghidEventTap)
    }

    private func releaseKeyboardLocked() {
        for key in pressedKeys {
            let event = CGEvent(keyboardEventSource: keyboardSource, virtualKey: key, keyDown: false)
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        pressedKeys.removeAll()
    }

    func sendAudio(pcm: [UInt8], frameCount: Int, ptsNanos: UInt64) {
        lock.lock()
        let shouldSend = speakerAudioEnabled && queuedVideoPackets < Self.maximumQueuedVideoPackets
        lock.unlock()
        // Audio is tiny; drop it only when video is already backed up, so a
        // congested link does not grow the receiver's audio latency.
        guard shouldSend else { return }
        sendSpeakerPacket(MacReceiverWire.packet(.audioFrame, Data(pcm)))
    }

    func setVolume(_ scalar: Float) {
        lock.lock()
        lastVolume = min(1, max(0, scalar))
        let level = muted ? 0 : lastVolume
        lock.unlock()
        sendSpeakerPacket(MacReceiverWire.jsonPacket(.volume, ["level": Double(level)]))
    }

    func setMute(_ isMuted: Bool) {
        lock.lock()
        muted = isMuted
        let level = isMuted ? 0 : lastVolume
        lock.unlock()
        sendSpeakerPacket(MacReceiverWire.jsonPacket(.volume, ["level": Double(level)]))
    }

    // MARK: Private

    private func sendSpeakerPacket(_ packet: Data) {
        sendQueue.async { [self] in
            lock.lock()
            let enabled = speakerAudioEnabled
            lock.unlock()
            if enabled { writeNow(packet) }
        }
    }

    private func fail(_ message: String) {
        lock.lock()
        if failure == nil, !closed {
            failure = message
        }
        lock.unlock()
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

    private func readPacket() throws -> (UInt8, Data) {
        let header = try readExactly(MacReceiverWire.headerSize)
        let length = Int(MacReceiverWire.readUInt32BE(header))
        guard length >= 1, length <= MacReceiverWire.maximumPacketLength else {
            throw IDisplayCaptureError("invalid packet length \(length)")
        }
        let payload = length > 1 ? try readExactly(length - 1) : []
        return (header[4], Data(payload))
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
        /// PARAM_SETS (keyframes only) followed by FRAME.
        let packets: [Data]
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

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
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
                  let output = Self.packets(from: sampleBuffer, codec: codec) else {
                self.requestKeyframe()
                return
            }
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

        var packets: [Data] = []
        if isKeyframe {
            guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                return nil
            }
            let sets = parameterSets(format, codec: codec)
            guard !sets.isEmpty else { return nil }
            packets.append(MacReceiverWire.parameterSetsPacket(codec: codec, sets: sets))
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
        packets.append(MacReceiverWire.packet(.frame, frame))
        return Output(isKeyframe: isKeyframe, packets: packets)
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
