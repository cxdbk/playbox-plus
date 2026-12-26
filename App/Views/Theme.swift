import SwiftUI
import UIKit

/// v1.8.8 清透玻璃 (glassmorphism) + 原版深色双主题。
///
/// One component set, two style parameter sets: every surface in
/// the app goes through the modifiers in this file (pbCard /
/// pbGlassBackground / pbGlassBar / button styles in
/// Feedback.swift), and each modifier branches on the current
/// PBThemeStyle. Switching in 我的 therefore restyles the whole
/// app immediately; ContentView observes PBThemeStore and
/// rebuilds the shell on change so no view keeps stale chrome.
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
        }
    }

    private init() {
        // Assign through the Published wrapper's storage, not
        // the wrapped property: direct assignment in init goes
        // through the wrapper setter (and didSet) before the
        // object is fully initialized.
        _style = Published(
            initialValue: UserDefaults.standard
                .string(forKey: Self.key)
                .flatMap(PBThemeStyle.init(rawValue:)) ?? .glass)
    }
}

enum PBTheme {
    static var style: PBThemeStyle { PBThemeStore.shared.style }
    static var isGlass: Bool { style != .original }
    /// 跟随系统 + system light appearance. 玻璃/原版 are fixed
    /// dark regardless of the system setting.
    static var isLight: Bool {
        style == .system
            && UITraitCollection.current.userInterfaceStyle == .light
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
    /// Hairline highlight stroke on glass surfaces.
    static var glassStroke: LinearGradient {
        LinearGradient(
            colors: isLight
                ? [.white.opacity(0.95), .black.opacity(0.05)]
                : [.white.opacity(0.62), .white.opacity(0.10)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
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
            ZStack {
                LinearGradient(
                    colors: PBTheme.isLight
                        ? [
                            Color(red: 0.82, green: 0.90, blue: 0.99),
                            Color(red: 0.90, green: 0.92, blue: 0.98),
                            Color(red: 0.88, green: 0.84, blue: 0.97),
                        ]
                        : [
                            Color(red: 0.04, green: 0.07, blue: 0.14),
                            Color(red: 0.05, green: 0.05, blue: 0.10),
                            Color(red: 0.09, green: 0.05, blue: 0.14),
                        ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing)
                RadialGradient(
                    colors: [PBTheme.accent.opacity(PBTheme.isLight ? 0.46 : 0.44), .clear],
                    center: .topLeading,
                    startRadius: 0, endRadius: 420)
                RadialGradient(
                    colors: [PBTheme.accentSecondary.opacity(
                                PBTheme.isLight ? 0.42 : 0.38),
                             .clear],
                    center: .bottomTrailing,
                    startRadius: 0, endRadius: 460)
            }
            .ignoresSafeArea()
        } else {
            PBTheme.background.ignoresSafeArea()
        }
    }
}

/// iOS 16-compatible empty state (ContentUnavailableView is iOS 17+).
struct EmptyStateView: View {
    let title: String
    let systemImage: String
    let message: String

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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pbGlassBackground()
    }
}

/// Adaptive layout tokens (v1.5 iPad canvas).
enum PBLayout {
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
                        .fill(LinearGradient(
                            colors: [
                                Color.white.opacity(
                                    PBTheme.isLight ? 0.35 : 0.16),
                                Color.white.opacity(0.02),
                                Color.clear,
                            ],
                            startPoint: .top,
                            endPoint: .center)))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius,
                                     style: .continuous)
                        .stroke(PBTheme.glassStroke, lineWidth: 0.75))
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
                        .stroke(PBTheme.glassStroke,
                                lineWidth: 0.75))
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

    /// Translucent bar chrome (tab bar / navigation bar).
    @ViewBuilder
    func pbGlassBar(_ placement: ToolbarPlacement) -> some View {
        if PBTheme.isGlass {
            self
                .toolbarBackground(.ultraThinMaterial,
                                   for: placement)
                .toolbarBackground(.visible, for: placement)
        } else {
            self
        }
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
