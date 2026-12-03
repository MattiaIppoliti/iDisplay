import Foundation
import Network

/// The signed camera extension listens in the app group only while a macOS
/// client is using its camera. Keep one JPEG in flight to avoid buffering video.
final class IDisplayCameraRelay: @unchecked Sendable {
    private let path: String
    private let request: (Bool) -> Void
    private let queue = DispatchQueue(label: "iDisplay camera relay")
    private var socket: NWConnection?
    private var ready = false
    private var sending = false
    private let enqueueGate = DispatchSemaphore(value: 1)
    private var stopped = false

    init?(request: @escaping (Bool) -> Void) {
        guard let executable = Bundle.main.executableURL else { return nil }
        let app = Bundle(url: executable
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
        guard let group = app?.object(forInfoDictionaryKey: "IDisplayCameraAppGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        path = container.appendingPathComponent("cam.sock").path
        self.request = request
    }

    func poll() {
        queue.async { [self] in
            guard !stopped, socket == nil else { return }
            let candidate = NWConnection(to: .unix(path: path), using: .tcp)
            socket = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.socket === candidate else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.request(true)
                    candidate.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak candidate] _, _, _, _ in
                        guard let self, let candidate, self.socket === candidate else { return }
                        self.disconnect()
                    }
                case .failed, .cancelled, .waiting:
                    self.disconnect()
                default: break
                }
            }
            candidate.start(queue: queue)
        }
    }

    func send(_ jpeg: Data) {
        guard enqueueGate.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            enqueueGate.signal()
            guard ready, !sending, let socket else { return }
            sending = true
            var length = UInt32(jpeg.count).bigEndian
            var frame = withUnsafeBytes(of: &length) { Data($0) }
            frame.append(jpeg)
            socket.send(content: frame, completion: .contentProcessed { [weak self, weak socket] error in
                guard let self, let socket, self.socket === socket else { return }
                self.sending = false
                if error != nil { self.disconnect() }
            })
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            disconnect()
        }
    }

    private func disconnect() {
        let socket = self.socket
        self.socket = nil
        socket?.cancel()
        if ready { request(false) }
        ready = false
        sending = false
    }
}
