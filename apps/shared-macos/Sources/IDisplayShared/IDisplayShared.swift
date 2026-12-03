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

    public init(
        streamingEnabled: Bool = true,
        allowWiFi: Bool = false,
        codec: IDisplayCodecPreference = .automatic,
        keepAwake: Bool = true,
        macReceiverKeyboardEnabled: Bool = false
    ) {
        self.streamingEnabled = streamingEnabled
        self.allowWiFi = allowWiFi
        self.codec = codec
        self.keepAwake = keepAwake
        self.macReceiverKeyboardEnabled = macReceiverKeyboardEnabled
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
        let parts = [
            link?.displayName,
            resolutionText,
            framesPerSecondText,
            megabitsPerSecondText,
            roundTripText,
            codec,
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

    /// "2 ms"
    public var roundTripText: String? {
        roundTripMilliseconds.map { "\(Self.wholeNumberText($0)) ms" }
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
