import SwiftUI
import UIKit

/// v1.8.8 清透玻璃 (glassmorphism) + 原版深色双主题。
///
/// One component set, two style parameter sets: every surface in
/// the app goes through the modifiers in this file (pbCard /
/// pbGlassBackground / pbGlassBar / button styles in
/// Feedback.swift), and each modifier branches on the current
/// PBThemeStyle.
///
/// Restyle propagation (1.8.91 device bug: 主题切换不生效,
/// 切后台才生效): reading the PBTheme singleton inside a view
/// body creates NO SwiftUI dependency, and a parent re-running
/// its body does not re-run child bodies whose inputs are
/// unchanged — so ContentView observing PBThemeStore restyled
/// only the shell chrome, while every page/card/background
/// kept the old theme until some unrelated state change (or a
/// background/foreground cycle) forced a rebuild. The fix is
/// that each themed surface observes PBThemeStore ITSELF:
/// PBGlassBackground, the pbGlass* modifiers, PBLiquidLens,
/// the button/toast styles in Feedback.swift, and every page
/// that reads a theme-dependent token directly
/// (themeStore.rowFill / isLight) declare
/// `@ObservedObject PBThemeStore.shared`, so a switch — or a
/// system light/dark flip under 跟随系统 — invalidates exactly
/// those surfaces in place. It must NOT rebuild the shell via
/// .id: that destroyed every navigation stack (see
/// ContentView). The modifiers also keep ONE view structure
/// across themes (values change, branches don't), so content
/// identity/state inside a card survives the switch.
///
/// Performance rule (120Hz, user 2026-12-31 界面帧率低):
/// NO per-card Material blur anywhere in scrolling content —
/// pbCard sits inside scroll views, so its old
/// ultraThinMaterial + radius-22 shadow re-blurred every card
/// every frame and capped the UI well under ProMotion.
/// Cards/rows use translucent fill + sheen + hairline stroke
/// (same clear-glass read over PBGlassBackground); real blur
/// stays only on one-off chrome (toast, player bars, dock).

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
    /// never saw light and stayed dark on device. Fed from
    /// three paths, all gated to the system theme: the
    /// environment colorScheme onChange in ContentView,
    /// PBAppearanceProbe trait changes (live flip, incl.
    /// returning from background), and a window-trait re-read
    /// on switch-to-system / foreground.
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
        // UIKit trait changes must land on the main thread,
        // and a switch tapped in a List row must restyle
        // NOW, not on the next background/foreground cycle
        // (真机: 点击主题不立刻生效、切 App 才生效). Apply
        // synchronously, then re-assert next runloop: the
        // SwiftUI preferredColorScheme update for the same
        // switch lands after didSet and can otherwise leave
        // the window override in the pre-switch state.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.applyWindowOverride()
            }
            return
        }
        applyWindowOverrideNow()
        DispatchQueue.main.async { [weak self] in
            self?.applyWindowOverrideNow()
        }
    }

    private func applyWindowOverrideNow() {
        let override = PBTheme.windowOverride(for: style)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene
            else { continue }
            for window in windowScene.windows {
                if window.overrideUserInterfaceStyle
                    != override {
                    window.overrideUserInterfaceStyle = override
                }
                // Force the trait change through the whole
                // hierarchy in this runloop instead of
                // waiting for the next layout pass / scene
                // activation.
                window.rootViewController?.view
                    .setNeedsLayout()
                // No layoutIfNeeded here: forcing a
                // synchronous layout pass inside a
                // SwiftUI update (onAppear / theme
                // switch) can recurse into the view
                // graph and crash on iPadOS 16.
            }
        }
        if style == .system {
            syncSystemSchemeFromWindow()
        }
    }

    func syncSystemScheme(isLight: Bool) {
        if systemIsLight != isLight {
            systemIsLight = isLight
        }
    }

    /// Re-read the system appearance from the window trait
    /// collection. Only meaningful under 跟随系统: the override
    /// is .unspecified then, so the window trait IS the system
    /// appearance. Under a fixed-dark theme the trait is forced
    /// dark and must not overwrite the remembered system value.
    /// Called on switch-to-system, on foreground (a system
    /// flip can land while backgrounded, where the SwiftUI
    /// colorScheme onChange is not guaranteed to fire), and
    /// from PBAppearanceProbe on every trait change.
    func syncSystemSchemeFromWindow() {
        guard style == .system else { return }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene
            else { continue }
            for window in windowScene.windows {
                syncSystemScheme(
                    isLight: window.traitCollection
                        .userInterfaceStyle == .light)
                return
            }
        }
        // No window yet (very early launch): screen traits
        // are the system setting, unaffected by any override.
        syncSystemScheme(
            isLight: UIScreen.main.traitCollection
                .userInterfaceStyle == .light)
    }

    /// PBAppearanceProbe report. Ignored under fixed-dark
    /// themes (trait is forced dark, not the system value);
    /// under 跟随系统 this is the live system flip, foreground
    /// or on return from background.
    func noteWindowTraitStyle(
        _ traitStyle: UIUserInterfaceStyle) {
        guard style == .system, traitStyle != .unspecified
        else { return }
        syncSystemScheme(isLight: traitStyle == .light)
    }

    /// Theme-dependent tokens bound to this store, so a view
    /// reading them through its @ObservedObject gets both the
    /// value and the invalidation dependency. (Reading the
    /// PBTheme.* statics alone creates no dependency.)
    var isGlass: Bool { PBTheme.resolvedIsGlass(style) }
    var isLight: Bool {
        PBTheme.resolvedIsLight(
            style, systemIsLight: systemIsLight)
    }
    var rowFill: Color {
        PBTheme.rowFill(
            style: style, systemIsLight: systemIsLight)
    }
}

/// Full clear-glass list-row background （我的页）: a sheen
/// gradient strong enough to read as translucent glass over
/// the page gradient. The plain rowFill (white 4.5% in dark
/// glass) over the dark gradient rendered as near-black
/// grouped bars on device — "栏背景黑的没清透玻璃".
/// A View (listRowBackground takes a View, not a
/// ShapeStyle) observing the store itself, so rows restyle
/// in place the moment the theme switches, even if the
/// parent list body is skipped.
struct PBGlassRowBackground: View {
    @ObservedObject private var themeStore = PBThemeStore.shared

    var body: some View {
        Rectangle().fill(PBTheme.glassRowBackground(
            style: themeStore.style,
            systemIsLight: themeStore.systemIsLight))
    }
}

enum PBTheme {
    static var style: PBThemeStyle { PBThemeStore.shared.style }
    static var isGlass: Bool { resolvedIsGlass(style) }
    /// 跟随系统 + system light appearance. 玻璃/原版 are fixed
    /// dark regardless of the system setting.
    static var isLight: Bool {
        resolvedIsLight(
            style,
            systemIsLight: PBThemeStore.shared.systemIsLight)
    }

    // Pure resolvers (unit-tested in ThemeTests): the whole
    // theme decision in one place, no singleton reads.
    static func resolvedIsGlass(
        _ style: PBThemeStyle) -> Bool {
        style != .original
    }
    static func resolvedIsLight(
        _ style: PBThemeStyle,
        systemIsLight: Bool) -> Bool {
        style == .system && systemIsLight
    }
    /// Window override per theme: fixed-dark themes pin dark;
    /// 跟随系统 clears the override so the window follows the
    /// system appearance live.
    static func windowOverride(
        for style: PBThemeStyle) -> UIUserInterfaceStyle {
        style == .system ? .unspecified : .dark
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
        rowFill(style: style,
                systemIsLight:
                    PBThemeStore.shared.systemIsLight)
    }
    static func rowFill(
        style: PBThemeStyle,
        systemIsLight: Bool) -> Color {
        if !resolvedIsGlass(style) { return card }
        return resolvedIsLight(
            style, systemIsLight: systemIsLight)
            ? Color.white.opacity(0.36)
            : Color.white.opacity(0.045)
    }
    /// Clear-glass list-row background (see
    /// PBGlassRowBackground): sheen gradient,
    /// no blur, so the page gradient/glow shows through
    /// instead of a black grouped bar. Original theme
    /// keeps its solid card colour.
    static func glassRowBackground(
        style: PBThemeStyle,
        systemIsLight: Bool) -> AnyShapeStyle {
        guard resolvedIsGlass(style) else {
            return AnyShapeStyle(card)
        }
        if resolvedIsLight(style, systemIsLight: systemIsLight) {
            return AnyShapeStyle(LinearGradient(
                colors: [
                    Color.white.opacity(0.58),
                    Color.white.opacity(0.34),
                ],
                startPoint: .top, endPoint: .bottom))
        }
        return AnyShapeStyle(LinearGradient(
            colors: [
                Color.white.opacity(0.16),
                Color.white.opacity(0.07),
            ],
            startPoint: .top, endPoint: .bottom))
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
    // Observes the store itself: as a background-closure view
    // with no inputs, SwiftUI otherwise skips its body when
    // the page re-runs, leaving the old theme's background
    // behind freshly restyled cards.
    @ObservedObject private var themeStore = PBThemeStore.shared

    var body: some View {
        if themeStore.isGlass {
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
                        colors: themeStore.isLight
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
                         opacity: themeStore.isLight ? 0.22 : 0.20,
                         center: CGPoint(x: w * 0.15, y: h * 0.08),
                         radius: r * 0.75)
                    glow(PBTheme.accentSecondary,
                         opacity: themeStore.isLight ? 0.18 : 0.16,
                         center: CGPoint(x: w * 0.92, y: h * 0.38),
                         radius: r * 0.70)
                    // Two glows total (was four fullscreen
                    // radial gradients = 4x overdraw on every
                    // page, stacked pages included; 120Hz).
                    glow(PBTheme.accentSecondary,
                         opacity: themeStore.isLight ? 0.20 : 0.17,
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
    /// flat in original). PBGlassBackground observes the theme
    /// store itself, so it restyles in place on a switch.
    func pbGlassBackground() -> some View {
        background { PBGlassBackground() }
    }

    /// Clear-glass list: no black grouped cards — rows are
    /// translucent over the gradient background, sheets too.
    func pbGlassList() -> some View {
        modifier(PBGlassListModifier())
    }

    /// Static glass surface: real Material blur + highlight
    /// stroke + soft shadow. Original: solid card fill.
    func pbGlassSurface(cornerRadius: CGFloat = PBTheme.cornerRadius)
        -> some View
    {
        modifier(PBGlassSurfaceModifier(
            cornerRadius: cornerRadius))
    }

    /// Scrolling-row glass approximation: translucent fill +
    /// hairline stroke, no blur, so long lists/grids stay smooth.
    func pbGlassRow(cornerRadius: CGFloat = 20) -> some View {
        modifier(PBGlassRowModifier(cornerRadius: cornerRadius))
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
    func pbGlassBottomBar() -> some View {
        modifier(PBGlassBottomBarModifier())
    }
}

/// Clear stand-in for the glass gradients in the original
/// theme: same type, invisible, so the modifier structure
/// (and therefore content identity) never branches.
private let pbClearGradient = LinearGradient(
    colors: [.clear], startPoint: .top, endPoint: .bottom)

/// Themed surfaces are real ViewModifiers observing
/// PBThemeStore: a theme switch (or system flip under
/// 跟随系统) re-runs ONLY the modifier body, restyling the
/// surface around the existing content — navigation stacks,
/// scroll position and @State inside the content are
/// untouched. One structure for both themes (original =
/// solid fill + clear overlays + no shadow): an if/else
/// branch would move content between _ConditionalContent
/// branches and reset its state on every switch.
/// Decorative overlays must not hit-test: a filled sheen
/// shape over a container swallows taps meant for controls
/// inside (run #56: network-mode segments inside pbGlassRow
/// were dead, mode stayed 自动; same trap in pbCard file
/// rows / parse TextEditor).
private struct PBGlassListModifier: ViewModifier {
    @ObservedObject private var themeStore = PBThemeStore.shared

    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .listRowBackground(PBGlassRowBackground())
            .background { PBGlassBackground() }
            .pbPresentationBackground()
    }
}

private extension View {
    /// presentationBackground is iOS 16.4+; deployment
    /// target is 16.0 (CI #126). The branch is per-OS
    /// version only, so identity never flips at runtime.
    @ViewBuilder
    func pbPresentationBackground() -> some View {
        if #available(iOS 16.4, *) {
            self.presentationBackground(.ultraThinMaterial)
        } else {
            self
        }
    }
}

private struct PBGlassSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat
    @ObservedObject private var themeStore = PBThemeStore.shared

    func body(content: Content) -> some View {
        let glass = themeStore.isGlass
        let shape = RoundedRectangle(
            cornerRadius: glass ? cornerRadius
                : min(cornerRadius, 14),
            style: .continuous)
        return content
            // Clear glass without blur (120Hz): translucent
            // fill lets the background glow show through, a
            // specular sheen across the top edge, a finer
            // brighter rim. Fill is a plain Color — the GPU
            // composites it in the same pass as the scroll.
            .background(
                glass ? themeStore.rowFill
                    : PBTheme.card,
                in: shape)
            .overlay(
                shape
                    .fill(glass ? PBTheme.glassSheen
                          : pbClearGradient)
                    .allowsHitTesting(false))
            .overlay(
                shape
                    .stroke(glass ? PBTheme.glassStroke
                            : pbClearGradient, lineWidth: 0.6)
                    .allowsHitTesting(false))
            // Inner refraction line, inset 1pt: the second
            // edge light bends through, sells the thickness.
            .overlay(
                RoundedRectangle(
                    cornerRadius: max(
                        (glass ? cornerRadius
                         : min(cornerRadius, 14)) - 1, 0),
                    style: .continuous)
                    .stroke(Color.white.opacity(
                        glass
                            ? (themeStore.isLight ? 0.35 : 0.10)
                            : 0),
                            lineWidth: 0.5)
                    .padding(1)
                    .allowsHitTesting(false))
            // Small shadow only: a radius-22 shadow forces an
            // offscreen pass per card while scrolling.
            .shadow(color: glass ? PBTheme.glassShadow : .clear,
                    radius: glass ? 8 : 0, y: glass ? 4 : 0)
    }
}

private struct PBGlassRowModifier: ViewModifier {
    var cornerRadius: CGFloat
    @ObservedObject private var themeStore = PBThemeStore.shared

    func body(content: Content) -> some View {
        let glass = themeStore.isGlass
        let shape = RoundedRectangle(
            cornerRadius: glass ? cornerRadius
                : min(cornerRadius, 14),
            style: .continuous)
        return content
            .background(glass ? themeStore.rowFill
                        : PBTheme.card,
                        in: shape)
            .overlay(
                shape
                    .fill(glass ? PBTheme.glassSheen
                          : pbClearGradient)
                    .allowsHitTesting(false))
            .overlay(
                shape
                    .stroke(glass ? PBTheme.glassStroke
                            : pbClearGradient, lineWidth: 0.6)
                    .allowsHitTesting(false))
    }
}

private struct PBGlassBottomBarModifier: ViewModifier {
    @ObservedObject private var themeStore = PBThemeStore.shared

    func body(content: Content) -> some View {
        content
            .background(.ultraThinMaterial)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(themeStore.isGlass
                          ? (themeStore.isLight
                             ? Color.black.opacity(0.10)
                             : Color.white.opacity(0.16))
                          : Color.clear)
                    .frame(height: 0.5)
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
    // Observes the store itself (inputs don't change on a
    // theme switch, so the parent re-running would skip it).
    // One structure both themes, values only — matchedGeometry
    // identity for the sliding lens is preserved.
    @ObservedObject private var themeStore = PBThemeStore.shared

    var body: some View {
        let glass = themeStore.isGlass
        // Pure decoration (selection lens / toggle thumb):
        // never intercept taps meant for the control under it.
        return shape
            .fill(glass ? AnyShapeStyle(.ultraThinMaterial)
                  : AnyShapeStyle(originalFill))
            .overlay(shape.fill(
                glass ? PBTheme.glassSheen : pbClearGradient))
            .overlay(shape.stroke(
                glass ? PBTheme.glassStroke
                    : LinearGradient(
                        colors: [.white.opacity(0.12)],
                        startPoint: .top, endPoint: .bottom),
                lineWidth: 0.6))
            .overlay(shape.stroke(
                Color.white.opacity(
                    glass
                        ? (themeStore.isLight ? 0.40 : 0.14)
                        : 0),
                lineWidth: 0.5).padding(1))
            .shadow(color: glass ? PBTheme.glassShadow : .clear,
                    radius: glass ? 10 : 0, y: glass ? 4 : 0)
            .allowsHitTesting(false)
    }
}

/// Glass switch: translucent track, lens thumb that springs
/// across with a slight overshoot scale while travelling.
/// No Toggle exists in the app yet; this is the switch chrome
/// ready for the first one, matching the lens language.
struct PBGlassToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        // Inner View so the chrome can observe the theme
        // store (a ToggleStyle body only re-runs with its
        // Toggle, which knows nothing about the theme).
        PBGlassToggle(configuration: configuration)
    }

    private struct PBGlassToggle: View {
        let configuration: Configuration
        @ObservedObject private var themeStore =
            PBThemeStore.shared

        var body: some View {
            // Dependency read: sheen/stroke tokens below are
            // light/dark dependent under 跟随系统.
            _ = themeStore.isLight
            return HStack {
                configuration.label
                Spacer()
                Capsule(style: .continuous)
                    .fill(configuration.isOn
                          ? AnyShapeStyle(
                              PBTheme.accent.opacity(0.55))
                          : AnyShapeStyle(.ultraThinMaterial))
                    .overlay(Capsule(style: .continuous)
                        .fill(PBTheme.glassSheen))
                    .overlay(Capsule(style: .continuous)
                        .stroke(PBTheme.glassStroke,
                                lineWidth: 0.6))
                    .frame(width: 52, height: 32)
                    .overlay(alignment: configuration.isOn
                             ? .trailing : .leading) {
                        PBLiquidLens(shape: Circle())
                            .frame(width: 26, height: 26)
                            .padding(3)
                    }
                    .onTapGesture {
                        PBHaptics.tap()
                        withAnimation(.spring(
                            response: 0.38,
                            dampingFraction: 0.62)) {
                            configuration.isOn.toggle()
                        }
                    }
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityValue(
                        configuration.isOn ? "开" : "关")
            }
        }
    }
}

extension ToggleStyle where Self == PBGlassToggleStyle {
    static var pbGlass: PBGlassToggleStyle { .init() }
}

/// Live system-appearance bridge for 跟随系统 (跟随系统没和
/// 系统深色联动): a transparent, non-interactive UIKit view
/// at the app root reporting every window trait flip to the
/// theme store. SwiftUI's environment colorScheme onChange
/// in ContentView is the other path, but a flip landing
/// while the app is backgrounded is not guaranteed to
/// deliver onChange on return; traitCollectionDidChange is.
/// Reports are ignored under fixed-dark themes (trait is
/// forced dark there), see PBThemeStore.noteWindowTraitStyle.
struct PBAppearanceProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView {
        ProbeView()
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        // The app root observes the theme store, so a switch
        // to 跟随系统 re-runs this: report the trait as it
        // stands now; traitCollectionDidChange follows with
        // the settled value if the override removal lands a
        // runloop later.
        uiView.report()
    }

    final class ProbeView: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            isOpaque = false
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            isOpaque = false
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func traitCollectionDidChange(
            _ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(
                previousTraitCollection)
            if previousTraitCollection?.userInterfaceStyle
                != traitCollection.userInterfaceStyle {
                report()
            }
        }

        func report() {
            PBThemeStore.shared.noteWindowTraitStyle(
                traitCollection.userInterfaceStyle)
        }
    }
}
