import Testing
@testable import IDisplayHelper

struct ApplianceAudioRecordTests {
    /// The same bytes are GOLDEN_AUDIO_HEADER in the appliance worker's test
    /// (apps/idisplay-imac/video/imac5k-core-test.c), which feeds them to the
    /// parser. A layout change on either side fails one of the two.
    @Test func audioHeaderMatchesTheBytesTheWorkerParses() {
        let header = ApplianceAudioDestination.blockHeader(
            sequence: 7,
            ptsNanos: 123_456_789,
            frameCount: 128
        )
        #expect(header == [
            0x49, 0x44, 0x53, 0x41, 0x55, 0x44, 0x30, 0x32,
            0x00, 0x00, 0x00, 0x28, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x00,
            0x07, 0x5b, 0xcd, 0x15, 0x00, 0x00, 0x00, 0x80,
            0x00, 0x00, 0xbb, 0x80, 0x00, 0x02, 0x00, 0x01,
        ])
    }
}
