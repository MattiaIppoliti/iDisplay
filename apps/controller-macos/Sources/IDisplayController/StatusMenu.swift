import AppKit
import Combine
import Foundation
import IDisplayShared

/// The iDisplay menu bar item. A click opens the glass panel; a right-click
/// or Control-click opens the classic menu. Settings and actions live in
/// ControllerModel, which the main window shares.
@MainActor
final class ControllerStatusMenu: NSObject, NSMenuDelegate {
    private let model: ControllerModel
    private let openWindow: () -> Void
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let panel: StatusPanelController
    private var statusSubscription: AnyCancellable?

    init(model: ControllerModel, openWindow: @escaping () -> Void) {
        self.model = model
        self.openWindow = openWindow
        panel = StatusPanelController(model: model, openWindow: openWindow)
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.image = NSImage(
                systemSymbolName: "display",
                accessibilityDescription: "iDisplay"
            )
            button.image?.isTemplate = true
        }
        statusSubscription = model.$status.sink { [weak self] status in
            self?.refreshIcon(status)
        }
    }

    private func refreshIcon(_ status: IDisplaySessionStatus?) {
        statusItem.button?.appearsDisabled = status?.state != .streaming
        statusItem.button?.toolTip = status.map { "iDisplay: \($0.message)" } ?? "iDisplay"
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        guard wantsMenu else {
            panel.toggle(relativeTo: sender)
            return
        }
        panel.close()
        // Attach the menu only for this click so a left click keeps opening
        // the panel.
        statusItem.menu = menu
        sender.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        model.refresh()
        menu.removeAllItems()
        let settings = model.settings
        let status = model.status

        let headline: String
        if !model.helperIsRunning {
            headline = "iDisplay helper is not running"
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

        menu.addItem(actionItem("Open iDisplay…", #selector(openMainWindow)))
        menu.addItem(actionItem(
            settings.streamingEnabled ? "Stop Streaming" : "Start Streaming",
            #selector(toggleStreaming)
        ))
        menu.addItem(.separator())

        menu.addItem(submenuItem("Mode", choices: [
            ("Extended Display", IDisplayDisplayMode.extended),
            ("Mirror Main Display", IDisplayDisplayMode.mirror),
        ], selected: settings.displayMode, action: #selector(chooseMode(_:))))

        let position = submenuItem("Position", choices: [
            ("As Arranged in System Settings", IDisplayDisplayPosition.system),
            ("Right of Main Display", .right),
            ("Left of Main Display", .left),
            ("Above Main Display", .above),
            ("Below Main Display", .below),
        ], selected: settings.position, action: #selector(choosePosition(_:)))
        position.isEnabled = settings.displayMode == .extended
        menu.addItem(position)

        menu.addItem(submenuItem("Video Codec (Mac Receivers)", choices: [
            ("Automatic", IDisplayCodecPreference.automatic),
            ("HEVC", .hevc),
            ("H.264", .h264),
        ], selected: settings.codec, action: #selector(chooseCodec(_:))))

        menu.addItem(checkItem(
            "Send Audio to Mac Receiver",
            on: settings.macReceiverSpeakerAudioEnabled,
            #selector(toggleMacReceiverSpeakerAudio)
        ))
        menu.addItem(checkItem(
            "Use iMac Keyboard over Thunderbolt",
            on: settings.macReceiverKeyboardEnabled,
            #selector(toggleMacReceiverKeyboard)
        ))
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

        if model.iDisplayIsMain {
            menu.addItem(actionItem("Use This Mac's Screen as Main", #selector(useMacScreenAsMain)))
        }
        menu.addItem(actionItem("Repair Connection", #selector(repairConnection)))
        menu.addItem(actionItem("Export Diagnostics…", #selector(exportDiagnostics)))
        menu.addItem(actionItem("Open Logs Folder", #selector(openLogs)))
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit iDisplay", #selector(quit)))
    }

    // MARK: Actions

    @objc private func openMainWindow() {
        openWindow()
    }

    @objc private func toggleStreaming() {
        model.toggleStreaming()
    }

    @objc private func chooseMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = IDisplayDisplayMode(rawValue: raw) else { return }
        model.update { $0.displayMode = mode }
    }

    @objc private func choosePosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let position = IDisplayDisplayPosition(rawValue: raw) else { return }
        model.update { $0.position = position }
    }

    @objc private func chooseCodec(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let codec = IDisplayCodecPreference(rawValue: raw) else { return }
        model.update { $0.codec = codec }
    }

    @objc private func toggleWiFi() {
        model.update { $0.allowWiFi.toggle() }
    }

    @objc private func toggleMacReceiverSpeakerAudio() {
        model.update { $0.macReceiverSpeakerAudioEnabled.toggle() }
    }

    @objc private func toggleMacReceiverKeyboard() {
        model.update { $0.macReceiverKeyboardEnabled.toggle() }
        if model.settings.macReceiverKeyboardEnabled && !CGPreflightPostEventAccess() {
            CGRequestPostEventAccess()
        }
    }

    @objc private func toggleKeepAwake() {
        model.update { $0.keepAwake.toggle() }
    }

    @objc private func repairConnection() {
        model.repairConnection()
    }

    @objc private func useMacScreenAsMain() {
        model.useMacScreenAsMain()
    }

    @objc private func openLogs() {
        model.openLogs()
    }

    @objc private func exportDiagnostics() {
        model.exportDiagnostics()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Helpers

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
