import SwiftUI
import UIKit

/// v1.8.8 清透玻璃 (glassmorphism) + 原版深色双主题。
///
/// One component set, two style parameter sets: every surface in
/// the app goes through the modifiers in this file (pbCard /
/// pbGlassBackground / pbGlassBar / button styles in
/// Feedback.swift), and each modifier branches on the current
/// PBThemeStyle. Switching in 我的 therefore restyles the whole
/// app immediately; ContentView observes PBThemeStore, so a
/// switch re-runs its body and surfaces re-read the tokens
/// in place. (It must NOT rebuild the shell via .id: that
/// destroyed every navigation stack — see ContentView.)
///
/// Performance rule: real Material blur only on static surfaces
/// (cards, bars, toast, player chrome). Scrolling list/grid rows
/// use a translucent fill + hairline stroke approximation
/// (pbGlassRow / listRowBackground tokens) — a blur per row is
/// what makes glass UIs stutter.

enum PBThemeStyle: String, CaseIterable, Identifiable {
    case glass
    case original
    case system

    var id: String { rawValue }
    var label: String {
        switch self {
        case .glass: return "清透玻璃"
        case .original: return "原版深色"
        case .system: return "跟随系统"
        }
    }
    var systemImage: String {
        switch self {
        case .glass: return "sparkles"
        case .original: return "moon.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }
}

/// Persisted theme choice. Default 清透玻璃 (v1.8.8 request);
/// 原版深色 keeps the exact pre-glass look.
final class PBThemeStore: ObservableObject {
    static let shared = PBThemeStore()
    private static let key = "pb-theme-style"

    @Published var style: PBThemeStyle {
        didSet {
            UserDefaults.standard.set(style.rawValue, forKey: Self.key)
            applyWindowOverride()
        }
    }

    /// System appearance, tracked explicitly. Reading
    /// UITraitCollection.current inside view bodies (the old
    /// isLight) returns the WINDOW's traits, which the fixed
    /// dark override had already forced to dark — so 跟随系统
    /// never saw light and stayed dark on device. ContentView
    /// feeds the real environment scheme in here whenever the
    /// window override is unspecified (system theme).
    @Published private(set) var systemIsLight: Bool

    private init() {
        // Assign through the Published wrapper's storage, not
        // the wrapped property: direct assignment in init goes
        // through the wrapper setter (and didSet) before the
        // object is fully initialized.
        _style = Published(
            initialValue: UserDefaults.standard
                .string(forKey: Self.key)
                .flatMap(PBThemeStyle.init(rawValue:)) ?? .glass)
        // Screen traits are the system setting, unaffected by
        // any window override.
        _systemIsLight = Published(
            initialValue: UIScreen.main.traitCollection
                .userInterfaceStyle == .light)
    }

    /// Drive the window override directly instead of
    /// SwiftUI preferredColorScheme: switching that modifier
    /// from .dark back to nil does not reliably clear the
    /// override it set, which is exactly how 跟随系统 stayed
    /// dark after visiting a fixed-dark theme. Setting
    /// overrideUserInterfaceStyle = .unspecified always
    /// restores the system appearance, live.
    func applyWindowOverride() {
        let override: UIUserInterfaceStyle =
            style == .system ? .unspecified : .dark
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene
            else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = override
            }
        }
        if style == .system {
            syncSystemScheme(
                isLight: UIScreen.main.traitCollection
                    .userInterfaceStyle == .light)
        }
    }

    func syncSystemScheme(isLight: Bool) {
        if systemIsLight != isLight {
            systemIsLight = isLight
        }
    }
}

enum PBTheme {
    static var style: PBThemeStyle { PBThemeStore.shared.style }
    static var isGlass: Bool { style != .original }
    /// 跟随系统 + system light appearance. 玻璃/原版 are fixed
    /// dark regardless of the system setting.
    static var isLight: Bool {
        style == .system && PBThemeStore.shared.systemIsLight
    }

    /// Page background base. Glass pages layer PBGlassBackground
    /// (gradient + glow) over this; original is the flat colour.
    static let background = Color(red: 0.05, green: 0.06, blue: 0.09)
    /// Solid card colour (原版深色 cards, and the opaque fallback
    /// wherever a plain Color is required).
    static let card = Color(red: 0.11, green: 0.13, blue: 0.18)
    static let accent = Color(red: 0.20, green: 0.78, blue: 0.95)
    static let accentSecondary = Color(red: 0.55, green: 0.45, blue: 1.0)

    /// Translucent row fill (no blur — scrolling-safe).
    static var rowFill: Color {
        if !isGlass { return card }
        return isLight ? Color.white.opacity(0.36)
            : Color.white.opacity(0.045)
    }
    /// Liquid-glass rim (v1.8.23, Apple-style principles,
    /// original implementation): light catches the top edge
    /// hardest, the sides nearly vanish, and a fainter bounce
    /// returns along the bottom — that asymmetry is what reads
    /// as a refractive edge instead of a drawn outline. Kept
    /// neutral white/black, never tinted, so the surface shows
    /// the background colour through it rather than its own.
    static var glassStroke: LinearGradient {
        LinearGradient(
            stops: isLight
                ? [
                    .init(color: .white.opacity(0.95), location: 0),
                    .init(color: .black.opacity(0.06), location: 0.35),
                    .init(color: .black.opacity(0.04), location: 0.75),
                    .init(color: .white.opacity(0.55), location: 1),
                ]
                : [
                    .init(color: .white.opacity(0.85), location: 0),
                    .init(color: .white.opacity(0.18), location: 0.35),
                    .init(color: .white.opacity(0.08), location: 0.75),
                    .init(color: .white.opacity(0.38), location: 1),
                ],
            startPoint: .top, endPoint: .bottom)
    }
    /// Specular sheen across the top of a glass surface:
    /// a bright mirror band that falls off fast, plus a whisper
    /// of bounce at the bottom edge.
    static var glassSheen: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .white.opacity(isLight ? 0.42 : 0.22),
                      location: 0),
                .init(color: .white.opacity(isLight ? 0.10 : 0.05),
                      location: 0.28),
                .init(color: .clear, location: 0.55),
                .init(color: .white.opacity(isLight ? 0.06 : 0.04),
                      location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
    }
    static var glassShadow: Color {
        Color.black.opacity(isLight ? 0.10 : 0.26)
    }
    static let cornerRadius: CGFloat = 26
}

/// Deep gradient + soft colour glows behind glass surfaces, so
/// the translucency has something to refract instead of flat
/// black. Original theme: the flat pre-glass background.
struct PBGlassBackground: View {
    var body: some View {
        if PBTheme.isGlass {
            // v1.8.28: glows spread over the WHOLE screen
            // (top / middle / bottom, radii relative to the
            // screen size). Before, one 420pt glow sat in the
            // top-leading corner and the rest was flat
            // blue-black, so the top looked blurred/transparent
            // and the lower two thirds a different, darker
            // surface with a visible seam (device screenshot).
            // The nav bar no longer paints its own material
            // either (pbGlassBar hides it), so this background
            // runs unbroken under the bar to the bottom edge.
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let r = max(w, h)
                ZStack {
                    LinearGradient(
                        colors: PBTheme.isLight
                            ? [
                                Color(red: 0.86, green: 0.90, blue: 0.95),
                                Color(red: 0.90, green: 0.92, blue: 0.96),
                                Color(red: 0.88, green: 0.88, blue: 0.94),
                            ]
                            : [
                                Color(red: 0.07, green: 0.10, blue: 0.14),
                                Color(red: 0.06, green: 0.08, blue: 0.12),
                                Color(red: 0.08, green: 0.07, blue: 0.13),
                            ],
                        startPoint: .top,
                        endPoint: .bottom)
                    glow(PBTheme.accent,
                         opacity: PBTheme.isLight ? 0.22 : 0.20,
                         center: CGPoint(x: w * 0.15, y: h * 0.08),
                         radius: r * 0.75)
                    glow(PBTheme.accentSecondary,
                         opacity: PBTheme.isLight ? 0.18 : 0.16,
                         center: CGPoint(x: w * 0.92, y: h * 0.38),
                         radius: r * 0.70)
                    glow(PBTheme.accent,
                         opacity: PBTheme.isLight ? 0.16 : 0.15,
                         center: CGPoint(x: w * 0.10, y: h * 0.72),
                         radius: r * 0.70)
                    glow(PBTheme.accentSecondary,
                         opacity: PBTheme.isLight ? 0.20 : 0.17,
                         center: CGPoint(x: w * 0.85, y: h * 0.98),
                         radius: r * 0.75)
                }
            }
            .ignoresSafeArea()
        } else {
            PBTheme.background.ignoresSafeArea()
        }
    }

    private func glow(_ color: Color, opacity: Double,
                      center: CGPoint, radius: CGFloat) -> some View {
        RadialGradient(
            colors: [color.opacity(opacity), .clear],
            center: UnitPoint(x: 0.5, y: 0.5),
            startRadius: 0, endRadius: radius)
            .frame(width: radius * 2, height: radius * 2)
            .position(center)
    }
}

/// iOS 16-compatible empty state (ContentUnavailableView is iOS 17+).
struct EmptyStateView: View {
    let title: String
    let systemImage: String
    let message: String
    /// False when a button follows the empty state in a VStack:
    /// maxHeight .infinity otherwise expands to fill the stack
    /// and pins the following button to the very bottom, under
    /// the floating tab capsule (run #54: gy-retry at y769-808,
    /// capsule y768-834, tap swallowed / button invisible).
    var fills: Bool = true

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 40))
                .foregroundStyle(PBTheme.accent)
                .frame(width: 84, height: 84)
                .pbGlassSurface(cornerRadius: 42)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity,
               maxHeight: fills ? .infinity : nil)
        .pbGlassBackground()
    }
}

/// Adaptive layout tokens (v1.5 iPad canvas).
enum PBLayout {
    /// Bottom clearance for the iPhone floating glass tab
    /// capsule (52pt buttons + padding, ~86pt tall incl. bottom
    /// margin). Pushed pages do NOT inherit ContentView's
    /// per-section safeAreaInset (run #54: local selection bar
    /// and gy-retry still sat under the capsule), so every
    /// page reserves this itself. iPad uses the sidebar: 0.
    static var tabClearance: CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad ? 0 : 96
    }
    static let column: CGFloat = 820
    static let wide: CGFloat = 1120
    static let playerBar: CGFloat = 1180
}

extension View {
    func pbContentWidth(_ maxWidth: CGFloat) -> some View {
        self
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }

    /// Page background for every screen (gradient+glow in glass,
    /// flat in original).
    func pbGlassBackground() -> some View {
        background { PBGlassBackground() }
    }

    /// Static glass surface: real Material blur + highlight
    /// stroke + soft shadow. Original: solid card fill.
    @ViewBuilder
    func pbGlassSurface(cornerRadius: CGFloat = PBTheme.cornerRadius)
        -> some View
    {
        if PBTheme.isGlass {
            self
                // Liquid Glass (v1.8.19): ultraThin blur so the
                // background glow refracts through, a specular
                // sheen across the top edge, a finer brighter
                // rim, and a softer wider shadow.
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(
                                cornerRadius: cornerRadius,
                                style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .fill(PBTheme.glassSheen)
                        .allowsHitTesting(false))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .stroke(PBTheme.glassStroke, lineWidth: 0.6)
                        .allowsHitTesting(false))
                // Inner refraction line, inset 1pt: the second
                // edge light bends through, sells the thickness.
                .overlay(
                    RoundedRectangle(
                        cornerRadius: max(cornerRadius - 1, 0),
                        style: .continuous)
                        .stroke(Color.white.opacity(
                                    PBTheme.isLight ? 0.35 : 0.10),
                                lineWidth: 0.5)
                        .padding(1)
                        .allowsHitTesting(false))
                .shadow(color: PBTheme.glassShadow,
                        radius: 22, y: 10)
        } else {
            self
                .background(PBTheme.card,
                            in: RoundedRectangle(
                                cornerRadius: min(cornerRadius, 14),
                                style: .continuous))
        }
    }

    /// Scrolling-row glass approximation: translucent fill +
    /// hairline stroke, no blur, so long lists/grids stay smooth.
    /// Decorative overlays here and in pbGlassSurface must not
    /// hit-test: a filled sheen shape over a container swallows
    /// taps meant for controls inside (run #56: network-mode
    /// segments inside pbGlassRow were dead, mode stayed 自动;
    /// same trap in pbCard file rows / parse TextEditor).
    @ViewBuilder
    func pbGlassRow(cornerRadius: CGFloat = 20) -> some View {
        if PBTheme.isGlass {
            self
                .background(PBTheme.rowFill,
                            in: RoundedRectangle(
                                cornerRadius: cornerRadius,
                                style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .fill(PBTheme.glassSheen)
                        .allowsHitTesting(false))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .stroke(PBTheme.glassStroke,
                                lineWidth: 0.6)
                        .allowsHitTesting(false))
        } else {
            self
                .background(PBTheme.card,
                            in: RoundedRectangle(
                                cornerRadius: min(cornerRadius, 14),
                                style: .continuous))
        }
    }

    /// The app-wide card.
    func pbCard() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .pbGlassSurface()
    }

    /// Bar chrome (tab bar / navigation bar): NO bar material
    /// at all. A visible ultraThinMaterial nav bar painted a
    /// lighter blurred band across the top of every page with
    /// a hard seam where it ended and the page background
    /// began (v1.8.27 device screenshot: top blurred/
    /// transparent, lower two thirds blue-black). Hiding the
    /// bar background lets PBGlassBackground run unbroken
    /// from the status bar to the bottom edge — one uniform
    /// clear-glass page, bar and content the same surface.
    func pbGlassBar(_ placement: ToolbarPlacement) -> some View {
        self.toolbarBackground(.hidden, for: placement)
    }

    /// Bottom action/selection bar surface.
    @ViewBuilder
    func pbGlassBottomBar() -> some View {
        if PBTheme.isGlass {
            self
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(PBTheme.isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.16))
                        .frame(height: 0.5)
                }
        } else {
            self.background(.ultraThinMaterial)
        }
    }
}

/// Reusable glass card container (same styling as pbCard).
struct GlassCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content() }
            .pbCard()
    }
}

/// A sliding liquid-glass lens (tab bar selection, segmented
/// control, theme rows): ultra-thin material so the background
/// colour shows through, specular sheen on top, refractive rim
/// with an inner edge line, neutral shadow. Pair with
/// matchedGeometryEffect + a spring for the elastic travel;
/// the lens itself carries no tint of its own.
struct PBLiquidLens<S: Shape>: View {
    var shape: S
    /// Original theme: no material, a quiet accent wash instead.
    var originalFill: Color = PBTheme.accent.opacity(0.20)

    var body: some View {
        // Pure decoration (selection lens / toggle thumb):
        // never intercept taps meant for the control under it.
        Group {
        if PBTheme.isGlass {
            shape
                .fill(.ultraThinMaterial)
                .overlay(shape.fill(PBTheme.glassSheen))
                .overlay(shape.stroke(PBTheme.glassStroke,
                                      lineWidth: 0.6))
                .overlay(shape.stroke(
                    Color.white.opacity(
                        PBTheme.isLight ? 0.40 : 0.14),
                    lineWidth: 0.5).padding(1))
                .shadow(color: PBTheme.glassShadow,
                        radius: 10, y: 4)
        } else {
            shape.fill(originalFill)
                .overlay(shape.stroke(
                    Color.white.opacity(0.12), lineWidth: 0.6))
        }
        }
        .allowsHitTesting(false)
    }
}

/// Glass switch: translucent track, lens thumb that springs
/// across with a slight overshoot scale while travelling.
/// No Toggle exists in the app yet; this is the switch chrome
/// ready for the first one, matching the lens language.
struct PBGlassToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer()
            Capsule(style: .continuous)
                .fill(configuration.isOn
                      ? AnyShapeStyle(PBTheme.accent.opacity(0.55))
                      : AnyShapeStyle(.ultraThinMaterial))
                .overlay(Capsule(style: .continuous)
                    .fill(PBTheme.glassSheen))
                .overlay(Capsule(style: .continuous)
                    .stroke(PBTheme.glassStroke, lineWidth: 0.6))
                .frame(width: 52, height: 32)
                .overlay(alignment: configuration.isOn
                         ? .trailing : .leading) {
                    PBLiquidLens(shape: Circle())
                        .frame(width: 26, height: 26)
                        .padding(3)
                }
                .onTapGesture {
                    PBHaptics.tap()
                    withAnimation(.spring(response: 0.38,
                                          dampingFraction: 0.62)) {
                        configuration.isOn.toggle()
                    }
                }
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(configuration.isOn ? "开" : "关")
        }
    }
}

extension ToggleStyle where Self == PBGlassToggleStyle {
    static var pbGlass: PBGlassToggleStyle { .init() }
}
