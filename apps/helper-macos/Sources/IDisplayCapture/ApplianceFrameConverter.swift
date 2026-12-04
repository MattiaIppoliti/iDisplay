import CoreVideo
import Darwin
import Foundation
import IDisplayWire
import Metal

/// How the appliance's frames are laid out on the wire; IDisplayWire.h
/// describes both. A session keeps one layout from its first frame.
public enum ApplianceFrameFormat: Sendable, Equatable {
    /// Full-range BT.709 4:2:2, 8 bits, two bytes a pixel. The default: half
    /// the bytes of `rgb10`, so it keeps 60 fps on a busy screen.
    case yuv422
    /// RGB, 10 bits a channel, one little-endian word a pixel (CoreVideo
    /// 'l10r'). Every pixel keeps its own colour; full frames are twice the
    /// size of `yuv422`.
    case rgb10

    var bytesPerPixel: Int { self == .yuv422 ? 2 : 4 }
    /// Pixels in one 32-bit word of the converted frame.
    var pixelsPerWord: Int { self == .yuv422 ? 2 : 1 }
    var fourCC: OSType { self == .yuv422 ? IDS_FOURCC_YUVF : IDS_FOURCC_L10R }
    /// What ScreenCaptureKit should deliver for this layout.
    public var capturePixelFormat: OSType {
        self == .yuv422 ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_ARGB2101010LEPacked
    }
    var sourceMetalFormat: MTLPixelFormat { self == .yuv422 ? .bgra8Unorm : .bgr10a2Unorm }
    var name: String { self == .yuv422 ? "4:2:2" : "10-bit RGB" }
}

struct IDisplayDamageRefinementResult {
    let decision: IDisplayDamageDecision
    let durationSeconds: Double
    let applied: Bool
    let changedPairCount: Int
    let changedWireByteCount: Int
    let meanWireByteDelta: Double
    let maxWireByteDelta: Int
}

private struct IDisplayTileRunKey: Hashable {
    let x: Int
    let width: Int
}

func iDisplayDamageRegionsFromTileFlags(
    _ flags: [UInt32],
    tileSize: Int = 64,
    frameWidth: Int = ApplianceFrameConverter.width,
    frameHeight: Int = ApplianceFrameConverter.height,
    maximumRegions: Int? = nil
) -> [IDisplayDamageRegion] {
    precondition(tileSize > 0)
    precondition(frameWidth > 0)
    precondition(frameHeight > 0)
    if let maximumRegions {
        precondition(maximumRegions > 0)
    }

    let baseColumns = (frameWidth + tileSize - 1) / tileSize
    let baseRows = (frameHeight + tileSize - 1) / tileSize
    precondition(flags.count == baseColumns * baseRows)

    var groupFactor = 1
    while true {
        let regions = iDisplayDamageRegionsFromGroupedTileFlags(
            flags,
            baseTileSize: tileSize,
            groupFactor: groupFactor,
            frameWidth: frameWidth,
            frameHeight: frameHeight,
            baseColumns: baseColumns,
            baseRows: baseRows
        )

        guard let maximumRegions,
              regions.count > maximumRegions else {
            return regions
        }

        groupFactor *= 2
    }
}

private func iDisplayDamageRegionsFromGroupedTileFlags(
    _ flags: [UInt32],
    baseTileSize: Int,
    groupFactor: Int,
    frameWidth: Int,
    frameHeight: Int,
    baseColumns: Int,
    baseRows: Int
) -> [IDisplayDamageRegion] {
    let groupedColumns =
        (baseColumns + groupFactor - 1) / groupFactor
    let groupedRows =
        (baseRows + groupFactor - 1) / groupFactor
    let groupedTileSize = baseTileSize * groupFactor

    func groupChanged(row: Int, column: Int) -> Bool {
        let baseRowStart = row * groupFactor
        let baseColumnStart = column * groupFactor
        let baseRowEnd = min(baseRows, baseRowStart + groupFactor)
        let baseColumnEnd = min(
            baseColumns,
            baseColumnStart + groupFactor
        )

        for baseRow in baseRowStart..<baseRowEnd {
            let rowOffset = baseRow * baseColumns
            for baseColumn in baseColumnStart..<baseColumnEnd
            where flags[rowOffset + baseColumn] != 0 {
                return true
            }
        }
        return false
    }

    var regions: [IDisplayDamageRegion] = []
    var activeRuns: [IDisplayTileRunKey: Int] = [:]

    for row in 0..<groupedRows {
        var currentRuns: [IDisplayTileRunKey: Int] = [:]
        var column = 0

        while column < groupedColumns {
            guard groupChanged(row: row, column: column) else {
                column += 1
                continue
            }

            let runStart = column
            repeat {
                column += 1
            } while column < groupedColumns
                && groupChanged(row: row, column: column)

            let x = runStart * groupedTileSize
            let xEnd = min(frameWidth, column * groupedTileSize)
            let y = row * groupedTileSize
            let yEnd = min(frameHeight, y + groupedTileSize)
            let key = IDisplayTileRunKey(
                x: x,
                width: xEnd - x
            )

            if let existingIndex = activeRuns[key] {
                let existing = regions[existingIndex]
                regions[existingIndex] = IDisplayDamageRegion(
                    x: existing.x,
                    y: existing.y,
                    width: existing.width,
                    height: existing.height + (yEnd - y)
                )
                currentRuns[key] = existingIndex
            } else {
                regions.append(
                    IDisplayDamageRegion(
                        x: x,
                        y: y,
                        width: xEnd - x,
                        height: yEnd - y
                    )
                )
                currentRuns[key] = regions.count - 1
            }
        }

        activeRuns = currentRuns
    }

    return regions
}

/// Turns ScreenCaptureKit frames into the appliance's wire layout on the
/// GPU, and keeps the last sent frame to drop damage that did not change a
/// single wire byte.
final class ApplianceFrameConverter: @unchecked Sendable {
    static let width = 5120
    static let height = 2880

    let format: ApplianceFrameFormat
    var stride: Int { Self.width * format.bytesPerPixel }
    var byteCount: Int { stride * Self.height }

    private static let tileSize = 64
    private static let tileColumns = width / tileSize
    private static let tileRows = height / tileSize
    private static let tileCount = tileColumns * tileRows
    private static let refinementThresholdPixels =
        width * height / 4
    private static let maximumRefinementRegions = 64

    private struct ShaderRegion {
        var x: UInt32
        var y: UInt32
        var width: UInt32
        var height: UInt32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DamageRegion {
        uint x;
        uint y;
        uint width;
        uint height;
    };

    // Pixels in one 32-bit word of the converted frame: 2 for 4:2:2 pairs,
    // 1 for 10-bit RGB. Fixed when the pipeline is built.
    constant uint pixelsPerWord [[function_constant(0)]];

    inline uchar pack_unorm(float value)
    {
        return uchar(clamp(value * 255.0f + 0.5f, 0.0f, 255.0f));
    }

    kernel void bgra_to_yuv422(
        texture2d<float, access::read> source [[texture(0)]],
        device uchar4 *destination [[buffer(0)]],
        constant DamageRegion &region [[buffer(1)]],
        uint2 position [[thread_position_in_grid]])
    {
        const uint pairsWide = region.width / 2u;
        if (position.x >= pairsWide || position.y >= region.height) {
            return;
        }

        const uint x = region.x + position.x * 2u;
        const uint y = region.y + position.y;

        const float3 rgb0 = source.read(uint2(x, y)).rgb;
        const float3 rgb1 = source.read(uint2(x + 1u, y)).rgb;
        const float3 chromaRGB = (rgb0 + rgb1) * 0.5f;

        const float y0 = dot(
            rgb0,
            float3(0.2126f, 0.7152f, 0.0722f)
        );
        const float y1 = dot(
            rgb1,
            float3(0.2126f, 0.7152f, 0.0722f)
        );
        const float cb =
            dot(
                chromaRGB,
                float3(-0.114572f, -0.385428f, 0.5f)
            ) + 0.5f;
        const float cr =
            dot(
                chromaRGB,
                float3(0.5f, -0.454153f, -0.045847f)
            ) + 0.5f;

        const uint pairIndex =
            y * 2560u + x / 2u;
        destination[pairIndex] = uchar4(
            pack_unorm(y0),
            pack_unorm(cb),
            pack_unorm(y1),
            pack_unorm(cr)
        );
    }

    // 'l10r' wire word: blue in bits 0-9, green 10-19, red 20-29, top bits 0.
    kernel void rgb10_to_wire(
        texture2d<float, access::read> source [[texture(0)]],
        device uint *destination [[buffer(0)]],
        constant DamageRegion &region [[buffer(1)]],
        uint2 position [[thread_position_in_grid]])
    {
        if (position.x >= region.width || position.y >= region.height) {
            return;
        }

        const uint x = region.x + position.x;
        const uint y = region.y + position.y;
        const uint3 v = uint3(clamp(
            source.read(uint2(x, y)).rgb * 1023.0f + 0.5f,
            0.0f,
            1023.0f
        ));
        destination[y * 5120u + x] = (v.r << 20) | (v.g << 10) | v.b;
    }

    kernel void mark_changed_tiles(
        device const uchar4 *current [[buffer(0)]],
        device const uchar4 *reference [[buffer(1)]],
        device uint *tileMetrics [[buffer(2)]],
        constant DamageRegion *regions [[buffer(3)]],
        constant uint &regionCount [[buffer(4)]],
        uint threadIndex [[thread_index_in_threadgroup]],
        uint3 groupPosition [[threadgroup_position_in_grid]])
    {
        constexpr uint tileSize = 64u;
        constexpr uint tilesWide = 80u;
        constexpr uint tilesHigh = 45u;
        constexpr uint tileCount = tilesWide * tilesHigh;
        constexpr uint frameWidth = 5120u;
        constexpr uint frameHeight = 2880u;
        const uint wordsPerRow = frameWidth / pixelsPerWord;

        const uint tileIndex = groupPosition.x;
        if (tileIndex >= tileCount) {
            return;
        }

        threadgroup uint rowChangedPairs[tileSize];
        threadgroup uint rowChangedBytes[tileSize];
        threadgroup uint rowDeltaSums[tileSize];
        threadgroup uint rowMaxDeltas[tileSize];
        threadgroup uint tileCandidate;

        const uint tileColumn = tileIndex % tilesWide;
        const uint tileRow = tileIndex / tilesWide;
        const uint x0 = tileColumn * tileSize;
        const uint y0 = tileRow * tileSize;
        const uint x1 = min(x0 + tileSize, frameWidth);
        const uint y1 = min(y0 + tileSize, frameHeight);

        if (threadIndex == 0u) {
            tileCandidate = 0u;
            for (uint i = 0u; i < regionCount; ++i) {
                const DamageRegion region = regions[i];
                const uint regionX1 = region.x + region.width;
                const uint regionY1 = region.y + region.height;
                if (x0 < regionX1 && region.x < x1 &&
                    y0 < regionY1 && region.y < y1) {
                    tileCandidate = 1u;
                    break;
                }
            }
        }

        rowChangedPairs[threadIndex] = 0u;
        rowChangedBytes[threadIndex] = 0u;
        rowDeltaSums[threadIndex] = 0u;
        rowMaxDeltas[threadIndex] = 0u;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (tileCandidate != 0u) {
            const uint y = y0 + threadIndex;
            if (y < y1) {
                uint changedPairs = 0u;
                uint changedBytes = 0u;
                uint deltaSum = 0u;
                uint maxDelta = 0u;

                for (uint x = x0; x < x1; x += pixelsPerWord) {
                    const uint pairIndex = y * wordsPerRow + x / pixelsPerWord;
                    const uchar4 now = current[pairIndex];
                    const uchar4 before = reference[pairIndex];
                    const uint4 delta = uint4(
                        abs(int(now.x) - int(before.x)),
                        abs(int(now.y) - int(before.y)),
                        abs(int(now.z) - int(before.z)),
                        abs(int(now.w) - int(before.w))
                    );

                    const uint pairMax = max(
                        max(delta.x, delta.y),
                        max(delta.z, delta.w)
                    );
                    if (pairMax != 0u) {
                        changedPairs += 1u;
                        if (delta.x != 0u) {
                            changedBytes += 1u;
                            deltaSum += delta.x;
                        }
                        if (delta.y != 0u) {
                            changedBytes += 1u;
                            deltaSum += delta.y;
                        }
                        if (delta.z != 0u) {
                            changedBytes += 1u;
                            deltaSum += delta.z;
                        }
                        if (delta.w != 0u) {
                            changedBytes += 1u;
                            deltaSum += delta.w;
                        }
                        maxDelta = max(maxDelta, pairMax);
                    }
                }

                rowChangedPairs[threadIndex] = changedPairs;
                rowChangedBytes[threadIndex] = changedBytes;
                rowDeltaSums[threadIndex] = deltaSum;
                rowMaxDeltas[threadIndex] = maxDelta;
            }
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (threadIndex == 0u) {
            uint changedPairs = 0u;
            uint changedBytes = 0u;
            uint deltaSum = 0u;
            uint maxDelta = 0u;
            for (uint i = 0u; i < tileSize; ++i) {
                changedPairs += rowChangedPairs[i];
                changedBytes += rowChangedBytes[i];
                deltaSum += rowDeltaSums[i];
                maxDelta = max(maxDelta, rowMaxDeltas[i]);
            }

            tileMetrics[tileIndex] = changedPairs;
            tileMetrics[tileCount + tileIndex] = changedBytes;
            tileMetrics[tileCount * 2u + tileIndex] = deltaSum;
            tileMetrics[tileCount * 3u + tileIndex] = maxDelta;
        }
    }

    kernel void copy_wire_region(
        device const uchar4 *source [[buffer(0)]],
        device uchar4 *destination [[buffer(1)]],
        constant DamageRegion &region [[buffer(2)]],
        uint2 position [[thread_position_in_grid]])
    {
        const uint wordsWide = region.width / pixelsPerWord;
        if (position.x >= wordsWide || position.y >= region.height) {
            return;
        }

        const uint y = region.y + position.y;
        const uint index =
            y * (5120u / pixelsPerWord) + region.x / pixelsPerWord + position.x;
        destination[index] = source[index];
    }
    """

    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let diffPipeline: MTLComputePipelineState
    private let referenceCopyPipeline: MTLComputePipelineState
    private let outputBuffer: MTLBuffer
    private let referenceBuffer: MTLBuffer
    private let tileMetricsBuffer: MTLBuffer
    private let textureCache: CVMetalTextureCache
    private let threadsPerThreadgroup: MTLSize
    private var referenceReady = false

    init(format: ApplianceFrameFormat = .yuv422) throws {
        self.format = format
        let byteCount = Self.width * format.bytesPerPixel * Self.height
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw IDisplayCaptureError(
                "Metal is unavailable for BGRA->4:2:2 conversion"
            )
        }
        guard let commandQueue = device.makeCommandQueue() else {
            throw IDisplayCaptureError(
                "failed to create Metal command queue for BGRA->4:2:2 conversion"
            )
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(
                source: Self.shaderSource,
                options: nil
            )
        } catch {
            throw IDisplayCaptureError(
                "failed to compile Metal BGRA->4:2:2 kernel: \(error)"
            )
        }

        let conversionName = format == .yuv422 ? "bgra_to_yuv422" : "rgb10_to_wire"
        guard let function = library.makeFunction(name: conversionName) else {
            throw IDisplayCaptureError(
                "Metal \(format.name) conversion kernel is missing"
            )
        }
        let constants = MTLFunctionConstantValues()
        var pixelsPerWord = UInt32(format.pixelsPerWord)
        constants.setConstantValue(&pixelsPerWord, type: .uint, index: 0)
        let diffFunction: MTLFunction
        let referenceCopyFunction: MTLFunction
        do {
            diffFunction = try library.makeFunction(
                name: "mark_changed_tiles",
                constantValues: constants
            )
            referenceCopyFunction = try library.makeFunction(
                name: "copy_wire_region",
                constantValues: constants
            )
        } catch {
            throw IDisplayCaptureError(
                "Metal content-damage kernels are missing: \(error)"
            )
        }

        let pipeline: MTLComputePipelineState
        do {
            pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            throw IDisplayCaptureError(
                "failed to create Metal BGRA->4:2:2 pipeline: \(error)"
            )
        }

        let diffPipeline: MTLComputePipelineState
        do {
            diffPipeline = try device.makeComputePipelineState(
                function: diffFunction
            )
        } catch {
            throw IDisplayCaptureError(
                "failed to create Metal content-damage pipeline: \(error)"
            )
        }

        let referenceCopyPipeline: MTLComputePipelineState
        do {
            referenceCopyPipeline = try device.makeComputePipelineState(
                function: referenceCopyFunction
            )
        } catch {
            throw IDisplayCaptureError(
                "failed to create Metal reference-copy pipeline: \(error)"
            )
        }

        guard let outputBuffer = device.makeBuffer(
            length: byteCount,
            options: .storageModeShared
        ) else {
            throw IDisplayCaptureError(
                "failed to allocate shared Metal 4:2:2 output buffer"
            )
        }

        guard let referenceBuffer = device.makeBuffer(
            length: byteCount,
            options: .storageModePrivate
        ) else {
            throw IDisplayCaptureError(
                "failed to allocate Metal 4:2:2 reference buffer"
            )
        }

        guard let tileMetricsBuffer = device.makeBuffer(
            length: Self.tileCount * 4 * MemoryLayout<UInt32>.stride,
            options: .storageModeShared
        ) else {
            throw IDisplayCaptureError(
                "failed to allocate Metal content-damage tile flags"
            )
        }

        var textureCache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(
            kCFAllocatorDefault,
            nil,
            device,
            nil,
            &textureCache
        )
        guard cacheStatus == kCVReturnSuccess,
              let textureCache else {
            throw IDisplayCaptureError(
                "CVMetalTextureCacheCreate failed: \(cacheStatus)"
            )
        }

        let threadWidth = max(1, pipeline.threadExecutionWidth)
        let threadHeight = max(
            1,
            min(
                8,
                pipeline.maxTotalThreadsPerThreadgroup / threadWidth
            )
        )

        self.commandQueue = commandQueue
        self.pipeline = pipeline
        self.diffPipeline = diffPipeline
        self.referenceCopyPipeline = referenceCopyPipeline
        self.outputBuffer = outputBuffer
        self.referenceBuffer = referenceBuffer
        self.tileMetricsBuffer = tileMetricsBuffer
        self.textureCache = textureCache
        threadsPerThreadgroup = MTLSize(
            width: threadWidth,
            height: threadHeight,
            depth: 1
        )
    }

    func conversionDamage(
        for decision: IDisplayDamageDecision
    ) -> IDisplayPendingDamage {
        guard referenceReady,
              let candidateRegions = decision.candidateRegions,
              let candidatePixels = decision.pixelCount,
              candidatePixels >= Self.refinementThresholdPixels,
              !candidateRegions.isEmpty,
              candidateRegions.count <= Self.maximumRefinementRegions else {
            return decision.damage
        }

        return .regions(candidateRegions)
    }

    func refineConvertedDamage(
        decision: IDisplayDamageDecision
    ) throws -> IDisplayDamageRefinementResult {
        guard referenceReady,
              let candidateRegions = decision.candidateRegions,
              let candidatePixels = decision.pixelCount,
              candidatePixels >= Self.refinementThresholdPixels,
              !candidateRegions.isEmpty,
              candidateRegions.count <= Self.maximumRefinementRegions else {
            return IDisplayDamageRefinementResult(
                decision: decision,
                durationSeconds: 0,
                applied: false,
                changedPairCount: 0,
                changedWireByteCount: 0,
                meanWireByteDelta: 0,
                maxWireByteDelta: 0
            )
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw IDisplayCaptureError(
                "failed to create Metal content-damage command buffer/encoder"
            )
        }

        let shaderRegions = candidateRegions.map {
            ShaderRegion(
                x: UInt32($0.x),
                y: UInt32($0.y),
                width: UInt32($0.width),
                height: UInt32($0.height)
            )
        }
        var regionCount = UInt32(shaderRegions.count)

        encoder.setComputePipelineState(diffPipeline)
        encoder.setBuffer(outputBuffer, offset: 0, index: 0)
        encoder.setBuffer(referenceBuffer, offset: 0, index: 1)
        encoder.setBuffer(tileMetricsBuffer, offset: 0, index: 2)
        shaderRegions.withUnsafeBufferPointer { buffer in
            encoder.setBytes(
                buffer.baseAddress!,
                length: buffer.count * MemoryLayout<ShaderRegion>.stride,
                index: 3
            )
        }
        encoder.setBytes(
            &regionCount,
            length: MemoryLayout<UInt32>.stride,
            index: 4
        )

        let start = DispatchTime.now().uptimeNanoseconds
        encoder.dispatchThreadgroups(
            MTLSize(width: Self.tileCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(
                width: Self.tileSize,
                height: 1,
                depth: 1
            )
        )
        encoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let end = DispatchTime.now().uptimeNanoseconds

        guard commandBuffer.status == .completed else {
            let detail = commandBuffer.error.map {
                String(describing: $0)
            } ?? "status=\(commandBuffer.status.rawValue)"
            throw IDisplayCaptureError(
                "Metal 4:2:2 content refinement failed: \(detail)"
            )
        }

        let metricsPointer = tileMetricsBuffer.contents()
            .bindMemory(
                to: UInt32.self,
                capacity: Self.tileCount * 4
            )
        let changedPairs = Array(
            UnsafeBufferPointer(
                start: metricsPointer,
                count: Self.tileCount
            )
        )
        let changedBytes = UnsafeBufferPointer(
            start: metricsPointer.advanced(by: Self.tileCount),
            count: Self.tileCount
        )
        let deltaSums = UnsafeBufferPointer(
            start: metricsPointer.advanced(by: Self.tileCount * 2),
            count: Self.tileCount
        )
        let maxDeltas = UnsafeBufferPointer(
            start: metricsPointer.advanced(by: Self.tileCount * 3),
            count: Self.tileCount
        )

        let changedPairCount = changedPairs.reduce(0) {
            $0 + Int($1)
        }
        let changedWireByteCount = changedBytes.reduce(0) {
            $0 + Int($1)
        }
        let totalWireDelta = deltaSums.reduce(UInt64(0)) {
            $0 + UInt64($1)
        }
        let maxWireByteDelta = maxDeltas.reduce(UInt32(0), max)
        let meanWireByteDelta =
            changedWireByteCount > 0
                ? Double(totalWireDelta)
                    / Double(changedWireByteCount)
                : 0

        let refinedRegions = iDisplayDamageRegionsFromTileFlags(
            changedPairs,
            maximumRegions: Self.maximumRefinementRegions
        )
        let refinedDecision = iDisplayAnalyzeRegions(
            refinedRegions,
            rectLimitReason: .contentRectLimit,
            coverageReason: .contentCoverageThreshold
        )

        return IDisplayDamageRefinementResult(
            decision: refinedDecision,
            durationSeconds: Double(end - start) / 1_000_000_000,
            applied: true,
            changedPairCount: changedPairCount,
            changedWireByteCount: changedWireByteCount,
            meanWireByteDelta: meanWireByteDelta,
            maxWireByteDelta: Int(maxWireByteDelta)
        )
    }

    func convert(
        pixelBuffer: CVPixelBuffer,
        damage: IDisplayPendingDamage
    ) throws -> (base: UnsafeRawPointer, durationSeconds: Double) {
        try validate(pixelBuffer)

        let regions = try damageRegions(damage)

        let cvTexture = try makeSourceCVTexture(pixelBuffer)
        guard let sourceTexture = CVMetalTextureGetTexture(cvTexture) else {
            throw IDisplayCaptureError(
                "failed to access ScreenCaptureKit Metal texture"
            )
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw IDisplayCaptureError(
                "failed to create Metal command buffer/encoder"
            )
        }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setBuffer(outputBuffer, offset: 0, index: 0)

        let start = DispatchTime.now().uptimeNanoseconds
        for region in regions {
            var shaderRegion = ShaderRegion(
                x: UInt32(region.x),
                y: UInt32(region.y),
                width: UInt32(region.width),
                height: UInt32(region.height)
            )
            encoder.setBytes(
                &shaderRegion,
                length: MemoryLayout<ShaderRegion>.stride,
                index: 1
            )
            encoder.dispatchThreads(
                MTLSize(
                    width: format == .yuv422 ? region.width / 2 : region.width,
                    height: region.height,
                    depth: 1
                ),
                threadsPerThreadgroup: threadsPerThreadgroup
            )
        }
        encoder.endEncoding()

        commandBuffer.commit()
        withExtendedLifetime(cvTexture) {
            commandBuffer.waitUntilCompleted()
        }
        let end = DispatchTime.now().uptimeNanoseconds

        guard commandBuffer.status == .completed else {
            let detail = commandBuffer.error.map {
                String(describing: $0)
            } ?? "status=\(commandBuffer.status.rawValue)"
            throw IDisplayCaptureError(
                "Metal BGRA->4:2:2 conversion failed: \(detail)"
            )
        }

        return (
            UnsafeRawPointer(outputBuffer.contents()),
            Double(end - start) / 1_000_000_000
        )
    }

    func commitReference(
        damage: IDisplayPendingDamage
    ) throws {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            throw IDisplayCaptureError(
                "failed to create Metal reference-update command buffer"
            )
        }
        if case .full = damage {
            guard let encoder = commandBuffer.makeBlitCommandEncoder() else {
                throw IDisplayCaptureError(
                    "failed to create Metal reference-update blit encoder"
                )
            }
            encoder.copy(
                from: outputBuffer, sourceOffset: 0,
                to: referenceBuffer, destinationOffset: 0,
                size: byteCount
            )
            encoder.endEncoding()
            commandBuffer.commit()
            referenceReady = true
            return
        }

        let regions = try damageRegions(damage)
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            throw IDisplayCaptureError(
                "failed to create Metal reference-update compute encoder"
            )
        }

        encoder.setComputePipelineState(referenceCopyPipeline)
        encoder.setBuffer(outputBuffer, offset: 0, index: 0)
        encoder.setBuffer(referenceBuffer, offset: 0, index: 1)

        for region in regions {
            var shaderRegion = ShaderRegion(
                x: UInt32(region.x),
                y: UInt32(region.y),
                width: UInt32(region.width),
                height: UInt32(region.height)
            )
            encoder.setBytes(
                &shaderRegion,
                length: MemoryLayout<ShaderRegion>.stride,
                index: 2
            )
            encoder.dispatchThreads(
                MTLSize(
                    width: region.width / format.pixelsPerWord,
                    height: region.height,
                    depth: 1
                ),
                threadsPerThreadgroup: threadsPerThreadgroup
            )
        }

        encoder.endEncoding()
        commandBuffer.commit()
        referenceReady = true
    }

    private func damageRegions(
        _ damage: IDisplayPendingDamage
    ) throws -> [IDisplayDamageRegion] {
        let regions: [IDisplayDamageRegion]
        switch damage {
        case .full:
            regions = [
                IDisplayDamageRegion(
                    x: 0,
                    y: 0,
                    width: Self.width,
                    height: Self.height
                ),
            ]
        case let .regions(damageRegions):
            guard !damageRegions.isEmpty else {
                throw IDisplayCaptureError(
                    "Metal 4:2:2 damage has no regions"
                )
            }
            regions = damageRegions
        }

        for region in regions {
            guard region.x >= 0,
                  region.y >= 0,
                  region.width > 0,
                  region.height > 0,
                  region.x % 2 == 0,
                  region.width % 2 == 0,
                  region.x + region.width <= Self.width,
                  region.y + region.height <= Self.height else {
                throw IDisplayCaptureError(
                    "invalid normalized 4:2:2 damage region " +
                    "x=\(region.x) y=\(region.y) " +
                    "w=\(region.width) h=\(region.height)"
                )
            }
        }

        return regions
    }

    private func validate(_ pixelBuffer: CVPixelBuffer) throws {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer)
                == format.capturePixelFormat,
              CVPixelBufferGetWidth(pixelBuffer) == Self.width,
              CVPixelBufferGetHeight(pixelBuffer) == Self.height,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 0 else {
            throw IDisplayCaptureError(
                "Metal \(format.name) converter expected packed 5120x2880 " +
                (format == .yuv422 ? "BGRA" : "ARGB2101010")
            )
        }
    }

    private func makeSourceCVTexture(
        _ pixelBuffer: CVPixelBuffer
    ) throws -> CVMetalTexture {
        var cvTexture: CVMetalTexture?
        let textureStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            format.sourceMetalFormat,
            Self.width,
            Self.height,
            0,
            &cvTexture
        )
        guard textureStatus == kCVReturnSuccess,
              let cvTexture else {
            throw IDisplayCaptureError(
                "failed to map ScreenCaptureKit \(format.name) frame into Metal: " +
                "\(textureStatus)"
            )
        }
        return cvTexture
    }
}
