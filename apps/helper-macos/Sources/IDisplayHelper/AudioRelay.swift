import IDisplayWire
import Darwin
import Foundation
import IDisplayCapture

private let iDisplayAudioLocalMagic = Array(IDS_LOCAL_AUDIO_MAGIC.utf8)
private let iDisplayAudioLocalVolumeMagic = Array(IDS_VOLUME_MAGIC.utf8)
private let iDisplayAudioLocalMuteMagic = Array(IDS_MUTE_MAGIC.utf8)
private let iDisplayAudioSocketPath = "/tmp/idisplay-audio.sock"
private let iDisplayAudioLocalHeaderSize = 24
private let iDisplayAudioLocalControlSize = 12
let iDisplayAudioChannels: UInt16 = 2

// Keep source PCM at unity. Speaker volume is owned by PipeWire/WirePlumber
// on the iMac and is controlled out-of-band through the iDisplay control
// plane, so PCM transport must never apply a second gain stage.
private let iDisplayAudioSafeGain: Float = 1.0

private struct IDisplayAudioBlock {
    let ptsNanos: UInt64
    let frameCount: Int
    let pcm: [UInt8]
}

private enum IDisplayAudioLocalMessage {
    case audio(IDisplayAudioBlock)
    case volume(Float)
    case mute(Bool)
}


/// Where the relay sends what the audio driver plays. The PCM is interleaved
/// S16LE stereo at 48 kHz. Two adapters: a Mac receiver's session connection
/// and the Linux appliance (ApplianceAudioDestination).
protocol IDisplayAudioDestination: AnyObject, Sendable {
    func sendAudio(pcm: [UInt8], frameCount: Int, ptsNanos: UInt64)
    func setVolume(_ scalar: Float)
    func setMute(_ muted: Bool)
    /// The relay will send nothing more. A destination that exists only for
    /// the relay closes here; a session's connection has nothing to do.
    func audioRelayStopped()
}

extension IDisplayAudioDestination {
    func audioRelayStopped() {}
}

/// Reads the audio driver's datagrams from a local socket and passes each one,
/// decoded, to its destination.
final class IDisplayAudioRelay: @unchecked Sendable {
    private let destination: IDisplayAudioDestination
    private let queue = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.helper.audio",
        qos: .userInteractive
    )
    private let stateLock = NSLock()
    private var localSocketFD: Int32 = -1
    private var stopped = false

    /// The Linux appliance route.
    convenience init(videoTarget: String) throws {
        try self.init(
            destination: ApplianceAudioDestination(videoTarget: videoTarget),
            name: "iDisplay Audio relay"
        )
    }

    /// The Mac receiver route: the session's TargetBridge connection.
    convenience init(destination: IDisplayAudioDestination) throws {
        try self.init(destination: destination, name: "speaker relay to Mac receiver")
    }

    private init(destination: IDisplayAudioDestination, name: String) throws {
        self.destination = destination
        localSocketFD = try Self.makeLocalSocket()
        let localFD = localSocketFD
        queue.async { [weak self] in
            self?.receiveLoop(fd: localFD)
        }
        print("iDisplay Helper: \(name) ready on " + iDisplayAudioSocketPath)
    }

    deinit {
        stop()
    }

    func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        let localFD = localSocketFD
        localSocketFD = -1
        stateLock.unlock()

        if localFD >= 0 {
            Darwin.close(localFD)
        }
        destination.audioRelayStopped()
        iDisplayAudioSocketPath.withCString {
            _ = Darwin.unlink($0)
        }
    }

    private func receiveLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)

        while !isStopped {
            let received = buffer.withUnsafeMutableBytes { bytes -> Int in
                guard let base = bytes.baseAddress else {
                    return -1
                }
                return Darwin.recv(fd, base, bytes.count, 0)
            }

            if received < 0 {
                if errno == EINTR {
                    continue
                }
                if isStopped || errno == EBADF {
                    return
                }
                fputs(
                    "iDisplay Helper: speaker local recv failed: " +
                    String(cString: strerror(errno)) + "\n",
                    stderr
                )
                return
            }
            if received == 0 {
                continue
            }

            let packet = Array(buffer[..<received])
            do {
                switch try Self.decodeLocalMessage(packet) {
                case .audio(let block):
                    destination.sendAudio(
                        pcm: block.pcm,
                        frameCount: block.frameCount,
                        ptsNanos: block.ptsNanos
                    )
                case .volume(let scalar):
                    destination.setVolume(scalar)
                case .mute(let muted):
                    destination.setMute(muted)
                }
            } catch {
                fputs(
                    "iDisplay Helper: invalid local audio/control packet: " +
                    "\(error)\n",
                    stderr
                )
            }
        }
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    private static func makeLocalSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw IDisplayCaptureError(
                "speaker local socket() failed: " +
                String(cString: strerror(errno))
            )
        }

        do {
            var receiveBuffer: Int32 = 1 << 20
            guard setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVBUF,
                &receiveBuffer,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0 else {
                throw IDisplayCaptureError(
                    "speaker local setsockopt(SO_RCVBUF) failed"
                )
            }

            iDisplayAudioSocketPath.withCString {
                _ = Darwin.unlink($0)
            }

            var address = sockaddr_un()
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            address.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = iDisplayAudioSocketPath.utf8CString
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard pathBytes.count <= capacity else {
                throw IDisplayCaptureError(
                    "speaker local socket path is too long"
                )
            }

            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(
                    to: CChar.self,
                    capacity: capacity
                ) { destination in
                    pathBytes.withUnsafeBufferPointer { source in
                        if let sourceBase = source.baseAddress {
                            memcpy(destination, sourceBase, pathBytes.count)
                        }
                    }
                }
            }

            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(
                    to: sockaddr.self,
                    capacity: 1
                ) { socketAddress in
                    Darwin.bind(
                        fd,
                        socketAddress,
                        socklen_t(MemoryLayout<sockaddr_un>.size)
                    )
                }
            }
            guard bindResult == 0 else {
                throw IDisplayCaptureError(
                    "speaker local bind() failed: " +
                    String(cString: strerror(errno))
                )
            }
            let chmodResult = iDisplayAudioSocketPath.withCString {
                Darwin.chmod($0, 0o666)
            }
            guard chmodResult == 0 else {
                throw IDisplayCaptureError(
                    "speaker local chmod() failed: " +
                    String(cString: strerror(errno))
                )
            }
            return fd
        } catch {
            Darwin.close(fd)
            iDisplayAudioSocketPath.withCString {
                _ = Darwin.unlink($0)
            }
            throw error
        }
    }

    private static func decodeLocalMessage(
        _ packet: [UInt8]
    ) throws -> IDisplayAudioLocalMessage {
        guard packet.count >= 8 else {
            throw IDisplayCaptureError(
                "local audio/control packet is too short"
            )
        }

        let magic = Array(packet[..<8])
        if magic == iDisplayAudioLocalMagic {
            return .audio(try decodeLocalPacket(packet))
        }

        if magic == iDisplayAudioLocalVolumeMagic {
            guard packet.count == iDisplayAudioLocalControlSize else {
                throw IDisplayCaptureError(
                    "local speaker volume packet size mismatch"
                )
            }
            let bits = readUInt32LE(packet, offset: 8)
            let scalar = Float(bitPattern: bits)
            guard scalar.isFinite else {
                throw IDisplayCaptureError(
                    "local speaker volume is not finite"
                )
            }
            return .volume(min(1, max(0, scalar)))
        }

        if magic == iDisplayAudioLocalMuteMagic {
            guard packet.count == iDisplayAudioLocalControlSize else {
                throw IDisplayCaptureError(
                    "local speaker mute packet size mismatch"
                )
            }
            switch readUInt32LE(packet, offset: 8) {
            case 0:
                return .mute(false)
            case 1:
                return .mute(true)
            default:
                throw IDisplayCaptureError(
                    "local speaker mute packet has invalid value"
                )
            }
        }

        throw IDisplayCaptureError(
            "invalid local audio/control magic/version"
        )
    }

    private static func decodeLocalPacket(
        _ packet: [UInt8]
    ) throws -> IDisplayAudioBlock {
        guard packet.count >= iDisplayAudioLocalHeaderSize,
              Array(packet[..<8]) == iDisplayAudioLocalMagic else {
            throw IDisplayCaptureError(
                "invalid local speaker audio magic/version"
            )
        }

        let frameCount = Int(readUInt32LE(packet, offset: 8))
        guard frameCount > 0, frameCount <= 128 else {
            throw IDisplayCaptureError(
                "invalid local speaker frame count \(frameCount)"
            )
        }

        let ptsNanos = readUInt64LE(packet, offset: 16)
        guard ptsNanos > 0 else {
            throw IDisplayCaptureError(
                "invalid local speaker presentation timestamp"
            )
        }

        let sampleCount = frameCount * Int(iDisplayAudioChannels)
        let expected = iDisplayAudioLocalHeaderSize + sampleCount * 4
        guard packet.count == expected else {
            throw IDisplayCaptureError(
                "local speaker packet size mismatch"
            )
        }

        var pcm = [UInt8](repeating: 0, count: sampleCount * 2)
        for sampleIndex in 0..<sampleCount {
            let offset = iDisplayAudioLocalHeaderSize + sampleIndex * 4
            let bits = readUInt32LE(packet, offset: offset)
            let quantized = IDisplayPCM.int16(
                fromFloat: Float(bitPattern: bits),
                gain: iDisplayAudioSafeGain
            )
            let value = UInt16(bitPattern: quantized)
            pcm[sampleIndex * 2] = UInt8(truncatingIfNeeded: value)
            pcm[sampleIndex * 2 + 1] = UInt8(
                truncatingIfNeeded: value >> 8
            )
        }

        return IDisplayAudioBlock(
            ptsNanos: ptsNanos,
            frameCount: frameCount,
            pcm: pcm
        )
    }

    private static func readUInt32LE(
        _ bytes: [UInt8],
        offset: Int
    ) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(
        _ bytes: [UInt8],
        offset: Int
    ) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return value
    }

    private static func appendUInt32LE(
        _ value: UInt32,
        to bytes: inout [UInt8]
    ) {
        bytes.append(UInt8(truncatingIfNeeded: value))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private static func appendUInt64LE(
        _ value: UInt64,
        to bytes: inout [UInt8]
    ) {
        for index in 0..<8 {
            bytes.append(
                UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
            )
        }
    }

    static func selfTest() -> Bool {
        do {
            let ipv6 = try IDisplayTransportEndpoint(
                target: "[fe80::1234%bridge0]:59202", portOverride: WirePorts.audio
            )
            guard ipv6.host == "fe80::1234%bridge0",
                  ipv6.port == "59204" else {
                return false
            }

            var packet = iDisplayAudioLocalMagic
            appendUInt32LE(1, to: &packet)
            appendUInt32LE(0, to: &packet)
            appendUInt64LE(123_456_789, to: &packet)
            appendUInt32LE(Float(1).bitPattern, to: &packet)
            appendUInt32LE(Float(-1).bitPattern, to: &packet)

            guard case .audio(let block) = try decodeLocalMessage(packet) else {
                return false
            }
            let header = ApplianceAudioDestination.blockHeader(
                sequence: 7,
                ptsNanos: block.ptsNanos,
                frameCount: block.frameCount
            )
            guard block.ptsNanos == 123_456_789,
                  block.frameCount == 1,
                  block.pcm == [0xff, 0x7f, 0x01, 0x80],
                  header.count == Int(IDS_AUDIO_HEADER_SIZE),
                  header.starts(with: IDS_AUDIO_MAGIC.utf8) else {
                return false
            }

            var volumePacket = iDisplayAudioLocalVolumeMagic
            appendUInt32LE(Float(0.6).bitPattern, to: &volumePacket)
            guard case .volume(let volume) =
                    try decodeLocalMessage(volumePacket),
                  abs(volume - 0.6) < 0.0001 else {
                return false
            }

            var mutePacket = iDisplayAudioLocalMuteMagic
            appendUInt32LE(1, to: &mutePacket)
            guard case .mute(true) = try decodeLocalMessage(mutePacket) else {
                return false
            }
        } catch {
            return false
        }
        return true
    }
}
