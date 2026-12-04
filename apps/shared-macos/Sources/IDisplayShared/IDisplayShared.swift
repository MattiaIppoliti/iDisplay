import Foundation
import CoreGraphics

public enum IDisplayDisplayIdentity {
    public static let vendorID: UInt32 = 0x0610
    public static let applianceProductID: UInt32 = 0xD151
    public static let macReceiverProductID: UInt32 = 0xD152

    public static func matches(_ display: CGDirectDisplayID) -> Bool {
        guard CGDisplayVendorNumber(display) == vendorID else { return false }
        let product = CGDisplayModelNumber(display)
        return product == applianceProductID || product == macReceiverProductID
    }
}

/// Video codec for receivers that decode a compressed stream (a Mac running
/// the iDisplay Receiver). The Linux 5K appliance always gets 4:2:2 frames.
public enum IDisplayCodecPreference: String, Codable, CaseIterable, Sendable {
    case automatic
    case hevc
    case h264
}

/// Colour depth for the 5K iMac running the Linux appliance. Mac receivers
/// get a compressed stream and ignore it.
public enum IDisplayApplianceColour: String, Codable, CaseIterable, Sendable {
    /// 8-bit 4:2:2, the default. Half the data of `tenBit`, so the iMac
    /// keeps 60 fps while video plays or pages scroll.
    case eightBit
    /// 10-bit RGB: every pixel keeps its own colour, with no chroma shared
    /// between neighbours. Full frames are twice as large, so video and
    /// scrolling drop to about 30 fps at 5K.
    case tenBit

    /// The value the status reports, in bits per channel.
    public var bitsPerChannel: Int { self == .tenBit ? 10 : 8 }
}

public struct IDisplaySettings: Codable, Equatable, Sendable {
    /// Start/Stop from the menu bar. When false the helper ends any session,
    /// removes the virtual display and waits.
    public var streamingEnabled: Bool
    /// Allow a Mac receiver that is reachable only over Wi-Fi. Cables are
    /// always preferred when both are available.
    public var allowWiFi: Bool
    public var codec: IDisplayCodecPreference
    public var macReceiverKeyboardEnabled: Bool
    /// Keep the Mac from idle-sleeping while a session streams.
    public var keepAwake: Bool
    /// 8 or 10 bits for the 5K iMac. A change reconnects the session.
    public var applianceColour: IDisplayApplianceColour
    /// Use this Mac as a display: the controller runs the receiver built
    /// into iDisplay.app whenever this Mac is not sending its own picture.
    public var receiverEnabled: Bool

    public init(
        streamingEnabled: Bool = true,
        allowWiFi: Bool = false,
        codec: IDisplayCodecPreference = .automatic,
        keepAwake: Bool = true,
        macReceiverKeyboardEnabled: Bool = false,
        applianceColour: IDisplayApplianceColour = .eightBit,
        receiverEnabled: Bool = false
    ) {
        self.streamingEnabled = streamingEnabled
        self.allowWiFi = allowWiFi
        self.codec = codec
        self.keepAwake = keepAwake
        self.macReceiverKeyboardEnabled = macReceiverKeyboardEnabled
        self.applianceColour = applianceColour
        self.receiverEnabled = receiverEnabled
    }

    // Decode field by field so a settings file written by an older or newer
    // build keeps every value it does carry.
    public init(from decoder: Decoder) throws {
        let defaults = IDisplaySettings()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        streamingEnabled = (try? container.decode(Bool.self, forKey: .streamingEnabled))
            ?? defaults.streamingEnabled
        allowWiFi = (try? container.decode(Bool.self, forKey: .allowWiFi))
            ?? defaults.allowWiFi
        codec = (try? container.decode(IDisplayCodecPreference.self, forKey: .codec))
            ?? defaults.codec
        keepAwake = (try? container.decode(Bool.self, forKey: .keepAwake))
            ?? defaults.keepAwake
        macReceiverKeyboardEnabled = (try? container.decode(
            Bool.self, forKey: .macReceiverKeyboardEnabled
        )) ?? defaults.macReceiverKeyboardEnabled
        applianceColour = (try? container.decode(
            IDisplayApplianceColour.self, forKey: .applianceColour
        )) ?? defaults.applianceColour
        receiverEnabled = (try? container.decode(Bool.self, forKey: .receiverEnabled))
            ?? defaults.receiverEnabled
    }
}

public enum IDisplayReceiverKind: String, Codable, Sendable {
    /// iMac 27" 5K running the iDisplay Linux appliance.
    case linuxAppliance
    /// Any Mac running the iDisplay Receiver app (TargetBridge protocol).
    case macReceiver
}

public enum IDisplayLinkKind: String, Codable, Sendable {
    case thunderbolt
    case usb
    case ethernet
    case wifi
    case network
    case unknown

    public var displayName: String {
        switch self {
        case .thunderbolt: return "Thunderbolt"
        case .usb: return "USB"
        case .ethernet: return "Ethernet"
        case .wifi: return "Wi-Fi"
        case .network: return "Local network"
        case .unknown: return "Unknown link"
        }
    }
}

public enum IDisplaySessionState: String, Codable, Sendable {
    case stopped
    case searching
    case connecting
    case streaming
    case waiting
}

/// A live snapshot the helper writes about once per second.
public struct IDisplaySessionStatus: Codable, Equatable, Sendable {
    public var state: IDisplaySessionState
    public var message: String
    public var receiverKind: IDisplayReceiverKind?
    public var receiverName: String?
    public var link: IDisplayLinkKind?
    public var codec: String?
    public var width: Int?
    public var height: Int?
    public var framesPerSecond: Double?
    public var megabitsPerSecond: Double?
    public var roundTripMilliseconds: Double?
    /// Screen to screen: from the moment the Mac finished drawing a frame to
    /// the moment the receiver put it on its panel. The median of the last
    /// few seconds, nil until the receiver has reported a frame.
    public var displayLatencyMilliseconds: Double?
    /// Bits per colour channel on the wire: 8 or 10 for the 5K iMac, nil
    /// for Mac receivers.
    public var bitsPerChannel: Int?
    /// The receiver panel's backlight, 0 to 1. Nil when the receiver cannot
    /// report it, which also means the app has no slider to show.
    public var receiverBrightness: Double?
    /// Night Shift on the receiver panel. Nil when the receiver has none:
    /// a Mac receiver without CoreBrightness, or an iMac daemon older than
    /// the warm tint.
    public var receiverNightShift: Bool?
    public var updatedAt: Date

    public init(
        state: IDisplaySessionState,
        message: String,
        receiverKind: IDisplayReceiverKind? = nil,
        receiverName: String? = nil,
        link: IDisplayLinkKind? = nil,
        codec: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        framesPerSecond: Double? = nil,
        megabitsPerSecond: Double? = nil,
        roundTripMilliseconds: Double? = nil,
        displayLatencyMilliseconds: Double? = nil,
        bitsPerChannel: Int? = nil,
        receiverBrightness: Double? = nil,
        receiverNightShift: Bool? = nil,
        updatedAt: Date = Date()
    ) {
        self.state = state
        self.message = message
        self.receiverKind = receiverKind
        self.receiverName = receiverName
        self.link = link
        self.codec = codec
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.megabitsPerSecond = megabitsPerSecond
        self.roundTripMilliseconds = roundTripMilliseconds
        self.displayLatencyMilliseconds = displayLatencyMilliseconds
        self.bitsPerChannel = bitsPerChannel
        self.receiverBrightness = receiverBrightness
        self.receiverNightShift = receiverNightShift
        self.updatedAt = updatedAt
    }

    /// One line for the menu bar, for example
    /// "Thunderbolt · 5120×2880 · 60 fps · 142 Mb/s · 27 ms latency".
    /// The screen-to-screen latency replaces the network round trip once
    /// the receiver reports it, since it already contains that trip.
    public var detailLine: String? {
        let parts = [
            link?.displayName,
            resolutionText,
            framesPerSecondText,
            megabitsPerSecondText,
            displayLatencyText ?? roundTripText,
            codec,
            colourDepthText,
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Measurement texts

    // The one place that decides how the live numbers read, so the menu
    // line, the panel and the main window cannot round them differently.

    /// "5120×2880"; nil until both sides are known.
    public var resolutionText: String? {
        guard let width, let height else { return nil }
        return "\(width)×\(height)"
    }

    /// "60 fps"
    public var framesPerSecondText: String? {
        framesPerSecond.map { "\(Self.wholeNumberText($0)) fps" }
    }

    /// "142 Mb/s"
    public var megabitsPerSecondText: String? {
        megabitsPerSecond.map { "\(Self.wholeNumberText($0)) Mb/s" }
    }

    /// "10 bit"
    public var colourDepthText: String? {
        bitsPerChannel.map { "\($0) bit" }
    }

    /// "2 ms"
    public var roundTripText: String? {
        roundTripMilliseconds.map { "\(Self.wholeNumberText($0)) ms" }
    }

    /// "27 ms latency"
    public var displayLatencyText: String? {
        displayLatencyMilliseconds.map { "\(Self.wholeNumberText($0)) ms latency" }
    }

    /// The number alone, "60" for 59.6, for a view that draws the unit itself.
    public static func wholeNumberText(_ value: Double) -> String {
        String(format: "%.0f", value)
    }

    // MARK: Age

    // The helper rewrites the status about once a second, so this long
    // without a write while streaming means it is stuck or gone.
    private static let streamingSilenceLimit: TimeInterval = 5

    /// False for a streaming status the helper has stopped rewriting: its
    /// numbers are no longer live. The other states do not go stale, since
    /// the helper may sit in them without anything new to report.
    public func isFresh(at now: Date) -> Bool {
        state != .streaming || now.timeIntervalSince(updatedAt) <= Self.streamingSilenceLimit
    }

    /// Whether the helper wrote this status at or after `instant`, for
    /// telling a status left by an earlier session from one that belongs to
    /// a connection started at `instant`.
    ///
    /// The store keeps whole seconds of `updatedAt` (see its encoder), so a
    /// loaded status can read up to a second older than it is. `instant` is
    /// cut to the second the same way, which counts every write in that
    /// second as "after".
    public func wasWritten(atOrAfter instant: Date) -> Bool {
        updatedAt.timeIntervalSince1970 >= instant.timeIntervalSince1970.rounded(.down)
    }
}

/// A change the app asks the helper to make on the receiver panel now. It is
/// not a setting: the panel keeps it, and the next status reports it back.
public enum IDisplayReceiverCommand: Equatable, Sendable {
    /// 0 to 1; values outside are clamped.
    case brightness(Double)
    case nightShift(Bool)

    /// Posted on DistributedNotificationCenter by the app; the helper
    /// forwards it to the session that is streaming, if any.
    public static let notification = Notification.Name(
        "com.mattiaippoliti.idisplay.receiver-command"
    )

    private static let brightnessKey = "brightness"
    private static let nightShiftKey = "nightShift"

    /// Distributed notifications carry property-list values only.
    public var userInfo: [String: Any] {
        switch self {
        case .brightness(let level):
            return [Self.brightnessKey: min(1, max(0, level.isFinite ? level : 0))]
        case .nightShift(let enabled):
            return [Self.nightShiftKey: enabled]
        }
    }

    /// Nil for anything that did not come from `userInfo`.
    public init?(userInfo: [AnyHashable: Any]?) {
        if let level = userInfo?[Self.brightnessKey] as? Double, level.isFinite {
            self = .brightness(min(1, max(0, level)))
        } else if let enabled = userInfo?[Self.nightShiftKey] as? Bool {
            self = .nightShift(enabled)
        } else {
            return nil
        }
    }

    public func post() {
        DistributedNotificationCenter.default().postNotificationName(
            Self.notification,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }
}

public struct IDisplaySharedStore: Sendable {
    /// Posted on DistributedNotificationCenter by the controller after it
    /// saves settings, so the helper reacts without polling the file.
    public static let settingsChangedNotification = Notification.Name(
        "com.mattiaippoliti.idisplay.settings-changed"
    )

    public let supportDirectory: URL

    public init(supportDirectory: URL) {
        self.supportDirectory = supportDirectory
    }

    public static func currentUser() -> IDisplaySharedStore {
        IDisplaySharedStore(
            supportDirectory: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
                .appendingPathComponent("iDisplay", isDirectory: true)
        )
    }

    public var settingsURL: URL {
        supportDirectory.appendingPathComponent("settings.json")
    }

    public var statusURL: URL {
        supportDirectory.appendingPathComponent("status.json")
    }

    /// Missing or unreadable settings fall back to the defaults.
    public func loadSettings() -> IDisplaySettings {
        guard let data = try? Data(contentsOf: settingsURL),
              let settings = try? Self.decoder.decode(IDisplaySettings.self, from: data)
        else {
            return IDisplaySettings()
        }
        return settings
    }

    public func saveSettings(_ settings: IDisplaySettings) throws {
        try write(settings, to: settingsURL)
    }

    public func loadStatus() -> IDisplaySessionStatus? {
        guard let data = try? Data(contentsOf: statusURL) else {
            return nil
        }
        return try? Self.decoder.decode(IDisplaySessionStatus.self, from: data)
    }

    public func saveStatus(_ status: IDisplaySessionStatus) throws {
        try write(status, to: statusURL)
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: supportDirectory,
            withIntermediateDirectories: true
        )
        let data = try Self.encoder.encode(value)
        try data.write(to: url, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // .iso8601 drops fractional seconds. IDisplaySessionStatus
        // .wasWritten(atOrAfter:) allows for that; keep the two in step.
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
