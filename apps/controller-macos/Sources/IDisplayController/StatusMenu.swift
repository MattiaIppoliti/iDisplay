import AppKit
import CoreAudio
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
            let icon = Bundle.main.url(forResource: "iDisplay-menu", withExtension: "png")
                .flatMap { NSImage(contentsOf: $0) }
                ?? NSImage(systemSymbolName: "display", accessibilityDescription: "iDisplay")
            icon?.size = NSSize(width: 18, height: 18)
            icon?.accessibilityDescription = "iDisplay"
            button.image = icon
            button.image?.isTemplate = true
        }
        statusSubscription = model.$status.sink { [weak self] status in
            self?.refreshIcon(status)
        }
    }

    /// While this Mac is a display the receiver's own menu bar item stands
    /// in for this one.
    func setVisible(_ visible: Bool) {
        if !visible { panel.close() }
        statusItem.isVisible = visible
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
        switch model.phase {
        case .permissionNeeded:
            headline = "Screen Recording permission required"
        case .failed(let error):
            headline = error
        case .ready:
            headline = "Ready to connect"
        case .starting:
            headline = "Starting…"
        case .searching(let live), .connecting(let live), .waiting(let live),
             .stopped(let live), .streaming(let live):
            headline = live.message
        }
        menu.addItem(disabledItem(headline))
        if let detail = status?.detailLine, status?.state == .streaming {
            menu.addItem(disabledItem(detail))
        }
        menu.addItem(.separator())

        if let update = model.updater.update {
            let item = actionItem("Install iDisplay \(update.version)…", #selector(installUpdate))
            item.isEnabled = !model.updater.isBusy
            menu.addItem(item)
            menu.addItem(.separator())
        }

        menu.addItem(actionItem("Open iDisplay…", #selector(openMainWindow)))
        menu.addItem(actionItem(
            model.streamingActionTitle,
            #selector(performStreamingAction)
        ))
        menu.addItem(.separator())

        if let display = model.display {
            menu.addItem(checkItem("Mirror Displays", on: display.mirrored, #selector(toggleMirror)))
            let position = NSMenuItem(title: "Position", action: nil, keyEquivalent: "")
            let sides = NSMenu()
            sides.autoenablesItems = false
            for side in IDisplayDisplaySide.allCases {
                let item = checkItem(sideTitle(side), on: display.side == side, #selector(chooseSide(_:)))
                item.representedObject = side.rawValue
                sides.addItem(item)
            }
            sides.addItem(.separator())
            sides.addItem(actionItem("Arrange in Displays Settings…", #selector(openDisplaySettings)))
            position.submenu = sides
            position.isEnabled = !display.mirrored
            menu.addItem(position)
        }

        menu.addItem(submenuItem("Video Codec (Mac Receivers)", choices: [
            ("Automatic", IDisplayCodecPreference.automatic),
            ("HEVC", .hevc),
            ("H.264", .h264),
        ], selected: settings.codec, action: #selector(chooseCodec(_:))))

        menu.addItem(audioItem("Sound Output", model.audio.outputs, model.audio.output, #selector(chooseOutput(_:))))
        menu.addItem(audioItem("Sound Input", model.audio.inputs, model.audio.input, #selector(chooseInput(_:))))
        menu.addItem(checkItem(
            "Use External Keyboard",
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
        if model.connectionRequested {
            menu.addItem(actionItem("Repair Connection", #selector(repairConnection)))
        }
        menu.addItem(actionItem("Export Diagnostics…", #selector(exportDiagnostics)))
        menu.addItem(actionItem("Open Logs Folder", #selector(openLogs)))
        if model.updater.installedVersion != nil {
            menu.addItem(checkItem(
                "Check for Updates Automatically",
                on: model.updater.checksAutomatically,
                #selector(toggleAutomaticUpdateChecks)
            ))
        }
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit iDisplay", #selector(quit)))
    }

    // MARK: Actions

    @objc private func openMainWindow() {
        openWindow()
    }

    @objc private func installUpdate() {
        model.updater.install()
    }

    @objc private func toggleAutomaticUpdateChecks() {
        model.updater.checksAutomatically.toggle()
    }

    @objc private func performStreamingAction() {
        model.performStreamingAction()
    }

    @objc private func toggleMirror() {
        model.setMirrored(!(model.display?.mirrored ?? false))
    }

    @objc private func chooseSide(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let side = IDisplayDisplaySide(rawValue: raw) else { return }
        model.place(side)
    }

    @objc private func openDisplaySettings() {
        model.openDisplaySettings()
    }

    @objc private func chooseOutput(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? AudioObjectID else { return }
        model.setDefaultAudio(id, .output)
    }

    @objc private func chooseInput(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? AudioObjectID else { return }
        model.setDefaultAudio(id, .input)
    }

    @objc private func chooseCodec(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let codec = IDisplayCodecPreference(rawValue: raw) else { return }
        model.update { $0.codec = codec }
    }

    @objc private func toggleWiFi() {
        model.update { $0.allowWiFi.toggle() }
    }

    @objc private func toggleMacReceiverKeyboard() {
        model.setKeyboardEnabled(!model.settings.macReceiverKeyboardEnabled)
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

    private func sideTitle(_ side: IDisplayDisplaySide) -> String {
        switch side {
        case .left: return "Left of Main Display"
        case .right: return "Right of Main Display"
        case .above: return "Above Main Display"
        case .below: return "Below Main Display"
        }
    }

    /// The same choices as the Sound settings menus.
    private func audioItem(
        _ title: String,
        _ devices: [IDisplayAudioDevice],
        _ selected: AudioObjectID?,
        _ action: Selector
    ) -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for device in devices {
            let item = checkItem(device.name, on: device.id == selected, action)
            item.representedObject = device.id
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = submenu
        return parent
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
