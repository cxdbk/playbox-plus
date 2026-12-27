import SwiftUI
import UIKit

/// v1.5.1 button-feedback system.
///
/// User report: "有些按钮按了没有反馈". Audit found three causes:
/// async actions with no busy state, actions whose only effect was
/// off-screen/hidden text, and plain-styled buttons with no pressed
/// state. Every tappable control now gets, as applicable:
///  - pressed-state scale/opacity (PBFeedbackButtonStyle, installed
///    as the environment default in ContentView so no button is
///    missed, with bordered/prominent variants where the old style
///    carried meaning),
///  - a light haptic tick on press-down,
///  - busy spinner + disabled state for async actions (PBActionLabel),
///  - a toast or status-text change when the action finishes
///    (pbToast modifier / existing message rows).

enum PBHaptics {
    static func tap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func success() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    static func warning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}

struct PBFeedbackButtonStyle: ButtonStyle {
    enum Kind { case plain, bordered, prominent }
    var kind: Kind = .plain
    var color: Color = PBTheme.accent

    func makeBody(configuration: Configuration) -> some View {
        PressedLabel(configuration: configuration, kind: kind, color: color)
    }

    private struct PressedLabel: View {
        let configuration: Configuration
        let kind: Kind
        let color: Color
        @Environment(\.isEnabled) private var isEnabled
        // Button chrome is theme-dependent; without observing
        // the store a theme switch left every bordered/
        // prominent button in the old theme (the button's own
        // inputs don't change on a switch).
        @ObservedObject private var themeStore =
            PBThemeStore.shared

        var body: some View {
            // Plain kind must not override the label's own color
            // (accent tint, destructive red, player white).
            Group {
                if kind == .plain {
                    configuration.label
                } else {
                    configuration.label.foregroundStyle(foreground)
                }
            }
                .padding(.horizontal, kind == .plain ? 0 : 14)
                .padding(.vertical, kind == .plain ? 0 : 9)
                .background { buttonBackground }
                .opacity(opacity)
                .scaleEffect(configuration.isPressed && isEnabled ? 0.96 : 1)
                .contentShape(Rectangle())
                .animation(.easeOut(duration: 0.12),
                           value: configuration.isPressed)
                .onChange(of: configuration.isPressed) { pressed in
                    if pressed && isEnabled { PBHaptics.tap() }
                }
        }

        private var foreground: Color {
            switch kind {
            case .plain: return .primary
            case .bordered: return color
            case .prominent: return .white
            }
        }

        /// Glass buttons (v1.8.8): bordered = translucent fill +
        /// hairline highlight stroke; prominent = accent gradient
        /// + top highlight + soft shadow. Original theme keeps
        /// the flat fills. Plain kind has no chrome either way.
        @ViewBuilder
        private var buttonBackground: some View {
            let shape = RoundedRectangle(
                cornerRadius: themeStore.isGlass ? 18 : 10,
                style: .continuous)
            switch kind {
            case .plain:
                Color.clear
            case .bordered:
                if themeStore.isGlass {
                    shape.fill(color.opacity(
                        configuration.isPressed ? 0.26 : 0.10))
                        .overlay(shape.fill(PBTheme.glassSheen))
                        .overlay(shape.stroke(
                            PBTheme.glassStroke, lineWidth: 0.6))
                } else {
                    shape.fill(color.opacity(
                        configuration.isPressed ? 0.35 : 0.16))
                }
            case .prominent:
                if themeStore.isGlass {
                    shape.fill(LinearGradient(
                        colors: [color.opacity(
                                    configuration.isPressed ? 0.75 : 0.95),
                                 color.opacity(
                                    configuration.isPressed ? 0.55 : 0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing))
                        .overlay(shape.fill(PBTheme.glassSheen))
                        .overlay(shape.stroke(
                            PBTheme.glassStroke, lineWidth: 0.6))
                        .shadow(color: color.opacity(0.28),
                                radius: 16, y: 7)
                } else {
                    shape.fill(color.opacity(
                        configuration.isPressed ? 0.65 : 1))
                }
            }
        }

        private var opacity: Double {
            if !isEnabled { return 0.4 }
            return configuration.isPressed && kind == .plain ? 0.55 : 1
        }
    }
}

extension ButtonStyle where Self == PBFeedbackButtonStyle {
    /// Pressed scale/opacity + haptic, no chrome. Environment
    /// default for the whole app (ContentView).
    static var pbPlain: PBFeedbackButtonStyle { .init(kind: .plain) }
    static func pbBordered(_ color: Color = PBTheme.accent)
        -> PBFeedbackButtonStyle { .init(kind: .bordered, color: color) }
    static func pbProminent(_ color: Color = PBTheme.accent)
        -> PBFeedbackButtonStyle { .init(kind: .prominent, color: color) }
}

/// Button label that swaps to a spinner + busy text while its async
/// action runs, so a tap is acknowledged immediately and the button
/// (disabled by the caller while busy) cannot be double-fired.
struct PBActionLabel: View {
    let title: String
    let systemImage: String
    var busyTitle: String? = nil
    var isBusy: Bool = false

    var body: some View {
        if isBusy {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(busyTitle ?? "处理中…")
            }
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

/// Transient confirmation/failure banner. Set `toast` to show;
/// auto-dismisses. Identifier pb-toast lets UI tests assert that a
/// tap produced visible feedback.
struct PBToast: Equatable {
    let id = UUID()
    let text: String
    var systemImage: String = "checkmark.circle.fill"

    static func ok(_ text: String) -> PBToast { PBToast(text: text) }
    static func warn(_ text: String) -> PBToast {
        PBToast(text: text, systemImage: "exclamationmark.triangle.fill")
    }
}

private struct PBToastModifier: ViewModifier {
    @Binding var toast: PBToast?
    @ObservedObject private var themeStore = PBThemeStore.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let toast {
                    Label(toast.text, systemImage: toast.systemImage)
                        .font(.subheadline.bold())
                        .foregroundStyle(themeStore.isGlass
                                         ? Color.primary : .white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background {
                            if themeStore.isGlass {
                                Capsule().fill(.ultraThinMaterial)
                                    .overlay(Capsule().fill(
                                        PBTheme.glassSheen))
                                    .overlay(Capsule().stroke(
                                        PBTheme.glassStroke,
                                        lineWidth: 0.6))
                                    .shadow(
                                        color: PBTheme.glassShadow,
                                        radius: 12, y: 5)
                            } else {
                                Capsule().fill(.black.opacity(0.82))
                            }
                        }
                        .padding(.bottom, 24 + PBLayout.tabClearance)
                        .padding(.horizontal, 20)
                        .transition(.move(edge: .bottom)
                            .combined(with: .opacity))
                        .accessibilityIdentifier("pb-toast")
                        // Toast must never swallow taps meant for
                        // controls underneath it (segmented picker
                        // at the bottom of 我的, retry buttons).
                        .allowsHitTesting(false)
                        .task(id: toast.id) {
                            // UI tests on a slow simulator can take
                            // >2.4s for one accessibility snapshot;
                            // hold the toast so the assertion can
                            // observe it (Codemagic run: network-mode
                            // toast expired before XCUI saw it).
                            let hold: UInt64 = TaskStore.isUITest
                                ? 12_000_000_000 : 2_400_000_000
                            let shownID = toast.id
                            try? await Task.sleep(nanoseconds: hold)
                            // Replacing a toast cancels this task;
                            // Task.sleep then throws immediately and
                            // the cancelled task must NOT clear the
                            // new toast (CI run #40: 重新找源 toast
                            // was still up when 网络模式 replaced it,
                            // the cancelled timer nilled the new
                            // toast in the same instant, so it never
                            // appeared despite the segment switching).
                            guard !Task.isCancelled,
                                  self.toast?.id == shownID
                            else { return }
                            withAnimation { self.toast = nil }
                        }
                }
            }
            .animation(.easeOut(duration: 0.2), value: toast)
    }
}

extension View {
    func pbToast(_ toast: Binding<PBToast?>) -> some View {
        modifier(PBToastModifier(toast: toast))
    }
}
