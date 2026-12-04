import IDisplayWire

/// One request on the appliance's control port, with the reply the iMac's
/// daemon owes it. Both are eight bytes of magic and one value byte; the
/// magics are defined in IDisplayWire.h, where the daemon reads them too.
struct ApplianceControlRequest: Equatable {
    let bytes: [UInt8]
    private let replyMagic: [UInt8]

    static let replySize = Int(IDS_CONTROL_MESSAGE_SIZE)

    /// `command`: 1 down, 2 up, 3 fine down, 4 fine up.
    static func brightnessStep(_ command: UInt8) -> Self {
        Self(IDS_BRIGHTNESS_STEP_MAGIC, command, reply: IDS_BRIGHTNESS_VALUE_MAGIC)
    }

    /// `fineUnit`: 0 to 64.
    static func brightnessSet(fineUnit: UInt8) -> Self {
        Self(IDS_BRIGHTNESS_SET_MAGIC, fineUnit, reply: IDS_BRIGHTNESS_VALUE_MAGIC)
    }

    static let brightnessQuery =
        Self(IDS_BRIGHTNESS_QUERY_MAGIC, 0, reply: IDS_BRIGHTNESS_VALUE_MAGIC)

    /// `unit`: 0 to 255.
    static func volume(unit: UInt8) -> Self {
        Self(IDS_VOLUME_SET_MAGIC, unit, reply: IDS_VOLUME_VALUE_MAGIC)
    }

    static func mute(_ muted: Bool) -> Self {
        Self(IDS_MUTE_SET_MAGIC, muted ? 1 : 0, reply: IDS_MUTE_VALUE_MAGIC)
    }

    static func nightShift(_ enabled: Bool) -> Self {
        Self(IDS_NIGHT_SET_MAGIC, enabled ? 1 : 0, reply: IDS_NIGHT_VALUE_MAGIC)
    }

    static let nightShiftQuery =
        Self(IDS_NIGHT_QUERY_MAGIC, 0, reply: IDS_NIGHT_VALUE_MAGIC)

    /// The value byte of `reply`, or nil when the daemon answered another
    /// request or sent something that is not a control message.
    func value(in reply: [UInt8]) -> UInt8? {
        guard reply.count == Self.replySize,
              reply.dropLast().elementsEqual(replyMagic) else { return nil }
        return reply.last
    }

    private init(_ magic: String, _ value: UInt8, reply: String) {
        bytes = Array(magic.utf8) + [value]
        replyMagic = Array(reply.utf8)
    }
}
