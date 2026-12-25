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

extension View {
    func pbCard() -> some View {
        self
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PBTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
