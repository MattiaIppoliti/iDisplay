import Darwin
import Foundation
import IDisplayCapture
import IDisplayWire

private let applianceAudioSampleRate: UInt32 = 48_000
private let applianceAudioFormatS16LE: UInt16 = 1

/// The Linux appliance as a speaker destination: PCM blocks over TCP on the
/// audio port, volume and mute over the control port.
///
/// It connects on the first block and again after a send fails. The block
/// that failed is dropped, and its sequence number goes to the next block:
/// the worker counts those numbers to find lost audio, and a block it never
/// received in whole must not leave a hole.
final class ApplianceAudioDestination: IDisplayAudioDestination, @unchecked Sendable {
    private let control: IDisplayControlSender
    private let open: () throws -> Int32
    /// "host:port" for the log; nil in tests.
    private let peer: String?
    /// Held for a whole block, so a stop never closes the socket under a send.
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var nextSequence: UInt64 = 0
    private var stopped = false

    convenience init(videoTarget: String) throws {
        let endpoint = try IDisplayTransportEndpoint(target: videoTarget, portOverride: WirePorts.audio)
        self.init(
            control: try IDisplayControlSender(videoTarget: videoTarget),
            peer: "\(endpoint.host):\(endpoint.port)"
        ) {
            try LinkSocket.open(endpoint, profile: .audio)
        }
    }

    /// `open` returns a connected stream socket that this object then owns.
    init(control: IDisplayControlSender, peer: String? = nil, open: @escaping () throws -> Int32) {
        self.control = control
        self.peer = peer
        self.open = open
    }

    deinit {
        audioRelayStopped()
    }

    func sendAudio(pcm: [UInt8], frameCount: Int, ptsNanos: UInt64) {
        do {
            let fd = try connectedSocket()
            lock.lock()
            defer { lock.unlock() }
            // A stop that came after the connect has closed this socket.
            guard socketFD == fd else {
                throw IDisplayCaptureError("speaker audio relay stopped")
            }
            do {
                try Self.sendAll(
                    fd: fd,
                    bytes: Self.blockHeader(sequence: nextSequence, ptsNanos: ptsNanos, frameCount: frameCount),
                    label: "speaker block header"
                )
                try Self.sendAll(fd: fd, bytes: pcm, label: "speaker PCM")
                nextSequence &+= 1
            } catch {
                socketFD = -1
                Darwin.close(fd)
                throw error
            }
        } catch {
            fputs("iDisplay Helper: speaker audio relay dropped block: \(error)\n", stderr)
        }
    }

    func setVolume(_ scalar: Float) {
        control.setVolume(scalar)
    }

    func setMute(_ muted: Bool) {
        control.setMute(muted)
    }

    func audioRelayStopped() {
        lock.lock()
        stopped = true
        let fd = socketFD
        socketFD = -1
        lock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private func connectedSocket() throws -> Int32 {
        lock.lock()
        let existing = socketFD
        let wasStopped = stopped
        lock.unlock()
        if wasStopped {
            throw IDisplayCaptureError("speaker audio relay stopped")
        }
        if existing >= 0 {
            return existing
        }

        // Connecting can take a second, so the lock is not held across it.
        // A stop that arrives meanwhile wins.
        let fd = try open()
        lock.lock()
        if stopped {
            lock.unlock()
            Darwin.close(fd)
            throw IDisplayCaptureError("speaker audio relay stopped")
        }
        if socketFD >= 0 {
            let current = socketFD
            lock.unlock()
            Darwin.close(fd)
            return current
        }
        socketFD = fd
        lock.unlock()
        if let peer {
            print("iDisplay Helper: iDisplay Audio connected to \(peer)")
        }
        return fd
    }

    static func blockHeader(sequence: UInt64, ptsNanos: UInt64, frameCount: Int) -> [UInt8] {
        precondition(frameCount > 0 && frameCount <= Int(UInt32.max))

        // IDisplayWire.h owns the layout; the worker decodes with its twin.
        var record = ids_audio_header(
            sequence: sequence,
            pts_nanos: ptsNanos,
            frame_count: UInt32(frameCount),
            sample_rate: applianceAudioSampleRate,
            channels: iDisplayAudioChannels,
            format: applianceAudioFormatS16LE
        )
        var header = [UInt8](repeating: 0, count: Int(IDS_AUDIO_HEADER_SIZE))
        ids_audio_header_encode(&header, &record)
        return header
    }

    private static func sendAll(fd: Int32, bytes: [UInt8], label: String) throws {
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                return
            }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if sent < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw IDisplayCaptureError(
                        "\(label) send() failed: " + String(cString: strerror(errno))
                    )
                }
                if sent == 0 {
                    throw IDisplayCaptureError("\(label) send() returned zero")
                }
                offset += sent
            }
        }
    }
}
