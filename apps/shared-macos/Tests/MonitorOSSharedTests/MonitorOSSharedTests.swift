import Foundation
import MonitorOSShared
import Testing

// Swift Testing instead of XCTest: it ships with both Xcode and the
// Command Line Tools, so `swift test` works on a Mac without Xcode.
struct MonitorOSSharedTests {
    private func temporaryStore() -> MonitorOSSharedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("monitoros-shared-\(UUID().uuidString)", isDirectory: true)
        return MonitorOSSharedStore(supportDirectory: directory)
    }

    private func discard(_ store: MonitorOSSharedStore) {
        try? FileManager.default.removeItem(at: store.supportDirectory)
    }

    @Test func missingSettingsUseDefaults() {
        let store = temporaryStore()
        defer { discard(store) }
        #expect(store.loadSettings() == MonitorOSSettings())
    }

    @Test func settingsRoundTrip() throws {
        let store = temporaryStore()
        defer { discard(store) }
        let settings = MonitorOSSettings(
            streamingEnabled: false,
            displayMode: .mirror,
            position: .above,
            allowWiFi: true,
            codec: .h264,
            keepAwake: false
        )
        try store.saveSettings(settings)
        #expect(store.loadSettings() == settings)
    }

    @Test func partialSettingsKeepKnownFields() throws {
        let store = temporaryStore()
        defer { discard(store) }
        try FileManager.default.createDirectory(
            at: store.supportDirectory,
            withIntermediateDirectories: true
        )
        try Data(#"{"position":"left","displayMode":"bogus"}"#.utf8)
            .write(to: store.settingsURL)
        let settings = store.loadSettings()
        #expect(settings.position == .left)
        #expect(settings.displayMode == .extended)
        #expect(settings.streamingEnabled)
    }

    @Test func statusRoundTripAndDetailLine() throws {
        let store = temporaryStore()
        defer { discard(store) }
        let status = MonitorOSSessionStatus(
            state: .streaming,
            message: "Streaming to iMac",
            receiverKind: .macReceiver,
            receiverName: "iMac",
            link: .thunderbolt,
            codec: "HEVC",
            width: 5120,
            height: 2880,
            framesPerSecond: 59.6,
            megabitsPerSecond: 141.7,
            roundTripMilliseconds: 1.6,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try store.saveStatus(status)
        #expect(store.loadStatus() == status)
        #expect(
            status.detailLine
                == "Thunderbolt · 5120×2880 · 60 fps · 142 Mb/s · 2 ms · HEVC"
        )
    }
}
