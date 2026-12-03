import AppKit
import CoreGraphics
import Foundation

/// Posts the receiver's key events to macOS. `RemoteKeyboardState` decides
/// what each event means; this class owns the lock and the posting.
final class RemoteKeyboard {
    private let lock = NSLock()
    private let keyboardSource = CGEventSource(stateID: .privateState)
    private var state = RemoteKeyboardState()

    func setEnabled(_ value: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let releases = state.setEnabled(value) else { return false }
        releases.forEach { post($0) }
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        state.stop().forEach { post($0) }
    }

    /// Returns true when the event took effect, which is what a stamped key
    /// press is acknowledged for.
    func receive(_ input: MacReceiverKeyEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let before = state
        switch state.receive(input) {
        case .rejected:
            return false
        case .swallowed:
            return true
        case .releaseAll(let releases):
            releases.forEach { post($0) }
            return true
        case .post(let event):
            if post(event) { return true }
            // A key event that could not be built leaves the key state as
            // it was. A media key keeps its state either way.
            if case .key = event { state = before }
            return false
        }
    }

    @discardableResult
    private func post(_ event: RemoteKeyboardState.Event) -> Bool {
        switch event {
        case .media(let key, let down):
            return Self.postMediaKey(Int(key), down: down)
        case .key(let key, let down, let modifiers, let isRepeat):
            guard let event = CGEvent(keyboardEventSource: keyboardSource, virtualKey: key, keyDown: down)
            else { return false }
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
            event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
            event.post(tap: .cghidEventTap)
            return true
        }
    }

    /// Volume, brightness and playback keys reach macOS as system-defined
    /// events, not key presses.
    @discardableResult
    private static func postMediaKey(_ key: Int, down: Bool) -> Bool {
        let state = down ? 0xA : 0xB
        let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,
            data1: (key << 16) | (state << 8),
            data2: -1
        )
        guard let cgEvent = event?.cgEvent else { return false }
        cgEvent.post(tap: .cghidEventTap)
        return true
    }
}
