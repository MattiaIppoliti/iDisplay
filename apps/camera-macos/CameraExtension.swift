import CoreImage
import CoreMediaIO
import Network

private let width = 640
private let height = 480
private let frameLimit = 98_304
private let frameDuration = CMTime(value: 1, timescale: 15)

private enum CameraError: Error {
    case missingAppGroup
    case displayFormat(OSStatus)
    case unsupportedFormat
}

private final class CameraSource: NSObject, CMIOExtensionStreamSource {
    private let queue = DispatchQueue(label: "iDisplay camera extension")
    private let context = CIContext()
    private let colors = CGColorSpace(name: CGColorSpace.sRGB)!
    private let format: CMVideoFormatDescription
    private let path: String
    private var listener: NWListener?
    private var connection: NWConnection?
    private var timer: DispatchSourceTimer?
    private var readers = 0
    private var latest: (CIImage, TimeInterval)?
    private var pool: CVPixelBufferPool?

    lazy var stream = CMIOExtensionStream(localizedName: "iDisplay Camera",
        streamID: UUID(uuidString: "E64A65D1-25AC-4A68-9687-2EBBC3E20CC4")!,
        direction: .source, clockType: .hostTime, source: self)

    init(group: String?) throws {
        guard let group,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { throw CameraError.missingAppGroup }
        path = container.appendingPathComponent("cam.sock").path
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCVPixelFormatType_32BGRA,
            width: Int32(width), height: Int32(height), extensions: nil, formatDescriptionOut: &format)
        guard status == noErr, let format else { throw CameraError.displayFormat(status) }
        self.format = format
        super.init()
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary, &pool)
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration]
    }
    var formats: [CMIOExtensionStreamFormat] {
        [CMIOExtensionStreamFormat(formatDescription: format, maxFrameDuration: frameDuration,
                                   minFrameDuration: frameDuration, validFrameDurations: nil)]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { result.frameDuration = frameDuration }
        return result
    }
    func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {
        if let index = properties.activeFormatIndex, index != 0 { throw CameraError.unsupportedFormat }
    }
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws {
        try queue.sync {
            if readers == 0 {
                try listen()
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now(), repeating: .nanoseconds(66_666_667))
                source.setEventHandler { [weak self] in self?.publish() }
                source.resume()
                timer = source
            }
            readers += 1
        }
    }

    func stopStream() throws {
        queue.sync {
            guard readers > 0 else { return }
            readers -= 1
            guard readers == 0 else { return }
            timer?.cancel()
            timer = nil
            listener?.cancel()
            listener = nil
            connection?.cancel()
            connection = nil
            latest = nil
        }
    }

    private func listen() throws {
        unlink(path)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        let server = try NWListener(using: parameters)
        server.newConnectionHandler = { [weak self, weak server] peer in
            guard let self, let server, self.listener === server else { peer.cancel(); return }
            self.connection?.cancel()
            self.latest = nil
            self.connection = peer
            peer.start(queue: self.queue)
            self.receiveFrame(peer)
        }
        listener = server
        server.start(queue: queue)
    }

    private func receiveFrame(_ peer: NWConnection) {
        peer.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, _, _ in
            guard let self, self.connection === peer else { return }
            guard let header, header.count == 4 else { self.close(peer); return }
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...frameLimit).contains(count) else { self.close(peer); return }
            peer.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
                guard let self, self.connection === peer else { return }
                guard let data, data.count == count else { self.close(peer); return }
                if let image = CIImage(data: data), image.extent.size == CGSize(width: width, height: height) {
                    self.latest = (image, ProcessInfo.processInfo.systemUptime)
                }
                self.receiveFrame(peer)
            }
        }
    }

    private func close(_ peer: NWConnection) {
        connection = nil
        latest = nil
        peer.cancel()
    }

    private func publish() {
        guard let pool else { return }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let image: CIImage
        if let (camera, instant) = latest, ProcessInfo.processInfo.systemUptime - instant < 0.6 {
            image = camera
        } else {
            latest = nil
            image = CIImage(color: .black).cropped(to: bounds)
        }
        context.render(image, to: pixelBuffer, bounds: bounds, colorSpace: colors)
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: frameDuration, presentationTimeStamp: now, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        if CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample {
            let time = CMTimeConvertScale(now, timescale: 1_000_000_000, method: .default)
            stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(time.value))
        }
    }
}

private final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceModel) { result.model = "iDisplay Camera" }
        return result
    }

    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}
}

private final class CameraProviderSource: NSObject, CMIOExtensionProviderSource {
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { result.manufacturer = "iDisplay" }
        return result
    }

    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
}

@main
struct CameraExtension {
    static func main() throws {
        let source = try CameraSource(group: Bundle.main.object(forInfoDictionaryKey: "IDisplayCameraAppGroup") as? String)
        let deviceSource = CameraDeviceSource()
        let providerSource = CameraProviderSource()
        let device = CMIOExtensionDevice(localizedName: "iDisplay Camera",
            deviceID: UUID(uuidString: "4B8F46B3-30E8-4EB1-B0DA-7698F74E1BDB")!, legacyDeviceID: nil, source: deviceSource)
        try device.addStream(source.stream)
        let provider = CMIOExtensionProvider(source: providerSource, clientQueue: nil)
        try provider.addDevice(device)
        CMIOExtensionProvider.startService(provider: provider)
        withExtendedLifetime((source, deviceSource, providerSource)) { RunLoop.main.run() }
    }
}
