import Darwin
import Foundation
import IDisplayCapture

/// Hands the receiver's microphone to the iDisplay Audio driver. The driver
/// connects to a local stream socket and reads 48 kHz stereo float frames;
/// the receiver sends the same rate as signed 16-bit.
final class IDisplayMicrophoneRelay {
    static let socketPath = "/tmp/idisplay-audio-mic.sock"

    /// Whether one driver connection wants the microphone right now. The
    /// driver writes a 1 while a client reads the iDisplay input; times are
    /// seconds of system uptime.
    struct Demand: Equatable {
        /// A driver that stops signalling counts as idle after this long.
        static let holdTime: TimeInterval = 1.5
        /// How long a driver that never signals gets before it is treated
        /// as an older one.
        static let legacyGrace: TimeInterval = 0.25

        let connectedAt: TimeInterval
        var lastDemand: TimeInterval?

        /// Records what one read from the driver's socket returned.
        mutating func note(received bytes: ArraySlice<UInt8>, now: TimeInterval) {
            if bytes.contains(1) { lastDemand = now }
        }

        func isRequested(now: TimeInterval, allowLegacyDriver: Bool) -> Bool {
            if let lastDemand {
                return now - lastDemand < Self.holdTime
            }
            // Older drivers connect without sending demand. Keep their default-input behavior.
            return allowLegacyDriver && now - connectedAt >= Self.legacyGrace
        }
    }

    private struct Client {
        let fd: Int32
        var demand: Demand
    }

    private let driverUID = getpwnam("_coreaudiod")?.pointee.pw_uid
    private let listenFD: Int32
    private let lock = NSLock()
    private var clients: [Client] = []
    private var acceptSource: DispatchSourceRead?

    init() throws {
        unlink(Self.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IDisplayCaptureError("microphone socket: \(String(cString: strerror(errno)))")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(Self.socketPath.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in path.prefix(raw.count - 1).enumerated() {
                raw[index] = UInt8(bitPattern: byte)
            }
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // coreaudiod's driver service runs as another user.
        guard bound == 0, chmod(Self.socketPath, 0o666) == 0, listen(fd, 4) == 0 else {
            let message = String(cString: strerror(errno))
            Darwin.close(fd)
            throw IDisplayCaptureError("microphone socket: \(message)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd

        let source = DispatchSource.makeReadSource(
            fileDescriptor: fd,
            queue: DispatchQueue(label: "com.mattiaippoliti.idisplay.helper.microphone")
        )
        source.setEventHandler { [weak self] in self?.acceptClients() }
        source.setCancelHandler { Darwin.close(fd) }
        acceptSource = source
        source.resume()
    }

    deinit {
        stop()
    }

    func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        let open = clients
        clients = []
        lock.unlock()
        guard let source else { return }
        source.cancel()
        open.forEach { _ = Darwin.close($0.fd) }
        unlink(Self.socketPath)
    }

    private func acceptClients() {
        while true {
            lock.lock()
            defer { lock.unlock() }
            guard acceptSource != nil else { return }
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == 0 || uid == driverUID else {
                Darwin.close(client)
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var buffer: Int32 = 8 * 1024 // about 21 ms of float stereo
            setsockopt(client, SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            clients.append(Client(fd: client, demand: Demand(connectedAt: ProcessInfo.processInfo.systemUptime)))
            print("iDisplay Helper: microphone driver connected")
        }
    }

    func inputIsRequested(allowLegacyDriver: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        var active: [Client] = []
        var requested = false
        var demand = [UInt8](repeating: 0, count: 32)
        for var client in clients {
            let count = demand.withUnsafeMutableBytes { recv(client.fd, $0.baseAddress, $0.count, 0) }
            if count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR) {
                Darwin.close(client.fd)
                continue
            }
            if count > 0 {
                client.demand.note(received: demand.prefix(count), now: now)
            }
            requested = requested || client.demand.isRequested(now: now, allowLegacyDriver: allowLegacyDriver)
            active.append(client)
        }
        clients = active
        return requested
    }

    /// `pcm` is interleaved stereo Int16, little-endian.
    func write(s16 pcm: Data) {
        guard let floats = IDisplayPCM.floats(fromS16LE: pcm) else { return }
        lock.lock()
        defer { lock.unlock() }
        clients.removeAll { client in
            let count = floats.count * MemoryLayout<Float32>.size
            let sent = floats.withUnsafeBytes { send(client.fd, $0.baseAddress, count, 0) }
            // A full socket means the driver is not reading right now: drop
            // this chunk instead of building latency.
            if sent == count || (sent < 0 && errno == EAGAIN) { return false }
            // A partial write would leave the stream off a frame boundary;
            // closing makes the driver reconnect and start clean.
            Darwin.close(client.fd)
            return true
        }
    }
}
