import IDisplayShared
import CoreAudio
import SwiftUI

// MARK: Sections and themes

/// Each section paints the whole window in its own gradient, the way the
/// main window's sidebar modules each own a color.
struct SectionTheme {
    let top: Color
    let bottom: Color
    let glow: Color
    let heroLight: Color
    let heroDeep: Color
    let orbTop: Color
    let orbBottom: Color
    let icon: Color
}

enum MainSection: String, CaseIterable, Identifiable {
    case display
    case connection
    case arrangement
    case performance
    case audioKeyboard
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .display: return "iDisplay"
        case .connection: return "Connection"
        case .arrangement: return "Arrangement"
        case .performance: return "Performance"
        case .audioKeyboard: return "Audio & Input"
        case .diagnostics: return "Diagnostics"
        }
    }

    var symbol: String {
        switch self {
        case .display: return "display"
        case .connection: return "cable.connector"
        case .arrangement: return "display.2"
        case .performance: return "speedometer"
        case .audioKeyboard: return "keyboard"
        case .diagnostics: return "stethoscope"
        }
    }

    var theme: SectionTheme {
        switch self {
        case .display:
            return SectionTheme(
                top: Color(hex: 0x120848), bottom: Color(hex: 0x7A1DB4), glow: Color(hex: 0xD9179E),
                heroLight: Color(hex: 0xF7A8E4), heroDeep: Color(hex: 0xC2189F),
                orbTop: Color(hex: 0xD61BE6), orbBottom: Color(hex: 0x8E0CC4), icon: Color(hex: 0xF5B8EE)
            )
        case .connection:
            return SectionTheme(
                top: Color(hex: 0x06203F), bottom: Color(hex: 0x0E7C7A), glow: Color(hex: 0x1FD6A8),
                heroLight: Color(hex: 0x9AF5DC), heroDeep: Color(hex: 0x12A08A),
                orbTop: Color(hex: 0x2BD9B5), orbBottom: Color(hex: 0x0B8C8E), icon: Color(hex: 0xA8F3E0)
            )
        case .arrangement:
            return SectionTheme(
                top: Color(hex: 0x0A1450), bottom: Color(hex: 0x2259D0), glow: Color(hex: 0x3E9BFF),
                heroLight: Color(hex: 0xA9D2FF), heroDeep: Color(hex: 0x2A6FE0),
                orbTop: Color(hex: 0x4AA3FF), orbBottom: Color(hex: 0x1F4FD6), icon: Color(hex: 0xB8D8FF)
            )
        case .performance:
            return SectionTheme(
                top: Color(hex: 0x2E0A26), bottom: Color(hex: 0xC1521F), glow: Color(hex: 0xFF8A3D),
                heroLight: Color(hex: 0xFFD39A), heroDeep: Color(hex: 0xF0662A),
                orbTop: Color(hex: 0xFFA045), orbBottom: Color(hex: 0xE04A28), icon: Color(hex: 0xFFD0A0)
            )
        case .audioKeyboard:
            return SectionTheme(
                top: Color(hex: 0x0E0A3E), bottom: Color(hex: 0x4B2FD1), glow: Color(hex: 0x8A6BFF),
                heroLight: Color(hex: 0xCBBDFF), heroDeep: Color(hex: 0x6243E6),
                orbTop: Color(hex: 0x9B7DFF), orbBottom: Color(hex: 0x5233D6), icon: Color(hex: 0xD2C7FF)
            )
        case .diagnostics:
            return SectionTheme(
                top: Color(hex: 0x2A0723), bottom: Color(hex: 0xB21F52), glow: Color(hex: 0xFF4F86),
                heroLight: Color(hex: 0xFFB3C8), heroDeep: Color(hex: 0xE0306A),
                orbTop: Color(hex: 0xFF5A8C), orbBottom: Color(hex: 0xC01B56), icon: Color(hex: 0xFFC0D2)
            )
        }
    }
}

/// Local view state. The Command Line Tools SDK ships SwiftUI's @State as a
/// macro without its compiler plugin, so views keep state in a StateObject.
final class ViewValue<Value>: ObservableObject {
    @Published var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// The selected section, shared by the window content and the orb panel.
final class MainWindowState: ObservableObject {
    @Published var section: MainSection = .display
}

/// Where the mouse is relative to the content area's center, -1...1 on each
/// axis, zero when it leaves the window. Only the heroes observe it, so a
/// mouse move redraws them and nothing else.
final class PointerState: ObservableObject {
    @Published var offset: CGSize = .zero
}

/// The window's typefaces, bundled under Contents/Resources/Fonts and loaded
/// through ATSApplicationFontsPath. A controller run outside the app gets
/// the system font instead.
extension Font {
    /// Newsreader, a serif, for page titles.
    static func pageTitle(size: CGFloat) -> Font {
        .custom("Newsreader", size: size)
    }

    /// DM Sans for the lines that describe a page or a setting.
    static func pageText(size: CGFloat) -> Font {
        .custom("DM Sans", size: size)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

// MARK: Window content

struct MainView: View {
    @ObservedObject var model: ControllerModel
    @ObservedObject var state: MainWindowState
    let pointer: PointerState

    static let sidebarWidth: CGFloat = 240
    /// Height of the orb's center above the window's bottom edge. The orb
    /// panel hangs the rest of the button below the window.
    static let orbLift: CGFloat = 14
    /// How much of the section gradient covers the blurred desktop behind
    /// the window. Reduce Transparency paints it solid.
    static let backdropOpacity: Double = 0.65

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var section: MainSection { state.section }

    var body: some View {
        GeometryReader { geometry in
            content
                .contentShape(Rectangle())
                .onContinuousHover(coordinateSpace: .local) { phase in
                    track(phase, in: geometry.size)
                }
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.4), value: section)
        .environment(\.colorScheme, .dark)
        .environmentObject(pointer)
    }

    private var content: some View {
        ZStack {
            ForEach(MainSection.allCases) { candidate in
                LinearGradient(
                    colors: [candidate.theme.top, candidate.theme.bottom],
                    startPoint: .topTrailing,
                    endPoint: .bottomLeading
                )
                .opacity(candidate == section ? (reduceTransparency ? 1 : Self.backdropOpacity) : 0)
            }

            HStack(spacing: 0) {
                Sidebar(model: model, updater: model.updater, selection: $state.section)
                    .frame(width: Self.sidebarWidth)

                LinearGradient(
                    colors: [.white.opacity(0), .white.opacity(0.1), .white.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: 1)
                .padding(.vertical, 60)

                page
                    .id(section)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topTrailing) {
            UpdateButton(updater: model.updater)
                .padding(.top, 12)
                .padding(.trailing, 16)
        }
    }

    private func track(_ phase: HoverPhase, in size: CGSize) {
        switch phase {
        case .active(let location):
            let contentWidth = size.width - Self.sidebarWidth - 1
            let centerX = Self.sidebarWidth + 1 + contentWidth / 2
            let x = (location.x - centerX) / max(contentWidth / 2, 1)
            let y = (location.y - size.height * 0.4) / max(size.height / 2, 1)
            pointer.offset = CGSize(width: min(max(x, -1), 1), height: min(max(y, -1), 1))
        case .ended:
            pointer.offset = .zero
        }
    }

    @ViewBuilder
    private var page: some View {
        switch section {
        case .display: DisplayPage(model: model)
        case .connection: ConnectionPage(model: model)
        case .arrangement: ArrangementPage(model: model)
        case .performance: PerformancePage(model: model)
        case .audioKeyboard: AudioKeyboardPage(model: model)
        case .diagnostics: DiagnosticsPage(model: model)
        }
    }
}

// MARK: Update button

/// A round download button in the window's top right corner while a newer
/// iDisplay is waiting. A click installs it: macOS asks for an administrator
/// password, then iDisplay quits and reopens.
private struct UpdateButton: View {
    @ObservedObject var updater: SoftwareUpdater
    @StateObject private var hover = ViewValue(false)

    var body: some View {
        ZStack {
            if let update = updater.update {
                Button {
                    updater.install()
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [Color(hex: 0x4F95FF), Color(hex: 0x2464E0)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        Circle()
                            .strokeBorder(.white.opacity(hover.value ? 0.6 : 0.35), lineWidth: 1)
                        if updater.isBusy {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 34, height: 34)
                    .shadow(color: Color(hex: 0x2464E0).opacity(0.7), radius: hover.value ? 10 : 6, y: 3)
                    .scaleEffect(hover.value ? 1.06 : 1)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(updater.isBusy)
                .onHover { hover.value = $0 }
                .animation(.easeOut(duration: 0.15), value: hover.value)
                .help(help(update))
                .accessibilityLabel("Install iDisplay \(update.version.description)")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: updater.update)
    }

    private func help(_ update: AvailableUpdate) -> String {
        switch updater.state {
        case .downloading: return "Downloading iDisplay \(update.version)…"
        case .installing: return "Installing iDisplay \(update.version)…"
        case .failed(let message, _): return "\(message). Click to try again."
        default: return "iDisplay \(update.version) is available. Click to install; iDisplay quits and reopens."
        }
    }
}

// MARK: Sidebar

private struct Sidebar: View {
    @ObservedObject var model: ControllerModel
    @ObservedObject var updater: SoftwareUpdater
    @Binding var selection: MainSection

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Spacer().frame(height: 84)
            ForEach(MainSection.allCases) { section in
                SidebarRow(
                    section: section,
                    selected: selection == section,
                    attention: section == .diagnostics && needsAttention
                ) {
                    selection = section
                }
            }
            Spacer()
            StatusPill(model: model)
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 24)
    }

    /// A display shows another Mac's screen and records none of its own, so
    /// missing Screen Recording is nothing to fix there.
    private var needsAttention: Bool {
        (!model.canCaptureScreen && !model.actsAsDisplay) || model.keyboardNeedsAccess ||
            (model.connectionRequested && !model.helperIsRunning) ||
            updater.update != nil
    }
}

private struct SidebarRow: View {
    let section: MainSection
    let selected: Bool
    let attention: Bool
    let action: () -> Void
    @StateObject private var hover = ViewValue(false)
    private var hovering: Bool { hover.value }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: section.symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, section.theme.icon],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .shadow(color: section.theme.glow.opacity(0.6), radius: 4, y: 2)
                    .frame(width: 28, height: 28)
                Text(section.title)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(selected ? 1 : 0.88))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(selected ? 0.12 : (hovering ? 0.05 : 0)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.white.opacity(selected ? 0.14 : 0), lineWidth: 1)
                    )
            }
        }
        .buttonStyle(.plain)
        .onHover { hover.value = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .overlay(alignment: .leading) {
            if attention {
                Circle()
                    .fill(Color(hex: 0xFF5FA8))
                    .frame(width: 6, height: 6)
                    .offset(x: -9)
            }
        }
    }
}

private struct StatusPill: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .shadow(color: color, radius: 4)
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.78))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(Capsule().fill(.white.opacity(0.07)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
    }

    private var label: String {
        if model.showsSenderPicture { return "Showing other Mac" }
        if model.actsAsDisplay { return "Display mode" }
        switch model.phase {
        case .permissionNeeded: return "Permission needed"
        case .failed: return "Connection error"
        case .ready: return "Ready"
        case .starting: return "Starting…"
        case .streaming(let status): return ["Streaming", status.link?.displayName].compactMap { $0 }.joined(separator: " · ")
        case .searching: return "Searching…"
        case .connecting: return "Connecting…"
        case .waiting: return "Waiting"
        case .stopped: return "Paused"
        }
    }

    // The dot does not go grey when Screen Recording is missing; see
    // phaseIgnoringPermission.
    private var color: Color {
        if model.showsSenderPicture { return Color(hex: 0x3FE0A0) }
        switch model.phaseIgnoringPermission {
        case .streaming: return Color(hex: 0x3FE0A0)
        case .failed, .searching, .connecting, .waiting: return Color(hex: 0xFFC24A)
        case .permissionNeeded, .ready, .starting, .stopped: return .white.opacity(0.4)
        }
    }
}

// MARK: Page scaffold

struct OrbAction {
    let title: String
    var enabled = true
    let perform: () -> Void
}

/// Hero, title, subtitle, optional details and the round action button at
/// the bottom. The hero hangs a fixed distance from the top, so every page's
/// icon sits at the same height however long its details are.
private struct SectionPage<Hero: View, Details: View>: View {
    let theme: SectionTheme
    let title: String
    var subtitle: String?
    var heroHeight: CGFloat = 160
    var titleSize: CGFloat = 36
    /// Leaves room for the orb panel and paints its glow inside the window.
    var showsOrb = false
    /// False keeps the orb's room but not its glow, for a page whose orb
    /// comes and goes: the content then stays where it is.
    var orbVisible = true
    /// Keeps two lines for the subtitle, so a shorter one moves nothing.
    var reservesSubtitleLines = false
    @ViewBuilder let hero: () -> Hero
    @ViewBuilder let details: () -> Details

    static var heroTop: CGFloat { 56 }

    var body: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: Self.heroTop)
            hero()
                .modifier(PointerTilt())
                .frame(height: heroHeight, alignment: .top)
                .background(
                    RadialGradient(
                        colors: [theme.glow.opacity(0.55), theme.glow.opacity(0)],
                        center: .center,
                        startRadius: 0,
                        endRadius: heroHeight * 1.1
                    )
                    .frame(width: heroHeight * 2.6, height: heroHeight * 2.2)
                    .allowsHitTesting(false)
                )
            Text(title)
                .font(.pageTitle(size: titleSize))
                .tracking(-0.2)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.top, 26)
            if let subtitle {
                Text(subtitle)
                    .font(.pageText(size: 16))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: reservesSubtitleLines)
                    .frame(maxWidth: 560)
                    .padding(.top, 10)
            }
            details()
                .padding(.top, 24)
            Spacer(minLength: 20)
            Spacer().frame(height: showsOrb ? 76 : 28)
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if showsOrb && orbVisible {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [theme.glow.opacity(0.6), theme.glow.opacity(0)],
                            center: .center,
                            startRadius: 20,
                            endRadius: 130
                        )
                    )
                    .frame(width: 260, height: 260)
                    .offset(y: 130 - MainView.orbLift)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: Round action button

/// The round action button. It lives in a borderless panel attached to the
/// main window so it can hang over the window's bottom edge.
struct OrbDock: View {
    @ObservedObject var model: ControllerModel
    @ObservedObject var state: MainWindowState
    static let size: CGFloat = 150

    var body: some View {
        ZStack {
            if let action = orbAction(for: state.section, model: model) {
                OrbButton(action: action, theme: state.section.theme)
                    .id(state.section)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .frame(width: Self.size, height: Self.size)
        .animation(.spring(response: 0.4, dampingFraction: 0.75), value: state.section)
        .environment(\.colorScheme, .dark)
    }
}

@MainActor
private func orbAction(for section: MainSection, model: ControllerModel) -> OrbAction? {
    switch section {
    case .display:
        return displayHeadline(model).orb
    case .connection:
        return OrbAction(title: model.connectionRequested ? "Repair" : model.streamingActionTitle) {
            model.repairConnection()
        }
    case .diagnostics:
        return OrbAction(title: "Export", enabled: !model.exportingDiagnostics) {
            model.exportDiagnostics()
        }
    case .arrangement, .performance, .audioKeyboard:
        return nil
    }
}

private struct OrbButton: View {
    let action: OrbAction
    let theme: SectionTheme
    @StateObject private var hover = ViewValue(false)
    private var hovering: Bool { hover.value }

    var body: some View {
        Button(action: action.perform) {
            Text(action.title)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .frame(width: 84, height: 84)
        }
        .buttonStyle(OrbStyle(theme: theme, hovering: hovering && action.enabled))
        .disabled(!action.enabled)
        .opacity(action.enabled ? 1 : 0.5)
        .onHover { hover.value = $0 }
    }
}

private struct OrbStyle: ButtonStyle {
    let theme: SectionTheme
    let hovering: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                ZStack {
                    Circle().fill(
                        LinearGradient(
                            colors: [theme.orbTop, theme.orbBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [.white.opacity(0.32), .white.opacity(0)],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                        .padding(2)
                }
            }
            .overlay(Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1.5))
            .shadow(color: theme.glow.opacity(hovering ? 0.9 : 0.65), radius: hovering ? 20 : 14)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 4)
            .scaleEffect(configuration.isPressed ? 0.94 : (hovering ? 1.03 : 1))
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.2), value: hovering)
    }
}

// MARK: Heroes

/// A slow bob, off when Reduce Motion is on.
private struct Floating: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var lift = ViewValue(false)

    func body(content: Content) -> some View {
        content
            .offset(y: lift.value ? -5 : 5)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 3).repeatForever(autoreverses: true)) {
                    lift.value = true
                }
            }
    }
}

/// Turns the hero toward the mouse like a lit 3D object.
private struct PointerTilt: ViewModifier {
    @EnvironmentObject private var pointer: PointerState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let offset = reduceMotion ? .zero : pointer.offset
        content
            .rotation3DEffect(.degrees(offset.width * 14), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
            .rotation3DEffect(.degrees(-offset.height * 9), axis: (x: 1, y: 0, z: 0), perspective: 0.5)
            .animation(.interactiveSpring(response: 0.5, dampingFraction: 0.82), value: offset)
    }
}

/// A highlight that slides toward the mouse and a shade that gathers on the
/// far side. Clip it to the surface it lights.
private struct PointerSheen: View {
    @EnvironmentObject private var pointer: PointerState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var strength: Double = 0.5
    /// Tones every page's light down from the strengths callers pass.
    private static let intensity = 0.7

    var body: some View {
        let offset = reduceMotion ? .zero : pointer.offset
        let strength = strength * Self.intensity
        let reach = min(1, (offset.width * offset.width + offset.height * offset.height).squareRoot())
        GeometryReader { geometry in
            let size = geometry.size
            let side = max(size.width, size.height) * 1.2
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [.white.opacity(strength), .white.opacity(0)],
                            center: .center,
                            startRadius: 0,
                            endRadius: side / 2
                        )
                    )
                    .frame(width: side, height: side)
                    .position(
                        x: size.width * (0.5 + offset.width * 0.45),
                        y: size.height * (0.25 + offset.height * 0.45)
                    )
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [.black.opacity(0.2 * reach), .black.opacity(0)],
                            center: .center,
                            startRadius: 0,
                            endRadius: side / 2
                        )
                    )
                    .frame(width: side, height: side)
                    .position(
                        x: size.width * (0.5 - offset.width * 0.75),
                        y: size.height * (0.6 - offset.height * 0.75)
                    )
            }
            .animation(.interactiveSpring(response: 0.5, dampingFraction: 0.82), value: offset)
        }
        .allowsHitTesting(false)
    }
}

/// A white iMac on the section's glossy tile, like the symbols on the other
/// pages. Its screen lights up with a small desktop while a session streams.
private struct IMacHero: View {
    let theme: SectionTheme
    let lit: Bool

    var body: some View {
        GlossyTile(theme: theme, side: 270) {
            iMac
                .scaleEffect(0.56)
                .frame(width: 270, height: 270)
        }
    }

    private var iMac: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                screen
                    .padding([.top, .horizontal], 13)
                Circle()
                    .fill(theme.heroDeep.opacity(0.55))
                    .frame(width: 9, height: 9)
                    .frame(maxHeight: .infinity)
                    .frame(height: 40)
            }
            .frame(width: 330, height: 222)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 30, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.78)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    PointerSheen(strength: 0.3)
                }
                .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.75), .white.opacity(0.1)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1.5
                    )
            )
            .shadow(color: theme.heroDeep.opacity(0.7), radius: 10, y: 7)

            StandNeck()
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.62), .white.opacity(0.88)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 92, height: 60)

            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.95), .white.opacity(0.6)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 168, height: 11)
                .background(
                    Ellipse()
                        .fill(.black.opacity(0.35))
                        .frame(width: 240, height: 18)
                        .blur(radius: 8)
                        .offset(y: 10)
                )
        }
    }

    private var screen: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(
                lit
                    ? LinearGradient(
                        colors: [theme.glow, theme.heroDeep, theme.bottom],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    : LinearGradient(
                        colors: [.black.opacity(0.55), .black.opacity(0.35)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
            )
            .overlay(alignment: .topLeading) {
                if lit {
                    VStack(alignment: .leading, spacing: 0) {
                        Rectangle()
                            .fill(.white.opacity(0.3))
                            .frame(height: 6)
                        HStack(alignment: .top, spacing: 12) {
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(.white.opacity(0.22))
                                .frame(width: 120, height: 80)
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(.white.opacity(0.14))
                                .frame(width: 90, height: 104)
                        }
                        .padding(.top, 18)
                        .padding(.leading, 26)
                    }
                    .transition(.opacity)
                }
            }
            .overlay(
                LinearGradient(
                    colors: [.white.opacity(0.22), .white.opacity(0)],
                    startPoint: .topLeading,
                    endPoint: .center
                )
            )
            .overlay(PointerSheen(strength: 0.3))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .animation(.easeInOut(duration: 0.6), value: lit)
    }
}

private struct StandNeck: Shape {
    func path(in rect: CGRect) -> Path {
        let inset = rect.width * 0.12
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// A tilted glossy tile with the section's symbol, for the settings pages.
private struct GlossyBadge: View {
    let symbol: String
    let theme: SectionTheme

    var body: some View {
        GlossyTile(theme: theme) {
            Image(systemName: symbol)
                .font(.system(size: 64, weight: .medium))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.white, .white.opacity(0.78)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .shadow(color: theme.heroDeep.opacity(0.7), radius: 6, y: 4)
        }
    }
}

/// The glossy tile behind every page's hero. `side` scales the corners with
/// it, so a larger tile keeps the same shape.
private struct GlossyTile<Content: View>: View {
    let theme: SectionTheme
    var side: CGFloat = 150
    @ViewBuilder let content: () -> Content

    private var radius: CGFloat { side * 38 / 150 }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [theme.heroLight, theme.heroDeep],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            RoundedRectangle(cornerRadius: radius - 2, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [.white.opacity(0.5), .white.opacity(0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
                .padding(3)
            PointerSheen(strength: 0.5)
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            content()
        }
        .frame(width: side, height: side)
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.75), .white.opacity(0.08)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.5
                )
        )
        .rotation3DEffect(.degrees(12), axis: (x: 1, y: -0.5, z: 0), perspective: 0.6)
        .shadow(color: theme.heroDeep.opacity(0.7), radius: 24, y: 18)
        .modifier(Floating())
    }
}

// MARK: Glass card

private struct GlassCard<Content: View>: View {
    var padding: CGFloat = 6
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            content()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, padding)
        .frame(maxWidth: 540)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.white.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.1))
        )
    }
}

private struct CardRow<Trailing: View>: View {
    let title: String
    var caption: String?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white)
                if let caption {
                    Text(caption)
                        .font(.pageText(size: 11.5))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            Spacer(minLength: 0)
            trailing()
        }
        .frame(minHeight: 44)
    }
}

private struct CardValue: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(.white.opacity(0.72))
            .monospacedDigit()
    }
}

private struct CardDivider: View {
    var body: some View {
        Rectangle()
            .fill(.white.opacity(0.08))
            .frame(height: 1)
    }
}

private struct PillButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(Capsule().fill(.white.opacity(0.14)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Display

private struct DisplayPage: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let theme = MainSection.display.theme
        SectionPage(
            theme: theme,
            title: headline.title,
            subtitle: headline.subtitle,
            heroHeight: 300,
            titleSize: 46,
            showsOrb: true,
            orbVisible: headline.orb != nil,
            reservesSubtitleLines: true
        ) {
            IMacHero(theme: theme, lit: model.isStreaming)
        } details: {
            VStack(spacing: 16) {
                if model.canBeDisplay {
                    RolePicker(model: model, tint: theme.orbBottom)
                }
                ReceiverPanelCard(model: model, tint: theme.orbBottom)
            }
        }
    }

    private var headline: (title: String, subtitle: String, orb: OrbAction?) {
        displayHeadline(model)
    }
}

/// Sender or display: the same app runs on both Macs, and this picks the
/// end this one plays.
private struct RolePicker: View {
    @ObservedObject var model: ControllerModel
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            ForEach(DeviceRole.allCases, id: \.self) { role in
                segment(role)
            }
        }
        .padding(4)
        .background(Capsule().fill(.white.opacity(0.08)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.14)))
        .animation(.easeOut(duration: 0.2), value: model.role)
    }

    private func segment(_ role: DeviceRole) -> some View {
        let selected = model.role == role
        return Button {
            model.setRole(role)
        } label: {
            Label(role.title, systemImage: role.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(selected ? 1 : 0.7))
                .padding(.horizontal, 16)
                .frame(height: 32)
                .background(Capsule().fill(selected ? tint : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: Connection

private struct ConnectionPage: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let theme = MainSection.connection.theme
        let status = model.isStreaming ? model.status : nil

        SectionPage(
            theme: theme,
            title: status?.link.map { "Connected over \($0.displayName)" } ?? "Not connected",
            showsOrb: true
        ) {
            GlossyBadge(symbol: MainSection.connection.symbol, theme: theme)
        } details: {
            GlassCard {
                CardRow(title: "Receiver") {
                    CardValue(text: status?.receiverName ?? (status == nil ? "Not connected" : "Connected"))
                }
                CardDivider()
                CardRow(title: "Round trip") {
                    CardValue(text: status?.roundTripText ?? "—")
                }
                CardDivider()
                CardRow(title: "Allow Wi-Fi connections") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.allowWiFi },
                        set: { value in model.update { $0.allowWiFi = value } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(theme.orbBottom)
                }
                if model.canBeDisplay {
                    CardDivider()
                    CardRow(title: "Use this Mac as a display") {
                        Toggle("", isOn: Binding(
                            get: { model.settings.receiverEnabled },
                            set: { model.setReceiverEnabled($0) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .tint(theme.orbBottom)
                    }
                }
            }
        }
    }
}

// MARK: Arrangement

private struct ArrangementPage: View {
    @ObservedObject var model: ControllerModel

    private let sides: [(IDisplayDisplaySide, String, String)] = [
        (.left, "Left", "arrow.left"),
        (.right, "Right", "arrow.right"),
        (.above, "Above", "arrow.up"),
        (.below, "Below", "arrow.down"),
    ]

    var body: some View {
        let theme = MainSection.arrangement.theme

        SectionPage(
            theme: theme,
            title: "Arrangement"
        ) {
            GlossyBadge(symbol: MainSection.arrangement.symbol, theme: theme)
        } details: {
            GlassCard(padding: 16) {
                if let display = model.display {
                    controls(display)
                } else {
                    HStack {
                        Text("Connect the iMac to arrange it.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        PillButton(title: "Open Displays") { model.openDisplaySettings() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func controls(_ display: DisplayState) -> some View {
        HStack(spacing: 12) {
            ModeTile(title: "Extended", mirror: false, selected: !display.mirrored) {
                model.setMirrored(false)
            }
            ModeTile(title: "Mirror", mirror: true, selected: display.mirrored) {
                model.setMirrored(true)
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            Text("Position")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
            HStack(spacing: 8) {
                ForEach(sides, id: \.0) { side, label, symbol in
                    PositionChip(label: label, symbol: symbol, selected: display.side == side) {
                        model.place(side)
                    }
                }
                Spacer(minLength: 0)
                PillButton(title: "Open Displays") { model.openDisplaySettings() }
            }
        }
        .padding(.top, 16)

        if display.resolutions.count > 1 {
            HStack {
                Text("Resolution")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Picker("", selection: Binding(
                    get: { display.resolution ?? display.resolutions[0] },
                    set: { model.setResolution($0) }
                )) {
                    ForEach(display.resolutions, id: \.self) { resolution in
                        Text(resolution.label).tag(resolution)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.top, 14)
        }

        if model.iDisplayIsMain {
            HStack {
                Text("Your iMac is the main display.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
                PillButton(title: "Use This Mac's Screen") { model.useMacScreenAsMain() }
            }
            .padding(.top, 14)
        }
    }
}

private struct ModeTile: View {
    let title: String
    let mirror: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                illustration
                    .frame(height: 44)
                    .padding(.bottom, 4)
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(selected ? 0.16 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(selected ? 0.6 : 0.1), lineWidth: selected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.2), value: selected)
    }

    @ViewBuilder
    private var illustration: some View {
        if mirror {
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.35))
                    .frame(width: 50, height: 32)
                    .offset(x: -10, y: 6)
                RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.8))
                    .frame(width: 58, height: 36)
                    .offset(x: 8, y: -3)
            }
        } else {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.35))
                    .frame(width: 46, height: 30)
                RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.8))
                    .frame(width: 60, height: 38)
            }
        }
    }
}

private struct PositionChip: View {
    let label: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 12.5, weight: .medium))
            }
            .foregroundStyle(.white.opacity(selected ? 1 : 0.8))
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(Capsule().fill(.white.opacity(selected ? 0.22 : 0.06)))
            .overlay(Capsule().strokeBorder(.white.opacity(selected ? 0.5 : 0.1)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: Performance

private struct PerformancePage: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let theme = MainSection.performance.theme
        let status = model.isStreaming ? model.status : nil

        SectionPage(
            theme: theme,
            title: "Performance"
        ) {
            GlossyBadge(symbol: MainSection.performance.symbol, theme: theme)
        } details: {
            GlassCard(padding: 14) {
                HStack(spacing: 10) {
                    StatTile(label: "Frame rate", value: status?.framesPerSecond.map(IDisplaySessionStatus.wholeNumberText), unit: "fps")
                    // Screen to screen. The network round trip alone is on
                    // the Connection page.
                    StatTile(label: "Latency", value: status?.displayLatencyMilliseconds.map(IDisplaySessionStatus.wholeNumberText), unit: "ms")
                    StatTile(label: "Bitrate", value: status?.megabitsPerSecond.map(IDisplaySessionStatus.wholeNumberText), unit: "Mb/s")
                    StatTile(label: "Resolution", value: status?.resolutionText, unit: "")
                }
                .padding(.bottom, 8)

                CardRow(title: "Video codec", caption: "Mac receivers only") {
                    Picker("", selection: Binding(
                        get: { model.settings.codec },
                        set: { value in model.update { $0.codec = value } }
                    )) {
                        Text("Auto").tag(IDisplayCodecPreference.automatic)
                        Text("HEVC").tag(IDisplayCodecPreference.hevc)
                        Text("H.264").tag(IDisplayCodecPreference.h264)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                }
                CardDivider()
                CardRow(
                    title: "iMac colour",
                    caption: model.settings.applianceColour == .tenBit
                        ? "5K iMac only. Every pixel in 10-bit colour; video and scrolling run at about 30 fps"
                        : "5K iMac only. 8-bit keeps 60 fps; 10-bit gives full colour at about 30 fps"
                ) {
                    Picker("", selection: Binding(
                        get: { model.settings.applianceColour },
                        set: { value in model.update { $0.applianceColour = value } }
                    )) {
                        Text("8 bit").tag(IDisplayApplianceColour.eightBit)
                        Text("10 bit").tag(IDisplayApplianceColour.tenBit)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                }
                CardDivider()
                CardRow(title: "Keep Mac awake while streaming") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.keepAwake },
                        set: { value in model.update { $0.keepAwake = value } }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(theme.orbBottom)
                }
            }
        }
    }
}

private struct StatTile: View {
    let label: String
    let value: String?
    let unit: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value ?? "—")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                if value != nil, !unit.isEmpty {
                    Text(unit)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.white.opacity(0.06))
        )
    }
}

// MARK: Diagnostics

private struct DiagnosticsPage: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let theme = MainSection.diagnostics.theme

        SectionPage(
            theme: theme,
            title: "Diagnostics",
            subtitle: "Export saves logs and settings as a zip on your Desktop.",
            showsOrb: true
        ) {
            GlossyBadge(symbol: MainSection.diagnostics.symbol, theme: theme)
        } details: {
            GlassCard {
                CardRow(title: "Streaming helper") {
                    StateLabel(ok: model.helperIsRunning, text: model.helperIsRunning ? "Running" : "Not running")
                }
                CardDivider()
                CardRow(title: "Screen Recording") {
                    if model.canCaptureScreen {
                        StateLabel(ok: true, text: "Allowed")
                    } else {
                        PillButton(title: "Open Settings") { model.openScreenRecordingSettings() }
                    }
                }
                if model.settings.macReceiverKeyboardEnabled {
                    CardDivider()
                    CardRow(title: "Accessibility", caption: "For the external keyboard") {
                        if model.canPostEvents {
                            StateLabel(ok: true, text: "Allowed")
                        } else {
                            PillButton(title: "Open Settings") { model.openAccessibilitySettings() }
                        }
                    }
                }
                CardDivider()
                CardRow(title: "Logs") {
                    PillButton(title: "Show in Finder") { model.openLogs() }
                }
                CardDivider()
                SoftwareUpdateRow(updater: model.updater)
            }
        }
    }
}

/// The installed version, what the last check found, and the one action
/// that fits: check, install, or open the release page.
private struct SoftwareUpdateRow: View {
    @ObservedObject var updater: SoftwareUpdater

    var body: some View {
        CardRow(title: title, caption: caption) {
            switch updater.state {
            case .unavailable:
                EmptyView()
            case .checking, .downloading, .installing:
                ProgressView()
                    .controlSize(.small)
            case .available(let update):
                PillButton(title: "Install \(update.version)") { updater.install() }
            case .failed(_, let update?):
                PillButton(title: "Try Again") { updater.install() }
                    .help("Install \(update.version.description)")
            case .newerWithoutPackage:
                PillButton(title: "Release Page") { updater.openReleasePage() }
            case .idle, .upToDate, .failed(_, .none):
                PillButton(title: "Check Now") { updater.checkNow() }
            }
        }
    }

    private var title: String {
        updater.installedVersion.map { "iDisplay \($0)" } ?? "iDisplay"
    }

    private var caption: String {
        switch updater.state {
        case .unavailable:
            return "Development build: no update checks"
        case .idle:
            if !updater.checksAutomatically { return "Automatic update checks are off" }
            return updater.lastCheck.map { "Checked \(Self.relative($0))" } ?? "Checks for updates once a day"
        case .checking:
            return "Checking for updates…"
        case .upToDate:
            return "Up to date"
        case .available(let update):
            return "Version \(update.version) is available. iDisplay quits and reopens to install it"
        case .newerWithoutPackage(let version, _):
            return "Version \(version) has no \(SoftwareUpdate.packageName) yet"
        case .downloading(let update):
            return "Downloading \(update.version)…"
        case .installing:
            return "Enter your administrator password to install. iDisplay reopens when it is done"
        case .failed(let message, _):
            return message
        }
    }

    private static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: Audio & Keyboard

private struct AudioKeyboardPage: View {
    @ObservedObject var model: ControllerModel

    var body: some View {
        let theme = MainSection.audioKeyboard.theme

        SectionPage(
            theme: theme,
            title: "Audio & Input"
        ) {
            GlossyBadge(symbol: MainSection.audioKeyboard.symbol, theme: theme)
        } details: {
            GlassCard {
                if let volume = model.audio.volume {
                    CardRow(title: "Volume", caption: "iDisplay Audio passes it on to the receiver") {
                        HStack(spacing: 10) {
                            if let muted = model.audio.muted {
                                Button {
                                    model.setMuted(!muted)
                                } label: {
                                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white.opacity(muted ? 0.55 : 0.85))
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(muted ? "Unmute" : "Mute")
                            }
                            Slider(value: Binding(get: { Double(volume) }, set: { model.setVolume(Float($0)) }), in: 0...1)
                                .controlSize(.small)
                                .frame(width: 180)
                                .tint(theme.orbBottom)
                                .opacity(model.audio.muted == true ? 0.5 : 1)
                        }
                    }
                    CardDivider()
                }
                CardRow(title: "Output") {
                    AudioPicker(
                        devices: model.audio.outputs,
                        selected: model.audio.output
                    ) { model.setDefaultAudio($0, .output) }
                }
                CardDivider()
                CardRow(title: "Input") {
                    AudioPicker(
                        devices: model.audio.inputs,
                        selected: model.audio.input
                    ) { model.setDefaultAudio($0, .input) }
                }
                CardDivider()
                CardRow(title: "iDisplay Audio plays and records on the iMac") {
                    PillButton(title: "Open Sound") { model.openSoundSettings() }
                }
                if CameraActivation.isBundled {
                    CardDivider()
                    CardRow(title: "iDisplay Camera", caption: "Requires a direct Thunderbolt connection") {
                        PillButton(title: "Enable") { CameraActivation.shared.install() }
                    }
                }
                CardDivider()
                CardRow(title: "Use external keyboard") {
                    Toggle("", isOn: Binding(
                        get: { model.settings.macReceiverKeyboardEnabled },
                        set: { value in model.setKeyboardEnabled(value) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(theme.orbBottom)
                }
                if model.keyboardNeedsAccess {
                    CardDivider()
                    CardRow(title: "Allow Accessibility so the keyboard can type") {
                        PillButton(title: "Open Settings") { model.openAccessibilitySettings() }
                    }
                }
            }
        }
    }
}

/// The receiver panel's brightness and Night Shift, while a receiver that
/// reports them streams.
private struct ReceiverPanelCard: View {
    @ObservedObject var model: ControllerModel
    let tint: Color

    var body: some View {
        let brightness = model.receiverBrightness
        let night = model.receiverNightShift
        if brightness != nil || night != nil {
            GlassCard {
                if let brightness {
                    CardRow(title: "Brightness") {
                        HStack(spacing: 10) {
                            Image(systemName: "sun.min.fill")
                                .foregroundStyle(.white.opacity(0.6))
                            Slider(value: Binding(get: { brightness }, set: { model.setReceiverBrightness($0) }), in: 0...1)
                                .controlSize(.small)
                                .frame(width: 200)
                                .tint(tint)
                            Image(systemName: "sun.max.fill")
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                }
                if brightness != nil, night != nil {
                    CardDivider()
                }
                if let night {
                    CardRow(title: "Night Shift", caption: "Warmer colours on the receiver") {
                        Toggle("", isOn: Binding(get: { night }, set: { model.setReceiverNightShift($0) }))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .tint(tint)
                    }
                }
            }
        }
    }
}

/// The Mac's sound devices; choosing one changes the default in Sound
/// settings.
struct AudioPicker: View {
    let devices: [IDisplayAudioDevice]
    let selected: AudioObjectID?
    let choose: (AudioObjectID) -> Void

    var body: some View {
        Picker("", selection: Binding(
            get: { selected ?? 0 },
            set: { if $0 != 0 { choose($0) } }
        )) {
            if selected == nil {
                Text("None").tag(AudioObjectID(0))
            }
            ForEach(devices) { device in
                Text(device.name).tag(device.id)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }
}

private struct StateLabel: View {
    let ok: Bool
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(ok ? Color(hex: 0x3FE0A0) : Color(hex: 0xFFC24A))
                .frame(width: 7, height: 7)
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.72))
        }
    }
}

/// Title, subtitle and orb action for the Display page, from the live state.
@MainActor
private func displayHeadline(_ model: ControllerModel) -> (title: String, subtitle: String, orb: OrbAction?) {
    let action = OrbAction(title: model.streamingActionTitle) { model.performStreamingAction() }

    // A display needs no Screen Recording, and no Start here: Start would
    // turn this Mac back into a sender. The role picker does that on purpose.
    if model.showsSenderPicture {
        return (
            "Showing your other Mac",
            "This Mac is its display right now. Show brings its screen back to the front.",
            OrbAction(title: "Show") { model.showReceiverPicture() }
        )
    }
    if model.actsAsDisplay {
        return (
            "Ready as a display",
            "Connect the other Mac and press Start in iDisplay there.",
            nil
        )
    }

    switch model.phase {
    case .permissionNeeded:
        return (
            "Allow Screen Recording",
            "Grant iDisplay access in System Settings. If access is already on, quit and reopen iDisplay.",
            action
        )
    case .failed(let error):
        return ("Connection error", error, action)
    case .ready:
        return ("Ready to connect", "Start to use the other device as an extended display.", action)
    case .starting:
        return ("Starting iDisplay…", "The streaming helper is launching.", action)
    case .streaming(let status):
        let receiver = status.receiverName
            ?? (status.receiverKind == .macReceiver ? "your Mac" : "your iMac")
        return ("Streaming to \(receiver)", status.detailLine ?? status.message, action)
    case .searching(let status):
        return ("Looking for a display", status.message, action)
    case .connecting(let status):
        return ("Connecting…", status.message, action)
    case .waiting(let status):
        return ("Waiting for the display", status.message, action)
    case .stopped:
        return ("Connecting…", "Waiting for the streaming helper.", action)
    }
}
