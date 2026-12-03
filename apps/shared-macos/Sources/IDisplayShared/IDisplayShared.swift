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

/// How the receiver's screen joins the Mac's desktop.
public enum IDisplayDisplayMode: String, Codable, CaseIterable, Sendable {
    /// The receiver is an additional display next to the Mac's own screens.
    case extended
    /// The Mac's own screen mirrors a virtual display shaped like the
    /// receiver, so the desktop takes the receiver's exact shape and the
    /// receiver shows it without bands.
    case mirror
}

/// Where an extended receiver sits relative to the Mac's main display.
public enum IDisplayDisplayPosition: String, Codable, CaseIterable, Sendable {
    /// Leave the arrangement macOS remembers from System Settings > Displays.
    case system
    case right
    case left
    case above
    case below
}

/// Video codec for receivers that decode a compressed stream (a Mac running
/// the iDisplay Receiver). The Linux 5K appliance always gets 4:2:2 frames.
public enum IDisplayCodecPreference: String, Codable, CaseIterable, Sendable {
    case automatic
    case hevc
    case h264
}

public struct IDisplaySettings: Codable, Equatable, Sendable {
    /// Start/Stop from the menu bar. When false the helper ends any session,
    /// removes the virtual display and waits.
    public var streamingEnabled: Bool
    public var displayMode: IDisplayDisplayMode
    public var position: IDisplayDisplayPosition
    /// Allow a Mac receiver that is reachable only over Wi-Fi. Cables are
    /// always preferred when both are available.
    public var allowWiFi: Bool
    public var codec: IDisplayCodecPreference
    public var macReceiverSpeakerAudioEnabled: Bool
    public var macReceiverKeyboardEnabled: Bool
    /// Keep the Mac from idle-sleeping while a session streams.
    public var keepAwake: Bool

    public init(
        streamingEnabled: Bool = true,
        displayMode: IDisplayDisplayMode = .extended,
        position: IDisplayDisplayPosition = .system,
        allowWiFi: Bool = false,
        codec: IDisplayCodecPreference = .automatic,
        keepAwake: Bool = true,
        macReceiverSpeakerAudioEnabled: Bool = true,
        macReceiverKeyboardEnabled: Bool = false
    ) {
        self.streamingEnabled = streamingEnabled
        self.displayMode = displayMode
        self.position = position
        self.allowWiFi = allowWiFi
        self.codec = codec
        self.keepAwake = keepAwake
        self.macReceiverSpeakerAudioEnabled = macReceiverSpeakerAudioEnabled
        self.macReceiverKeyboardEnabled = macReceiverKeyboardEnabled
    }

    // Decode field by field so a settings file written by an older or newer
    // build keeps every value it does carry.
    public init(from decoder: Decoder) throws {
        let defaults = IDisplaySettings()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        streamingEnabled = (try? container.decode(Bool.self, forKey: .streamingEnabled))
            ?? defaults.streamingEnabled
        displayMode = (try? container.decode(IDisplayDisplayMode.self, forKey: .displayMode))
            ?? defaults.displayMode
        position = (try? container.decode(IDisplayDisplayPosition.self, forKey: .position))
            ?? defaults.position
        allowWiFi = (try? container.decode(Bool.self, forKey: .allowWiFi))
            ?? defaults.allowWiFi
        codec = (try? container.decode(IDisplayCodecPreference.self, forKey: .codec))
            ?? defaults.codec
        keepAwake = (try? container.decode(Bool.self, forKey: .keepAwake))
            ?? defaults.keepAwake
        macReceiverSpeakerAudioEnabled = (try? container.decode(
            Bool.self, forKey: .macReceiverSpeakerAudioEnabled
        )) ?? defaults.macReceiverSpeakerAudioEnabled
        macReceiverKeyboardEnabled = (try? container.decode(
            Bool.self, forKey: .macReceiverKeyboardEnabled
        )) ?? defaults.macReceiverKeyboardEnabled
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
        self.updatedAt = updatedAt
    }

    /// One line for the menu bar, for example
    /// "Thunderbolt · 5120×2880 · 60 fps · 142 Mb/s · 2 ms".
    public var detailLine: String? {
        var parts: [String] = []
        if let link {
            parts.append(link.displayName)
        }
        if let width, let height {
            parts.append("\(width)×\(height)")
        }
        if let framesPerSecond {
            parts.append(String(format: "%.0f fps", framesPerSecond))
        }
        if let megabitsPerSecond {
            parts.append(String(format: "%.0f Mb/s", megabitsPerSecond))
        }
        if let roundTripMilliseconds {
            parts.append(String(format: "%.0f ms", roundTripMilliseconds))
        }
        if let codec {
            parts.append(codec)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
