import Darwin
import Foundation
import IDisplayWire

public enum WirePorts {
    public static let control = UInt16(IDS_CONTROL_PORT)
    public static let audio = UInt16(IDS_AUDIO_PORT)
}

public struct IDisplayTransportEndpoint: Equatable {
    public let host: String
    public let port: String

    public init(target: String, portOverride: UInt16? = nil) throws {
        guard target.hasPrefix("["),
              let closingBracket = target.firstIndex(of: "]") else {
            throw Self.invalid(target)
        }
        let separator = target.index(after: closingBracket)
        guard separator < target.endIndex,
              target[separator] == ":" else {
            throw Self.invalid(target)
        }

        let host = String(
            target[target.index(after: target.startIndex)..<closingBracket]
        )
        let portText = String(target[target.index(after: separator)...])
        guard host.contains(":"),
              let port = UInt16(portText) else {
            throw Self.invalid(target)
        }

        self.host = host
        self.port = String(portOverride ?? port)
    }

    private static func invalid(_ target: String) -> IDisplayCaptureError {
        IDisplayCaptureError(
            "invalid transport target \(target); expected [IPv6%scope]:PORT"
        )
    }
}

public enum LinkSocket {
    public enum Profile { case video, audio, control, macReceiver }

    public static func open(_ endpoint: IDisplayTransportEndpoint, profile: Profile) throws -> Int32 {
        let target = "[\(endpoint.host)]:\(endpoint.port)"

        var hints = addrinfo()
        hints.ai_family = AF_INET6
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        hints.ai_flags = AI_NUMERICSERV

        var addresses: UnsafeMutablePointer<addrinfo>?
        let resolveResult = endpoint.host.withCString { host in
            endpoint.port.withCString { port in
                getaddrinfo(host, port, &hints, &addresses)
            }
        }
        guard resolveResult == 0 else {
            throw IDisplayCaptureError(
                "resolve(\(target)) failed: " +
                String(cString: gai_strerror(resolveResult))
            )
        }
        defer {
            if let addresses {
                freeaddrinfo(addresses)
            }
        }

        var address = addresses
        var lastError: IDisplayCaptureError?
        while let candidate = address {
            let info = candidate.pointee
            let fd = Darwin.socket(
                info.ai_family,
                info.ai_socktype,
                info.ai_protocol
            )
            if fd < 0 {
                lastError = IDisplayCaptureError(
                    "socket() failed: \(String(cString: strerror(errno)))"
                )
                address = info.ai_next
                continue
            }

            do {
                try configure(fd, profile: profile)
                guard let socketAddress = info.ai_addr else {
                    throw IDisplayCaptureError(
                        "resolved transport target has no socket address"
                    )
                }
                try connectSocket(
                    fd,
                    to: socketAddress,
                    length: info.ai_addrlen,
                    target: target
                )
                return fd
            } catch let error as IDisplayCaptureError {
                lastError = error
                Darwin.close(fd)
            } catch {
                lastError = IDisplayCaptureError(String(describing: error))
                Darwin.close(fd)
            }

            address = info.ai_next
        }

        throw lastError ?? IDisplayCaptureError(
            "resolve(\(target)) returned no usable addresses"
        )
    }

    public static func configure(_ fd: Int32, profile: Profile) throws {
        var service = profile == .control ? NET_SERVICE_TYPE_RD : NET_SERVICE_TYPE_RV
        _ = setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, socklen_t(MemoryLayout<Int32>.size))
        if profile == .macReceiver {
            var bytes: Int32 = 128 * 1024
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bytes, socklen_t(MemoryLayout<Int32>.size))
        }
        var on: Int32 = 1
        guard setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw IDisplayCaptureError("TCP_NODELAY failed: " + String(cString: strerror(errno)))
        }
        if profile == .control {
            var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw IDisplayCaptureError("SO_RCVTIMEO failed: " + String(cString: strerror(errno)))
            }
        }
        var noSigPipe: Int32 = 1
        guard setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0 else {
            throw IDisplayCaptureError(
                "setsockopt(SO_NOSIGPIPE) failed: " +
                String(cString: strerror(errno))
            )
        }

        var sendTimeout = profile == .audio ? timeval(tv_sec: 0, tv_usec: 100_000) : timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &sendTimeout,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 else {
            throw IDisplayCaptureError(
                "setsockopt(SO_SNDTIMEO) failed: " +
                String(cString: strerror(errno))
            )
        }
    }

    public static func connectSocket(
        _ fd: Int32,
        to address: UnsafePointer<sockaddr>,
        length: socklen_t,
        target: String,
        timeout: TimeInterval = 1
    ) throws {
        let originalFlags = fcntl(fd, F_GETFL)
        guard originalFlags >= 0 else {
            throw IDisplayCaptureError(
                "fcntl(F_GETFL) failed: \(String(cString: strerror(errno)))"
            )
        }

        guard fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
            throw IDisplayCaptureError(
                "fcntl(F_SETFL, O_NONBLOCK) failed: " +
                String(cString: strerror(errno))
            )
        }

        let connectResult = Darwin.connect(fd, address, length)
        if connectResult != 0 {
            guard errno == EINPROGRESS else {
                throw IDisplayCaptureError(
                    "connect(\(target)) failed: " +
                    String(cString: strerror(errno))
                )
            }

            var descriptor = pollfd(
                fd: fd,
                events: Int16(POLLOUT),
                revents: 0
            )
            var pollResult: Int32
            repeat {
                pollResult = Darwin.poll(&descriptor, 1, Int32(clamping: Int(timeout * 1000)))
            } while pollResult < 0 && errno == EINTR

            guard pollResult > 0 else {
                let message = pollResult == 0
                    ? "timed out after \(timeout) s"
                    : String(cString: strerror(errno))
                throw IDisplayCaptureError(
                    "connect(\(target)) failed: \(message)"
                )
            }

            var socketError: Int32 = 0
            var socketErrorLength = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(
                fd,
                SOL_SOCKET,
                SO_ERROR,
                &socketError,
                &socketErrorLength
            ) == 0 else {
                throw IDisplayCaptureError(
                    "getsockopt(SO_ERROR) failed: " +
                    String(cString: strerror(errno))
                )
            }

            guard socketError == 0 else {
                throw IDisplayCaptureError(
                    "connect(\(target)) failed: " +
                    String(cString: strerror(socketError))
                )
            }
        }

        guard fcntl(fd, F_SETFL, originalFlags) == 0 else {
            throw IDisplayCaptureError(
                "failed to restore socket flags: " +
                String(cString: strerror(errno))
            )
        }
    }
}
