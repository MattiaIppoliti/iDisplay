import AppKit
import CoreGraphics
import Foundation

/// Samples pointer changes separately from video capture.
@MainActor
final class HelperCursorRelay {
    struct State: Equatable {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
        var visible: Bool
        var type: Int
        var large: Bool
    }

    /// CURSOR positions are in quarter points (see CursorMovement.sample).
    nonisolated static let unitsPerPoint: CGFloat = 4

    private let sendsAppearance: Bool
    private let sendImage: ((Data) -> Void)?
    private let movement: CursorMovement
    private var appearanceTimer: Timer?
    private var sampledImage: NSImage?
    private var sampledHotspot = CGPoint.zero
    private var sampledSize: CGFloat = 0
    private var large = false
    private var cursorSize: CGFloat = 1
    private var largeCheckedAt = Date.distantPast
    private var lastImage: Data?

    // Receiver cursor types (display.c): 0 arrow, 1 I-beam, 2 pointing hand,
    // 3 horizontal resize, 4 vertical resize, 6 crosshair.
    private lazy var standardCursors: [(Data, Int)] = [
        (NSCursor.arrow, 0),
        (NSCursor.iBeam, 1),
        (NSCursor.pointingHand, 2),
        (NSCursor.resizeLeftRight, 3),
        (NSCursor.resizeUpDown, 4),
        (NSCursor.crosshair, 6),
    ].compactMap { cursor, type in
        cursor.image.tiffRepresentation.map { ($0, type) }
    }

    /// With `sendImage`, the receiver gets the Mac's own cursor bitmap
    /// whenever it changes and draws that instead of its built-in shapes.
    init(
        displayID: CGDirectDisplayID,
        sendsAppearance: Bool = true,
        sendImage: ((Data) -> Void)? = nil,
        send: @escaping (State) -> Void
    ) {
        self.sendsAppearance = sendsAppearance
        self.sendImage = sendImage
        movement = CursorMovement(display: displayID, send: send)
    }

    static func transitionSelfTest() -> Bool {
        let bounds = CGRect(x: -100, y: 0, width: 100, height: 100)
        func step(_ x: CGFloat, _ previous: State?) -> State? {
            CursorMovement.transition(point: CGPoint(x: x, y: 10), bounds: bounds, type: 2, large: false, last: previous)
        }
        guard let outside = step(0, nil), !outside.visible, step(1, outside) == nil,
              let inside = step(-0.25, outside), inside.visible, inside.x == 399,
              step(-0.25, inside) == nil, let hidden = step(0, inside), !hidden.visible else { return false }
        return step(-100, hidden)?.x == 0
    }

    func start() {
        movement.start()
        guard sendsAppearance else { return }
        _ = standardCursors
        updateAppearance()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateAppearance() }
        }
        RunLoop.main.add(timer, forMode: .common)
        appearanceTimer = timer
    }

    func stop() {
        appearanceTimer?.invalidate()
        appearanceTimer = nil
        movement.stop()
    }

    private func updateAppearance() {
        if Date().timeIntervalSince(largeCheckedAt) > 2 {
            largeCheckedAt = Date()
            let size = CFPreferencesCopyAppValue(
                "mouseDriverCursorSize" as CFString,
                "com.apple.universalaccess" as CFString
            ) as? Double
            cursorSize = CGFloat(min(max(size ?? 1, 1), 4))
            large = cursorSize >= 1.5
        }
        guard let cursor = NSCursor.currentSystem else {
            sampledImage = nil
            movement.setAppearance(type: 0, large: large)
            return
        }
        let image = cursor.image
        if sampledImage === image, sampledHotspot == cursor.hotSpot, sampledSize == cursorSize,
           !image.representations.contains(where: {
               (($0 as? NSBitmapImageRep)?.value(forProperty: .frameCount) as? Int ?? 1) > 1
           }) { return }
        sampledImage = image
        sampledHotspot = cursor.hotSpot
        sampledSize = cursorSize
        sendImageIfChanged(cursor)
        let bytes = image.tiffRepresentation
        let sampledType = standardCursors.first { $0.0 == bytes }?.1 ?? 0
        movement.setAppearance(type: sampledType, large: large)
    }

    /// Sends the system cursor's bitmap when it differs from the last one,
    /// so the receiver shows the Mac's own pointer, not its built-in shapes.
    private func sendImageIfChanged(_ cursor: NSCursor) {
        guard let sendImage,
              let payload = Self.imagePayload(cursor, size: cursorSize),
              payload != lastImage else { return }
        lastImage = payload
        sendImage(payload)
    }

    /// TB_PKT_CURSOR_IMAGE payload: the cursor drawn at Retina scale (times
    /// the Accessibility pointer size), straight-alpha RGBA, top row first.
    static func imagePayload(_ cursor: NSCursor, size factor: CGFloat) -> Data? {
        let points = cursor.image.size
        guard points.width > 0, points.height > 0 else { return nil }
        let scale = min(2 * factor, 1024 / max(points.width, points.height))
        let width = Int((points.width * scale).rounded(.up))
        let height = Int((points.height * scale).rounded(.up))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        cursor.image.draw(in: NSRect(x: 0, y: 0, width: points.width * scale, height: points.height * scale))
        NSGraphicsContext.restoreGraphicsState()
        guard let pixels = context.data else { return nil }

        var payload = Data(capacity: 10 + width * height * 4)
        for value in [
            width,
            height,
            Int((cursor.hotSpot.x * scale).rounded()),
            Int((cursor.hotSpot.y * scale).rounded()),
            // Image pixels per CURSOR position unit, times 100.
            Int((scale / unitsPerPoint * 100).rounded()),
        ] {
            payload.append(UInt8(truncatingIfNeeded: value >> 8))
            payload.append(UInt8(truncatingIfNeeded: value))
        }
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for index in stride(from: 0, to: rgba.count, by: 4) {
            let alpha = Int(bytes[index + 3])
            rgba[index + 3] = UInt8(alpha)
            guard alpha > 0 else { continue }
            for channel in 0..<3 {
                rgba[index + channel] = UInt8(min(255, (Int(bytes[index + channel]) * 255 + alpha / 2) / alpha))
            }
        }
        payload.append(contentsOf: rgba)
        return payload
    }


}

/// Position sampling has its own queue. AppKit cursor images stay on the main thread.
private final class CursorMovement: @unchecked Sendable {
    private let queue = DispatchQueue(label: "idisplay.pointer", qos: .userInteractive)
    private let display: CGDirectDisplayID
    private let send: (HelperCursorRelay.State) -> Void
    private var timer: DispatchSourceTimer?
    private var last: HelperCursorRelay.State?
    private var type = 0
    private var large = false

    init(display: CGDirectDisplayID, send: @escaping (HelperCursorRelay.State) -> Void) {
        self.display = display
        self.send = send
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .microseconds(8333), leeway: .microseconds(500))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        queue.sync {}
    }

    func setAppearance(type: Int, large: Bool) {
        queue.async {
            self.type = type
            self.large = large
        }
    }

    private func sample() {
        guard let point = CGEvent(source: nil)?.location else { return }
        let bounds = CGDisplayBounds(display)
        guard let state = Self.transition(point: point, bounds: bounds, type: type, large: large, last: last) else { return }
        last = state
        send(state)
    }

    static func transition(point: CGPoint, bounds: CGRect, type: Int, large: Bool,
                           last: HelperCursorRelay.State?) -> HelperCursorRelay.State? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let visible = bounds.contains(point)
        if !visible, last?.visible == false { return nil }
        // Fixed-point units preserve sub-point motion across Retina screens.
        let units = HelperCursorRelay.unitsPerPoint
        let width = max(1, Int((bounds.width * units).rounded()))
        let height = max(1, Int((bounds.height * units).rounded()))
        let state = HelperCursorRelay.State(
            x: min(width - 1, max(0, Int(((point.x - bounds.minX) * units).rounded()))),
            y: min(height - 1, max(0, Int(((point.y - bounds.minY) * units).rounded()))),
            width: width, height: height, visible: visible,
            type: visible ? type : 0, large: visible && large
        )
        guard state != last else { return nil }
        return state
    }
}
