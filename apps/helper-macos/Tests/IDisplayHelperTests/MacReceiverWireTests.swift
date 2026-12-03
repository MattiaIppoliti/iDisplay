import Foundation
import Testing
@testable import IDisplayHelper

struct MacReceiverWireTests {
    @Test func packetFramesLengthTypeAndPayload() {
        // Length 4 counts the type byte plus three payload bytes.
        let packet = MacReceiverWire.packet(.keyboardEvent, Data([1, 0, 1]))
        #expect(Array(packet) == [0, 0, 0, 4, 0x39, 1, 0, 1])
    }
}
