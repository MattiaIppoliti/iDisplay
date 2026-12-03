import AppKit
import CoreGraphics
import Foundation
import IDisplayWire

final class RemoteKeyboard {
    private let lock = NSLock()
    private let keyboardSource = CGEventSource(stateID: .privateState)
    private var pressedKeys: Set<CGKeyCode> = []
    private var media: Set<CGKeyCode> = []
    private var enabled = false

    private var stopped = false

    func setEnabled(_ value: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, enabled != value else { return false }
        enabled = value
        if !value { releaseKeyboardLocked() }
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        enabled = false
        releaseKeyboardLocked()
    }

    func receive(_ payload: Data) -> Bool {
        guard let (action, key, modifiers) = MacReceiverWire.keyboardPayload(payload) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return false }
        if action == IDS_KEY_RELEASE_ALL {
            releaseKeyboardLocked()
            return true
        }
        if action >= IDS_MEDIA_DOWN {
            if action == IDS_MEDIA_DOWN { media.insert(key) } else if media.remove(key) == nil { return false }
            return Self.postMediaKey(Int(key), down: action == IDS_MEDIA_DOWN)
        }
        let down = action != IDS_KEY_UP
        guard let event = CGEvent(keyboardEventSource: keyboardSource, virtualKey: key, keyDown: down)
        else { return false }
        if action == IDS_KEY_REPEAT && !pressedKeys.contains(key) { return false }
        if down {
            pressedKeys.insert(key)
        } else if pressedKeys.remove(key) == nil {
            return true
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
        event.setIntegerValueField(.keyboardEventAutorepeat, value: action == IDS_KEY_REPEAT ? 1 : 0)
        event.post(tap: .cghidEventTap)
        return true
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

    private func releaseKeyboardLocked() {
        for key in pressedKeys {
            let event = CGEvent(keyboardEventSource: keyboardSource, virtualKey: key, keyDown: false)
            if (0x36...0x3E).contains(key) { event?.type = .flagsChanged }
            event?.flags = []
            event?.post(tap: .cghidEventTap)
        }
        pressedKeys.removeAll()
        for key in media { Self.postMediaKey(Int(key), down: false) }
        media.removeAll()
    }
}
