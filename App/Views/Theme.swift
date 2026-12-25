import SwiftUI

/// PlayBox+ dark theme tokens (v1 UI is designed in-house for this build).
enum PBTheme {
    static let background = Color(red: 0.05, green: 0.06, blue: 0.09)
    static let card = Color(red: 0.11, green: 0.13, blue: 0.18)
    static let accent = Color(red: 0.20, green: 0.78, blue: 0.95)
    static let accentSecondary = Color(red: 0.55, green: 0.45, blue: 1.0)
}

/// iOS 16-compatible empty state (ContentUnavailableView is iOS 17+).
struct EmptyStateView: View {
    let title: String
    let systemImage: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 44))
                .foregroundStyle(PBTheme.accent)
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
        .background(PBTheme.background)
    }
}

/// Adaptive layout tokens (v1.5 iPad canvas): content never stretches
/// edge-to-edge on a big screen; columns cap at readable widths and
/// center. All decisions key off horizontalSizeClass, not device model,
/// so iPad split-screen narrow windows fall back to the phone layout.
enum PBLayout {
    /// Settings / task list / detail readable column.
    static let column: CGFloat = 820
    /// Home / parse wide canvas.
    static let wide: CGFloat = 1120
    /// Player control bar.
    static let playerBar: CGFloat = 1180
}

extension View {
    /// Cap width and center horizontally (no-op effect on phones,
    /// where the screen is narrower than the cap).
    func pbContentWidth(_ maxWidth: CGFloat) -> some View {
        self
            .frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }

    func pbCard() -> some View {
        self
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PBTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
