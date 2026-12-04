import AppKit
import Foundation
import IDisplayWire
import Testing
@testable import IDisplayHelper

/// Header bytes written out by hand, followed by the JSON text exactly as it
/// must appear on the wire. Only concatenates, so the expectation never comes
/// from the code under test.
private func wire(_ header: [UInt8], _ json: String) -> Data {
    Data(header) + Data(json.utf8)
}

/// Golden bytes for every message the sender emits. There is no receiver
/// hardware in CI, so these literals are what keeps the wire format fixed.
struct MacReceiverOutboundTests {
    @Test func hello() {
        let extended = MacReceiverOutbound.hello(MacReceiverOutbound.Hello(
            senderName: "Studio",
            uiLanguage: "it",
            supportsProbes: true,
            captureSource: .extended,
            codec: .hevc,
            captureWidth: 5120,
            captureHeight: 2880
        ))
        #expect(extended.packet == wire(
            [0, 0, 0, 205, 0x10],
            #"{"captureHeight":2880,"capturePreset":"iDisplay","captureSource":"extended","captureWidth":5120,"codec":"hevc","senderName":"Studio","supportsKeyframeRequest":true,"supportsProbes":true,"uiLanguage":"it"}"#
        ))

        let mirrored = MacReceiverOutbound.hello(MacReceiverOutbound.Hello(
            senderName: "Mac",
            uiLanguage: "en",
            supportsProbes: false,
            captureSource: .mirror,
            codec: .h264,
            captureWidth: 2048,
            captureHeight: 1152
        ))
        #expect(mirrored.packet == wire(
            [0, 0, 0, 201, 0x10],
            #"{"captureHeight":1152,"capturePreset":"iDisplay","captureSource":"mirror","captureWidth":2048,"codec":"h264","senderName":"Mac","supportsKeyframeRequest":true,"supportsProbes":false,"uiLanguage":"en"}"#
        ))
    }

    @Test func cursor() {
        func packet(_ state: HelperCursorRelay.State) -> Data {
            MacReceiverOutbound.cursor(state).packet
        }
        let visible = HelperCursorRelay.State(
            x: 399, y: 40, width: 10240, height: 5760, visible: true, type: 2, large: false
        )
        #expect(packet(visible) == wire(
            [0, 0, 0, 83, 0x32],
            #"{"height":5760,"large":false,"type":2,"visible":true,"width":10240,"x":399,"y":40}"#
        ))
        let hidden = HelperCursorRelay.State(
            x: 0, y: 0, width: 1, height: 1, visible: false, type: 0, large: true
        )
        #expect(packet(hidden) == wire(
            [0, 0, 0, 73, 0x32],
            #"{"height":1,"large":true,"type":0,"visible":false,"width":1,"x":0,"y":0}"#
        ))
    }

    @Test func heartbeat() {
        let packet = MacReceiverOutbound.heartbeat(milliseconds: 1_764_788_400_123).packet
        #expect(packet == wire([0, 0, 0, 28, 0x30], #"{"timestamp":1764788400123}"#))
    }

    @Test func teardown() {
        func packet(_ reason: String?) -> Data {
            MacReceiverOutbound.teardown(reason: reason).packet
        }
        #expect(packet("asleep") == wire([0, 0, 0, 20, 0x31], #"{"reason":"asleep"}"#))
        #expect(packet("capture_failed") == wire([0, 0, 0, 28, 0x31], #"{"reason":"capture_failed"}"#))
        // A settings-change restart sends no reason; the receiver gets "".
        #expect(packet(nil) == wire([0, 0, 0, 14, 0x31], #"{"reason":""}"#))
    }

    @Test func inputControl() {
        func packet(_ enabled: Bool) -> Data {
            MacReceiverOutbound.inputControl(keyboard: enabled).packet
        }
        #expect(packet(true) == wire([0, 0, 0, 24, 0x34], #"{"mode":"keyboardOnly"}"#))
        #expect(packet(false) == wire([0, 0, 0, 15, 0x34], #"{"mode":"off"}"#))
    }

    @Test func micControl() {
        func packet(_ enabled: Bool) -> Data {
            MacReceiverOutbound.micControl(enabled: enabled).packet
        }
        #expect(packet(true) == wire([0, 0, 0, 17, 0x3A], #"{"enabled":true}"#))
        #expect(packet(false) == wire([0, 0, 0, 18, 0x3A], #"{"enabled":false}"#))
    }

    @Test func cameraControl() {
        func packet(_ enabled: Bool) -> Data {
            MacReceiverOutbound.cameraControl(enabled: enabled).packet
        }
        #expect(Array(packet(true)) == [0, 0, 0, 2, 0x43, 1])
        #expect(Array(packet(false)) == [0, 0, 0, 2, 0x43, 0])
    }

    @Test func volume() {
        func packet(_ level: Float) -> Data {
            MacReceiverOutbound.volume(level: level).packet
        }
        #expect(packet(0.5) == wire([0, 0, 0, 14, 0x37], #"{"level":0.5}"#))
        #expect(packet(0) == wire([0, 0, 0, 12, 0x37], #"{"level":0}"#))
        #expect(packet(1) == wire([0, 0, 0, 12, 0x37], #"{"level":1}"#))
        // The level is a Float widened to Double, so 0.3 carries the Float's
        // rounding error onto the wire.
        #expect(packet(0.3) == wire([0, 0, 0, 30, 0x37], #"{"level":0.30000001192092896}"#))
    }

    @Test func brightness() {
        #expect(MacReceiverOutbound.brightness(level: 0.25).packet == wire([0, 0, 0, 15, 0x35], #"{"level":0.25}"#))
        #expect(MacReceiverOutbound.brightness(level: 1.4).packet == wire([0, 0, 0, 12, 0x35], #"{"level":1}"#))
        #expect(MacReceiverOutbound.brightness(level: -1).packet == wire([0, 0, 0, 12, 0x35], #"{"level":0}"#))
    }

    /// The receiver's parser (sender_messages.c) reads each field on its
    /// own, so Night Shift goes out without a True Tone field.
    @Test func nightShift() {
        #expect(MacReceiverOutbound.nightShift(true).packet == wire([0, 0, 0, 20, 0x38], #"{"nightShift":true}"#))
        #expect(MacReceiverOutbound.nightShift(false).packet == wire([0, 0, 0, 21, 0x38], #"{"nightShift":false}"#))
    }

    @Test func probe() {
        let packet = MacReceiverOutbound.probe(target: .frame, stamp: 0x0102_0304).packet
        #expect(Array(packet) == [0, 0, 0, 6, 0x3E, 0x21, 1, 2, 3, 4])
        let audio = MacReceiverOutbound.probe(target: .audioFrame, stamp: 7).packet
        #expect(Array(audio) == [0, 0, 0, 6, 0x3E, 0x23, 0, 0, 0, 7])
    }

    @Test func keyboardProbeAck() {
        // What the reader thread answers a stamped keyboard packet with.
        let packet = MacReceiverOutbound.probeAck(target: .keyboardEvent, stamp: 0xAABB_CCDD).packet
        #expect(Array(packet) == [0, 0, 0, 6, 0x3F, 0x39, 0xAA, 0xBB, 0xCC, 0xDD])
    }

    @Test func parameterSets() {
        let hevc = MacReceiverOutbound.parameterSets(codec: .hevc, sets: [Data([1, 2]), Data([3])]).packet
        #expect(Array(hevc) == [0, 0, 0, 14, 0x20, 2, 2, 0, 0, 0, 2, 1, 2, 0, 0, 0, 1, 3])
        let h264 = MacReceiverOutbound.parameterSets(codec: .h264, sets: [Data([0x67])]).packet
        #expect(Array(h264) == [0, 0, 0, 8, 0x20, 1, 1, 0, 0, 0, 1, 0x67])
    }

    @Test func frame() {
        let packet = MacReceiverOutbound.frame(Data([9, 8, 7])).packet
        #expect(Array(packet) == [0, 0, 0, 4, 0x21, 9, 8, 7])
    }

    @Test func audio() {
        #expect(Array(MacReceiverOutbound.audio(pcm: Data([1, 2, 3, 4]), sequence: nil).packet)
            == [0, 0, 0, 5, 0x23, 1, 2, 3, 4])
        #expect(Array(MacReceiverOutbound.audio(pcm: Data([1, 2, 3, 4]), sequence: 0x0102_0304).packet)
            == [0, 0, 0, 9, 0x41, 1, 2, 3, 4, 1, 2, 3, 4])

        // The same layouts through the queue that assigns the sequence.
        var plain = ReceiverRealtimePackets()
        plain.addPCM(Data([1, 2, 3, 4]), sequenced: false, marker: nil)
        #expect(plain.take().map(Array.init) == [[0, 0, 0, 5, 0x23, 1, 2, 3, 4]])

        var sequenced = ReceiverRealtimePackets()
        sequenced.addPCM(Data([1, 2, 3, 4]), sequenced: true, marker: nil)
        sequenced.addPCM(Data([5, 6, 7, 8]), sequenced: true, marker: nil)
        #expect(sequenced.take().map(Array.init) == [
            [0, 0, 0, 9, 0x41, 0, 0, 0, 0, 1, 2, 3, 4],
            [0, 0, 0, 9, 0x41, 0, 0, 0, 1, 5, 6, 7, 8],
        ])
    }

    @Test func videoSlice() {
        let packet = MacReceiverOutbound.videoSlice(Data([0, 0, 0, 4, 0x21])).packet
        #expect(Array(packet) == [0, 0, 0, 6, 0x3C, 0, 0, 0, 4, 0x21])
    }

    @Test func cursorImage() {
        let image = MacReceiverCursorImage(
            width: 2, height: 1, hotSpotX: 1, hotSpotY: 0, pixelsPerUnitTimes100: 50,
            rgba: [10, 20, 30, 255, 40, 50, 60, 128]
        )
        // Five BE16 fields, then the pixels.
        #expect(Array(MacReceiverOutbound.cursorImage(image).packet) == [
            0, 0, 0, 19, 0x3D,
            0, 2, 0, 1, 0, 1, 0, 0, 0, 50,
            10, 20, 30, 255, 40, 50, 60, 128,
        ])
        // Sizes above 255 use the high byte.
        let wide = MacReceiverCursorImage(
            width: 0x0102, height: 0x0304, hotSpotX: 0x0506, hotSpotY: 0x0708,
            pixelsPerUnitTimes100: 0x090A, rgba: []
        )
        #expect(Array(MacReceiverOutbound.cursorImage(wide).packet)
            == [0, 0, 0, 11, 0x3D, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
    }

    @MainActor @Test func cursorImageDrawnFromAnNSCursor() throws {
        // A 4x2 point opaque red cursor with its hot spot at (1, 1). At the
        // default pointer size it is drawn at 2x: 8x4 pixels, hot spot (2, 2),
        // and 2 px per point / 4 units per point * 100 = 50.
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 16, bitsPerPixel: 32
        ))
        let pixels = try #require(bitmap.bitmapData)
        for index in 0..<8 {
            pixels[index * 4] = 255
            pixels[index * 4 + 1] = 0
            pixels[index * 4 + 2] = 0
            pixels[index * 4 + 3] = 255
        }
        let image = NSImage(size: NSSize(width: 4, height: 2))
        image.addRepresentation(bitmap)
        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: 1, y: 1))

        let drawn = try #require(HelperCursorRelay.image(cursor, size: 1))
        let packet = MacReceiverOutbound.cursorImage(drawn).packet
        #expect(Array(packet.prefix(15)) == [0, 0, 0, 139, 0x3D, 0, 8, 0, 4, 0, 2, 0, 2, 0, 50])
        #expect(packet.count == 143)
        // Opaque pixels keep full alpha through the straight-alpha conversion.
        #expect(stride(from: 18, to: 143, by: 4).allSatisfy { packet[$0] == 255 })
    }
}

struct MacReceiverKeyboardPacketTests {
    /// The receiver builds its packets with ids_keyboard_packet from the
    /// shared C header, so the sender's framing must match it byte for byte.
    @Test func unstampedPacketMatchesTheSharedHeader() {
        var encoded = [UInt8](repeating: 0, count: 12)
        let size = ids_keyboard_packet(&encoded, UInt8(IDS_KEY_DOWN), 0, 1, 0)
        #expect(size == 8)
        #expect(Array(encoded.prefix(size)) == [0, 0, 0, 4, 0x39, 1, 0, 1])
        #expect(Array(MacReceiverWire.packet(.keyboardEvent, Data([1, 0, 1]))) == [0, 0, 0, 4, 0x39, 1, 0, 1])
    }

    @Test func stampedPacketMatchesTheSharedHeader() {
        var encoded = [UInt8](repeating: 0, count: 12)
        let size = ids_keyboard_packet(&encoded, UInt8(IDS_KEY_DOWN), 0, 1, 0x0102_0304)
        #expect(size == 12)
        #expect(encoded == [0, 0, 0, 8, 0x39, 1, 0, 1, 1, 2, 3, 4])
        #expect(
            Array(MacReceiverWire.packet(.keyboardEvent, Data([1, 0, 1, 1, 2, 3, 4])))
                == [0, 0, 0, 8, 0x39, 1, 0, 1, 1, 2, 3, 4]
        )
    }

    @Test func actionValuesMatchTheSharedHeader() {
        #expect(MacReceiverKeyEvent.Action.up.rawValue == 0)
        #expect(MacReceiverKeyEvent.Action.down.rawValue == 1)
        #expect(MacReceiverKeyEvent.Action.repeat.rawValue == 2)
        #expect(MacReceiverKeyEvent.Action.releaseAll.rawValue == 3)
        #expect(MacReceiverKeyEvent.Action.mediaDown.rawValue == 4)
        #expect(MacReceiverKeyEvent.Action.mediaUp.rawValue == 5)
        #expect(IDS_KEY_UP == 0)
        #expect(IDS_KEY_DOWN == 1)
        #expect(IDS_KEY_REPEAT == 2)
        #expect(IDS_KEY_RELEASE_ALL == 3)
        #expect(IDS_MEDIA_DOWN == 4)
        #expect(IDS_MEDIA_UP == 5)
    }
}

/// Decodes one received packet the way the reader thread does.
private func inbound(_ type: UInt8, _ payload: [UInt8], stampedKeyboard: Bool = false) -> MacReceiverInbound {
    MacReceiverInbound(type: type, payload: Data(payload), stampedKeyboard: stampedKeyboard)
}

struct MacReceiverInboundTests {
    private func key(_ action: MacReceiverKeyEvent.Action, _ key: CGKeyCode, _ modifiers: UInt8) -> MacReceiverKeyEvent {
        MacReceiverKeyEvent(action: action, key: key, modifiers: modifiers)
    }

    @Test func keyboardDecodesActionKeyAndModifiers() {
        #expect(inbound(0x39, [1, 0, 1]) == .keyboard(key(.down, 0, 1), stamp: nil))
        #expect(inbound(0x39, [0, 0x24, 0]) == .keyboard(key(.up, 0x24, 0), stamp: nil))
        #expect(inbound(0x39, [2, 0x31, 8]) == .keyboard(key(.repeat, 0x31, 8), stamp: nil))
        #expect(inbound(0x39, [3, 0, 0]) == .keyboard(key(.releaseAll, 0, 0), stamp: nil))
        // Media down carries an NX_KEYTYPE in the key byte.
        #expect(inbound(0x39, [4, 16, 0]) == .keyboard(key(.mediaDown, 16, 0), stamp: nil))
        // The largest values each field accepts.
        #expect(inbound(0x39, [5, 127, 31]) == .keyboard(key(.mediaUp, 127, 31), stamp: nil))
    }

    @Test func keyboardRejectsBadLengthsAndRanges() {
        #expect(inbound(0x39, []) == .ignored)
        #expect(inbound(0x39, [1, 0]) == .ignored)
        #expect(inbound(0x39, [1, 0, 1, 0]) == .ignored)
        #expect(inbound(0x39, [6, 0, 0]) == .ignored)
        #expect(inbound(0x39, [1, 128, 0]) == .ignored)
        #expect(inbound(0x39, [1, 0, 32]) == .ignored)
    }

    @Test func aStampIsReadOnlyWhenProbesWereNegotiated() {
        let stamped: [UInt8] = [1, 0, 1, 1, 2, 3, 4]
        #expect(inbound(0x39, stamped, stampedKeyboard: true) == .keyboard(key(.down, 0, 1), stamp: 0x0102_0304))
        // Without probes a 7-byte payload is a malformed key event.
        #expect(inbound(0x39, stamped) == .ignored)
        // With probes an unstamped key still decodes, and a zero stamp is
        // still a stamp: the reader acknowledges it.
        #expect(inbound(0x39, [1, 0, 1], stampedKeyboard: true) == .keyboard(key(.down, 0, 1), stamp: nil))
        #expect(inbound(0x39, [1, 0, 1, 0, 0, 0, 0], stampedKeyboard: true) == .keyboard(key(.down, 0, 1), stamp: 0))
        // The three key bytes of a stamped packet are validated the same way.
        #expect(inbound(0x39, [6, 0, 1, 1, 2, 3, 4], stampedKeyboard: true) == .ignored)
        #expect(inbound(0x39, [1, 0, 1, 1, 2, 3, 4, 5], stampedKeyboard: true) == .ignored)
    }

    @Test func aStampedPacketFromTheSharedHeaderDecodes() {
        var encoded = [UInt8](repeating: 0, count: 12)
        _ = ids_keyboard_packet(&encoded, UInt8(IDS_KEY_REPEAT), 0x31, 2, 0xDEAD_BEEF)
        #expect(inbound(encoded[4], Array(encoded.dropFirst(5)), stampedKeyboard: true)
            == .keyboard(key(.repeat, 0x31, 2), stamp: 0xDEAD_BEEF))
    }

    /// Written as tb_receiver_send_display_tweaks_if_changed in main.c
    /// writes them.
    @Test func displayTweaksReportThePanel() {
        func report(_ json: String) -> MacReceiverInbound { inbound(0x38, Array(json.utf8)) }
        #expect(report(#"{"nightShift":true,"trueTone":false,"brightness":0.42}"#)
            == .displayTweaks(nightShift: true, brightness: 0.42))
        // A Mac that cannot read its backlight leaves the field out.
        #expect(report(#"{"nightShift":false,"trueTone":true}"#)
            == .displayTweaks(nightShift: false, brightness: nil))
        // JSON true and 1 both arrive as NSNumber; each key takes only its own type.
        #expect(report(#"{"nightShift":1,"brightness":true}"#) == .ignored)
        #expect(report(#"{"nightShift":true,"brightness":1}"#) == .displayTweaks(nightShift: true, brightness: 1))
        #expect(report(#"{"trueTone":true}"#) == .ignored)
        #expect(report("not json") == .ignored)
    }

    @Test func profileSaysWhetherTheReceiverHasNightShift() throws {
        let json = #"{"panelWidth":2560,"panelHeight":1600,"supportsNightShift":true}"#
        let profile = try JSONDecoder().decode(MacReceiverDisplayProfile.self, from: Data(json.utf8))
        #expect(profile.supportsNightShift == true)
        let old = try JSONDecoder().decode(
            MacReceiverDisplayProfile.self, from: Data(#"{"panelWidth":2560,"panelHeight":1600}"#.utf8)
        )
        #expect(old.supportsNightShift == nil)
    }

    @Test func keyframeRequestCarriesNoPayload() {
        #expect(inbound(0x42, []) == .keyframeRequest)
        #expect(inbound(0x42, [0]) == .ignored)
    }

    @Test func probeAckIsTargetTypeThenStamp() {
        #expect(inbound(0x3F, [0x21, 1, 2, 3, 4]) == .probeAck(target: 0x21, stamp: 0x0102_0304))
        #expect(inbound(0x3F, [0x21, 1, 2, 3]) == .ignored)
        #expect(inbound(0x3F, [0x21, 1, 2, 3, 4, 5]) == .ignored)
    }

    @Test func micFramePassesItsPayloadThrough() {
        #expect(inbound(0x3B, [1, 2, 3, 4]) == .micFrame(Data([1, 2, 3, 4])))
        // The microphone relay checks the sample count itself.
        #expect(inbound(0x3B, []) == .micFrame(Data()))
    }

    @Test func cameraFrameIsBoundedByTheSharedLimit() {
        #expect(inbound(0x44, [0xFF, 0xD8]) == .cameraFrame(Data([0xFF, 0xD8])))
        #expect(inbound(0x44, []) == .ignored)
        let largest = [UInt8](repeating: 1, count: 98304)
        #expect(inbound(0x44, largest) == .cameraFrame(Data(largest)))
        #expect(inbound(0x44, largest + [1]) == .ignored)
    }

    @Test func displayProfileDecodesItsJSON() {
        let json = #"{"receiverName":"iMac","panelWidth":5120,"panelHeight":2880,"modeWidth":2560,"modeHeight":1440,"hiDPI":true,"supportsHEVCDecode":false,"supportsKeyboard":true,"supportsProbes":true,"supportsCamera":true}"#
        guard case .displayProfile(let profile) = inbound(0x11, Array(json.utf8)) else {
            Issue.record("expected a display profile")
            return
        }
        #expect(profile.receiverName == "iMac")
        #expect(profile.panelWidth == 5120)
        #expect(profile.panelHeight == 2880)
        #expect(profile.modeWidth == 2560)
        #expect(profile.modeHeight == 1440)
        #expect(profile.hiDPI == true)
        #expect(profile.supportsHEVCDecode == false)
        #expect(profile.supportsHEVCSoftwareDecode == nil)
        #expect(profile.supportsKeyboard == true)
        #expect(profile.supportsAudio == nil)
        #expect(profile.supportsProbes == true)
        #expect(profile.supportsCamera == true)
        #expect(profile.logicalSize == (2560, 1440))
        #expect(profile.capturePixels == (5120, 2880))
    }

    @Test func aDisplayProfileWithoutItsPanelSizeIsMalformed() {
        guard case .malformedDisplayProfile(let message) = inbound(0x11, Array(#"{"receiverName":"iMac"}"#.utf8)) else {
            Issue.record("expected a malformed display profile")
            return
        }
        #expect(message.contains("panelWidth"))
        guard case .malformedDisplayProfile = inbound(0x11, []) else {
            Issue.record("expected a malformed display profile")
            return
        }
    }

    @Test func otherTypesAreIgnored() {
        // Sender-only and unknown types must never take the connection down.
        #expect(inbound(0x10, [1]) == .ignored)
        #expect(inbound(0x21, [1, 2, 3]) == .ignored)
        #expect(inbound(0x30, Array(#"{"timestamp":1}"#.utf8)) == .ignored)
        #expect(inbound(0x00, []) == .ignored)
        #expect(inbound(0xFF, [1]) == .ignored)
    }
}

struct MacReceiverHeaderTests {
    @Test func headerGivesTheTypeAndThePayloadLength() throws {
        let keyboard = try MacReceiverWire.header([0, 0, 0, 4, 0x39])
        #expect(keyboard.type == 0x39)
        #expect(keyboard.payloadLength == 3)
        // Length 1 is a bare type byte.
        let keyframe = try MacReceiverWire.header([0, 0, 0, 1, 0x42])
        #expect(keyframe.type == 0x42)
        #expect(keyframe.payloadLength == 0)
        // 64 MiB exactly is the largest packet.
        let largest = try MacReceiverWire.header([0x04, 0, 0, 0, 0x21])
        #expect(largest.payloadLength == 67_108_863)
    }

    @Test func headerRejectsZeroAndOversizeLengths() {
        #expect(throws: (any Error).self) { try MacReceiverWire.header([0, 0, 0, 0, 0x39]) }
        #expect(throws: (any Error).self) { try MacReceiverWire.header([0x04, 0, 0, 1, 0x21]) }
        #expect(throws: (any Error).self) { try MacReceiverWire.header([0xFF, 0xFF, 0xFF, 0xFF, 0x21]) }
        // The connection always reads five bytes; anything else is a bug.
        #expect(throws: (any Error).self) { try MacReceiverWire.header([0, 0, 0, 4]) }
    }

    @Test func rejectedLengthsKeepTheirMessage() {
        do {
            _ = try MacReceiverWire.header([0, 0, 0, 0, 0x39])
            Issue.record("expected a throw")
        } catch {
            #expect("\(error)" == "invalid packet length 0")
        }
    }
}

struct ReceiverRealtimePacketsTests {
    private static let halfBlock = Data(repeating: 0, count: 480 * 4)

    @Test func audioIsBoundedTo960FramesAndTheSequenceSurvivesEviction() {
        var pending = ReceiverRealtimePackets()
        for _ in 0..<3 {
            pending.addPCM(Self.halfBlock, sequenced: true, marker: nil)
        }
        // Three 480-frame blocks exceed 960 frames, so the first is evicted.
        // The survivors carry sequence 1 and 2: the gap tells the playout
        // device that audio was lost.
        let packets = pending.take()
        #expect(packets.count == 2)
        // Length 1925 = type byte + 4 sequence bytes + 1920 PCM bytes.
        #expect(Array(packets[0].prefix(9)) == [0, 0, 0x07, 0x85, 0x41, 0, 0, 0, 1])
        #expect(Array(packets[1].prefix(9)) == [0, 0, 0x07, 0x85, 0x41, 0, 0, 0, 2])
        #expect(packets[0].count == 1929)
    }

    @Test func oneOversizeBlockIsKeptUntilTheNextArrives() {
        var pending = ReceiverRealtimePackets()
        pending.addPCM(Data(repeating: 0, count: 1000 * 4), sequenced: false, marker: nil)
        pending.addPCM(Data([1, 2, 3, 4]), sequenced: false, marker: nil)
        #expect(pending.take().map(Array.init) == [[0, 0, 0, 5, 0x23, 1, 2, 3, 4]])

        pending.addPCM(Data(repeating: 0, count: 1000 * 4), sequenced: false, marker: nil)
        #expect(pending.take().map(\.count) == [4005])
    }

    @Test func malformedPCMIsDroppedWithoutUsingASequenceNumber() {
        var pending = ReceiverRealtimePackets()
        pending.addPCM(Data(), sequenced: true, marker: nil)
        pending.addPCM(Data([1, 2, 3]), sequenced: true, marker: nil)
        pending.addPCM(Data([1, 2, 3, 4]), sequenced: true, marker: nil)
        #expect(pending.take().map(Array.init) == [[0, 0, 0, 9, 0x41, 0, 0, 0, 0, 1, 2, 3, 4]])
    }

    @Test func unsequencedAudioStillAdvancesTheSequence() {
        var pending = ReceiverRealtimePackets()
        pending.addPCM(Data([1, 2, 3, 4]), sequenced: false, marker: nil)
        pending.addPCM(Data([5, 6, 7, 8]), sequenced: true, marker: nil)
        #expect(pending.take().map(Array.init) == [
            [0, 0, 0, 5, 0x23, 1, 2, 3, 4],
            [0, 0, 0, 9, 0x41, 0, 0, 0, 1, 5, 6, 7, 8],
        ])
    }

    @Test func aProbeMarkerGoesOutRightBeforeItsAudioPacket() {
        var pending = ReceiverRealtimePackets()
        let marker = Data([0, 0, 0, 6, 0x3E, 0x23, 0, 0, 0, 7])
        pending.addPCM(Data([1, 2, 3, 4]), sequenced: false, marker: marker)
        #expect(pending.take().map(Array.init) == [
            [0, 0, 0, 6, 0x3E, 0x23, 0, 0, 0, 7, 0, 0, 0, 5, 0x23, 1, 2, 3, 4],
        ])
    }

    @Test func takeOrdersCursorKeyboardAckHeartbeatThenAudioAndEmptiesTheQueue() {
        var pending = ReceiverRealtimePackets()
        pending.addPCM(Data([1, 2, 3, 4]), sequenced: false, marker: nil)
        pending.heartbeat = Data([3])
        pending.keyboardAck = Data([2])
        pending.cursor = Data([1])
        #expect(pending.take().map(Array.init) == [[1], [2], [3], [0, 0, 0, 5, 0x23, 1, 2, 3, 4]])
        #expect(pending.take().isEmpty)
    }
}

struct ReceiverPacketWriterTests {
    private enum Event: Equatable {
        case flush
        case write(Data)
    }

    private func events(_ packet: Data, slicing: Bool) -> [Event] {
        var events: [Event] = []
        ReceiverPacketWriter.video(
            packet,
            slicing: slicing,
            write: { events.append(.write($0)) },
            flushRealtime: { events.append(.flush) }
        )
        return events
    }

    /// A FRAME packet whose 65536-byte payload makes it 65541 bytes long:
    /// two full 32768-byte slices and one of 5 bytes.
    private static let largeFrame = Data([0, 1, 0, 1, 0x21]) + Data(repeating: 7, count: 65536)

    @Test func withoutSlicingThePacketGoesOutWholeAfterOneFlush() {
        #expect(events(Self.largeFrame, slicing: false) == [.flush, .write(Self.largeFrame)])
    }

    @Test func aPacketWithinOneSliceIsNotWrapped() {
        let small = Data([0, 0, 0, 4, 0x21, 9, 8, 7])
        #expect(events(small, slicing: true) == [.flush, .write(small)])
        let exact = Data(repeating: 5, count: 32768)
        #expect(events(exact, slicing: true) == [.flush, .write(exact)])
    }

    @Test func aLargePacketIsCutIntoSlicesWithAFlushAroundEach() throws {
        let recorded = events(Self.largeFrame, slicing: true)
        #expect(recorded.count == 7)
        var slices: [Data] = []
        for (index, event) in recorded.enumerated() {
            if index.isMultiple(of: 2) {
                #expect(event == .flush)
            } else if case .write(let slice) = event {
                slices.append(slice)
            } else {
                Issue.record("expected a slice at \(index)")
            }
        }
        try #require(slices.count == 3)
        // Slice length 32769 = type byte + 32768 bytes of the video packet.
        #expect(Array(slices[0].prefix(10)) == [0, 0, 0x80, 0x01, 0x3C, 0, 1, 0, 1, 0x21])
        #expect(slices[0].count == 32773)
        #expect(Array(slices[1].prefix(6)) == [0, 0, 0x80, 0x01, 0x3C, 7])
        #expect(slices[1].count == 32773)
        #expect(Array(slices[2]) == [0, 0, 0, 6, 0x3C, 7, 7, 7, 7, 7])
        // The slice payloads put back together are the original packet.
        #expect(slices.map { Data($0.dropFirst(5)) }.reduce(Data(), +) == Self.largeFrame)
    }
}
