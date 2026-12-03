import CoreGraphics
import Testing
@testable import IDisplayHelper

struct RemoteKeyboardStateTests {
    private typealias Event = RemoteKeyboardState.Event

    private func key(_ action: MacReceiverKeyEvent.Action, _ code: CGKeyCode, modifiers: UInt8 = 0) -> MacReceiverKeyEvent {
        MacReceiverKeyEvent(action: action, key: code, modifiers: modifiers)
    }

    /// A keyboard that is switched on, the way a session leaves it.
    private func enabledKeyboard() -> RemoteKeyboardState {
        var keyboard = RemoteKeyboardState()
        _ = keyboard.setEnabled(true)
        return keyboard
    }

    @Test func nothingIsForwardedUntilTheKeyboardIsEnabled() {
        var keyboard = RemoteKeyboardState()
        #expect(keyboard.receive(key(.down, 0)) == .rejected)
        #expect(keyboard.receive(key(.mediaDown, 16)) == .rejected)
        #expect(keyboard.receive(key(.releaseAll, 0)) == .rejected)
        // The rejected down left nothing to release.
        #expect(keyboard.setEnabled(true) == [])
        #expect(keyboard.receive(key(.up, 0)) == .swallowed)
    }

    @Test func downThenUpPostsBothWithTheirModifiers() {
        var keyboard = enabledKeyboard()
        #expect(keyboard.receive(key(.down, 0, modifiers: 1))
            == .post(.key(0, down: true, modifiers: 1, isRepeat: false)))
        #expect(keyboard.receive(key(.up, 0, modifiers: 1))
            == .post(.key(0, down: false, modifiers: 1, isRepeat: false)))
    }

    @Test func aRepeatNeedsItsKeyDown() {
        var keyboard = enabledKeyboard()
        #expect(keyboard.receive(key(.repeat, 0x31)) == .rejected)
        _ = keyboard.receive(key(.down, 0x31))
        #expect(keyboard.receive(key(.repeat, 0x31, modifiers: 2))
            == .post(.key(0x31, down: true, modifiers: 2, isRepeat: true)))
        _ = keyboard.receive(key(.up, 0x31))
        #expect(keyboard.receive(key(.repeat, 0x31)) == .rejected)
    }

    /// The receiver is acknowledged, but macOS sees no stray key up.
    @Test func anUpForAKeyThatIsNotDownIsSwallowed() {
        var keyboard = enabledKeyboard()
        #expect(keyboard.receive(key(.up, 0x24)) == .swallowed)
        _ = keyboard.receive(key(.down, 0x24))
        _ = keyboard.receive(key(.up, 0x24))
        #expect(keyboard.receive(key(.up, 0x24)) == .swallowed)
    }

    @Test func aSecondDownForAHeldKeyIsPostedAgain() {
        var keyboard = enabledKeyboard()
        _ = keyboard.receive(key(.down, 0x24))
        #expect(keyboard.receive(key(.down, 0x24))
            == .post(.key(0x24, down: true, modifiers: 0, isRepeat: false)))
        // It is still one held key: one up releases it.
        _ = keyboard.receive(key(.up, 0x24))
        #expect(keyboard.receive(key(.up, 0x24)) == .swallowed)
    }

    @Test func aMediaUpNeedsItsDown() {
        var keyboard = enabledKeyboard()
        #expect(keyboard.receive(key(.mediaUp, 16)) == .rejected)
        #expect(keyboard.receive(key(.mediaDown, 16)) == .post(.media(16, down: true)))
        #expect(keyboard.receive(key(.mediaUp, 16)) == .post(.media(16, down: false)))
        #expect(keyboard.receive(key(.mediaUp, 16)) == .rejected)
    }

    /// Key code 16 as a key and NX_KEYTYPE 16 as a media key are tracked apart.
    @Test func keysAndMediaKeysDoNotShareState() {
        var keyboard = enabledKeyboard()
        _ = keyboard.receive(key(.down, 16))
        #expect(keyboard.receive(key(.mediaUp, 16)) == .rejected)
        _ = keyboard.receive(key(.mediaDown, 16))
        #expect(keyboard.receive(key(.up, 16)) == .post(.key(16, down: false, modifiers: 0, isRepeat: false)))
        #expect(keyboard.receive(key(.mediaUp, 16)) == .post(.media(16, down: false)))
    }

    @Test func releaseAllLiftsEveryHeldKeyWithoutModifiers() {
        var keyboard = enabledKeyboard()
        _ = keyboard.receive(key(.down, 0x38, modifiers: 1))
        _ = keyboard.receive(key(.down, 0, modifiers: 1))
        _ = keyboard.receive(key(.mediaDown, 16))
        #expect(keyboard.receive(key(.releaseAll, 0)) == .releaseAll([
            .key(0, down: false, modifiers: 0, isRepeat: false),
            .key(0x38, down: false, modifiers: 0, isRepeat: false),
            .media(16, down: false),
        ]))
        // Everything is up now.
        #expect(keyboard.receive(key(.releaseAll, 0)) == .releaseAll([]))
        #expect(keyboard.receive(key(.up, 0)) == .swallowed)
        #expect(keyboard.receive(key(.mediaUp, 16)) == .rejected)
    }

    @Test func disablingReleasesHeldKeysAndReportsTheChange() {
        var keyboard = RemoteKeyboardState()
        // Already off: no change.
        #expect(keyboard.setEnabled(false) == nil)
        #expect(keyboard.setEnabled(true) == [])
        #expect(keyboard.setEnabled(true) == nil)
        _ = keyboard.receive(key(.down, 0x24))
        _ = keyboard.receive(key(.mediaDown, 7))
        #expect(keyboard.setEnabled(false) == [
            .key(0x24, down: false, modifiers: 0, isRepeat: false),
            .media(7, down: false),
        ])
        #expect(keyboard.receive(key(.down, 0x24)) == .rejected)
    }

    @Test func stopReleasesEverythingAndCannotBeUndone() {
        var keyboard = enabledKeyboard()
        _ = keyboard.receive(key(.down, 0x37, modifiers: 8))
        _ = keyboard.receive(key(.mediaDown, 0))
        #expect(keyboard.stop() == [
            .key(0x37, down: false, modifiers: 0, isRepeat: false),
            .media(0, down: false),
        ])
        #expect(keyboard.stop() == [])
        #expect(keyboard.setEnabled(true) == nil)
        #expect(keyboard.receive(key(.down, 0)) == .rejected)
    }
}
