import CoreGraphics
import Foundation
import IDisplayCapture
import IDisplayWire

// Sender side of the TargetBridge wire protocol spoken by the iDisplay
// Receiver (apps/receiver-macos/TBReceiverC/src/proto.h):
//
//   [4 bytes BE length][1 byte type][payload], length counts type + payload.
//
// This file owns every message layout of that protocol on the Swift side:
// packet types, JSON keys and payload offsets. The session and the connection
// build `MacReceiverOutbound` values and switch over `MacReceiverInbound`;
// neither spells a key or an offset. Tests/IDisplayHelperTests pins the bytes.

struct MacReceiverPacketType: Equatable {
    let rawValue: UInt8

    static let hello = Self(rawValue: UInt8(TB_PKT_HELLO_RECEIVER))
    static let displayProfile = Self(rawValue: UInt8(TB_PKT_DISPLAY_PROFILE))
    static let paramSets = Self(rawValue: UInt8(TB_PKT_PARAM_SETS))
    static let frame = Self(rawValue: UInt8(TB_PKT_FRAME))
    static let audioFrame = Self(rawValue: UInt8(TB_PKT_AUDIO_FRAME))
    static let sequencedAudio = Self(rawValue: UInt8(TB_PKT_SEQUENCED_AUDIO))
    static let heartbeat = Self(rawValue: UInt8(TB_PKT_HEARTBEAT))
    static let teardown = Self(rawValue: UInt8(TB_PKT_TEARDOWN))
    static let cursor = Self(rawValue: UInt8(TB_PKT_CURSOR))
    static let inputControl = Self(rawValue: UInt8(TB_PKT_INPUT_CONTROL))
    static let volume = Self(rawValue: UInt8(TB_PKT_VOLUME))
    static let brightness = Self(rawValue: UInt8(TB_PKT_BRIGHTNESS))
    static let displayTweaks = Self(rawValue: UInt8(TB_PKT_DISPLAY_TWEAKS))
    static let keyboardEvent = Self(rawValue: UInt8(TB_PKT_KEYBOARD_EVENT))
    static let micControl = Self(rawValue: UInt8(TB_PKT_MIC_CONTROL))
    static let micFrame = Self(rawValue: UInt8(TB_PKT_MIC_FRAME))
    static let cameraControl = Self(rawValue: UInt8(TB_PKT_CAMERA_CONTROL))
    static let cameraFrame = Self(rawValue: UInt8(TB_PKT_CAMERA_FRAME))
    static let probe = Self(rawValue: UInt8(TB_PKT_PROBE))
    static let probeAck = Self(rawValue: UInt8(TB_PKT_PROBE_ACK))
    static let videoSlice = Self(rawValue: UInt8(TB_PKT_VIDEO_SLICE))
    static let cursorImage = Self(rawValue: UInt8(TB_PKT_CURSOR_IMAGE))
    static let requestKeyframe = Self(rawValue: UInt8(TB_PKT_REQUEST_KEYFRAME))
}

/// The 5-byte framing shared by both directions.
enum MacReceiverWire {
    static let headerSize = Int(TB_HDR_BYTES)
    /// The receiver rejects packets above 64 MiB (net.c).
    static let maximumPacketLength = 64 * 1024 * 1024

    static func packet(_ type: MacReceiverPacketType, _ payload: Data) -> Data {
        var data = Data(capacity: headerSize + payload.count)
        appendUInt32BE(&data, UInt32(payload.count + 1))
        data.append(type.rawValue)
        data.append(payload)
        return data
    }

    /// Validates a received header and says how many payload bytes follow.
    /// The length field counts the type byte, so 0 is as invalid as a length
    /// above the limit.
    static func header(_ bytes: [UInt8]) throws -> (type: UInt8, payloadLength: Int) {
        guard bytes.count == headerSize else {
            throw IDisplayCaptureError("invalid packet header of \(bytes.count) bytes")
        }
        let length = Int(readUInt32BE(bytes))
        guard length >= 1, length <= maximumPacketLength else {
            throw IDisplayCaptureError("invalid packet length \(length)")
        }
        return (bytes[4], length - 1)
    }

    fileprivate static func jsonPacket(_ type: MacReceiverPacketType, _ object: [String: Any]) -> Data {
        // Sorted keys keep the bytes stable from run to run.
        let payload = (try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )) ?? Data("{}".utf8)
        return packet(type, payload)
    }

    fileprivate static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    fileprivate static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    fileprivate static func readUInt32BE(_ bytes: [UInt8], offset: Int = 0) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    static func keyboardSelfTest() -> Bool {
        // Matches the Receiver's TB_PKT_KEYBOARD_EVENT packet for Shift+A.
        let packet = Data([0, 0, 0, 4, 0x39, 1, 0, 1])
        var encoded = [UInt8](repeating: 0, count: 12)
        let size = ids_keyboard_packet(&encoded, UInt8(IDS_KEY_DOWN), 0, 1, 0)
        func decode(_ payload: [UInt8], stamped: Bool = false) -> MacReceiverInbound {
            MacReceiverInbound(
                type: MacReceiverPacketType.keyboardEvent.rawValue,
                payload: Data(payload),
                stampedKeyboard: stamped
            )
        }
        let shiftA = MacReceiverKeyEvent(action: .down, key: 0, modifiers: 1)
        guard Data(encoded.prefix(size)) == packet,
              ids_keyboard_packet(&encoded, UInt8(IDS_KEY_DOWN), 0, 1, 0x01020304) == 12,
              Data(encoded) == Data([0, 0, 0, 8, 0x39, 1, 0, 1, 1, 2, 3, 4]),
              self.packet(.keyboardEvent, Data([1, 0, 1])) == packet,
              decode(Array(packet.dropFirst(headerSize))) == .keyboard(shiftA, stamp: nil),
              decode(Array(encoded.dropFirst(headerSize)), stamped: true)
                == .keyboard(shiftA, stamp: 0x01020304) else { return false }
        return decode([1, 0]) == .ignored
            && decode([4, 0, 0]) == .keyboard(MacReceiverKeyEvent(action: .mediaDown, key: 0, modifiers: 0), stamp: nil)
            && decode([6, 0, 0]) == .ignored
            && decode([1, 128, 0]) == .ignored
            && decode([1, 0, 32]) == .ignored
    }
}

/// The receiver's DISPLAY_PROFILE JSON (send_display_profile in main.c). The
/// property names are the JSON keys.
struct MacReceiverDisplayProfile: Decodable, Equatable, Sendable {
    var receiverName: String?
    var panelWidth: Int
    var panelHeight: Int
    var modeWidth: Int?
    var modeHeight: Int?
    var hiDPI: Bool?
    var captureWidth: Int?
    var captureHeight: Int?
    var supportsHEVCDecode: Bool?
    var supportsHEVCSoftwareDecode: Bool?
    var supportsKeyboard: Bool?
    var supportsAudio: Bool?
    var supportsCursorImage: Bool?
    var supportsSequencedAudio: Bool?
    var supportsProbes: Bool?
    var supportsVideoSlices: Bool?
    var supportsMicrophone: Bool?
    var supportsCamera: Bool?
    /// The receiver can switch its own Night Shift (CoreBrightness).
    var supportsNightShift: Bool?

    /// Logical (points) size for the virtual display. A Retina receiver
    /// reports its current HiDPI mode; a non-Retina one reports raw pixels,
    /// which become a 1x-looking logical size backed by a 2x canvas.
    var logicalSize: (width: Int, height: Int) {
        if hiDPI == true, let modeWidth, let modeHeight, modeWidth > 0, modeHeight > 0 {
            return (modeWidth, modeHeight)
        }
        if panelWidth > 3840 {
            return (panelWidth / 2, panelHeight / 2)
        }
        return (panelWidth, panelHeight)
    }

    /// Pixel size the receiver wants frames in.
    var capturePixels: (width: Int, height: Int) {
        let width = (captureWidth ?? 0) > 0 ? captureWidth! : panelWidth
        let height = (captureHeight ?? 0) > 0 ? captureHeight! : panelHeight
        return (width, height)
    }
}

/// CURSOR_IMAGE: the Mac's cursor bitmap. Each field is 16 bits on the wire.
struct MacReceiverCursorImage: Equatable {
    var width: UInt16
    var height: UInt16
    var hotSpotX: UInt16
    var hotSpotY: UInt16
    /// Image pixels per CURSOR position unit, times 100.
    var pixelsPerUnitTimes100: UInt16
    /// width * height straight-alpha RGBA pixels, top row first.
    var rgba: [UInt8]
}

/// Every message the sender emits. `packet` is the framed bytes for the socket.
enum MacReceiverOutbound {
    struct Hello {
        enum CaptureSource: String {
            case mirror
            case extended
        }

        var senderName: String
        /// Two-letter language for the receiver's own messages.
        var uiLanguage: String
        var supportsProbes: Bool
        var captureSource: CaptureSource
        var codec: MacReceiverCodec
        var captureWidth: Int
        var captureHeight: Int
    }

    /// Tells the receiver what is coming; it shows it on its idle screen and
    /// in its status line.
    case hello(Hello)
    case cursor(HelperCursorRelay.State)
    case cursorImage(MacReceiverCursorImage)
    /// Milliseconds since 1970. Feeds the receiver's 10 s idle watchdog.
    case heartbeat(milliseconds: Int)
    /// `reason` is one of the keys the iDisplay Receiver knows (asleep,
    /// stopped, quit, capture_failed); it shows a matching message. Without a
    /// reason the receiver gets an empty string.
    case teardown(reason: String?)
    case inputControl(keyboard: Bool)
    case micControl(enabled: Bool)
    case cameraControl(enabled: Bool)
    case volume(level: Float)
    /// The receiver panel's backlight, 0 to 1.
    case brightness(level: Double)
    /// Night Shift on the receiver panel. Send it only to a receiver whose
    /// profile has `supportsNightShift`.
    case nightShift(Bool)
    /// Announces that the next packet of type `target` carries `stamp`.
    case probe(target: MacReceiverPacketType, stamp: UInt32)
    /// Echoes the stamp of a packet of type `target` that took effect here.
    case probeAck(target: MacReceiverPacketType, stamp: UInt32)
    case parameterSets(codec: MacReceiverCodec, sets: [Data])
    /// One encoded frame in AVCC form.
    case frame(Data)
    /// 48 kHz stereo signed 16-bit PCM. With a sequence number it goes out as
    /// SEQUENCED_AUDIO so the playout device can detect a gap.
    case audio(pcm: Data, sequence: UInt32?)
    /// A piece of an already framed video packet.
    case videoSlice(Data)

    var packet: Data {
        switch self {
        case .hello(let hello):
            return MacReceiverWire.jsonPacket(.hello, [
                "senderName": hello.senderName,
                "uiLanguage": hello.uiLanguage,
                "capturePreset": "iDisplay",
                "supportsProbes": hello.supportsProbes,
                "supportsKeyframeRequest": true,
                "captureSource": hello.captureSource.rawValue,
                "codec": hello.codec.rawValue,
                "captureWidth": hello.captureWidth,
                "captureHeight": hello.captureHeight,
            ])
        case .cursor(let state):
            return MacReceiverWire.jsonPacket(.cursor, [
                "x": state.x,
                "y": state.y,
                "width": state.width,
                "height": state.height,
                "visible": state.visible,
                "type": state.type,
                "large": state.large,
            ])
        case .cursorImage(let image):
            var payload = Data(capacity: 10 + image.rgba.count)
            for value in [
                image.width, image.height, image.hotSpotX, image.hotSpotY, image.pixelsPerUnitTimes100,
            ] {
                MacReceiverWire.appendUInt16BE(&payload, value)
            }
            payload.append(contentsOf: image.rgba)
            return MacReceiverWire.packet(.cursorImage, payload)
        case .heartbeat(let milliseconds):
            return MacReceiverWire.jsonPacket(.heartbeat, ["timestamp": milliseconds])
        case .teardown(let reason):
            return MacReceiverWire.jsonPacket(.teardown, ["reason": reason ?? ""])
        case .inputControl(let keyboard):
            return MacReceiverWire.jsonPacket(.inputControl, ["mode": keyboard ? "keyboardOnly" : "off"])
        case .micControl(let enabled):
            return MacReceiverWire.jsonPacket(.micControl, ["enabled": enabled])
        case .cameraControl(let enabled):
            return MacReceiverWire.packet(.cameraControl, Data([enabled ? 1 : 0]))
        case .volume(let level):
            return MacReceiverWire.jsonPacket(.volume, ["level": Double(level)])
        case .brightness(let level):
            return MacReceiverWire.jsonPacket(.brightness, ["level": min(1, max(0, level))])
        case .nightShift(let enabled):
            return MacReceiverWire.jsonPacket(.displayTweaks, ["nightShift": enabled])
        case .probe(let target, let stamp):
            return MacReceiverWire.packet(.probe, Self.stampPayload(target, stamp))
        case .probeAck(let target, let stamp):
            return MacReceiverWire.packet(.probeAck, Self.stampPayload(target, stamp))
        case .parameterSets(let codec, let sets):
            var payload = Data()
            payload.append(codec.marker)
            payload.append(UInt8(min(sets.count, 255)))
            for set in sets.prefix(255) {
                MacReceiverWire.appendUInt32BE(&payload, UInt32(set.count))
                payload.append(set)
            }
            return MacReceiverWire.packet(.paramSets, payload)
        case .frame(let frame):
            return MacReceiverWire.packet(.frame, frame)
        case .audio(let pcm, let sequence):
            guard let sequence else {
                return MacReceiverWire.packet(.audioFrame, pcm)
            }
            var payload = Data()
            MacReceiverWire.appendUInt32BE(&payload, sequence)
            payload.append(pcm)
            return MacReceiverWire.packet(.sequencedAudio, payload)
        case .videoSlice(let slice):
            return MacReceiverWire.packet(.videoSlice, slice)
        }
    }

    /// Probe and acknowledgment payload: target packet type, then BE32 stamp.
    private static func stampPayload(_ target: MacReceiverPacketType, _ stamp: UInt32) -> Data {
        var payload = Data([target.rawValue])
        MacReceiverWire.appendUInt32BE(&payload, stamp)
        return payload
    }
}

/// One key event from the keyboard plugged into the receiver.
struct MacReceiverKeyEvent: Equatable {
    /// Up, down, repeat and release all carry a virtual key code; media down
    /// and up carry an NX_KEYTYPE (volume, brightness, play).
    enum Action: UInt8 {
        case up = 0
        case down = 1
        case `repeat` = 2
        case releaseAll = 3
        case mediaDown = 4
        case mediaUp = 5
    }

    var action: Action
    var key: CGKeyCode
    /// Bit 0 Shift, 1 Control, 2 Option, 3 Command, 4 Caps Lock.
    var modifiers: UInt8

    /// [action, key, modifiers].
    fileprivate init?(_ bytes: ArraySlice<UInt8>) {
        let bytes = Array(bytes)
        guard bytes.count == 3,
              let action = Action(rawValue: bytes[0]),
              bytes[1] <= 127, bytes[2] <= 31 else { return nil }
        self.init(action: action, key: CGKeyCode(bytes[1]), modifiers: bytes[2])
    }

    init(action: Action, key: CGKeyCode, modifiers: UInt8) {
        self.action = action
        self.key = key
        self.modifiers = modifiers
    }
}

/// What the receiver sends, decoded from one packet's type byte and payload.
/// Anything malformed or unknown is `.ignored`: the reader skips it and the
/// connection stays up.
enum MacReceiverInbound: Equatable {
    /// `stamp` is set on a sampled key press the receiver wants acknowledged.
    case keyboard(MacReceiverKeyEvent, stamp: UInt32?)
    /// The receiver's decoder fell behind and needs a random access frame.
    case keyframeRequest
    case probeAck(target: UInt8, stamp: UInt32)
    /// 48 kHz stereo signed 16-bit little-endian PCM.
    case micFrame(Data)
    /// One JPEG of at most TB_CAMERA_FRAME_MAX bytes.
    case cameraFrame(Data)
    case displayProfile(MacReceiverDisplayProfile)
    /// A DISPLAY_PROFILE whose JSON did not decode, with the decoder's error.
    case malformedDisplayProfile(String)
    /// The panel's state, sent whenever it changes on the receiver. A field
    /// is nil when the receiver cannot read it.
    case displayTweaks(nightShift: Bool?, brightness: Double?)
    case ignored

    /// `stampedKeyboard` says whether probes were negotiated. Only then does
    /// a 7-byte keyboard payload mean three key bytes plus a BE32 stamp;
    /// without it that length is malformed.
    init(type: UInt8, payload: Data, stampedKeyboard: Bool) {
        switch MacReceiverPacketType(rawValue: type) {
        case .keyboardEvent:
            let bytes = [UInt8](payload)
            let stamped = stampedKeyboard && bytes.count == 7
            guard let key = MacReceiverKeyEvent(stamped ? bytes.prefix(3) : bytes[...]) else {
                self = .ignored
                return
            }
            self = .keyboard(key, stamp: stamped ? MacReceiverWire.readUInt32BE(bytes, offset: 3) : nil)
        case .requestKeyframe:
            self = payload.isEmpty ? .keyframeRequest : .ignored
        case .probeAck:
            let bytes = [UInt8](payload)
            guard bytes.count == 5 else {
                self = .ignored
                return
            }
            self = .probeAck(target: bytes[0], stamp: MacReceiverWire.readUInt32BE(bytes, offset: 1))
        case .micFrame:
            self = .micFrame(payload)
        case .cameraFrame:
            self = !payload.isEmpty && payload.count <= Int(TB_CAMERA_FRAME_MAX) ? .cameraFrame(payload) : .ignored
        case .displayProfile:
            do {
                self = .displayProfile(try JSONDecoder().decode(MacReceiverDisplayProfile.self, from: payload))
            } catch {
                self = .malformedDisplayProfile("\(error)")
            }
        case .displayTweaks:
            guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
                self = .ignored
                return
            }
            // JSONSerialization reads true as an NSNumber that also casts
            // to Double, so the types are checked one key at a time.
            let night = (object["nightShift"] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
            }
            let brightness = (object["brightness"] as? NSNumber).flatMap {
                CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : min(1, max(0, $0.doubleValue))
            }
            self = night == nil && brightness == nil ? .ignored : .displayTweaks(nightShift: night, brightness: brightness)
        default:
            self = .ignored
        }
    }
}
