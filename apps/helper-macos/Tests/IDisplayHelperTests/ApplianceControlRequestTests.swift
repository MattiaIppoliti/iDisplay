import Testing
@testable import IDisplayHelper

/// The iMac daemon's tests (apps/idisplay-imac/src/control.rs) parse the same
/// request bytes and write the same reply bytes.
struct ApplianceControlRequestTests {
    private func message(_ magic: String, _ value: UInt8) -> [UInt8] {
        Array(magic.utf8) + [value]
    }

    @Test func requestsAreAMagicAndOneValueByte() {
        #expect(ApplianceControlRequest.brightnessStep(2).bytes == [
            0x49, 0x44, 0x53, 0x42, 0x52, 0x54, 0x30, 0x31, 0x02,
        ])
        #expect(ApplianceControlRequest.brightnessSet(fineUnit: 37).bytes == message("IDSBRS01", 0x25))
        #expect(ApplianceControlRequest.brightnessQuery.bytes == message("IDSBRQ01", 0))
        #expect(ApplianceControlRequest.volume(unit: 153).bytes == message("IDSVLS01", 0x99))
        #expect(ApplianceControlRequest.mute(true).bytes == message("IDSMTS01", 1))
        #expect(ApplianceControlRequest.mute(false).bytes == message("IDSMTS01", 0))
        #expect(ApplianceControlRequest.nightShift(true).bytes == message("IDSNTS01", 1))
        #expect(ApplianceControlRequest.nightShift(false).bytes == message("IDSNTS01", 0))
        #expect(ApplianceControlRequest.nightShiftQuery.bytes == message("IDSNTQ01", 0))
    }

    @Test func eachRequestReadsOnlyItsOwnReply() {
        let brightness = message("IDSBRV01", 0x21)
        #expect(ApplianceControlRequest.brightnessStep(1).value(in: brightness) == 0x21)
        #expect(ApplianceControlRequest.brightnessSet(fineUnit: 37).value(in: brightness) == 0x21)
        #expect(ApplianceControlRequest.brightnessQuery.value(in: brightness) == 0x21)
        #expect(ApplianceControlRequest.volume(unit: 9).value(in: message("IDSVLR01", 9)) == 9)
        #expect(ApplianceControlRequest.mute(true).value(in: message("IDSMTR01", 1)) == 1)

        #expect(ApplianceControlRequest.volume(unit: 9).value(in: brightness) == nil)
        #expect(ApplianceControlRequest.mute(true).value(in: message("IDSVLR01", 1)) == nil)
        #expect(ApplianceControlRequest.brightnessQuery.value(in: message("IDSBRS01", 0x21)) == nil)
        #expect(ApplianceControlRequest.nightShift(true).value(in: message("IDSNTR01", 1)) == 1)
        #expect(ApplianceControlRequest.nightShiftQuery.value(in: message("IDSNTR01", 0)) == 0)
        #expect(ApplianceControlRequest.nightShiftQuery.value(in: brightness) == nil)
    }

    @Test func aReplyOfTheWrongLengthIsNotRead() {
        #expect(ApplianceControlRequest.replySize == 9)
        #expect(ApplianceControlRequest.brightnessQuery.value(in: Array("IDSBRV01".utf8)) == nil)
        #expect(ApplianceControlRequest.brightnessQuery.value(in: message("IDSBRV01", 1) + [2]) == nil)
        #expect(ApplianceControlRequest.brightnessQuery.value(in: []) == nil)
    }
}
