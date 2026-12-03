import Foundation
import IDisplayShared
import Testing

// Swift Testing instead of XCTest: it ships with both Xcode and the
// Command Line Tools, so `swift test` works on a Mac without Xcode.
struct IDisplaySharedTests {
    private func temporaryStore() -> IDisplaySharedStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("idisplay-shared-\(UUID().uuidString)", isDirectory: true)
        return IDisplaySharedStore(supportDirectory: directory)
    }

    private func discard(_ store: IDisplaySharedStore) {
        try? FileManager.default.removeItem(at: store.supportDirectory)
    }

    @Test func missingSettingsUseDefaults() {
        let store = temporaryStore()
        defer { discard(store) }
        #expect(store.loadSettings() == IDisplaySettings())
    }

    @Test func settingsRoundTrip() throws {
        let store = temporaryStore()
        defer { discard(store) }
        let settings = IDisplaySettings(
            streamingEnabled: false,
            allowWiFi: true,
            codec: .h264,
            keepAwake: false,
            macReceiverKeyboardEnabled: true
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
        // A 0.4 file still carries displayMode and position; they are
        // ignored now that macOS owns the arrangement.
        try Data(#"{"allowWiFi":true,"codec":"bogus","displayMode":"mirror","position":"left"}"#.utf8)
            .write(to: store.settingsURL)
        let settings = store.loadSettings()
        #expect(settings.allowWiFi)
        #expect(settings.codec == .automatic)
        #expect(settings.streamingEnabled)
        #expect(!settings.macReceiverKeyboardEnabled)
    }

    @Test func statusRoundTripAndDetailLine() throws {
        let store = temporaryStore()
        defer { discard(store) }
        let status = IDisplaySessionStatus(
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

    @Test func sideOfMainDisplay() {
        let main = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let own = CGRect(x: 3000, y: 0, width: 2560, height: 1440)
        for side in IDisplayDisplaySide.allCases {
            let origin = IDisplayNativeDisplay.origin(for: side, main: main, own: own)
            let placed = CGRect(origin: origin, size: own.size)
            #expect(IDisplayNativeDisplay.side(own: placed, main: main) == side)
        }
        #expect(IDisplayNativeDisplay.origin(for: .right, main: main, own: own) == CGPoint(x: 1512, y: -229))
        #expect(IDisplayNativeDisplay.origin(for: .above, main: main, own: own) == CGPoint(x: -524, y: -1440))
        #expect(IDisplayNativeDisplay.side(own: own, main: main) == nil)
    }
}
