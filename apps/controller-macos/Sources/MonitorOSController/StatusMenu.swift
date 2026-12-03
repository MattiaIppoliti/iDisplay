import AppKit
import CoreGraphics
import Foundation
import MonitorOSShared

/// The monitorOS menu bar item. It edits settings.json, which the helper
/// reads, and shows the status.json the helper writes about once a second.
final class ControllerStatusMenu: NSObject, NSMenuDelegate {
    private let store: MonitorOSSharedStore
    private let logDirectory: URL
    private let helperRunning: () -> Bool
    private let restartHelper: () -> Void
    private let log: (String) -> Void
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var refreshTimer: Timer?

    init(
        store: MonitorOSSharedStore,
        logDirectory: URL,
        helperRunning: @escaping () -> Bool,
        restartHelper: @escaping () -> Void,
        log: @escaping (String) -> Void
    ) {
        self.store = store
        self.logDirectory = logDirectory
        self.helperRunning = helperRunning
        self.restartHelper = restartHelper
        self.log = log
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "display",
                accessibilityDescription: "monitorOS"
            )
            button.image?.isTemplate = true
        }
        refreshIcon()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshIcon()
        }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    // MARK: Status

    private func currentStatus() -> MonitorOSSessionStatus? {
        guard helperRunning(), let status = store.loadStatus() else {
            return nil
        }
        // A streaming status that stopped updating means the helper is
        // stuck or gone; do not show its last numbers as live.
        if status.state == .streaming, Date().timeIntervalSince(status.updatedAt) > 5 {
            return nil
        }
        return status
    }

    private func refreshIcon() {
        let status = currentStatus()
        statusItem.button?.appearsDisabled = status?.state != .streaming
        statusItem.button?.toolTip = status.map { "monitorOS: \($0.message)" } ?? "monitorOS"
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = store.loadSettings()
        let status = currentStatus()

        let headline: String
        if !helperRunning() {
            headline = "monitorOS helper is not running"
        } else if let status {
            headline = status.message
        } else {
            headline = "Starting…"
        }
        menu.addItem(disabledItem(headline))
        if let detail = status?.detailLine, status?.state == .streaming {
            menu.addItem(disabledItem(detail))
        }
        menu.addItem(.separator())

        menu.addItem(actionItem(
            settings.streamingEnabled ? "Stop Streaming" : "Start Streaming",
            #selector(toggleStreaming)
        ))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Mode", choices: [
            ("Extended Display", MonitorOSDisplayMode.extended),
            ("Mirror Main Display", MonitorOSDisplayMode.mirror),
        ], selected: settings.displayMode, action: #selector(chooseMode(_:))))

        let position = submenuItem("Position", choices: [
            ("As Arranged in System Settings", MonitorOSDisplayPosition.system),
            ("Right of Main Display", .right),
            ("Left of Main Display", .left),
            ("Above Main Display", .above),
            ("Below Main Display", .below),
        ], selected: settings.position, action: #selector(choosePosition(_:)))
        position.isEnabled = settings.displayMode == .extended
        menu.addItem(position)

        menu.addItem(submenuItem("Video Codec (Mac Receivers)", choices: [
            ("Automatic", MonitorOSCodecPreference.automatic),
            ("HEVC", .hevc),
            ("H.264", .h264),
        ], selected: settings.codec, action: #selector(chooseCodec(_:))))

        menu.addItem(checkItem(
            "Allow Wi-Fi Connections",
            on: settings.allowWiFi,
            #selector(toggleWiFi)
        ))
        menu.addItem(checkItem(
            "Keep Mac Awake While Streaming",
            on: settings.keepAwake,
            #selector(toggleKeepAwake)
        ))
        menu.addItem(.separator())

        if MonitorOSDisplayIdentity.matches(CGMainDisplayID()) {
            menu.addItem(actionItem("Use This Mac's Screen as Main", #selector(useMacScreenAsMain)))
        }
        menu.addItem(actionItem("Repair Connection", #selector(repairConnection)))
        menu.addItem(actionItem("Export Diagnostics…", #selector(exportDiagnostics)))
        menu.addItem(actionItem("Open Logs Folder", #selector(openLogs)))
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit monitorOS", #selector(quit)))
    }

    // MARK: Actions

    @objc private func toggleStreaming() {
        update { $0.streamingEnabled.toggle() }
    }

    @objc private func chooseMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = MonitorOSDisplayMode(rawValue: raw) else { return }
        update { $0.displayMode = mode }
    }

    @objc private func choosePosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let position = MonitorOSDisplayPosition(rawValue: raw) else { return }
        update { $0.position = position }
    }

    @objc private func chooseCodec(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let codec = MonitorOSCodecPreference(rawValue: raw) else { return }
        update { $0.codec = codec }
    }

    @objc private func toggleWiFi() {
        update { $0.allowWiFi.toggle() }
    }

    @objc private func toggleKeepAwake() {
        update { $0.keepAwake.toggle() }
    }

    /// Restarts the helper: it ends the session (the receiver is told why),
    /// drops the virtual display and rediscovers every receiver from scratch.
    @objc private func repairConnection() {
        log("repair connection requested from the menu bar")
        restartHelper()
    }

    /// Moves the menu bar back to a real display when macOS made the monitorOS
    /// display the main one. The main display is the one at origin (0, 0), so
    /// every online display shifts by the chosen display's current origin.
    @objc private func useMacScreenAsMain() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else {
            return
        }
        let online = Array(ids.prefix(Int(count)))
        let main = CGMainDisplayID()
        let candidates = online.filter {
            let mirrored = CGDisplayMirrorsDisplay($0)
            return !MonitorOSDisplayIdentity.matches($0) && (mirrored == kCGNullDirectDisplay || mirrored == main)
        }
        guard let target = candidates.first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? candidates.first else {
            log("no physical display to make main")
            return
        }
        let shift = CGDisplayBounds(target).origin
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return
        }
        let unmirroring = CGDisplayMirrorsDisplay(target) == main
        if unmirroring,
           CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay) != .success {
            CGCancelDisplayConfiguration(config)
            return
        }
        let active = online.filter { $0 != target && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
        let rightEdge = online.filter { !MonitorOSDisplayIdentity.matches($0) }
            .map { CGDisplayBounds($0).maxX }.max() ?? CGDisplayBounds(target).maxX
        for id in active + [target] {
            var origin = CGDisplayBounds(id).origin
            if unmirroring, id == main { origin.x = rightEdge }
            guard CGConfigureDisplayOrigin(config, id, Int32(origin.x - shift.x), Int32(origin.y - shift.y)) == .success else {
                CGCancelDisplayConfiguration(config)
                return
            }
        }
        let result = CGCompleteDisplayConfiguration(config, .permanently)
        guard result == .success, CGMainDisplayID() == target else {
            log("could not make display \(target) main (\(result.rawValue))")
            return
        }
        if unmirroring { update { $0.displayMode = .extended } }
        log("made display \(target) main")
    }

    @objc private func openLogs() {
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(logDirectory)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// Zips the logs, settings, live status and a short system summary to
    /// the Desktop so a user can attach one file to a bug report.
    @objc private func exportDiagnostics() {
        let fm = FileManager.default
        let stamp = ISO8601DateFormatter.string(
            from: Date(),
            timeZone: .current,
            formatOptions: [.withFullDate, .withTime]
        )
        let name = "monitorOS-diagnostics-\(stamp)"
        let staging = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let destination = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(name + ".zip")

        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }

            if fm.fileExists(atPath: logDirectory.path) {
                try fm.copyItem(at: logDirectory, to: staging.appendingPathComponent("Logs"))
            }
            for url in [store.settingsURL, store.statusURL] where fm.fileExists(atPath: url.path) {
                try fm.copyItem(at: url, to: staging.appendingPathComponent(url.lastPathComponent))
            }
            try systemSummary().write(
                to: staging.appendingPathComponent("system.txt"),
                atomically: true,
                encoding: .utf8
            )

            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", staging.path, destination.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                throw NSError(
                    domain: "monitorOS",
                    code: Int(ditto.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: "ditto exited with \(ditto.terminationStatus)"]
                )
            }
            log("diagnostics exported to \(destination.path)")
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            log("diagnostics export failed: \(error)")
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Could not export diagnostics"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    // MARK: Helpers

    private func update(_ change: (inout MonitorOSSettings) -> Void) {
        var settings = store.loadSettings()
        change(&settings)
        do {
            try store.saveSettings(settings)
            DistributedNotificationCenter.default().postNotificationName(
                MonitorOSSharedStore.settingsChangedNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        } catch {
            log("could not save settings: \(error)")
        }
    }

    private func systemSummary() -> String {
        var model = [CChar](repeating: 0, count: 256)
        var size = model.count
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let info = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return """
        monitorOS \(version ?? "development build")
        macOS \(info.operatingSystemVersionString)
        Model \(String(cString: model))
        Memory \(info.physicalMemory / 1_073_741_824) GB
        Helper running \(helperRunning())

        """
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func actionItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func checkItem(_ title: String, on: Bool, _ action: Selector) -> NSMenuItem {
        let item = actionItem(title, action)
        item.state = on ? .on : .off
        return item
    }

    private func submenuItem<Value: RawRepresentable & Equatable>(
        _ title: String,
        choices: [(String, Value)],
        selected: Value,
        action: Selector
    ) -> NSMenuItem where Value.RawValue == String {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for (label, value) in choices {
            let item = actionItem(label, action)
            item.representedObject = value.rawValue
            item.state = value == selected ? .on : .off
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return parent
    }
}
