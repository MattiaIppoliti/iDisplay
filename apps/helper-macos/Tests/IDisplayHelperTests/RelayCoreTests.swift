import Foundation
import Testing
@testable import IDisplayHelper

struct MicrophoneDemandTests {
    private typealias Demand = IDisplayMicrophoneRelay.Demand

    @Test func demandHoldsForOneAndAHalfSeconds() {
        var demand = Demand(connectedAt: 100)
        demand.note(received: [0, 1, 0], now: 110)
        #expect(demand.lastDemand == 110)
        #expect(demand.isRequested(now: 110, allowLegacyDriver: false))
        #expect(demand.isRequested(now: 111.4, allowLegacyDriver: false))
        #expect(!demand.isRequested(now: 111.5, allowLegacyDriver: false))
        #expect(!demand.isRequested(now: 120, allowLegacyDriver: false))
    }

    @Test func onlyAOneByteCountsAsDemand() {
        var demand = Demand(connectedAt: 100)
        demand.note(received: [0, 0, 2, 255], now: 101)
        demand.note(received: [], now: 102)
        #expect(demand.lastDemand == nil)
        demand.note(received: [1], now: 103)
        #expect(demand.lastDemand == 103)
        // A later read without demand does not move the time back or forward.
        demand.note(received: [0], now: 104)
        #expect(demand.lastDemand == 103)
    }

    /// A driver that never signals is an older one: it gets the microphone
    /// a quarter second after connecting, and only when iDisplay is the
    /// default input.
    @Test func aSilentDriverIsTreatedAsLegacyAfterAQuarterSecond() {
        let silent = Demand(connectedAt: 100)
        #expect(!silent.isRequested(now: 100.2, allowLegacyDriver: true))
        #expect(silent.isRequested(now: 100.25, allowLegacyDriver: true))
        #expect(silent.isRequested(now: 500, allowLegacyDriver: true))
        #expect(!silent.isRequested(now: 100.25, allowLegacyDriver: false))
        #expect(!silent.isRequested(now: 500, allowLegacyDriver: false))
    }

    /// Once a driver has signalled, the legacy rule no longer applies to it.
    @Test func aDriverThatSignalledOnceNeverFallsBackToTheLegacyRule() {
        var demand = Demand(connectedAt: 100)
        demand.note(received: [1], now: 101)
        #expect(!demand.isRequested(now: 110, allowLegacyDriver: true))
    }
}

struct PCMConversionTests {
    @Test func speakerSamplesScaleBy32767() {
        #expect(IDisplayPCM.int16(fromFloat: 0, gain: 1) == 0)
        #expect(IDisplayPCM.int16(fromFloat: 1, gain: 1) == 32767)
        // Symmetric: -1 is -32767, not Int16.min.
        #expect(IDisplayPCM.int16(fromFloat: -1, gain: 1) == -32767)
        // 16383.5 rounds away from zero.
        #expect(IDisplayPCM.int16(fromFloat: 0.5, gain: 1) == 16384)
        #expect(IDisplayPCM.int16(fromFloat: -0.5, gain: 1) == -16384)
        #expect(IDisplayPCM.int16(fromFloat: 0.25, gain: 1) == 8192)
        #expect(IDisplayPCM.int16(fromFloat: 0.00001, gain: 1) == 0)
    }

    @Test func speakerSamplesAreClampedAndNonFiniteOnesSilenced() {
        #expect(IDisplayPCM.int16(fromFloat: 2, gain: 1) == 32767)
        #expect(IDisplayPCM.int16(fromFloat: -2, gain: 1) == -32767)
        #expect(IDisplayPCM.int16(fromFloat: .nan, gain: 1) == 0)
        #expect(IDisplayPCM.int16(fromFloat: .infinity, gain: 1) == 0)
        #expect(IDisplayPCM.int16(fromFloat: -.infinity, gain: 1) == 0)
    }

    @Test func gainAppliesAfterTheClamp() {
        #expect(IDisplayPCM.int16(fromFloat: 1, gain: 0.5) == 16384)
        #expect(IDisplayPCM.int16(fromFloat: 4, gain: 0.5) == 16384)
    }

    /// Little-endian Int16 pairs, divided by 32768.
    @Test func microphoneSamplesScaleBy32768() throws {
        let pcm = Data([
            0x00, 0x00, 0x00, 0x40, // 0, 16384
            0x00, 0xC0, 0xFF, 0x7F, // -16384, 32767
            0x00, 0x80, 0x01, 0x00, // -32768, 1
            0xFF, 0xFF, 0x00, 0x20, // -1, 8192
        ])
        let floats = try #require(IDisplayPCM.floats(fromS16LE: pcm))
        #expect(floats == [0, 0.5, -0.5, 0.999969482421875, -1, 0.000030517578125, -0.000030517578125, 0.25])
    }

    @Test func microphoneBlocksMustHoldWholeStereoFrames() {
        #expect(IDisplayPCM.floats(fromS16LE: Data()) == nil)
        #expect(IDisplayPCM.floats(fromS16LE: Data([1])) == nil)
        #expect(IDisplayPCM.floats(fromS16LE: Data([1, 2])) == nil)
        #expect(IDisplayPCM.floats(fromS16LE: Data([1, 2, 3])) == nil)
        #expect(IDisplayPCM.floats(fromS16LE: Data([1, 2, 3, 4, 5, 6])) == nil)
        #expect(IDisplayPCM.floats(fromS16LE: Data([0, 0, 0, 0]))?.count == 2)
    }

    /// The reader hands over slices of a larger buffer, which do not start
    /// at index zero.
    @Test func aSliceIsReadFromItsOwnStart() {
        let buffer = Data([0xEE, 0xEE, 0xEE, 0x00, 0x40, 0x00, 0xC0])
        #expect(IDisplayPCM.floats(fromS16LE: buffer.dropFirst(3)) == [0.5, -0.5])
    }
}

/// The virtual display's serial number is FNV-1a of the receiver's ID or
/// name. macOS keys the saved arrangement and resolution on it, so these
/// values must never change. The first three are the published FNV-1a 32-bit
/// test vectors.
struct StableSerialTests {
    @Test func matchesThePublishedFNV1aVectors() {
        #expect(stableSerial("") == 0x811C_9DC5)
        #expect(stableSerial("a") == 0xE40C_292C)
        #expect(stableSerial("foobar") == 0xBF9C_F968)
    }

    @Test func receiverNamesAndIDsKeepTheirSerial() {
        #expect(stableSerial("iMac") == 0x3164_B427)
        #expect(stableSerial("Studio Display") == 0xE2DB_8DD1)
        #expect(stableSerial("8C1A7B4E-52D0-4F6E-9A3B-0D1E2F3A4B5C") == 0x887C_5773)
        // Non-ASCII names hash their UTF-8 bytes.
        #expect(stableSerial("Büro") == 0xC9A2_5905)
    }
}
