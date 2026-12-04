import CoreAudio
import CoreGraphics
import Foundation

// iDisplay keeps no display or audio settings of its own. The app's
// controls read and write the same state as System Settings > Displays and
// > Sound, so a change made in either place shows up in the other.

/// Where the receiver's display sits next to the Mac's main display.
public enum IDisplayDisplaySide: String, CaseIterable, Sendable {
    case left
    case right
    case above
    case below
}

/// One resolution the receiver's display offers, as Displays lists it.
public struct IDisplayResolution: Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let hiDPI: Bool

    public var label: String {
        "\(width) × \(height)"
    }
}

/// The iDisplay virtual display as macOS currently configures it.
public enum IDisplayNativeDisplay {
    /// The receiver's display while a session runs; nil otherwise.
    public static var displayID: CGDirectDisplayID? {
        onlineDisplays().first(where: IDisplayDisplayIdentity.matches)
    }

    /// True when the receiver mirrors a Mac screen or the other way round.
    public static func isMirrored(_ virtualID: CGDirectDisplayID) -> Bool {
        onlineDisplays().contains { id in
            id == virtualID
                ? CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
                : CGDisplayMirrorsDisplay(id) == virtualID
        }
    }

    /// Turns mirroring on or off the way Displays settings does, and macOS
    /// remembers it. When mirroring, the Mac's screen copies the receiver,
    /// so the shared desktop has the receiver's full size.
    @discardableResult
    public static func setMirrored(_ mirrored: Bool, _ virtualID: CGDirectDisplayID) -> Bool {
        let online = onlineDisplays()
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        if mirrored {
            let physical = online.filter { !IDisplayDisplayIdentity.matches($0) }
            let main = CGMainDisplayID()
            guard let source = physical.contains(main) ? main
                    : physical.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? physical.first,
                  CGConfigureDisplayMirrorOfDisplay(config, source, virtualID) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        } else {
            for id in online where id == virtualID
                ? CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay
                : CGDisplayMirrorsDisplay(id) == virtualID {
                guard CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay) == .success else {
                    CGCancelDisplayConfiguration(config)
                    return false
                }
            }
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    /// The edge of the main display the receiver touches, or nil when it
    /// is mirrored, is the main display, or touches no edge.
    public static func side(of virtualID: CGDirectDisplayID) -> IDisplayDisplaySide? {
        let main = CGMainDisplayID()
        guard virtualID != main, !isMirrored(virtualID) else { return nil }
        return side(own: CGDisplayBounds(virtualID), main: CGDisplayBounds(main))
    }

    public static func side(own: CGRect, main: CGRect) -> IDisplayDisplaySide? {
        let overlapsX = own.minX < main.maxX && own.maxX > main.minX
        let overlapsY = own.minY < main.maxY && own.maxY > main.minY
        if own.minX == main.maxX && overlapsY { return .right }
        if own.maxX == main.minX && overlapsY { return .left }
        if own.maxY == main.minY && overlapsX { return .above }
        if own.minY == main.maxY && overlapsX { return .below }
        return nil
    }

    /// Moves the receiver to the middle of one edge of the main display,
    /// saved like a drag in Displays settings.
    @discardableResult
    public static func place(_ side: IDisplayDisplaySide, _ virtualID: CGDirectDisplayID) -> Bool {
        let mainID = CGMainDisplayID()
        guard virtualID != mainID else { return false }
        let origin = origin(for: side, main: CGDisplayBounds(mainID), own: CGDisplayBounds(virtualID))
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayOrigin(config, virtualID, Int32(origin.x), Int32(origin.y)) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    public static func origin(for side: IDisplayDisplaySide, main: CGRect, own: CGRect) -> CGPoint {
        switch side {
        case .right:
            return CGPoint(x: main.maxX, y: (main.midY - own.height / 2).rounded())
        case .left:
            return CGPoint(x: main.minX - own.width, y: (main.midY - own.height / 2).rounded())
        case .above:
            return CGPoint(x: (main.midX - own.width / 2).rounded(), y: main.minY - own.height)
        case .below:
            return CGPoint(x: (main.midX - own.width / 2).rounded(), y: main.maxY)
        }
    }

    /// The resolutions Displays settings offers for the receiver, largest
    /// first; Retina (HiDPI) modes win over a low-resolution duplicate.
    public static func resolutions(_ virtualID: CGDirectDisplayID) -> [IDisplayResolution] {
        var best: [String: IDisplayResolution] = [:]
        for mode in modes(virtualID) where mode.isUsableForDesktopGUI() {
            let resolution = resolution(of: mode)
            let key = "\(resolution.width)x\(resolution.height)"
            if best[key] == nil || (resolution.hiDPI && best[key]?.hiDPI == false) {
                best[key] = resolution
            }
        }
        return best.values.sorted { ($0.width, $0.height) > ($1.width, $1.height) }
    }

    public static func currentResolution(_ virtualID: CGDirectDisplayID) -> IDisplayResolution? {
        CGDisplayCopyDisplayMode(virtualID).map(resolution(of:))
    }

    @discardableResult
    public static func setResolution(_ resolution: IDisplayResolution, _ virtualID: CGDirectDisplayID) -> Bool {
        let current = CGDisplayCopyDisplayMode(virtualID)
        let candidates = modes(virtualID).filter {
            $0.isUsableForDesktopGUI() && self.resolution(of: $0) == resolution
        }
        // Keep the refresh rate the display runs at when the mode offers it.
        guard let mode = candidates.first(where: { $0.refreshRate == current?.refreshRate })
                ?? candidates.first else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayWithDisplayMode(config, virtualID, mode, nil) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    private static func resolution(of mode: CGDisplayMode) -> IDisplayResolution {
        IDisplayResolution(width: mode.width, height: mode.height, hiDPI: mode.pixelWidth > mode.width)
    }

    private static func modes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        return CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}

/// An audio device as Sound settings lists it.
public struct IDisplayAudioDevice: Hashable, Identifiable, Sendable {
    public let id: AudioObjectID
    public let uid: String
    public let name: String
}

/// The Mac's audio devices and its default output and input, the same
/// values Sound settings shows and changes.
public enum IDisplayAudioDevices {
    /// The iDisplay Audio driver: the receiver's speakers and microphone.
    public static let iDisplayUID = "com.mattiaippoliti.idisplay.audio.speakers"

    public enum Direction: Sendable {
        case output
        case input

        var scope: AudioObjectPropertyScope {
            self == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
        }

        var defaultSelector: AudioObjectPropertySelector {
            self == .output
                ? kAudioHardwarePropertyDefaultOutputDevice
                : kAudioHardwarePropertyDefaultInputDevice
        }
    }

    public static func devices(_ direction: Direction) -> [IDisplayAudioDevice] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasStreams(id, direction),
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return IDisplayAudioDevice(id: id, uid: uid, name: name)
        }
    }

    public static func defaultDevice(_ direction: Direction) -> AudioObjectID? {
        var address = address(direction.defaultSelector)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    @discardableResult
    public static func setDefault(_ device: AudioObjectID, _ direction: Direction) -> Bool {
        var address = address(direction.defaultSelector)
        var device = device
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &device
        ) == noErr
    }

    public static var iDisplayOutputVolume: Float? {
        guard let device = devices(.output).first(where: { $0.uid == iDisplayUID }) else { return nil }
        var property = address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device.id, &property, 0, nil, &size, &value) == noErr,
              value.isFinite else { return nil }
        return max(0, min(1, value))
    }

    /// The default output's volume, 0 to 1, as the menu bar's Sound slider
    /// shows it. Nil for a device without a volume control (HDMI often has
    /// none). A device without a main volume is read from its first channel.
    public static var outputVolume: Float? {
        guard let device = defaultDevice(.output) else { return nil }
        for element in volumeElements(device) {
            var property = address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
            var value: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr, value.isFinite {
                return max(0, min(1, value))
            }
        }
        return nil
    }

    /// Sets the default output's volume; for a device with only channel
    /// volumes, sets the left and right channels alike. Moving the volume
    /// also unmutes, as the Sound slider does.
    @discardableResult
    public static func setOutputVolume(_ volume: Float) -> Bool {
        guard let device = defaultDevice(.output) else { return false }
        var value = Float32(max(0, min(1, volume.isFinite ? volume : 0)))
        var changed = false
        for element in volumeElements(device) {
            var property = address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
            changed = AudioObjectSetPropertyData(
                device, &property, 0, nil, UInt32(MemoryLayout<Float32>.size), &value
            ) == noErr || changed
        }
        if changed, value > 0, outputMuted == true {
            setOutputMuted(false)
        }
        return changed
    }

    /// Nil for a device that cannot mute.
    public static var outputMuted: Bool? {
        guard let device = defaultDevice(.output) else { return nil }
        var property = address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @discardableResult
    public static func setOutputMuted(_ muted: Bool) -> Bool {
        guard let device = defaultDevice(.output) else { return false }
        var property = address(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput)
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(
            device, &property, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value
        ) == noErr
    }

    /// The main element when the device has a settable main volume,
    /// otherwise its first two channels.
    private static func volumeElements(_ device: AudioObjectID) -> [AudioObjectPropertyElement] {
        var main = address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput)
        if AudioObjectHasProperty(device, &main) {
            return [kAudioObjectPropertyElementMain]
        }
        return [1, 2].filter { channel in
            var property = address(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: channel)
            return AudioObjectHasProperty(device, &property)
        }
    }

    /// True when the Mac's default input is the receiver's microphone.
    public static var iDisplayIsDefaultInput: Bool {
        guard let device = defaultDevice(.input) else { return false }
        return string(device, kAudioDevicePropertyDeviceUID) == iDisplayUID
    }

    private static func hasStreams(_ device: AudioObjectID, _ direction: Direction) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: direction.scope)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element
        )
    }
}
