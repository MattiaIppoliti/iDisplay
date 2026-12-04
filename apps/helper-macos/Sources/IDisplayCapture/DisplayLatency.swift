import CoreMedia
import Darwin
import Foundation
import IDisplayWire
import ScreenCaptureKit

/// Nanoseconds on the clock ScreenCaptureKit stamps frames with
/// (`mach_absolute_time`, which stops while the Mac sleeps).
public func iDisplayUptimeNanoseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
}

/// When the window server displayed this frame, on the clock of
/// `iDisplayUptimeNanoseconds`: the start of every latency measured here.
/// Nil when ScreenCaptureKit did not say.
public func iDisplayFrameDisplayNanoseconds(_ sampleBuffer: CMSampleBuffer) -> UInt64? {
    guard
        let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
        let ticks = (attachmentsArray.first?[.displayTime] as? NSNumber)?.uint64Value,
        case let nanos = iDisplayNanoseconds(machTicks: ticks),
        nanos != 0
    else {
        return nil
    }
    return nanos
}

/// `mach_absolute_time` ticks are not nanoseconds on Apple silicon. 0 for a
/// count too large to be a time.
func iDisplayNanoseconds(machTicks ticks: UInt64) -> UInt64 {
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else {
        return ticks
    }
    let divisor = UInt64(timebase.denom)
    let (high, low) = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
    // dividingFullWidth traps when the quotient does not fit.
    guard high < divisor else { return 0 }
    return divisor.dividingFullWidth((high, low)).quotient
}

/// What a window of latency samples says, in milliseconds.
public struct IDisplayLatencySummary: Equatable, Sendable {
    public let median: Double
    public let p95: Double
    public let sampleCount: Int
}

/// The latency samples of the last few seconds.
///
/// The picture can stand still for a long time, and then no frame is
/// measured. The window keeps its last samples through that, so the number
/// on screen does not blank between two keystrokes, and gives up on them
/// after `staleNanoseconds`.
public struct IDisplayLatencyWindow: Sendable {
    public static let spanNanoseconds: UInt64 = 3_000_000_000
    public static let staleNanoseconds: UInt64 = 60_000_000_000
    public static let capacity = 240

    private var samples: [(at: UInt64, milliseconds: Double)] = []

    public init() {}

    /// A latency below zero or above two seconds is a clock mix-up, not a
    /// measurement.
    public static func isPlausible(_ milliseconds: Double) -> Bool {
        milliseconds >= 0 && milliseconds <= 2000
    }

    public mutating func add(_ milliseconds: Double, at now: UInt64) {
        guard Self.isPlausible(milliseconds) else { return }
        samples.append((now, milliseconds))
        let oldest = now > Self.spanNanoseconds ? now - Self.spanNanoseconds : 0
        samples.removeAll { $0.at < oldest }
        if samples.count > Self.capacity {
            samples.removeFirst(samples.count - Self.capacity)
        }
    }

    public func summary(at now: UInt64) -> IDisplayLatencySummary? {
        guard let newest = samples.last,
              now < newest.at || now - newest.at <= Self.staleNanoseconds else {
            return nil
        }
        let sorted = samples.map(\.milliseconds).sorted()
        return IDisplayLatencySummary(
            median: Self.percentile(sorted, 50),
            p95: Self.percentile(sorted, 95),
            sampleCount: sorted.count
        )
    }

    /// Nearest rank: the smallest sample with at least `percent` of the
    /// window at or below it.
    static func percentile(_ sorted: [Double], _ percent: Int) -> Double {
        precondition(!sorted.isEmpty && (1...100).contains(percent))
        let rank = (sorted.count * percent + 99) / 100
        return sorted[max(rank, 1) - 1]
    }
}

/// Screen-to-screen latency of the 5K appliance, with the three parts it is
/// made of.
public struct IDisplayApplianceLatency: Equatable, Sendable {
    /// The Mac finished drawing the frame -> the iMac's panel started
    /// scanning it out.
    public let screenToScreen: IDisplayLatencySummary
    /// The Mac finished drawing -> the transport picked the frame up:
    /// ScreenCaptureKit's delivery and the wait behind the frame before it.
    public let captureMedian: Double
    /// Picked up -> last byte written: conversion, diff and the socket.
    public let sendMedian: Double
    /// Last byte read on the iMac -> on its panel: upload, render and the
    /// wait for the vblank.
    public let receiverMedian: Double
}

/// The sender's side of the worker's frame acks (IDS_ACK in IDisplayWire.h).
///
/// The transport tells it when each frame was captured and sent; a reader
/// thread on the video socket takes the acks. Both hosts' clocks are only
/// ever subtracted from themselves, so they need not agree.
final class ApplianceLatencyMeter: @unchecked Sendable {
    struct SentFrame {
        var capturedNanos: UInt64
        var pickedNanos: UInt64
        var sentNanos: UInt64
    }

    private let lock = NSLock()
    private var outstanding: [UInt64: SentFrame] = [:]
    private var total = IDisplayLatencyWindow()
    private var capture = IDisplayLatencyWindow()
    private var send = IDisplayLatencyWindow()
    private var receiver = IDisplayLatencyWindow()
    private var stopped = false
    private var lastLogNanos: UInt64 = 0

    /// Frames the worker never flips are never acked, so the table is
    /// pruned by the acks that do arrive and bounded besides.
    static let maximumOutstanding = 256

    /// Call before the frame's first byte is written, so its ack cannot
    /// arrive first; `finished` fills in `sentNanos`.
    func sent(frameID: UInt64, _ frame: SentFrame) {
        lock.lock()
        defer { lock.unlock() }
        if outstanding.count >= Self.maximumOutstanding,
           let oldest = outstanding.keys.min() {
            outstanding[oldest] = nil
        }
        outstanding[frameID] = frame
    }

    /// The last byte of `frameID` has been written.
    func finished(frameID: UInt64, at nanos: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        outstanding[frameID]?.sentNanos = nanos
    }

    /// One ack, read at `arrivedNanos` on this Mac's clock.
    func acknowledged(_ ack: ids_frame_ack, arrivedNanos: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = outstanding[ack.frame_id] else { return }
        // Acks come in frame order: nothing older is still on its way.
        outstanding = outstanding.filter { $0.key > ack.frame_id }
        guard frame.capturedNanos != 0 else { return }

        // Subtract before converting: a Double holds a difference of
        // nanoseconds exactly, but not two uptimes past 104 days.
        let milliseconds = { (from: UInt64, to: UInt64) -> Double in
            Double(Int64(bitPattern: to &- from)) / 1_000_000
        }
        // The worker wrote the ack `ack_delay_us` after the frame reached
        // the panel. The ack's own trip back is left in: well under a
        // millisecond on Thunderbolt, and it errs toward a higher number.
        let onPanel = milliseconds(frame.capturedNanos, arrivedNanos)
            - Double(ack.ack_delay_us) / 1000
        total.add(onPanel, at: arrivedNanos)
        capture.add(milliseconds(frame.capturedNanos, frame.pickedNanos), at: arrivedNanos)
        send.add(milliseconds(frame.pickedNanos, frame.sentNanos), at: arrivedNanos)
        receiver.add(Double(ack.present_us) / 1000, at: arrivedNanos)

        if arrivedNanos &- lastLogNanos >= 10_000_000_000,
           let latency = latencyLocked(at: arrivedNanos) {
            lastLogNanos = arrivedNanos
            fputs(
                String(
                    format: "latency: screen to screen p50=%.1f ms p95=%.1f ms " +
                        "(capture %.1f + send %.1f + iMac %.1f) samples=%d\n",
                    latency.screenToScreen.median,
                    latency.screenToScreen.p95,
                    latency.captureMedian,
                    latency.sendMedian,
                    latency.receiverMedian,
                    latency.screenToScreen.sampleCount
                ),
                stderr
            )
        }
    }

    func latency(at now: UInt64 = iDisplayUptimeNanoseconds()) -> IDisplayApplianceLatency? {
        lock.lock()
        defer { lock.unlock() }
        return latencyLocked(at: now)
    }

    private func latencyLocked(at now: UInt64) -> IDisplayApplianceLatency? {
        guard let screenToScreen = total.summary(at: now) else { return nil }
        return IDisplayApplianceLatency(
            screenToScreen: screenToScreen,
            captureMedian: capture.summary(at: now)?.median ?? 0,
            sendMedian: send.summary(at: now)?.median ?? 0,
            receiverMedian: receiver.summary(at: now)?.median ?? 0
        )
    }

    // MARK: Reading acks

    /// Reads acks from `socket` on a thread of its own until `stop()`. The
    /// thread works on a duplicate of the descriptor, so the transport can
    /// close its own whenever it likes; the duplicate goes at most one poll
    /// interval later.
    func startReading(socket: Int32) {
        let descriptor = dup(socket)
        guard descriptor >= 0 else { return }
        let thread = Thread { [self] in
            readAcks(from: descriptor)
            Darwin.close(descriptor)
        }
        thread.name = "com.mattiaippoliti.idisplay.capture.acks"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func readAcks(from descriptor: Int32) {
        let recordSize = Int(IDS_ACK_SIZE)
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: recordSize * 16)
        while !isStopped {
            var pending = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pending, 1, 100)
            if ready < 0, errno != EINTR { return }
            guard ready > 0 else { continue }

            // MSG_DONTWAIT, not O_NONBLOCK: the flag would be shared with
            // the transport's descriptor and its blocking sends.
            let count = chunk.withUnsafeMutableBytes {
                recv(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT)
            }
            if count == 0 { return }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                return
            }
            let arrived = iDisplayUptimeNanoseconds()
            buffer.append(contentsOf: chunk[0..<count])
            while buffer.count >= recordSize {
                var ack = ids_frame_ack()
                let status = buffer.withUnsafeBufferPointer {
                    ids_frame_ack_decode($0.baseAddress, &ack)
                }
                // Anything else on this socket is not ours to interpret;
                // the stream goes on without latency.
                guard status == IDS_RECORD_OK else { return }
                buffer.removeFirst(recordSize)
                acknowledged(ack, arrivedNanos: arrived)
            }
        }
    }
}
