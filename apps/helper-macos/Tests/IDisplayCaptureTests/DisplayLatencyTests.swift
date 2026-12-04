import Darwin
import Foundation
import IDisplayWire
import Testing
@testable import IDisplayCapture

@Suite struct DisplayLatencyTests {
    private static let second: UInt64 = 1_000_000_000
    private static let millisecond: UInt64 = 1_000_000

    /// GOLDEN_ACK in the worker's test (imac5k-core-test.c), which checks
    /// that its encoder writes exactly these bytes.
    private static let goldenAck: [UInt8] = [
        0x49, 0x44, 0x53, 0x41, 0x43, 0x4b, 0x30, 0x31,
        0x00, 0x00, 0x00, 0x20, 0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x4e, 0x20,
        0x00, 0x00, 0x01, 0xf4, 0x00, 0x00, 0x00, 0x00,
    ]
    private static let goldenFrameID: UInt64 = 0x0102_0304_0506_0708

    // MARK: Window

    @Test func theWindowReportsMedianAndP95() {
        var window = IDisplayLatencyWindow()
        #expect(window.summary(at: 0) == nil)
        for (index, value) in [30.0, 10, 50, 20, 40].enumerated() {
            window.add(value, at: Self.second + UInt64(index) * Self.millisecond)
        }
        let summary = window.summary(at: Self.second + 10 * Self.millisecond)
        #expect(summary == IDisplayLatencySummary(median: 30, p95: 50, sampleCount: 5))
    }

    @Test func nearestRankPercentiles() {
        #expect(IDisplayLatencyWindow.percentile([7], 50) == 7)
        #expect(IDisplayLatencyWindow.percentile([1, 2], 50) == 1)
        #expect(IDisplayLatencyWindow.percentile([1, 2, 3, 4], 50) == 2)
        #expect(IDisplayLatencyWindow.percentile(Array(stride(from: 1.0, through: 100, by: 1)), 95) == 95)
        #expect(IDisplayLatencyWindow.percentile([1, 2, 3], 100) == 3)
    }

    @Test func samplesOlderThanTheSpanLeaveWhenNewOnesArrive() {
        var window = IDisplayLatencyWindow()
        window.add(100, at: Self.second)
        window.add(20, at: Self.second + IDisplayLatencyWindow.spanNanoseconds + 1)
        #expect(window.summary(at: 10 * Self.second)?.median == 20)
        #expect(window.summary(at: 10 * Self.second)?.sampleCount == 1)
    }

    /// A still picture produces no frames to measure. The last number stays
    /// for a minute instead of blanking, then stops being claimed.
    @Test func theLastSamplesOutliveAQuietMinuteButNotMore() {
        var window = IDisplayLatencyWindow()
        window.add(25, at: Self.second)
        #expect(window.summary(at: Self.second + 59 * Self.second)?.median == 25)
        #expect(window.summary(at: Self.second + 61 * Self.second) == nil)
    }

    @Test func implausibleSamplesAreNotMeasurements() {
        var window = IDisplayLatencyWindow()
        window.add(-1, at: Self.second)
        window.add(2001, at: Self.second)
        window.add(.nan, at: Self.second)
        #expect(window.summary(at: Self.second) == nil)
    }

    @Test func theWindowIsBounded() {
        var window = IDisplayLatencyWindow()
        for index in 0..<(IDisplayLatencyWindow.capacity + 50) {
            window.add(1, at: Self.second + UInt64(index))
        }
        #expect(window.summary(at: Self.second + 1000)?.sampleCount == IDisplayLatencyWindow.capacity)
    }

    @Test func machTicksConvertWithoutOverflow() {
        var timebase = mach_timebase_info_data_t()
        #expect(mach_timebase_info(&timebase) == KERN_SUCCESS)
        // On Apple silicon (125/3) this count times 125 no longer fits in
        // 64 bits, while the answer does.
        let ticks: UInt64 = 1 << 58
        let expected = ticks / UInt64(timebase.denom) * UInt64(timebase.numer)
        let converted = iDisplayNanoseconds(machTicks: ticks)
        // Dividing first loses at most `numer` nanoseconds.
        #expect(converted >= expected && converted - expected <= UInt64(timebase.numer))
        #expect(iDisplayNanoseconds(machTicks: 0) == 0)
        // A count that is no time at all must not trap.
        if timebase.numer > timebase.denom {
            #expect(iDisplayNanoseconds(machTicks: .max) == 0)
        }
    }

    // MARK: Appliance acks

    private func ack(frame: UInt64, presentMicros: UInt32, delayMicros: UInt32) -> ids_frame_ack {
        ids_frame_ack(frame_id: frame, present_us: presentMicros, ack_delay_us: delayMicros)
    }

    /// Drawn at 1.000 s, picked up 8 ms later, last byte 4 ms after that.
    /// The ack arrives at 1.030 s and says it was written 2 ms after the
    /// frame reached the panel, 13 ms after its last byte was read.
    @Test func anAckBecomesScreenToScreenLatencyAndItsParts() throws {
        let meter = ApplianceLatencyMeter()
        meter.sent(frameID: 7, .init(
            capturedNanos: Self.second,
            pickedNanos: Self.second + 8 * Self.millisecond,
            sentNanos: 0
        ))
        meter.finished(frameID: 7, at: Self.second + 12 * Self.millisecond)
        let arrived = Self.second + 30 * Self.millisecond
        meter.acknowledged(ack(frame: 7, presentMicros: 13_000, delayMicros: 2_000), arrivedNanos: arrived)

        let latency = try #require(meter.latency(at: arrived))
        #expect(latency.screenToScreen == IDisplayLatencySummary(median: 28, p95: 28, sampleCount: 1))
        #expect(latency.captureMedian == 8)
        #expect(latency.sendMedian == 4)
        #expect(latency.receiverMedian == 13)
    }

    @Test func anAckForAnUnknownFrameMeasuresNothing() {
        let meter = ApplianceLatencyMeter()
        meter.acknowledged(ack(frame: 3, presentMicros: 1, delayMicros: 1), arrivedNanos: Self.second)
        #expect(meter.latency(at: Self.second) == nil)
    }

    /// The worker applies some frames without flipping them and never acks
    /// those. The next ack clears them, and each frame is measured once.
    @Test func framesTheWorkerSkippedAreForgottenAndNoFrameCountsTwice() throws {
        let meter = ApplianceLatencyMeter()
        for frame in UInt64(1)...3 {
            meter.sent(frameID: frame, .init(
                capturedNanos: Self.second,
                pickedNanos: Self.second,
                sentNanos: Self.second
            ))
        }
        let arrived = Self.second + 20 * Self.millisecond
        meter.acknowledged(ack(frame: 2, presentMicros: 0, delayMicros: 0), arrivedNanos: arrived)
        meter.acknowledged(ack(frame: 1, presentMicros: 0, delayMicros: 0), arrivedNanos: arrived)
        meter.acknowledged(ack(frame: 2, presentMicros: 0, delayMicros: 0), arrivedNanos: arrived)
        #expect(try #require(meter.latency(at: arrived)).screenToScreen.sampleCount == 1)

        meter.acknowledged(ack(frame: 3, presentMicros: 0, delayMicros: 0), arrivedNanos: arrived)
        #expect(try #require(meter.latency(at: arrived)).screenToScreen.sampleCount == 2)
    }

    @Test func aFrameWithoutACaptureTimeIsNotMeasured() {
        let meter = ApplianceLatencyMeter()
        meter.sent(frameID: 1, .init(capturedNanos: 0, pickedNanos: 5, sentNanos: 6))
        meter.acknowledged(ack(frame: 1, presentMicros: 0, delayMicros: 0), arrivedNanos: Self.second)
        #expect(meter.latency(at: Self.second) == nil)
    }

    @Test func theOutstandingTableIsBounded() {
        let meter = ApplianceLatencyMeter()
        let count = UInt64(ApplianceLatencyMeter.maximumOutstanding)
        for frame in 0..<(count + 10) {
            meter.sent(frameID: frame, .init(capturedNanos: 1, pickedNanos: 1, sentNanos: 1))
        }
        // The ten oldest were dropped to make room.
        meter.acknowledged(ack(frame: 9, presentMicros: 0, delayMicros: 0), arrivedNanos: Self.second)
        #expect(meter.latency(at: Self.second) == nil)
        meter.acknowledged(ack(frame: 10, presentMicros: 0, delayMicros: 0), arrivedNanos: Self.second)
        #expect(meter.latency(at: Self.second) != nil)
    }

    /// The reader thread against a real socket: the worker's golden record,
    /// split across two writes, then the sender's end closing.
    @Test func theReaderTakesTheWorkersRecordOffTheSocket() throws {
        var sockets: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[1]) }

        let meter = ApplianceLatencyMeter()
        let now = iDisplayUptimeNanoseconds()
        meter.sent(frameID: Self.goldenFrameID, .init(
            capturedNanos: now - 30 * Self.millisecond,
            pickedNanos: now - 22 * Self.millisecond,
            sentNanos: now - 18 * Self.millisecond
        ))
        meter.startReading(socket: sockets[0])
        // The meter reads from its own duplicate.
        close(sockets[0])

        #expect(write(sockets[1], Self.goldenAck, 20) == 20)
        usleep(20_000)
        #expect(meter.latency() == nil)
        #expect(Self.goldenAck.withUnsafeBytes { write(sockets[1], $0.baseAddress! + 20, 12) } == 12)

        var latency: IDisplayApplianceLatency?
        for _ in 0..<200 where latency == nil {
            usleep(10_000)
            latency = meter.latency()
        }
        meter.stop()
        let measured = try #require(latency)
        // 30 ms old when registered, minus the 0.5 ms the record says it
        // waited, plus however long this test took to get here.
        #expect(measured.screenToScreen.median >= 29.5)
        #expect(measured.screenToScreen.median < 2000)
        #expect(measured.receiverMedian == 20)
        #expect(measured.captureMedian == 8)
        #expect(measured.sendMedian == 4)
    }

    @Test func bytesThatAreNotAnAckEndTheReaderWithoutAMeasurement() {
        var sockets: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
        defer { close(sockets[1]) }

        let meter = ApplianceLatencyMeter()
        meter.sent(frameID: Self.goldenFrameID, .init(capturedNanos: 1, pickedNanos: 1, sentNanos: 1))
        meter.startReading(socket: sockets[0])
        close(sockets[0])

        var garbage = Self.goldenAck
        garbage[0] = 0x58
        #expect(write(sockets[1], garbage, garbage.count) == garbage.count)
        #expect(write(sockets[1], Self.goldenAck, Self.goldenAck.count) == Self.goldenAck.count)
        usleep(150_000)
        meter.stop()
        #expect(meter.latency() == nil)
    }
}
