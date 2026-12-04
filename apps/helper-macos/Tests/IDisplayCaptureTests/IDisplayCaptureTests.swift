import CoreVideo
import Darwin
import Metal
import Testing
@testable import IDisplayCapture

// Swift Testing instead of XCTest: it ships with the Command Line Tools, so
// `swift test` works on a Mac without Xcode. Serialized because XCTest ran
// these one at a time and each Metal test allocates full 5K frames.
@Suite(.serialized) struct IDisplayCaptureTests {
    private static let metalAvailable = MTLCreateSystemDefaultDevice() != nil

    /// The same bytes are GOLDEN_DELTA_HEADER and GOLDEN_RECT in the appliance
    /// worker's test (apps/idisplay-imac/video/imac5k-core-test.c), which feeds
    /// them to the parser. A layout change on either side fails one of the two.
    @Test func frameHeaderAndRectMatchTheBytesTheWorkerParses() throws {
        let header = try ApplianceVideoRecord.frameHeader(
            frameID: 0x0102_0304_0506_0708,
            ptsNanos: 0x1112_1314_1516_1718,
            fourCC: kCVPixelFormatType_422YpCbCr8FullRange,
            planeCount: 1,
            stride0: 10240,
            stride1: 0,
            size0: 272,
            size1: 0,
            rectCount: 2
        )
        #expect(header == [
            0x49, 0x44, 0x53, 0x35, 0x4b, 0x30, 0x30, 0x32,
            0x00, 0x00, 0x00, 0x40, 0x01, 0x02, 0x03, 0x04,
            0x05, 0x06, 0x07, 0x08, 0x11, 0x12, 0x13, 0x14,
            0x15, 0x16, 0x17, 0x18, 0x00, 0x00, 0x14, 0x00,
            0x00, 0x00, 0x0b, 0x40, 0x79, 0x75, 0x76, 0x66,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x28, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x10,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,
        ])

        var descriptors = [UInt8](repeating: 0xee, count: 48)
        ApplianceVideoRecord.put(
            IDisplayDamageRegion(x: 5116, y: 2878, width: 4, height: 2),
            into: &descriptors,
            at: 16
        )
        #expect(descriptors == [UInt8](repeating: 0xee, count: 16) + [
            0x00, 0x00, 0x13, 0xfc, 0x00, 0x00, 0x0b, 0x3e,
            0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x02,
        ] + [UInt8](repeating: 0xee, count: 16))
    }

    /// GOLDEN_CURSOR and GOLDEN_STOP in the worker's test are these bytes.
    @Test func cursorAndStopRecordsMatchTheBytesTheWorkerParses() {
        let zeros = { (count: Int) in [UInt8](repeating: 0, count: count) }
        #expect(ApplianceVideoRecord.cursor(x: 5119, y: 2879, visible: true) == [
            0x49, 0x44, 0x53, 0x43, 0x55, 0x52, 0x30, 0x31,
            0x00, 0x00, 0x13, 0xff, 0x00, 0x00, 0x0b, 0x3f,
            0x01,
        ] + zeros(47))
        #expect(ApplianceVideoRecord.cursor(x: 0, y: 0, visible: false)
            == [0x49, 0x44, 0x53, 0x43, 0x55, 0x52, 0x30, 0x31] + zeros(56))
        #expect(ApplianceVideoRecord.stop(.captureFailed) == [
            0x49, 0x44, 0x53, 0x45, 0x4e, 0x44, 0x30, 0x31,
            0x04,
        ] + zeros(55))
    }

    /// The worker turns these numbers into the sentence it shows on the iMac.
    @Test func stopReasonsAreTheNumbersTheWorkerKnows() {
        #expect(IDisplayStreamStopReason.asleep.rawValue == 1)
        #expect(IDisplayStreamStopReason.stopped.rawValue == 2)
        #expect(IDisplayStreamStopReason.quit.rawValue == 3)
        #expect(IDisplayStreamStopReason.captureFailed.rawValue == 4)
        #expect(IDisplayStreamStopReason.restarting.rawValue == 5)
    }

    @Test func frameHeaderRefusesSizesTheWireCannotCarry() {
        #expect(throws: IDisplayCaptureError.self) {
            try ApplianceVideoRecord.frameHeader(
                frameID: 1,
                ptsNanos: 1,
                fourCC: kCVPixelFormatType_422YpCbCr8FullRange,
                planeCount: 1,
                stride0: 10240,
                stride1: 0,
                size0: Int(UInt32.max) + 1,
                size1: 0,
                rectCount: 0
            )
        }
    }

    @Test func transportEndpointAcceptsScopedIPv6() throws {
        let endpoint = try IDisplayTransportEndpoint(
            target: "[fe80::1234%bridge0]:59202"
        )
        #expect(endpoint.host == "fe80::1234%bridge0")
        #expect(endpoint.port == "59202")
    }

    @Test func transportEndpointRejectsNonProductionTargets() {
        for target in [
            "192.0.2.1:59202",
            "idisplay.local:59202",
            "fe80::1234:59202",
            "[fe80::1234%bridge0]59202",
            "[]:59202",
            "[fe80::1234%bridge0]:not-a-port",
            "[fe80::1234%bridge0]:70000",
        ] {
            #expect(throws: (any Error).self, "\(target)") {
                try IDisplayTransportEndpoint(target: target)
            }
        }
    }

    @Test func linkSocketProfilesApplyInteractiveTCPOptions() throws {
        for profile in [LinkSocket.Profile.video, .audio, .control, .macReceiver] {
            let fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
            #expect(fd >= 0)
            defer { Darwin.close(fd) }
            try LinkSocket.configure(fd, profile: profile)

            for (level, option) in [(IPPROTO_TCP, TCP_NODELAY), (SOL_SOCKET, SO_NOSIGPIPE)] {
                var value: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                #expect(getsockopt(fd, level, option, &value, &size) == 0)
                #expect(value != 0)
            }
            var timeout = timeval()
            var size = socklen_t(MemoryLayout<timeval>.size)
            #expect(getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, &size) == 0)
            let microseconds = Int(timeout.tv_sec) * 1_000_000 + Int(timeout.tv_usec)
            #expect(microseconds == (profile == .audio ? 100_000 : 5_000_000))
        }
    }

    @Test func virtualDisplayConfigurationUsesRetinaBacking() {
        let configuration = IDisplayVirtualDisplayConfiguration(
            name: "test",
            serialNumber: 7
        )

        #expect(configuration.logicalWidth == 2560)
        #expect(configuration.logicalHeight == 1440)
        #expect(configuration.physicalWidth == 5120)
        #expect(configuration.physicalHeight == 2880)
        #expect(configuration.maximumBackingWidth == 7680)
        #expect(configuration.maximumBackingHeight == 4320)
        #expect(configuration.flexibleScalingBackingSizes.count == 100)
        #expect(
            configuration.flexibleScalingBackingSizes.first?.width == 1280
        )
        #expect(
            configuration.flexibleScalingBackingSizes.first?.height == 720
        )
        #expect(
            configuration.flexibleScalingBackingSizes.dropLast().last?.width == 7552
        )
        #expect(
            configuration.flexibleScalingBackingSizes.dropLast().last?.height == 4248
        )
        #expect(
            configuration.flexibleScalingBackingSizes.last?.width == 7680
        )
        #expect(
            configuration.flexibleScalingBackingSizes.last?.height == 4320
        )
        #expect(
            configuration.flexibleScalingBackingSizes.contains {
                $0.width == 5120 && $0.height == 2880
            }
        )
        #expect(
            configuration.flexibleScalingBackingSizes.contains {
                $0.width == 5888 && $0.height == 3312
            }
        )
        #expect(configuration.serialNumber == 7)
    }

    @Test func damageRectsExpandHorizontallyTo422Pairs() {
        let regions = iDisplayNormalizeDamageRects([
            CGRect(x: 1.2, y: 2.4, width: 3.2, height: 3.1),
        ])

        #expect(
            regions == [
                IDisplayDamageRegion(
                    x: 0,
                    y: 2,
                    width: 6,
                    height: 4
                ),
            ]
        )
    }

    @Test func damageRectsCoalesceOverlapsAndClampToFrame() {
        let regions = iDisplayNormalizeDamageRects([
            CGRect(x: -4, y: -3, width: 14, height: 13),
            CGRect(x: 8, y: 8, width: 12, height: 12),
            CGRect(x: 6000, y: 3000, width: 10, height: 10),
        ])

        #expect(
            regions == [
                IDisplayDamageRegion(
                    x: 0,
                    y: 0,
                    width: 20,
                    height: 20
                ),
            ]
        )
    }


    @Test func damageAtEightyPercentFallsBackToFullFrame() {
        let decision = iDisplayDamageDecision(
            from: [
                CGRect(x: 0, y: 0, width: 4096, height: 2880),
            ]
        )

        #expect(decision.damage == .full)
        #expect(decision.fullReason == .coverageThreshold)
        #expect(decision.rectCount == 1)
        #expect(decision.pixelCount == 4096 * 2880)
    }

    @Test func missingDirtyRectsReportsUnknownFullDamage() {
        let decision = iDisplayDamageDecision(from: nil)

        #expect(decision.damage == .full)
        #expect(decision.fullReason == .missingMetadata)
        #expect(decision.pixelCount == nil)
        #expect(decision.rectCount == 0)
    }

    @Test func mergedPendingDamagePreservesDisjointChanges() {
        let first = iDisplayDamageState(
            from: [
                CGRect(x: 10, y: 20, width: 100, height: 50),
            ]
        )
        let second = iDisplayDamageState(
            from: [
                CGRect(x: 1000, y: 1200, width: 80, height: 40),
            ]
        )

        #expect(
            iDisplayMergeDamage(first, second) == .regions([
                IDisplayDamageRegion(
                    x: 10,
                    y: 20,
                    width: 100,
                    height: 50
                ),
                IDisplayDamageRegion(
                    x: 1000,
                    y: 1200,
                    width: 80,
                    height: 40
                ),
            ])
        )
    }

    @Test func fullDamageDominatesPendingDelta() {
        let delta = iDisplayDamageState(
            from: [
                CGRect(x: 10, y: 10, width: 20, height: 20),
            ]
        )

        #expect(
            iDisplayMergeDamage(.full, delta) == .full
        )
    }

    @Test func mergedCoverageFallbackPreservesCandidateUnion() {
        let large = iDisplayDamageDecision(
            from: [
                CGRect(x: 0, y: 0, width: 4300, height: 2880),
            ]
        )
        let later = iDisplayDamageDecision(
            from: [
                CGRect(x: 4800, y: 100, width: 100, height: 100),
            ]
        )

        let merged = iDisplayMergeDamageDecision(large, later)

        #expect(merged.damage == .full)
        #expect(
            merged.fullReason == .mergedCoverageThreshold
        )
        #expect(
            merged.candidateRegions == [
                IDisplayDamageRegion(
                    x: 0,
                    y: 0,
                    width: 4300,
                    height: 2880
                ),
                IDisplayDamageRegion(
                    x: 4800,
                    y: 100,
                    width: 100,
                    height: 100
                ),
            ]
        )
    }

    @Test func mergedDamageReportsCoverageFallbackReason() {
        let first = iDisplayDamageDecision(
            from: [
                CGRect(x: 0, y: 0, width: 2200, height: 2880),
            ]
        )
        let second = iDisplayDamageDecision(
            from: [
                CGRect(x: 2200, y: 0, width: 2200, height: 2880),
            ]
        )

        let merged = iDisplayMergeDamageDecision(first, second)

        #expect(merged.damage == .full)
        #expect(merged.fullReason == .mergedCoverageThreshold)
        #expect(merged.rectCount == 2)
        #expect(merged.pixelCount == 4400 * 2880)
    }

    @Test func tileFlagsMergeIntoExactRectangles() {
        let regions = iDisplayDamageRegionsFromTileFlags(
            [
                1, 1, 0, 0,
                1, 1, 0, 1,
            ],
            tileSize: 64,
            frameWidth: 256,
            frameHeight: 128
        )

        #expect(
            regions == [
                IDisplayDamageRegion(
                    x: 0,
                    y: 0,
                    width: 128,
                    height: 128
                ),
                IDisplayDamageRegion(
                    x: 192,
                    y: 64,
                    width: 64,
                    height: 64
                ),
            ]
        )
    }

    @Test func tileFlagsCoarsenInsteadOfExceedingWireRectLimit() {
        let tileSize = 64
        let frameWidth = 1024
        let frameHeight = 1024
        let columns = frameWidth / tileSize
        let rows = frameHeight / tileSize
        var flags = [UInt32](repeating: 0, count: columns * rows)

        for row in 0..<rows {
            for column in 0..<columns
            where (row + column).isMultiple(of: 2) {
                flags[row * columns + column] = 1
            }
        }

        let regions = iDisplayDamageRegionsFromTileFlags(
            flags,
            tileSize: tileSize,
            frameWidth: frameWidth,
            frameHeight: frameHeight,
            maximumRegions: 64
        )

        #expect(regions.count <= 64)

        for row in 0..<rows {
            for column in 0..<columns
            where flags[row * columns + column] != 0 {
                let tileX = column * tileSize
                let tileY = row * tileSize
                #expect(
                    regions.contains { region in
                        region.x <= tileX
                            && region.y <= tileY
                            && region.x + region.width
                                >= tileX + tileSize
                            && region.y + region.height
                                >= tileY + tileSize
                    },
                    "changed tile \(column),\(row) was dropped"
                )
            }
        }
    }

    @Test(.enabled(if: metalAvailable, "Metal device unavailable"))
    func metalContentDiffRefinesLargeFalseDamage() throws {
        let baseline = try makeMetalBGRAFrame()
        let unchanged = try makeMetalBGRAFrame()
        let alphaOnly = try makeMetalBGRAFrame()
        let changed = try makeMetalBGRAFrame()

        let converter = try ApplianceFrameConverter()
        _ = try converter.convert(
            pixelBuffer: baseline,
            damage: .full
        )
        try converter.commitReference(damage: .full)

        let largeDecision = iDisplayDamageDecision(
            from: [
                CGRect(
                    x: 0,
                    y: 0,
                    width: 5120,
                    height: 2820
                ),
            ]
        )
        #expect(largeDecision.damage == .full)
        #expect(
            largeDecision.fullReason == .coverageThreshold
        )

        let conversionDamage = converter.conversionDamage(
            for: largeDecision
        )
        #expect(
            conversionDamage == .regions([
                IDisplayDamageRegion(
                    x: 0,
                    y: 0,
                    width: 5120,
                    height: 2820
                ),
            ])
        )

        _ = try converter.convert(
            pixelBuffer: unchanged,
            damage: conversionDamage
        )
        let unchangedRefinement =
            try converter.refineConvertedDamage(
                decision: largeDecision
            )
        #expect(unchangedRefinement.applied)
        #expect(
            unchangedRefinement.decision.damage == .regions([])
        )
        #expect(
            unchangedRefinement.decision.pixelCount == 0
        )
        #expect(
            unchangedRefinement.changedPairCount == 0
        )
        #expect(
            unchangedRefinement.changedWireByteCount == 0
        )
        #expect(
            unchangedRefinement.meanWireByteDelta == 0
        )
        #expect(
            unchangedRefinement.maxWireByteDelta == 0
        )

        try fillBGRA(
            alphaOnly,
            rect: CGRect(
                x: 100,
                y: 100,
                width: 16,
                height: 16
            ),
            b: 0,
            g: 0,
            r: 0,
            a: 255
        )
        _ = try converter.convert(
            pixelBuffer: alphaOnly,
            damage: conversionDamage
        )
        let alphaRefinement =
            try converter.refineConvertedDamage(
                decision: largeDecision
            )
        #expect(alphaRefinement.applied)
        #expect(
            alphaRefinement.decision.damage == .regions([])
        )
        #expect(
            alphaRefinement.changedPairCount == 0
        )
        #expect(
            alphaRefinement.changedWireByteCount == 0
        )

        try fillBGRA(
            changed,
            rect: CGRect(
                x: 100,
                y: 100,
                width: 16,
                height: 16
            ),
            b: 255,
            g: 255,
            r: 255,
            a: 255
        )
        _ = try converter.convert(
            pixelBuffer: changed,
            damage: conversionDamage
        )
        let changedRefinement =
            try converter.refineConvertedDamage(
                decision: largeDecision
            )
        #expect(changedRefinement.applied)
        #expect(
            changedRefinement.decision.damage == .regions([
                IDisplayDamageRegion(
                    x: 64,
                    y: 64,
                    width: 64,
                    height: 64
                ),
            ])
        )
        #expect(
            changedRefinement.decision.pixelCount == 64 * 64
        )
        #expect(
            changedRefinement.changedPairCount == 16 * 16 / 2
        )
        #expect(
            changedRefinement.changedWireByteCount == 16 * 16
        )
        #expect(
            changedRefinement.meanWireByteDelta == 255
        )
        #expect(
            changedRefinement.maxWireByteDelta == 255
        )
    }

    @Test(.enabled(if: metalAvailable, "Metal device unavailable"))
    func wireDomainRefinementDropsRGBChangesThatQuantizeIdentically() throws {
        let baseline = try makeMetalBGRAFrame()
        let quantizedSame = try makeMetalBGRAFrame()
        let patch = CGRect(x: 100, y: 100, width: 16, height: 16)

        try fillBGRA(
            baseline,
            rect: patch,
            b: 8,
            g: 0,
            r: 0,
            a: 0
        )
        try fillBGRA(
            quantizedSame,
            rect: patch,
            b: 9,
            g: 0,
            r: 0,
            a: 0
        )

        let converter = try ApplianceFrameConverter()
        _ = try converter.convert(
            pixelBuffer: baseline,
            damage: .full
        )
        try converter.commitReference(damage: .full)

        let largeDecision = iDisplayDamageDecision(
            from: [
                CGRect(
                    x: 0,
                    y: 0,
                    width: 5120,
                    height: 2820
                ),
            ]
        )
        let conversionDamage = converter.conversionDamage(
            for: largeDecision
        )
        _ = try converter.convert(
            pixelBuffer: quantizedSame,
            damage: conversionDamage
        )
        let refinement = try converter.refineConvertedDamage(
            decision: largeDecision
        )

        #expect(refinement.applied)
        #expect(
            refinement.decision.damage == .regions([])
        )
        #expect(refinement.changedPairCount == 0)
        #expect(refinement.changedWireByteCount == 0)
    }

    @Test(.enabled(if: metalAvailable, "Metal device unavailable"))
    func metalApplianceFrameConverterPacksRedBluePairAsBT709FullRange() throws {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var pixelBuffer: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            ApplianceFrameConverter.width,
            ApplianceFrameConverter.height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        #expect(createStatus == kCVReturnSuccess)

        let buffer = try #require(pixelBuffer)
        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        #expect(lockStatus == kCVReturnSuccess)
        guard lockStatus == kCVReturnSuccess else {
            return
        }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            Issue.record("failed to access test BGRA pixel buffer")
            return
        }

        let sourceX = 2
        let sourceY = 1
        let sourceOffset =
            sourceY * CVPixelBufferGetBytesPerRow(buffer)
            + sourceX * 4
        let bytes = base
            .advanced(by: sourceOffset)
            .assumingMemoryBound(to: UInt8.self)
        // BGRA memory: red followed by blue.
        bytes[0] = 0
        bytes[1] = 0
        bytes[2] = 255
        bytes[3] = 255
        bytes[4] = 255
        bytes[5] = 0
        bytes[6] = 0
        bytes[7] = 255
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let converter = try ApplianceFrameConverter()
        let converted = try converter.convert(
            pixelBuffer: buffer,
            damage: .regions([
                IDisplayDamageRegion(
                    x: sourceX,
                    y: sourceY,
                    width: 2,
                    height: 1
                ),
            ])
        )

        let pairIndex =
            sourceY * (ApplianceFrameConverter.width / 2)
            + sourceX / 2
        let output = converted.base
            .advanced(by: pairIndex * 4)
            .assumingMemoryBound(to: UInt8.self)
        #expect(
            Array(UnsafeBufferPointer(start: output, count: 4)) == [54, 177, 18, 185]
        )
    }

    /// A 5120x2880 'l10r' frame, every pixel the same word.
    private func makeMetalRGB10Frame(word: UInt32 = 0) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            ApplianceFrameConverter.width,
            ApplianceFrameConverter.height,
            kCVPixelFormatType_ARGB2101010LEPacked,
            attributes as CFDictionary,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(pixelBuffer)
        try setRGB10(buffer, x: 0, y: 0, width: ApplianceFrameConverter.width,
                     height: ApplianceFrameConverter.height, word: word)
        return buffer
    }

    private func setRGB10(
        _ buffer: CVPixelBuffer, x: Int, y: Int, width: Int, height: Int, word: UInt32
    ) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw IDisplayCaptureError("failed to lock test l10r frame")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for row in y..<(y + height) {
            let words = base.advanced(by: row * bytesPerRow)
                .assumingMemoryBound(to: UInt32.self)
            for column in x..<(x + width) {
                words[column] = word.littleEndian
            }
        }
    }

    /// 'l10r' word: alpha in bits 30-31, red 20-29, green 10-19, blue 0-9.
    private func l10r(alpha: UInt32 = 3, red: UInt32, green: UInt32, blue: UInt32) -> UInt32 {
        (alpha << 30) | (red << 20) | (green << 10) | blue
    }

    @Test(.enabled(if: metalAvailable, "Metal device unavailable"))
    func rgb10ConverterKeepsEveryTenBitValue() throws {
        let frame = try makeMetalRGB10Frame()
        // Values an 8-bit path cannot tell apart from their neighbours.
        try setRGB10(frame, x: 3, y: 1, width: 1, height: 1,
                     word: l10r(red: 1023, green: 513, blue: 1))
        try setRGB10(frame, x: 4, y: 1, width: 1, height: 1,
                     word: l10r(red: 0, green: 514, blue: 1022))

        let converter = try ApplianceFrameConverter(format: .rgb10)
        #expect(converter.stride == 5120 * 4)
        #expect(converter.byteCount == 5120 * 2880 * 4)
        let converted = try converter.convert(
            pixelBuffer: frame,
            damage: .regions([IDisplayDamageRegion(x: 2, y: 1, width: 4, height: 1)])
        )
        let words = converted.base.assumingMemoryBound(to: UInt32.self)
        // Wire words drop alpha: bits 30-31 are zero.
        #expect(UInt32(littleEndian: words[5120 + 3]) == l10r(alpha: 0, red: 1023, green: 513, blue: 1))
        #expect(UInt32(littleEndian: words[5120 + 4]) == l10r(alpha: 0, red: 0, green: 514, blue: 1022))
        #expect(UInt32(littleEndian: words[5120 + 2]) == 0)
    }

    @Test(.enabled(if: metalAvailable, "Metal device unavailable"))
    func rgb10RefinementSeesOneTenBitStep() throws {
        let gray = l10r(red: 512, green: 512, blue: 512)
        let baseline = try makeMetalRGB10Frame(word: gray)
        let changed = try makeMetalRGB10Frame(word: gray)
        // One 10-bit step on one channel of one pixel: the same 8-bit value.
        try setRGB10(changed, x: 200, y: 130, width: 1, height: 1,
                     word: l10r(red: 512, green: 513, blue: 512))

        let converter = try ApplianceFrameConverter(format: .rgb10)
        _ = try converter.convert(pixelBuffer: baseline, damage: .full)
        try converter.commitReference(damage: .full)

        let largeDecision = iDisplayDamageDecision(
            from: [CGRect(x: 0, y: 0, width: 5120, height: 2820)]
        )
        let conversionDamage = converter.conversionDamage(for: largeDecision)
        _ = try converter.convert(pixelBuffer: changed, damage: conversionDamage)
        let refinement = try converter.refineConvertedDamage(decision: largeDecision)

        #expect(refinement.applied)
        #expect(refinement.changedPairCount == 1)
        #expect(
            refinement.decision.damage == .regions([
                IDisplayDamageRegion(x: 192, y: 128, width: 64, height: 64),
            ])
        )

        // The reference now holds the change; the same frame again is clean.
        try converter.commitReference(damage: conversionDamage)
        _ = try converter.convert(pixelBuffer: changed, damage: conversionDamage)
        let again = try converter.refineConvertedDamage(decision: largeDecision)
        #expect(again.decision.damage == .regions([]))
    }

    /// Fails on the first macOS that drops or renames a CGVirtualDisplay
    /// class or method the helper calls, before any user meets it.
    @Test func virtualDisplayPrivateAPIIsStillPresent() {
        #expect(IDisplayVirtualDisplay.isSupported)
    }

    @Test func frameFormatsMatchTheWireHeader() {
        #expect(ApplianceFrameFormat.yuv422.fourCC == kCVPixelFormatType_422YpCbCr8FullRange)
        #expect(ApplianceFrameFormat.rgb10.fourCC == kCVPixelFormatType_ARGB2101010LEPacked)
        #expect(ApplianceFrameFormat.yuv422.capturePixelFormat == kCVPixelFormatType_32BGRA)
        #expect(ApplianceFrameFormat.rgb10.capturePixelFormat == kCVPixelFormatType_ARGB2101010LEPacked)
        #expect(ApplianceFrameFormat.rgb10.bytesPerPixel == 2 * ApplianceFrameFormat.yuv422.bytesPerPixel)
    }

    private func makeMetalBGRAFrame() throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            ApplianceFrameConverter.width,
            ApplianceFrameConverter.height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        #expect(status == kCVReturnSuccess)

        let buffer = try #require(pixelBuffer)
        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        #expect(lockStatus == kCVReturnSuccess)
        guard lockStatus == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw IDisplayCaptureError(
                "failed to initialize test BGRA frame"
            )
        }
        memset(
            base,
            0,
            CVPixelBufferGetBytesPerRow(buffer)
                * CVPixelBufferGetHeight(buffer)
        )
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func fillBGRA(
        _ buffer: CVPixelBuffer,
        rect: CGRect,
        b: UInt8,
        g: UInt8,
        r: UInt8,
        a: UInt8
    ) throws {
        let x0 = Int(rect.minX)
        let y0 = Int(rect.minY)
        let x1 = Int(rect.maxX)
        let y1 = Int(rect.maxY)

        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        #expect(lockStatus == kCVReturnSuccess)
        guard lockStatus == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw IDisplayCaptureError(
                "failed to access test BGRA frame"
            )
        }
        defer {
            CVPixelBufferUnlockBaseAddress(buffer, [])
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in y0..<y1 {
            let row = base
                .advanced(by: y * bytesPerRow)
                .assumingMemoryBound(to: UInt8.self)
            for x in x0..<x1 {
                let offset = x * 4
                row[offset] = b
                row[offset + 1] = g
                row[offset + 2] = r
                row[offset + 3] = a
            }
        }
    }

}
