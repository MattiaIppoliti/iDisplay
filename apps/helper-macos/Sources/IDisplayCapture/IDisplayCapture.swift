import IDisplayWire
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit
import CGVirtualDisplayPrivate

public struct IDisplayCaptureError: Error, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        message
    }
}

public struct IDisplayVirtualDisplayConfiguration: Sendable {
    public var name: String
    public var logicalWidth: Int
    public var logicalHeight: Int
    public var refreshRate: Double
    public var pixelsPerInch: Double
    public var vendorID: UInt32
    public var productID: UInt32
    public var serialNumber: UInt32

    public init(
        name: String,
        logicalWidth: Int = 2560,
        logicalHeight: Int = 1440,
        refreshRate: Double = 60,
        pixelsPerInch: Double = 220,
        vendorID: UInt32 = 0x4944,
        productID: UInt32 = 0xD150,
        serialNumber: UInt32
    ) {
        self.name = name
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.refreshRate = refreshRate
        self.pixelsPerInch = pixelsPerInch
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
    }

    public var physicalWidth: Int {
        logicalWidth * 2
    }

    public var physicalHeight: Int {
        logicalHeight * 2
    }

    // BetterDisplay's raw CGVirtualDisplaySettings mode list, captured in
    // LLDB on macOS 27: 1280x720 through 7552x4248 in 64x36 steps, followed
    // by the 7680x4320 ceiling. These are raw pixel modes; WindowServer
    // synthesizes the corresponding HiDPI logical modes from them.
    var flexibleScalingBackingSizes: [(width: Int, height: Int)] {
        var sizes = stride(
            from: 1280,
            through: 7552,
            by: 64
        ).map { width in
            (
                width: width,
                height: width * logicalHeight / logicalWidth
            )
        }
        let ceilingWidth = max(7680, physicalWidth)
        sizes.append((width: ceilingWidth, height: ceilingWidth * logicalHeight / logicalWidth))
        if !sizes.contains(where: { $0.width == physicalWidth && $0.height == physicalHeight }) {
            sizes.append((width: physicalWidth, height: physicalHeight))
        }
        return sizes
    }

    var maximumBackingWidth: Int {
        flexibleScalingBackingSizes.last?.width ?? physicalWidth
    }

    var maximumBackingHeight: Int {
        flexibleScalingBackingSizes.last?.height ?? physicalHeight
    }
}

@MainActor
public final class IDisplayVirtualDisplay {
    private let display: CGVirtualDisplay
    private let configuration: IDisplayVirtualDisplayConfiguration

    public let displayID: CGDirectDisplayID

    /// Whether this macOS still has the private CGVirtualDisplay classes and
    /// methods iDisplay calls. Checked at run time, never bound at launch.
    public nonisolated static var isSupported: Bool { IDSVirtualDisplayAPIAvailable() }

    public init(configuration: IDisplayVirtualDisplayConfiguration) throws {
        self.configuration = configuration

        // Private API, looked up at run time: see CGVirtualDisplayPrivate.h.
        guard let descriptor = IDSNewVirtualDisplayDescriptor(),
              let settings = IDSNewVirtualDisplaySettings() else {
            throw IDisplayCaptureError(
                "this version of macOS no longer offers CGVirtualDisplay, " +
                "so iDisplay cannot add its display"
            )
        }
        descriptor.setDispatchQueue(.main)
        descriptor.name = configuration.name
        // Match BetterDisplay exactly: its descriptor ceiling is 7680x4320.
        // The pretty picker disappears if this ceiling is reduced to 5K.
        descriptor.maxPixelsWide = UInt32(configuration.maximumBackingWidth)
        descriptor.maxPixelsHigh = UInt32(configuration.maximumBackingHeight)
        descriptor.sizeInMillimeters = CGSize(
            width: Double(configuration.physicalWidth) * 25.4 / configuration.pixelsPerInch,
            height: Double(configuration.physicalHeight) * 25.4 / configuration.pixelsPerInch
        )
        descriptor.vendorID = configuration.vendorID
        descriptor.productID = configuration.productID
        descriptor.serialNum = configuration.serialNumber
        descriptor.terminationHandler = { _, _ in
            fputs("iDisplay virtual display terminated by WindowServer\n", stderr)
        }

        guard let display = IDSNewVirtualDisplay(descriptor) else {
            throw IDisplayCaptureError("macOS refused to create the iDisplay virtual display")
        }
        self.display = display

        settings.hiDPI = 1

        // Match BetterDisplay's raw mode ordering as captured in LLDB.
        // Crucially, the list is ascending from 1280x720; BetterDisplay does
        // not put 5120x2880 first.
        let backingSizes = configuration.flexibleScalingBackingSizes

        settings.modes = try backingSizes.map { size in
            guard let mode = IDSNewVirtualDisplayMode(
                UInt(size.width),
                UInt(size.height),
                configuration.refreshRate
            ) else {
                throw IDisplayCaptureError("macOS refused virtual display mode \(size.width)x\(size.height)")
            }
            return mode
        }

        fputs(
            "iDisplay virtual display flexible scaling: " +
            "rawModes=\(backingSizes.count) " +
            "range=\(backingSizes.first!.width)x" +
            "\(backingSizes.first!.height)-" +
            "\(backingSizes.last!.width)x" +
            "\(backingSizes.last!.height) " +
            "defaultTarget=\(configuration.logicalWidth)x" +
            "\(configuration.logicalHeight)@2x\n",
            stderr
        )

        guard display.apply(settings) else {
            throw IDisplayCaptureError("CGVirtualDisplay.apply failed")
        }

        displayID = display.displayID
    }

    public func waitUntilReady(
        requireConfiguredLogicalSize: Bool = true
    ) async throws {
        for _ in 0..<50 {
            let online = CGDisplayIsOnline(displayID) == 1
            let active = CGDisplayIsActive(displayID) == 1
            let bounds = CGDisplayBounds(displayID)
            let logicalSizeReady =
                !requireConfiguredLogicalSize
                || (
                    Int(bounds.width.rounded()) == configuration.logicalWidth
                    && Int(bounds.height.rounded()) == configuration.logicalHeight
                )

            if online, active, logicalSizeReady {
                return
            }

            try await Task.sleep(for: .milliseconds(100))
        }

        let online = CGDisplayIsOnline(displayID) == 1
        let active = CGDisplayIsActive(displayID) == 1
        let bounds = CGDisplayBounds(displayID)

        if requireConfiguredLogicalSize {
            throw IDisplayCaptureError(
                "virtual display did not settle at " +
                "\(configuration.logicalWidth)x\(configuration.logicalHeight) logical " +
                "(online=\(online) active=\(active) bounds=\(bounds))"
            )
        }

        throw IDisplayCaptureError(
            "virtual display did not become ready " +
            "(online=\(online) active=\(active) bounds=\(bounds))"
        )
    }
}

public func iDisplayFindScreenCaptureDisplay(
    displayID: CGDirectDisplayID
) async throws -> SCDisplay {
    var lastDisplays: [SCDisplay] = []

    for _ in 0..<50 {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        lastDisplays = content.displays

        if let display = content.displays.first(where: { $0.displayID == displayID }) {
            return display
        }

        try await Task.sleep(for: .milliseconds(100))
    }

    let visible = lastDisplays.map {
        "id=\($0.displayID) \($0.width)x\($0.height)"
    }.joined(separator: ", ")

    throw IDisplayCaptureError(
        "virtual display \(displayID) never appeared in ScreenCaptureKit; " +
        "visible displays: [\(visible)]"
    )
}

public func iDisplayFrameStatus(_ sampleBuffer: CMSampleBuffer) -> SCFrameStatus {
    guard
        let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
        let attachments = attachmentsArray.first,
        let rawValue = attachments[.status] as? Int,
        let status = SCFrameStatus(rawValue: rawValue)
    else {
        return .complete
    }

    return status
}


public func iDisplayFrameDirtyRects(
    _ sampleBuffer: CMSampleBuffer
) -> [CGRect]? {
    guard
        let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
        let attachments = attachmentsArray.first,
        let rawRects = attachments[.dirtyRects] as? NSArray
    else {
        return nil
    }

    var rects: [CGRect] = []
    rects.reserveCapacity(rawRects.count)

    for element in rawRects {
        if let value = element as? NSValue {
            rects.append(value.rectValue)
            continue
        }

        guard let dictionary = element as? NSDictionary,
              let x = dictionary.object(forKey: "X") as? NSNumber,
              let y = dictionary.object(forKey: "Y") as? NSNumber,
              let width = dictionary.object(forKey: "Width") as? NSNumber,
              let height = dictionary.object(forKey: "Height") as? NSNumber
        else {
            return nil
        }

        rects.append(
            CGRect(
                x: CGFloat(x.doubleValue),
                y: CGFloat(y.doubleValue),
                width: CGFloat(width.doubleValue),
                height: CGFloat(height.doubleValue)
            )
        )
    }

    return rects
}

struct IDisplayDamageRegion: Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var pixelCount: Int {
        width * height
    }

}

private let iDisplayFrameWidth = 5120
private let iDisplayFrameHeight = 2880
private let iDisplayMaximumDeltaRects = 64
private let iDisplayFullFrameThresholdPixels =
    iDisplayFrameWidth * iDisplayFrameHeight * 4 / 5

func iDisplayNormalizeDamageRects(
    _ rects: [CGRect]
) -> [IDisplayDamageRegion] {
    let frameBounds = CGRect(
        x: 0,
        y: 0,
        width: iDisplayFrameWidth,
        height: iDisplayFrameHeight
    )

    var regions: [IDisplayDamageRegion] = []
    regions.reserveCapacity(rects.count)

    for rect in rects {
        let standardized = rect.standardized
        guard standardized.minX.isFinite,
              standardized.minY.isFinite,
              standardized.maxX.isFinite,
              standardized.maxY.isFinite else {
            continue
        }

        let clipped = standardized.intersection(frameBounds)
        if clipped.isNull || clipped.isEmpty {
            continue
        }

        var x0 = max(0, Int(floor(clipped.minX)))
        let y0 = max(0, Int(floor(clipped.minY)))
        var x1 = min(iDisplayFrameWidth, Int(ceil(clipped.maxX)))
        let y1 = min(iDisplayFrameHeight, Int(ceil(clipped.maxY)))

        if x0 % 2 != 0 {
            x0 -= 1
        }
        if x1 % 2 != 0 {
            x1 = min(iDisplayFrameWidth, x1 + 1)
        }

        guard x1 > x0, y1 > y0 else {
            continue
        }

        regions.append(
            IDisplayDamageRegion(
                x: x0,
                y: y0,
                width: x1 - x0,
                height: y1 - y0
            )
        )
    }

    return iDisplayCoalesceDamageRegions(regions)
}

private func iDisplayCoalesceDamageRegions(
    _ regions: [IDisplayDamageRegion]
) -> [IDisplayDamageRegion] {
    var result = regions
    var index = 0

    while index < result.count {
        var candidate = index + 1
        while candidate < result.count {
            let first = result[index]
            let second = result[candidate]
            let overlaps =
                first.x < second.x + second.width
                && second.x < first.x + first.width
                && first.y < second.y + second.height
                && second.y < first.y + first.height

            if overlaps {
                let x0 = min(first.x, second.x)
                let y0 = min(first.y, second.y)
                let x1 = max(first.x + first.width, second.x + second.width)
                let y1 = max(first.y + first.height, second.y + second.height)
                result[index] = IDisplayDamageRegion(
                    x: x0,
                    y: y0,
                    width: x1 - x0,
                    height: y1 - y0
                )
                result.remove(at: candidate)
                candidate = index + 1
            } else {
                candidate += 1
            }
        }
        index += 1
    }

    return result
}

enum IDisplayPendingDamage: Equatable {
    case full
    case regions([IDisplayDamageRegion])
}

enum IDisplayFullDamageReason: String, Equatable {
    case initialFrame = "initial"
    case missingMetadata = "missing-metadata"
    case rectLimit = "rect-limit"
    case coverageThreshold = "coverage-threshold"
    case mergedRectLimit = "merged-rect-limit"
    case mergedCoverageThreshold = "merged-coverage-threshold"
    case contentRectLimit = "content-rect-limit"
    case contentCoverageThreshold = "content-coverage-threshold"
}

struct IDisplayDamageDecision: Equatable {
    let damage: IDisplayPendingDamage
    let pixelCount: Int?
    let rectCount: Int
    let fullReason: IDisplayFullDamageReason?
    let candidateRegions: [IDisplayDamageRegion]?

    init(
        damage: IDisplayPendingDamage,
        pixelCount: Int?,
        rectCount: Int,
        fullReason: IDisplayFullDamageReason?,
        candidateRegions: [IDisplayDamageRegion]? = nil
    ) {
        self.damage = damage
        self.pixelCount = pixelCount
        self.rectCount = rectCount
        self.fullReason = fullReason
        self.candidateRegions = candidateRegions
    }
}

func iDisplayAnalyzeRegions(
    _ regions: [IDisplayDamageRegion],
    rectLimitReason: IDisplayFullDamageReason,
    coverageReason: IDisplayFullDamageReason
) -> IDisplayDamageDecision {
    let pixels = regions.reduce(0) { partial, region in
        partial + region.pixelCount
    }

    if regions.count > iDisplayMaximumDeltaRects {
        return IDisplayDamageDecision(
            damage: .full,
            pixelCount: pixels,
            rectCount: regions.count,
            fullReason: rectLimitReason,
            candidateRegions: regions
        )
    }

    if pixels >= iDisplayFullFrameThresholdPixels {
        return IDisplayDamageDecision(
            damage: .full,
            pixelCount: pixels,
            rectCount: regions.count,
            fullReason: coverageReason,
            candidateRegions: regions
        )
    }

    return IDisplayDamageDecision(
        damage: .regions(regions),
        pixelCount: pixels,
        rectCount: regions.count,
        fullReason: nil,
        candidateRegions: regions
    )
}

func iDisplayDamageDecision(
    from rects: [CGRect]?
) -> IDisplayDamageDecision {
    guard let rects else {
        return IDisplayDamageDecision(
            damage: .full,
            pixelCount: nil,
            rectCount: 0,
            fullReason: .missingMetadata
        )
    }

    return iDisplayAnalyzeRegions(
        iDisplayNormalizeDamageRects(rects),
        rectLimitReason: .rectLimit,
        coverageReason: .coverageThreshold
    )
}

func iDisplayDamageState(
    from rects: [CGRect]?
) -> IDisplayPendingDamage {
    iDisplayDamageDecision(from: rects).damage
}

func iDisplayMergeDamageDecision(
    _ first: IDisplayDamageDecision,
    _ second: IDisplayDamageDecision
) -> IDisplayDamageDecision {
    guard let firstRegions = first.candidateRegions else {
        return first
    }
    guard let secondRegions = second.candidateRegions else {
        return second
    }

    return iDisplayAnalyzeRegions(
        iDisplayCoalesceDamageRegions(firstRegions + secondRegions),
        rectLimitReason: .mergedRectLimit,
        coverageReason: .mergedCoverageThreshold
    )
}

func iDisplayMergeDamage(
    _ first: IDisplayPendingDamage,
    _ second: IDisplayPendingDamage
) -> IDisplayPendingDamage {
    switch (first, second) {
    case (.full, _), (_, .full):
        return .full
    case let (.regions(firstRegions), .regions(secondRegions)):
        return iDisplayAnalyzeRegions(
            iDisplayCoalesceDamageRegions(firstRegions + secondRegions),
            rectLimitReason: .mergedRectLimit,
            coverageReason: .mergedCoverageThreshold
        ).damage
    }
}

private struct FrameSendResult {
    let payloadBytes: Int
    let sendDurationSeconds: Double
    let conversionDurationSeconds: Double?
    let packingDurationSeconds: Double
    let isFullFrame: Bool
    let rectCount: Int
    let decision: IDisplayDamageDecision
    let refinementDurationSeconds: Double
    let refinementApplied: Bool
    let refinementChangedPairCount: Int
    let refinementChangedWireByteCount: Int
    let refinementMeanWireByteDelta: Double
    let refinementMaxWireByteDelta: Int
}

private enum FrameSendOutcome {
    case sent(FrameSendResult)
    case unchanged(candidatePixels: Int)
}

/// IDS_STOP_* in IDisplayWire.h; the worker shows a sentence for each.
public enum IDisplayStreamStopReason: UInt8, Sendable {
    case asleep = 1
    case stopped = 2
    case quit = 3
    case captureFailed = 4
    case restarting = 5
}

/// The records the appliance's video worker reads on the video port.
/// IDisplayWire.h owns their layout: the worker decodes with the functions
/// that sit beside these encoders.
enum ApplianceVideoRecord {
    static let headerSize = Int(IDS_FRAME_HEADER_SIZE)
    static let rectSize = Int(IDS_RECT_SIZE)

    static func frameHeader(
        frameID: UInt64,
        ptsNanos: UInt64,
        fourCC: OSType,
        planeCount: Int,
        stride0: Int,
        stride1: Int,
        size0: Int,
        size1: Int,
        rectCount: Int
    ) throws -> [UInt8] {
        guard stride0 <= Int(UInt32.max),
              stride1 <= Int(UInt32.max),
              size0 <= Int(UInt32.max),
              size1 <= Int(UInt32.max),
              rectCount <= Int(UInt32.max) else {
            throw IDisplayCaptureError(
                "frame metadata exceeds transport protocol limits"
            )
        }

        var record = ids_frame_header(
            frame_id: frameID,
            pts_nanos: ptsNanos,
            width: UInt32(iDisplayFrameWidth),
            height: UInt32(iDisplayFrameHeight),
            fourcc: fourCC,
            plane_count: UInt32(planeCount),
            stride_y: UInt32(stride0),
            stride_uv: UInt32(stride1),
            size_y: UInt32(size0),
            size_uv: UInt32(size1),
            rect_count: UInt32(rectCount)
        )
        var header = [UInt8](repeating: 0, count: Self.headerSize)
        ids_frame_header_encode(&header, &record)
        return header
    }

    static func cursor(x: UInt32, y: UInt32, visible: Bool) -> [UInt8] {
        var record = ids_cursor_record(x: x, y: y, visible: visible ? 1 : 0)
        var bytes = [UInt8](repeating: 0, count: Self.headerSize)
        ids_cursor_record_encode(&bytes, &record)
        return bytes
    }

    static func stop(_ reason: IDisplayStreamStopReason) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: Self.headerSize)
        ids_stop_record_encode(&bytes, reason.rawValue)
        return bytes
    }

    /// Writes one rect descriptor at `offset` of `descriptors`.
    static func put(
        _ region: IDisplayDamageRegion,
        into descriptors: inout [UInt8],
        at offset: Int
    ) {
        precondition(offset >= 0 && offset + rectSize <= descriptors.count)
        var rect = ids_rect(
            x: UInt32(region.x),
            y: UInt32(region.y),
            width: UInt32(region.width),
            height: UInt32(region.height)
        )
        descriptors.withUnsafeMutableBufferPointer { bytes in
            ids_rect_encode(bytes.baseAddress! + offset, &rect)
        }
    }
}

private final class TcpFrameSender: @unchecked Sendable {
    private static let rectDescriptorSize = ApplianceVideoRecord.rectSize

    private var socketFD: Int32
    private let capabilities: UInt8?
    var supportsCursor: Bool { capabilities == 1 }
    private let converter: ApplianceFrameConverter
    var format: ApplianceFrameFormat { converter.format }
    private var deltaStorage: UnsafeMutableRawPointer?
    private var deltaCapacity = 0
    /// Screen-to-screen latency from the worker's frame acks. A worker that
    /// sends none leaves it empty.
    let latency = ApplianceLatencyMeter()

    init(target: String, preferredFormat: ApplianceFrameFormat) throws {
        let socket = try LinkSocket.open(try IDisplayTransportEndpoint(target: target), profile: .video)
        socketFD = socket
        let greeting = Self.readCapabilities(socket)
        capabilities = greeting.cursor
        // 10-bit only when the worker said it can show it; an older worker
        // keeps getting 4:2:2.
        let format: ApplianceFrameFormat =
            preferredFormat == .rgb10 && greeting.formats & UInt8(IDS_FORMAT_L10R) != 0
            ? .rgb10 : .yuv422
        if format != preferredFormat {
            fputs("transport: the iMac cannot show \(preferredFormat.name); sending \(format.name)\n", stderr)
        }
        do {
            converter = try ApplianceFrameConverter(format: format)
        } catch {
            Darwin.close(socket)
            throw error
        }

        var sendBufferBytes: Int32 = 0
        var sendBufferLength = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(
            socketFD,
            SOL_SOCKET,
            SO_SNDBUF,
            &sendBufferBytes,
            &sendBufferLength
        ) == 0 {
            fputs(
                "transport socket: SO_SNDBUF=\(sendBufferBytes) bytes\n",
                stderr
            )
        } else {
            fputs(
                "warning: getsockopt(SO_SNDBUF) failed: " +
                String(cString: strerror(errno)) + "\n",
                stderr
            )
        }
        // The greeting has been read; from here on the worker only writes
        // frame acks.
        latency.startReading(socket: socketFD)
    }

    // Older receivers send nothing. They continue to receive ordinary frames.
    // A worker that shows more than 4:2:2 follows the cursor byte with
    // IDS_FORMATS_MAGIC and a byte of IDS_FORMAT_* bits, in the same write;
    // the short wait only costs time against a worker that sends neither.
    private static func readCapabilities(_ fd: Int32) -> (cursor: UInt8?, formats: UInt8) {
        var timeout = timeval(tv_sec: 0, tv_usec: 750_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { return (nil, 0) }
        var greeting = [UInt8](repeating: 0, count: 8)
        let received = greeting.withUnsafeMutableBytes {
            recv(fd, $0.baseAddress, $0.count, MSG_WAITALL)
        }
        guard received == greeting.count,
              greeting.elementsEqual(IDS_CAP_MAGIC.utf8) else { return (nil, 0) }
        timeout = timeval(tv_sec: 5, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { return (nil, 0) }
        var flags: UInt8 = 0
        guard recv(fd, &flags, 1, 0) == 1, flags == 48 || flags == 49 else { return (nil, 0) }
        return (flags - 48, readFormats(fd))
    }

    private static func readFormats(_ fd: Int32) -> UInt8 {
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { return 0 }
        var message = [UInt8](repeating: 0, count: Int(IDS_FORMATS_MESSAGE_SIZE))
        let received = message.withUnsafeMutableBytes {
            recv(fd, $0.baseAddress, $0.count, MSG_WAITALL)
        }
        guard received == message.count,
              message.prefix(8).elementsEqual(IDS_FORMATS_MAGIC.utf8) else { return 0 }
        return message[8]
    }

    func sendCursor(x: UInt32, y: UInt32, visible: Bool) throws {
        try sendHeader(ApplianceVideoRecord.cursor(x: x, y: y, visible: visible))
    }

    func sendStop(_ reason: IDisplayStreamStopReason) throws {
        guard capabilities != nil else { return }
        try sendHeader(ApplianceVideoRecord.stop(reason))
    }

    deinit {
        latency.stop()
        free(deltaStorage)
        if socketFD >= 0 {
            Darwin.close(socketFD)
        }
    }

    func sendFrame(
        pixelBuffer: CVPixelBuffer,
        frameID: UInt64,
        ptsNanos: UInt64,
        decision: IDisplayDamageDecision
    ) throws -> FrameSendOutcome {
        try sendConverted(
            pixelBuffer: pixelBuffer,
            frameID: frameID,
            ptsNanos: ptsNanos,
            decision: decision
        )
    }

    private func sendConverted(
        pixelBuffer: CVPixelBuffer,
        frameID: UInt64,
        ptsNanos: UInt64,
        decision: IDisplayDamageDecision
    ) throws -> FrameSendOutcome {
        let format = converter.format
        guard CVPixelBufferGetPixelFormatType(pixelBuffer)
                == format.capturePixelFormat else {
            throw IDisplayCaptureError(
                "\(format.name) transport got a ScreenCaptureKit buffer in another pixel format"
            )
        }
        guard CVPixelBufferGetWidth(pixelBuffer) == ApplianceFrameConverter.width,
              CVPixelBufferGetHeight(pixelBuffer) == ApplianceFrameConverter.height,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 0 else {
            throw IDisplayCaptureError(
                "\(format.name) transport expected a packed 5120x2880 frame"
            )
        }
        let stride = converter.stride
        let byteCount = converter.byteCount

        let effectiveDecision: IDisplayDamageDecision
        if frameID == 0 {
            effectiveDecision = IDisplayDamageDecision(
                damage: .full,
                pixelCount: nil,
                rectCount: 0,
                fullReason: .initialFrame
            )
        } else {
            effectiveDecision = decision
        }

        let conversionDamage = converter.conversionDamage(
            for: effectiveDecision
        )
        let converted = try converter.convert(
            pixelBuffer: pixelBuffer,
            damage: conversionDamage
        )
        let refinement = try converter.refineConvertedDamage(
            decision: effectiveDecision
        )
        let refinedDecision = refinement.decision

        if case let .regions(regions) = refinedDecision.damage,
           regions.isEmpty {
            return .unchanged(
                candidatePixels: effectiveDecision.pixelCount ?? 0
            )
        }

        switch refinedDecision.damage {
        case .full:
            let header = try ApplianceVideoRecord.frameHeader(
                frameID: frameID,
                ptsNanos: ptsNanos,
                fourCC: format.fourCC,
                planeCount: 1,
                stride0: stride,
                stride1: 0,
                size0: byteCount,
                size1: 0,
                rectCount: 0
            )

            let start = DispatchTime.now().uptimeNanoseconds
            try sendHeader(header)
            try sendAll(converted.base, count: byteCount)
            let end = DispatchTime.now().uptimeNanoseconds
            try converter.commitReference(damage: conversionDamage)

            return .sent(
                FrameSendResult(
                    payloadBytes: byteCount,
                    sendDurationSeconds: Double(end - start) / 1_000_000_000,
                    conversionDurationSeconds: converted.durationSeconds,
                    packingDurationSeconds: 0,
                    isFullFrame: true,
                    rectCount: 0,
                    decision: refinedDecision,
                    refinementDurationSeconds: refinement.durationSeconds,
                    refinementApplied: refinement.applied,
                    refinementChangedPairCount:
                        refinement.changedPairCount,
                    refinementChangedWireByteCount:
                        refinement.changedWireByteCount,
                    refinementMeanWireByteDelta:
                        refinement.meanWireByteDelta,
                    refinementMaxWireByteDelta:
                        refinement.maxWireByteDelta
                )
            )

        case let .regions(regions):
            let bytesPerPixel = format.bytesPerPixel
            let payloadBytes = regions.reduce(0) { $0 + $1.pixelCount * bytesPerPixel }
            if payloadBytes > deltaCapacity {
                free(deltaStorage)
                deltaStorage = malloc(payloadBytes)
                deltaCapacity = deltaStorage == nil ? 0 : payloadBytes
            }
            guard let deltaStorage else {
                throw IDisplayCaptureError("failed to allocate packed delta buffer")
            }
            var descriptors = [UInt8](
                repeating: 0,
                count: regions.count * Self.rectDescriptorSize
            )
            var payloadOffset = 0
            let packingStart = DispatchTime.now().uptimeNanoseconds

            for (index, region) in regions.enumerated() {
                let descriptorOffset = index * Self.rectDescriptorSize
                ApplianceVideoRecord.put(
                    region,
                    into: &descriptors,
                    at: descriptorOffset
                )

                let rowBytes = region.width * bytesPerPixel
                for row in 0..<region.height {
                    let sourceOffset =
                        (region.y + row) * stride
                        + region.x * bytesPerPixel
                    deltaStorage
                        .advanced(by: payloadOffset)
                        .copyMemory(
                            from: converted.base.advanced(by: sourceOffset),
                            byteCount: rowBytes
                        )
                    payloadOffset += rowBytes
                }
            }

            let packingEnd = DispatchTime.now().uptimeNanoseconds
            let packingDurationSeconds =
                Double(packingEnd - packingStart) / 1_000_000_000

            let header = try ApplianceVideoRecord.frameHeader(
                frameID: frameID,
                ptsNanos: ptsNanos,
                fourCC: format.fourCC,
                planeCount: 1,
                stride0: stride,
                stride1: 0,
                size0: payloadBytes,
                size1: 0,
                rectCount: regions.count
            )

            let start = DispatchTime.now().uptimeNanoseconds
            try sendHeader(header)
            try sendBytes(descriptors)
            try sendAll(deltaStorage, count: payloadBytes)
            let end = DispatchTime.now().uptimeNanoseconds
            try converter.commitReference(damage: conversionDamage)

            return .sent(
                FrameSendResult(
                    payloadBytes: descriptors.count + payloadBytes,
                    sendDurationSeconds: Double(end - start) / 1_000_000_000,
                    conversionDurationSeconds: converted.durationSeconds,
                    packingDurationSeconds: packingDurationSeconds,
                    isFullFrame: false,
                    rectCount: regions.count,
                    decision: refinedDecision,
                    refinementDurationSeconds: refinement.durationSeconds,
                    refinementApplied: refinement.applied,
                    refinementChangedPairCount:
                        refinement.changedPairCount,
                    refinementChangedWireByteCount:
                        refinement.changedWireByteCount,
                    refinementMeanWireByteDelta:
                        refinement.meanWireByteDelta,
                    refinementMaxWireByteDelta:
                        refinement.maxWireByteDelta
                )
            )
        }
    }

    private func sendHeader(_ header: [UInt8]) throws {
        try header.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else {
                throw IDisplayCaptureError(
                    "failed to access transport header"
                )
            }
            try sendAll(base, count: bytes.count)
        }
    }


    private func sendBytes(_ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { rawBytes in
            guard let base = rawBytes.baseAddress else {
                return
            }
            try sendAll(base, count: rawBytes.count)
        }
    }

    private func sendAll(_ base: UnsafeRawPointer, count: Int) throws {
        var offset = 0
        while offset < count {
            let sent = Darwin.send(
                socketFD,
                base.advanced(by: offset),
                count - offset,
                0
            )
            if sent < 0 {
                if errno == EINTR {
                    continue
                }
                throw IDisplayCaptureError(
                    "send() failed: \(String(cString: strerror(errno)))"
                )
            }
            if sent == 0 {
                throw IDisplayCaptureError(
                    "send() returned zero before payload completed"
                )
            }
            offset += sent
        }
    }

}

private struct PendingTransportFrame {
    let pixelBuffer: CVPixelBuffer
    let ptsNanos: UInt64
    /// When the oldest change this update carries was drawn. A frame that
    /// replaces an unsent one inherits its damage, and its age with it, so
    /// latency is measured from the change that waited longest.
    let capturedNanos: UInt64
    let decision: IDisplayDamageDecision

    var damage: IDisplayPendingDamage {
        decision.damage
    }
}

public struct IDisplayTransportSnapshot: Sendable {
    public let submittedFrames: Int
    public let replacedFrames: Int
    public let skippedFrames: Int
    public let sentFrames: Int
    public let refinedFrames: Int
    public let contentSkippedFrames: Int
    public let refinementCandidatePixels: UInt64
    public let refinementTileCoveragePixels: UInt64
    public let refinementChangedPairs: UInt64
    public let refinementChangedWireBytes: UInt64
    public let error: String?
}

public final class IDisplayAsyncFrameTransport: @unchecked Sendable {
    private let sender: TcpFrameSender
    private let worker = DispatchQueue(
        label: "com.mattiaippoliti.idisplay.capture.transport",
        qos: .userInteractive
    )
    private let lock = NSLock()

    private var pendingCursor: (x: UInt32, y: UInt32, visible: Bool)?
    private var cursorWriteScheduled = false
    public var supportsCursor: Bool { sender.supportsCursor }
    /// The layout this session sends: the one asked for, or 4:2:2 when the
    /// worker cannot show it. ScreenCaptureKit must deliver
    /// `format.capturePixelFormat`.
    public var format: ApplianceFrameFormat { sender.format }

    public func submitCursor(x: UInt32, y: UInt32, visible: Bool) {
        guard supportsCursor else { return }
        lock.lock()
        let needsWrite = !cursorWriteScheduled
        cursorWriteScheduled = true
        pendingCursor = (x, y, visible)
        lock.unlock()
        guard needsWrite else { return }
        worker.async { [self] in
            lock.lock()
            cursorWriteScheduled = false
            lock.unlock()
            sendPendingCursor()
        }
    }

    private func sendPendingCursor() {
        lock.lock()
        let cursor = pendingCursor
        pendingCursor = nil
        let failed = transportError != nil
        lock.unlock()
        guard let cursor, !failed else { return }
        do {
            try sender.sendCursor(x: cursor.x, y: cursor.y, visible: cursor.visible)
        } catch {
            lock.lock()
            transportError = String(describing: error)
            lock.unlock()
        }
    }

    private var pendingFrame: PendingTransportFrame?
    private var workerScheduled = false
    private var nextFrameID: UInt64 = 0
    private var submittedFrames = 0
    private var replacedFrames = 0
    private var skippedFrames = 0
    private var sentFrames = 0
    private var refinedFrames = 0
    private var contentSkippedFrames = 0
    private var refinementCandidatePixels: UInt64 = 0
    private var refinementTileCoveragePixels: UInt64 = 0
    private var refinementChangedPairs: UInt64 = 0
    private var refinementChangedWireBytes: UInt64 = 0
    private var transportError: String?

    public init(target: String, preferredFormat: ApplianceFrameFormat = .yuv422) throws {
        sender = try TcpFrameSender(target: target, preferredFormat: preferredFormat)
    }

    /// Screen-to-screen latency over the last few seconds; nil until the
    /// iMac has reported a frame on its panel, and always nil with a worker
    /// older than frame acks.
    public var latency: IDisplayApplianceLatency? {
        sender.latency.latency()
    }

    public var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return transportError
    }

    /// `capturedNanos` is when the window server displayed the frame
    /// (`iDisplayFrameDisplayNanoseconds`); latency is measured from it.
    /// Without it the presentation time stands in.
    public func submit(
        pixelBuffer: CVPixelBuffer,
        ptsNanos: UInt64,
        damageRects: [CGRect]? = nil,
        capturedNanos: UInt64? = nil
    ) {
        var shouldSchedule = false

        lock.lock()
        if transportError == nil {
            submittedFrames += 1

            let needsInitialFull =
                nextFrameID == 0
                && pendingFrame == nil
                && !workerScheduled
            let incomingDecision: IDisplayDamageDecision
            if needsInitialFull {
                incomingDecision = IDisplayDamageDecision(
                    damage: .full,
                    pixelCount: nil,
                    rectCount: 0,
                    fullReason: .initialFrame
                )
            } else {
                incomingDecision = iDisplayDamageDecision(
                    from: damageRects
                )
            }

            if case let .regions(regions) = incomingDecision.damage,
               regions.isEmpty {
                skippedFrames += 1
                lock.unlock()
                return
            }

            if let pendingFrame {
                replacedFrames += 1
                self.pendingFrame = PendingTransportFrame(
                    pixelBuffer: pixelBuffer,
                    ptsNanos: ptsNanos,
                    capturedNanos: pendingFrame.capturedNanos,
                    decision: iDisplayMergeDamageDecision(
                        pendingFrame.decision,
                        incomingDecision
                    )
                )
            } else {
                pendingFrame = PendingTransportFrame(
                    pixelBuffer: pixelBuffer,
                    ptsNanos: ptsNanos,
                    capturedNanos: capturedNanos ?? ptsNanos,
                    decision: incomingDecision
                )
            }

            if !workerScheduled {
                workerScheduled = true
                shouldSchedule = true
            }
        }
        lock.unlock()

        if shouldSchedule {
            worker.async { [self] in
                drain()
            }
        }
    }

    public func finish(reason: IDisplayStreamStopReason? = nil) -> IDisplayTransportSnapshot {
        worker.sync {
            if let reason, error == nil { try? sender.sendStop(reason) }
        }
        return snapshot()
    }

    public func snapshot() -> IDisplayTransportSnapshot {
        lock.lock()
        defer { lock.unlock() }

        return IDisplayTransportSnapshot(
            submittedFrames: submittedFrames,
            replacedFrames: replacedFrames,
            skippedFrames: skippedFrames,
            sentFrames: sentFrames,
            refinedFrames: refinedFrames,
            contentSkippedFrames: contentSkippedFrames,
            refinementCandidatePixels: refinementCandidatePixels,
            refinementTileCoveragePixels: refinementTileCoveragePixels,
            refinementChangedPairs: refinementChangedPairs,
            refinementChangedWireBytes: refinementChangedWireBytes,
            error: transportError
        )
    }

    private func drain() {
        while true {
            sendPendingCursor()
            lock.lock()
            guard let frame = pendingFrame, transportError == nil else {
                pendingFrame = nil
                workerScheduled = false
                lock.unlock()
                return
            }
            pendingFrame = nil
            let frameID = nextFrameID
            lock.unlock()

            sender.latency.sent(
                frameID: frameID,
                ApplianceLatencyMeter.SentFrame(
                    capturedNanos: frame.capturedNanos,
                    pickedNanos: iDisplayUptimeNanoseconds(),
                    sentNanos: 0
                )
            )
            do {
                let outcome = try sender.sendFrame(
                    pixelBuffer: frame.pixelBuffer,
                    frameID: frameID,
                    ptsNanos: frame.ptsNanos,
                    decision: frame.decision
                )

                guard case let .sent(result) = outcome else {
                    if case let .unchanged(candidatePixels) = outcome {
                        lock.lock()
                        skippedFrames += 1
                        contentSkippedFrames += 1
                        refinedFrames += 1
                        refinementCandidatePixels += UInt64(candidatePixels)
                        lock.unlock()
                    }
                    continue
                }

                sender.latency.finished(
                    frameID: frameID,
                    at: iDisplayUptimeNanoseconds()
                )
                lock.lock()
                nextFrameID &+= 1
                sentFrames += 1
                if result.refinementApplied {
                    refinedFrames += 1
                    refinementCandidatePixels += UInt64(
                        frame.decision.pixelCount ?? 0
                    )
                    refinementTileCoveragePixels += UInt64(
                        result.decision.pixelCount ?? 0
                    )
                    refinementChangedPairs += UInt64(
                        result.refinementChangedPairCount
                    )
                    refinementChangedWireBytes += UInt64(
                        result.refinementChangedWireByteCount
                    )
                }
                lock.unlock()

                let conversionSeconds =
                    result.conversionDurationSeconds ?? 0
                let pipelineSeconds =
                    result.refinementDurationSeconds
                    + conversionSeconds
                    + result.packingDurationSeconds
                    + result.sendDurationSeconds

                if pipelineSeconds > (1.0 / 60.0)
                    || conversionSeconds > 0.010
                    || result.packingDurationSeconds > 0.005 {
                    let kind = result.isFullFrame ? "FULL" : "DELTA"
                    func percentText(_ pixels: Int?) -> String {
                        guard let pixels else {
                            return "n/a"
                        }
                        return String(
                            format: "%.1f%%",
                            Double(pixels) * 100.0
                                / Double(
                                    iDisplayFrameWidth
                                        * iDisplayFrameHeight
                                )
                        )
                    }
                    let damageText: String
                    if result.refinementApplied {
                        let format = sender.format
                        let totalPairs =
                            Double(ApplianceFrameConverter.width)
                                * Double(ApplianceFrameConverter.height)
                                / Double(format.pixelsPerWord)
                        let pairChangedPercent =
                            Double(result.refinementChangedPairCount)
                                * 100.0 / totalPairs
                        let wireChangedPercent =
                            Double(result.refinementChangedWireByteCount)
                                * 100.0
                                / Double(
                                    ApplianceFrameConverter.width
                                        * ApplianceFrameConverter.height
                                        * format.bytesPerPixel
                                )
                        damageText =
                            "candidate=\(percentText(frame.decision.pixelCount)) " +
                            "tile-coverage=\(percentText(result.decision.pixelCount)) " +
                            String(
                                format:
                                    "pair-changed=%.2f%% wire-changed=%.2f%%",
                                pairChangedPercent,
                                wireChangedPercent
                            )
                    } else {
                        damageText =
                            "damage=\(percentText(result.decision.pixelCount))"
                    }
                    let reason =
                        result.decision.fullReason?.rawValue ?? "delta"
                    let payloadMiB =
                        Double(result.payloadBytes) / (1024.0 * 1024.0)
                    let sendGbps =
                        result.sendDurationSeconds > 0
                        ? Double(result.payloadBytes) * 8.0
                            / result.sendDurationSeconds / 1_000_000_000.0
                        : 0

                    let timingText = String(
                        format:
                            "yuv-delta=%.2f/%d bytes=%.2fMiB " +
                            "diff=%.3fms metal=%.3fms " +
                            "pack=%.3fms send=%.3fms " +
                            "rate=%.2fGb/s total=%.3fms",
                        result.refinementMeanWireByteDelta,
                        result.refinementMaxWireByteDelta,
                        payloadMiB,
                        result.refinementDurationSeconds * 1000,
                        conversionSeconds * 1000,
                        result.packingDurationSeconds * 1000,
                        result.sendDurationSeconds * 1000,
                        sendGbps,
                        pipelineSeconds * 1000
                    )
                    fputs(
                        "slow frame pipeline: frame=\(frameID) " +
                        "type=\(kind) rects=\(result.decision.rectCount) " +
                        "\(damageText) reason=\(reason) " +
                        timingText + "\n",
                        stderr
                    )
                }
            } catch {
                lock.lock()
                transportError = String(describing: error)
                pendingFrame = nil
                workerScheduled = false
                lock.unlock()
                return
            }
        }
    }
}
