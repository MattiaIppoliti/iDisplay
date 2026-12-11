import AppKit
import IDisplayShared
import SwiftUI

/// The glass panel that drops from the menu bar icon. It shows the live
/// session on "Now" and the streaming options on "Settings".
@MainActor
final class StatusPanelController: NSObject, NSWindowDelegate {
    private static let width: CGFloat = 360
    private static let cornerRadius: CGFloat = 26
    private static let gap: CGFloat = 6

    private let panel: StatusPanel
    private var hosting: NSHostingView<StatusPanelView>!
    private var anchor: NSRect = .zero
    private var monitors: [Any] = []
    private var closedAt = Date.distantPast

    init(model: ControllerModel, openWindow: @escaping () -> Void) {
        panel = StatusPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 400),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.delegate = self

        hosting = NSHostingView(rootView: StatusPanelView(
            model: model,
            width: Self.width,
            openWindow: { [weak self] in
                self?.close()
                openWindow()
            },
            onHeightChange: { [weak self] height in
                // SwiftUI reports the height from inside the hosting view's
                // layout pass. Resizing the window there makes AppKit apply
                // the height change to the hosting view a second time, so
                // the content drifts out of the panel; wait for the pass to end.
                DispatchQueue.main.async { self?.resize(toHeight: height) }
            }
        ))
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = roundedContainer(makeBackground(containing: hosting))
    }

    var isVisible: Bool { panel.isVisible }

    func toggle(relativeTo button: NSStatusBarButton) {
        if panel.isVisible {
            close()
        } else if Date().timeIntervalSince(closedAt) > 0.25 {
            // A click on the icon first takes key from the panel, which
            // closes it; do not reopen it on the same click.
            show(relativeTo: button)
        }
    }

    func show(relativeTo button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        place(height: hosting.fittingSize.height, screen: buttonWindow.screen)
        panel.makeKeyAndOrderFront(nil)
        panel.invalidateShadow()
        installMonitors()
    }

    func close() {
        guard panel.isVisible else { return }
        panel.orderOut(nil)
        closedAt = Date()
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }

    // MARK: Layout

    private func resize(toHeight height: CGFloat) {
        guard panel.isVisible, abs(panel.frame.height - height) > 0.5 else { return }
        place(height: height, screen: panel.screen)
        panel.invalidateShadow()
    }

    /// Centers the panel under the menu bar icon and keeps it on screen.
    private func place(height: CGFloat, screen: NSScreen?) {
        let width = Self.width
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? anchor
        var x = anchor.midX - width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - width - 8)
        let y = anchor.minY - Self.gap - height
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }

    private func makeBackground(containing content: NSView) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = Self.cornerRadius
            glass.style = .regular
            glass.contentView = content
            return glass
        }

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = roundedMask(radius: Self.cornerRadius)
        content.frame = effect.bounds
        effect.addSubview(content)
        return effect
    }

    /// Clips the window's whole content to the rounded shape. Whatever the
    /// glass or the hosting view leaves outside it would otherwise stay in
    /// the window's rectangle, and the window server draws the panel's
    /// shadow and edge around that rectangle: square corners around the
    /// round panel.
    private func roundedContainer(_ background: NSView) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = Self.cornerRadius
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        background.frame = container.bounds
        background.autoresizingMask = [.width, .height]
        container.addSubview(background)
        return container
    }

    private func roundedMask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }

    // MARK: Dismissal

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        if let outside = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown],
            handler: { [weak self] _ in
                Task { @MainActor in self?.close() }
            }
        ) {
            monitors.append(outside)
        }
        if let escape = NSEvent.addLocalMonitorForEvents(
            matching: .keyDown,
            handler: { [weak self] event in
                guard event.keyCode == 53 else { return event }
                Task { @MainActor in self?.close() }
                return nil
            }
        ) {
            monitors.append(escape)
        }
    }
}

/// Takes key so Escape and the pickers work, without activating the app.
private final class StatusPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: Content

private enum StatusTab: String, CaseIterable {
    case now = "Now"
    case settings = "Settings"
}

private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct StatusPanelView: View {
    @ObservedObject var model: ControllerModel
    let width: CGFloat
    let openWindow: () -> Void
    let onHeightChange: (CGFloat) -> Void
    @StateObject private var tab = ViewValue(StatusTab.now)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                TabSwitch(selection: $tab.value)
                HStack {
                    Spacer()
                    Button(action: openWindow) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressStyle())
                    .help("Open iDisplay")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            UpdateBanner(updater: model.updater)

            switch tab.value {
            case .now: NowTab(model: model)
            case .settings: SettingsTab(model: model)
            }
        }
        .padding(.bottom, 14)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geometry in
                Color.clear.preference(key: PanelHeightKey.self, value: geometry.size.height)
            }
        )
        .onPreferenceChange(PanelHeightKey.self, perform: onHeightChange)
        // minHeight 0 keeps the content pinned to the top while it is taller
        // than the panel, until the panel catches up. Without it SwiftUI
        // centers the overflow and the tab switch slides down and back.
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }
}

private struct TabSwitch: View {
    @Binding var selection: StatusTab

    var body: some View {
        HStack(spacing: 2) {
            ForEach(StatusTab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(.white.opacity(selection == tab ? 1 : 0.75))
                        .padding(.horizontal, 16)
                        .frame(height: 30)
                        .background(
                            Capsule().fill(.white.opacity(selection == tab ? 0.2 : 0))
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(Capsule().fill(.white.opacity(0.06)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .animation(.easeOut(duration: 0.18), value: selection)
    }
}

// MARK: Now

private struct NowTab: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let summary = self.summary
        let status = model.isStreaming ? model.status : nil

        VStack(spacing: 0) {
            Image(systemName: summary.symbol)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.top, 22)
            Text(summary.kicker)
                .font(.system(size: 14.5))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.top, 10)
            Text(summary.title)
                .font(.system(size: 30, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 20)
                .padding(.top, 2)
            if let detail = summary.detail {
                Text(detail)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 28)
                    .padding(.top, 6)
            }

            HStack(spacing: 10) {
                CapsuleButton(title: summary.primary.title, prominent: true, action: summary.primary.perform)
                if model.connectionRequested {
                    CapsuleButton(title: "Repair") { model.repairConnection() }
                }
            }
            .padding(.top, 18)

            if let status {
                VStack(spacing: 8) {
                    PanelRow(symbol: "bolt.fill", tint: Color(hex: 0xC9A227), title: "Link") {
                        RowValue(text: status.link?.displayName ?? "—")
                    }
                    PanelRow(symbol: "display", tint: Color(hex: 0xC455D6), title: "Picture") {
                        RowValue(text: picture(status))
                    }
                    PanelRow(symbol: "speedometer", tint: Color(hex: 0x8E8E93), title: "Bitrate") {
                        RowValue(text: bitrate(status))
                    }
                    if let latency = status.displayLatencyMilliseconds {
                        PanelRow(symbol: "timer", tint: Color(hex: 0x34A6F2), title: "Latency") {
                            RowValue(text: "\(IDisplaySessionStatus.wholeNumberText(latency)) ms")
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 20)
            }

            PanelControls(model: model)
                .padding(.horizontal, 14)
                .padding(.top, 8)
        }
    }

    private struct Summary {
        let symbol: String
        let kicker: String
        let title: String
        var detail: String?
        let primary: OrbAction
    }

    private var summary: Summary {
        let action = OrbAction(title: model.streamingActionTitle) { model.performStreamingAction() }

        switch model.phase {
        case .permissionNeeded:
            return Summary(
                symbol: "rectangle.dashed.badge.record",
                kicker: "iDisplay is paused",
                title: "Screen Recording",
                detail: "Allow Screen Recording to stream this Mac's display.",
                primary: action
            )
        case .failed(let error):
            return Summary(symbol: "exclamationmark.triangle", kicker: "iDisplay", title: "Connection error", detail: error, primary: action)
        case .ready:
            return Summary(symbol: "pause.circle", kicker: "iDisplay", title: "Ready to connect", primary: action)
        case .starting:
            return Summary(symbol: "hourglass", kicker: "iDisplay", title: "Starting…", primary: action)
        case .streaming(let status):
            return Summary(
                symbol: "display",
                kicker: "Streaming to",
                title: status.receiverName ?? (status.receiverKind == .macReceiver ? "Mac" : "iMac"),
                primary: action
            )
        case .searching(let status):
            return Summary(symbol: "dot.radiowaves.left.and.right", kicker: "iDisplay is on", title: "Searching", detail: status.message, primary: action)
        case .connecting(let status):
            return Summary(symbol: "cable.connector", kicker: "iDisplay is on", title: "Connecting", detail: status.message, primary: action)
        case .waiting(let status):
            return Summary(symbol: "hourglass", kicker: "iDisplay is on", title: "Waiting", detail: status.message, primary: action)
        case .stopped:
            return Summary(symbol: "hourglass", kicker: "iDisplay", title: "Connecting", primary: action)
        }
    }

    private func picture(_ status: IDisplaySessionStatus) -> String {
        let parts = [status.resolutionText, status.framesPerSecondText, status.colourDepthText].compactMap { $0 }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func bitrate(_ status: IDisplaySessionStatus) -> String {
        let parts = [status.megabitsPerSecondText, status.roundTripText].compactMap { $0 }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

// MARK: Settings

private struct SettingsTab: View {
    @ObservedObject var model: ControllerModel

    var body: some View {

        VStack(spacing: 8) {
            if let display = model.display {
                PanelRow(symbol: "rectangle.on.rectangle", tint: Color(hex: 0x3E8BFF), title: "Mode") {
                    Picker("", selection: Binding(
                        get: { display.mirrored },
                        set: { model.setMirrored($0) }
                    )) {
                        Text("Extended").tag(false)
                        Text("Mirror").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 150)
                }
                PanelRow(symbol: "arrow.left.and.right", tint: Color(hex: 0x1FB89A), title: "Position") {
                    Menu(display.side.map { $0.rawValue.capitalized } ?? "Custom") {
                        ForEach(IDisplayDisplaySide.allCases, id: \.self) { side in
                            Button(side.rawValue.capitalized) { model.place(side) }
                        }
                        Divider()
                        Button("Arrange in Displays…") { model.openDisplaySettings() }
                    }
                    .fixedSize()
                }
                .disabled(display.mirrored)
                .opacity(display.mirrored ? 0.45 : 1)
            }
            PanelRow(symbol: "film", tint: Color(hex: 0xF0782A), title: "Codec") {
                Picker("", selection: binding(\.codec)) {
                    Text("Auto").tag(IDisplayCodecPreference.automatic)
                    Text("HEVC").tag(IDisplayCodecPreference.hevc)
                    Text("H.264").tag(IDisplayCodecPreference.h264)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            PanelRow(symbol: "paintpalette.fill", tint: Color(hex: 0xB548C6), title: "iMac colour") {
                Picker("", selection: binding(\.applianceColour)) {
                    Text("8 bit").tag(IDisplayApplianceColour.eightBit)
                    Text("10 bit (30 fps)").tag(IDisplayApplianceColour.tenBit)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            PanelRow(symbol: "keyboard", tint: Color(hex: 0x6E7A8A), title: "External keyboard") {
                Toggle("", isOn: Binding(
                    get: { model.settings.macReceiverKeyboardEnabled },
                    set: { value in model.setKeyboardEnabled(value) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
            if model.keyboardNeedsAccess {
                CapsuleButton(title: "Allow Keyboard in Accessibility") { model.openAccessibilitySettings() }
            }
            PanelRow(symbol: "wifi", tint: Color(hex: 0x34C759), title: "Wi-Fi connections") {
                Toggle("", isOn: binding(\.allowWiFi))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            PanelRow(symbol: "cup.and.saucer.fill", tint: Color(hex: 0xD6559B), title: "Keep Mac awake") {
                Toggle("", isOn: binding(\.keepAwake))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }

            if model.iDisplayIsMain {
                CapsuleButton(title: "Use This Mac's Screen as Main") { model.useMacScreenAsMain() }
                    .padding(.top, 6)
            }

            HStack(spacing: 8) {
                CapsuleButton(title: "Export Diagnostics") { model.exportDiagnostics() }
                CapsuleButton(title: "Logs") { model.openLogs() }
                CapsuleButton(title: "Quit") { NSApp.terminate(nil) }
            }
            .padding(.top, 8)
        }
        .padding(.horizontal, 14)
        .padding(.top, 18)
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<IDisplaySettings, Value>) -> Binding<Value> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { value in model.update { $0[keyPath: keyPath] = value } }
        )
    }
}

// MARK: Controls

/// The receiver panel's brightness and Night Shift, then the Mac's volume and
/// sound devices. The panel rows appear only while a receiver that reports
/// them is streaming.
private struct PanelControls: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        VStack(spacing: 8) {
            if let brightness = model.receiverBrightness {
                PanelRow(symbol: "sun.max.fill", tint: Color(hex: 0xF2A93B), title: "Brightness") {
                    Slider(value: Binding(get: { brightness }, set: { model.setReceiverBrightness($0) }), in: 0...1)
                        .controlSize(.small)
                        .frame(width: 150)
                }
            }
            if let night = model.receiverNightShift {
                PanelRow(symbol: "moon.fill", tint: Color(hex: 0xE07A2E), title: "Night Shift") {
                    Toggle("", isOn: Binding(get: { night }, set: { model.setReceiverNightShift($0) }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
            if let volume = model.audio.volume {
                PanelRow(symbol: "speaker.wave.2.fill", tint: Color(hex: 0x7C5CFF), title: "Volume") {
                    HStack(spacing: 8) {
                        if let muted = model.audio.muted {
                            Button {
                                model.setMuted(!muted)
                            } label: {
                                Image(systemName: muted ? "speaker.slash.fill" : "speaker.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white.opacity(muted ? 0.55 : 0.9))
                                    .frame(width: 22, height: 22)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PressStyle())
                            .help(muted ? "Unmute" : "Mute")
                        }
                        Slider(value: Binding(get: { Double(volume) }, set: { model.setVolume(Float($0)) }), in: 0...1)
                            .controlSize(.small)
                            .frame(width: 128)
                            .opacity(model.audio.muted == true ? 0.5 : 1)
                    }
                }
            }
            PanelRow(symbol: "hifispeaker.fill", tint: Color(hex: 0x5B6BFF), title: "Output") {
                AudioPicker(devices: model.audio.outputs, selected: model.audio.output) {
                    model.setDefaultAudio($0, .output)
                }
            }
            PanelRow(symbol: "mic.fill", tint: Color(hex: 0xE0457B), title: "Input") {
                AudioPicker(devices: model.audio.inputs, selected: model.audio.input) {
                    model.setDefaultAudio($0, .input)
                }
            }
        }
    }
}

// MARK: Update

/// A row above both tabs while a newer iDisplay is waiting to be installed.
private struct UpdateBanner: View {
    @ObservedObject var updater: SoftwareUpdater

    var body: some View {
        if let update = updater.update {
            PanelRow(symbol: "arrow.down.circle.fill", tint: Color(hex: 0x2F7CF6), title: "iDisplay \(update.version)") {
                switch updater.state {
                case .downloading, .installing:
                    ProgressView()
                        .controlSize(.small)
                default:
                    Button("Install") { updater.install() }
                        .buttonStyle(PressStyle())
                        .font(.system(size: 14.5, weight: .semibold))
                        .help(failure ?? "Install iDisplay \(update.version); iDisplay quits and reopens")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
        }
    }

    private var failure: String? {
        if case .failed(let message, _) = updater.state { return message }
        return nil
    }
}

// MARK: Pieces

private struct PanelRow<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(LinearGradient(colors: [tint.opacity(0.95), tint.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                )
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.white.opacity(0.08))
        )
    }
}

private struct RowValue: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
    }
}

private struct CapsuleButton: View {
    let title: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(Capsule().fill(.white.opacity(prominent ? 0.2 : 0.06)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.28)))
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
    }
}

private struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.65 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
