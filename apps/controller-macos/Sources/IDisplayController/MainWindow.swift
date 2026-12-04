import AppKit
import SwiftUI

/// Owns the main iDisplay window. iDisplay is a menu bar app, so it becomes a
/// regular app (Dock icon, app menu) only while this window is open.
///
/// The round action button sits in a separate borderless child panel that
/// straddles the window's bottom edge, so it can stick out of the window
/// while the window keeps its system frame, traffic lights and resizing.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private let model: ControllerModel
    private let state = MainWindowState()
    private let pointer = PointerState()
    private var window: NSWindow?
    private var orbPanel: NSPanel?

    init(model: ControllerModel) {
        self.model = model
        super.init()
    }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        model.refresh()
        NSApp.setActivationPolicy(.regular)
        installMainMenu()
        window.makeKeyAndOrderFront(nil)
        attachOrbPanel(to: window)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        detachOrbPanel()
        pointer.offset = .zero
        NSApp.setActivationPolicy(.accessory)
    }

    func windowDidResize(_ notification: Notification) {
        positionOrbPanel()
    }

    func windowDidMove(_ notification: Notification) {
        positionOrbPanel()
    }

    func windowWillMiniaturize(_ notification: Notification) {
        detachOrbPanel()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if let window {
            attachOrbPanel(to: window)
        }
    }

    // MARK: Orb panel

    private func attachOrbPanel(to window: NSWindow) {
        let panel = orbPanel ?? makeOrbPanel()
        orbPanel = panel
        if panel.parent == nil {
            window.addChildWindow(panel, ordered: .above)
        }
        positionOrbPanel()
    }

    private func detachOrbPanel() {
        guard let panel = orbPanel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Centers the orb under the content area, MainView.orbLift points above
    /// the window's bottom edge.
    private func positionOrbPanel() {
        guard let window, let panel = orbPanel else { return }
        let frame = window.frame
        let contentWidth = frame.width - MainView.sidebarWidth - 1
        let centerX = frame.minX + MainView.sidebarWidth + 1 + contentWidth / 2
        let centerY = frame.minY + MainView.orbLift
        let side = OrbDock.size
        panel.setFrame(
            NSRect(x: centerX - side / 2, y: centerY - side / 2, width: side, height: side),
            display: false
        )
    }

    private func makeOrbPanel() -> NSPanel {
        let side = OrbDock.size
        let panel = OrbPanel(
            contentRect: NSRect(x: 0, y: 0, width: side, height: side),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = FirstMouseHostingView(rootView: OrbDock(model: model, state: state))
        return panel
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "iDisplay"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.appearance = NSAppearance(named: .darkAqua)
        // The section gradient in MainView is partly see-through; the
        // blurred desktop shows under it.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.contentMinSize = NSSize(width: 900, height: 680)
        // Full screen would push the hanging orb off the screen; the green
        // button zooms instead.
        window.collectionBehavior.insert(.fullScreenNone)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let backdrop = NSVisualEffectView()
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        let hosting = NSHostingView(
            rootView: MainView(model: model, state: state, pointer: pointer)
        )
        // contentMinSize owns the window's size; the hosting view only fills it.
        hosting.sizingOptions = []
        hosting.frame = backdrop.bounds
        hosting.autoresizingMask = [.width, .height]
        backdrop.addSubview(hosting)
        window.contentView = backdrop
        if !window.setFrameUsingName("iDisplayMainWindow") {
            window.center()
        }
        window.setFrameAutosaveName("iDisplayMainWindow")
        return window
    }

    /// Shows the result where the update row lives.
    @objc private func checkForUpdates() {
        state.section = .diagnostics
        model.updater.checkNow()
    }

    /// A menu bar app has no main menu; give the window Quit, Close and
    /// Minimize shortcuts while it is a regular app.
    private func installMainMenu() {
        guard NSApp.mainMenu?.items.isEmpty ?? true else { return }

        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About iDisplay",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        if model.updater.installedVersion != nil {
            let check = appMenu.addItem(
                withTitle: "Check for Updates…",
                action: #selector(checkForUpdates),
                keyEquivalent: ""
            )
            check.target = self
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide iDisplay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit iDisplay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }
}

/// Never takes key or main, so clicking the orb leaves the main window focused.
private final class OrbPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The orb panel is never key; without first-mouse the first click on the
/// orb would only be swallowed.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
