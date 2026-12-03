import CoreGraphics

/// Which keys the receiver's keyboard holds down, and what each incoming
/// event means given that. Pure: it says what to post and `RemoteKeyboard`
/// posts it, so the rules can be tested without sending events to macOS.
struct RemoteKeyboardState {
    /// One event for macOS.
    enum Event: Equatable {
        /// A virtual key going down or up. `modifiers` uses the wire bits
        /// (Shift, Control, Option, Command, Caps Lock from bit 0).
        case key(CGKeyCode, down: Bool, modifiers: UInt8, isRepeat: Bool)
        /// A media key (an NX_KEYTYPE) going down or up.
        case media(CGKeyCode, down: Bool)
    }

    /// What to do with one received event. Only an event that took effect
    /// is acknowledged to the receiver.
    enum Step: Equatable {
        /// Do nothing and do not acknowledge.
        case rejected
        /// Acknowledge without posting.
        case swallowed
        /// Post this; acknowledge if posting worked.
        case post(Event)
        /// Post every release, then acknowledge.
        case releaseAll([Event])
    }

    private var pressedKeys: Set<CGKeyCode> = []
    private var pressedMedia: Set<CGKeyCode> = []
    private var enabled = false
    private var stopped = false

    /// Returns nil when nothing changed: the keyboard was already in that
    /// state, or it was stopped. Otherwise the releases to post, which are
    /// empty when switching on.
    mutating func setEnabled(_ value: Bool) -> [Event]? {
        guard !stopped, enabled != value else { return nil }
        enabled = value
        return value ? [] : releaseAll()
    }

    /// Ends forwarding for good and returns the releases to post, so no key
    /// stays down on the Mac after the receiver is gone.
    mutating func stop() -> [Event] {
        stopped = true
        enabled = false
        return releaseAll()
    }

    mutating func receive(_ input: MacReceiverKeyEvent) -> Step {
        guard enabled else { return .rejected }
        switch input.action {
        case .releaseAll:
            return .releaseAll(releaseAll())
        case .mediaDown:
            pressedMedia.insert(input.key)
            return .post(.media(input.key, down: true))
        case .mediaUp:
            // An up without its down would toggle the key on the Mac.
            guard pressedMedia.remove(input.key) != nil else { return .rejected }
            return .post(.media(input.key, down: false))
        case .repeat:
            // The down was lost or came before forwarding was on.
            guard pressedKeys.contains(input.key) else { return .rejected }
            return .post(.key(input.key, down: true, modifiers: input.modifiers, isRepeat: true))
        case .down:
            pressedKeys.insert(input.key)
            return .post(.key(input.key, down: true, modifiers: input.modifiers, isRepeat: false))
        case .up:
            // The receiver still gets its acknowledgment: the key is up on
            // both sides, which is what it asked for.
            guard pressedKeys.remove(input.key) != nil else { return .swallowed }
            return .post(.key(input.key, down: false, modifiers: input.modifiers, isRepeat: false))
        }
    }

    /// Keys first, then media keys, each in key code order.
    private mutating func releaseAll() -> [Event] {
        let events = pressedKeys.sorted().map { Event.key($0, down: false, modifiers: 0, isRepeat: false) }
            + pressedMedia.sorted().map { Event.media($0, down: false) }
        pressedKeys.removeAll()
        pressedMedia.removeAll()
        return events
    }
}
