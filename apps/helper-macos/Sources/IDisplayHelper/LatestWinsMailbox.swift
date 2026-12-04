import Foundation

/// Holds the newest value for a consumer that is slower than its producer:
/// a slider dragged faster than the iMac answers. A value offered before the
/// previous one was taken replaces it.
///
/// One drain runs at a time. `offer` tells its caller when to start one, and
/// the drain is a loop over `take` until it returns nil:
///
///     if mailbox.offer(value) {
///         queue.async { while let next = mailbox.take() { send(next) } }
///     }
final class LatestWinsMailbox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Value?
    private var draining = false

    /// Stores `value`. True when no drain is running: the caller starts one.
    func offer(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending = value
        if draining { return false }
        draining = true
        return true
    }

    /// The value to send next. Nil ends the drain; the offer after that
    /// starts a new one.
    func take() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        guard let value = pending else {
            draining = false
            return nil
        }
        pending = nil
        return value
    }
}
