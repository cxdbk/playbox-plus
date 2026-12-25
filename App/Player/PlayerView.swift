import MediaPlayer
import SwiftUI
import UIKit

/// Full-screen player (v1.4): system / VLC / mpv kernels behind one
/// control surface. Gestures: tap toggles controls, double-tap sides
/// seek ±10s, vertical drag left = brightness / right = volume,
/// horizontal drag = scrub with preview.
struct PlayerView: View {
    let url: URL
    var headers: [String: String] = [:]
    var title: String = ""

    @StateObject private var controller = PlayerController()
    @State private var preference = PlayerKernel.stored
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var scrubPreview: Double?
    @State private var hudText: String?
    @State private var screenshot: UIImage?
    @State private var showShare = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// iPad (regular width): roomier control bar, larger type.
    private var isRegular: Bool { sizeClass == .regular }
    private var barPadding: CGFloat { isRegular ? 32 : 18 }

    private var displayTitle: String {
        title.isEmpty ? url.lastPathComponent : title
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let backend = controller.backend {
                BackendView(backend: backend)
                    .ignoresSafeArea()
            }
            gestureLayer
            if controller.isBuffering, controller.errorText == nil {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
            }
            if let preview = scrubPreview {
                hud("\(timeText(preview)) / \(timeText(controller.duration))")
            } else if let hudText {
                hud(hudText)
            }
            if let error = controller.errorText {
                errorOverlay(error)
            } else if controlsVisible {
                controlsOverlay
            }
            if locked {
                VStack {
                    Spacer()
                    Button {
                        locked = false
                        controlsVisible = true
                        flashHUD("已解锁")
                    } label: {
                        Image(systemName: "lock.fill")
                            .font(.title2)
                            .padding(14)
                            .background(.black.opacity(0.45), in: Circle())
                            .foregroundStyle(.white)
                    }
                    .padding(.bottom, 28)
                    .accessibilityLabel("解锁")
                    .accessibilityIdentifier("player-unlock")
                }
            }
        }
        .navigationBarHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(!controlsVisible)
        .onAppear {
            if !isRegular { requestOrientation(.landscape) }
            controller.start(url: url, headers: headers,
                             title: displayTitle,
                             preference: preference)
            scheduleHideControls()
        }
        .onDisappear {
            controller.stop()
            if !isRegular { requestOrientation(.portrait) }
        }
        .background { keyboardShortcuts }
        .sheet(isPresented: $showShare) {
            if let screenshot {
                ShareSheet(items: [screenshot])
            }
        }
    }

    /// Hardware-keyboard shortcuts (iPad): space play/pause,
    /// ←/→ seek ±10s, ↑/↓ volume, F toggle controls, Esc exit.
    /// Hidden buttons carry the shortcuts; they never render.
    private var keyboardShortcuts: some View {
        Group {
            Button("") { if !locked { togglePlayWithHUD() } }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { if !locked { controller.seek(by: -10); flashHUD("-10 秒") } }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { if !locked { controller.seek(by: 10); flashHUD("+10 秒") } }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { adjustVolume(by: 0.05); flashHUD("音量 +") }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("") { adjustVolume(by: -0.05); flashHUD("音量 -") }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("") { controlsVisible.toggle() }
                .keyboardShortcut("f", modifiers: [])
            Button("") { dismiss() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .frame(width: 1, height: 1)
        .accessibilityHidden(true)
    }

    // MARK: Gestures

    private var gestureLayer: some View {
        GestureLayer(
            onSingleTap: {
                guard !locked else { return }
                controlsVisible.toggle()
                if controlsVisible { scheduleHideControls() }
            },
            onDoubleTap: { x in
                guard !locked else { return }
                let width = UIScreen.main.bounds.width
                if x < width / 3 {
                    controller.seek(by: -10)
                    flashHUD("-10 秒")
                } else if x > width * 2 / 3 {
                    controller.seek(by: 10)
                    flashHUD("+10 秒")
                } else {
                    togglePlayWithHUD()
                }
            },
            onDrag: { translation, startX, ended in
                guard !locked else { return }
                if ended {
                    if let preview = scrubPreview {
                        controller.seek(to: preview)
                    }
                    scrubPreview = nil
                    hudText = nil
                } else {
                    handleDrag(translation: translation, startX: startX)
                }
            })
    }

    private func handleDrag(translation: CGSize, startX: CGFloat) {
        let dx = translation.width
        let dy = translation.height
        if abs(dx) > abs(dy) * 1.4, controller.duration > 0 {
            // Horizontal: scrub, 1 screen width ≈ 120 seconds.
            let width = max(UIScreen.main.bounds.width, 1)
            let delta = Double(dx / width) * 120
            scrubPreview = min(max(controller.currentTime + delta, 0),
                               controller.duration)
        } else if abs(dy) > 24 {
            let height = max(UIScreen.main.bounds.height, 1)
            let fraction = -dy / height
            if startX < UIScreen.main.bounds.width / 2 {
                let level = min(max(
                    UIScreen.main.brightness + fraction * 0.02, 0), 1)
                UIScreen.main.brightness = level
                hudText = "亮度 \(Int(level * 100))%"
            } else {
                adjustVolume(by: Float(fraction * 0.02))
                hudText = "音量"
            }
        }
    }

    private func adjustVolume(by delta: Float) {
        let volumeView = MPVolumeView()
        if let slider = volumeView.subviews.compactMap(
            { $0 as? UISlider }).first {
            slider.value = min(max(slider.value + delta, 0), 1)
        }
    }

    // MARK: Overlays

    private var controlsOverlay: some View {
        VStack {
            HStack(spacing: 14) {
                Button { dismiss() } label: {
                    Image(systemName: "chevron.left")
                        .font(.headline)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("返回")
                .accessibilityIdentifier("player-back")
                Text(displayTitle)
                    .font(isRegular ? .title3.bold() : .headline)
                    .lineLimit(1)
                Spacer()
                kernelMenu
                moreMenu
            }
            .foregroundStyle(.white)
            .padding(.horizontal, barPadding)
            .padding(.top, isRegular ? 18 : 10)
            .pbContentWidth(PBLayout.playerBar)

            Spacer()

            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text(timeText(scrubPreview ?? controller.currentTime))
                        .font(.caption.monospacedDigit())
                    Slider(
                        value: Binding(
                            get: {
                                scrubPreview ?? controller.currentTime
                            },
                            set: { scrubPreview = $0 }),
                        in: 0...max(controller.duration, 1),
                        onEditingChanged: { editing in
                            if editing { PBHaptics.tap() }
                            if !editing, let preview = scrubPreview {
                                controller.seek(to: preview)
                                scrubPreview = nil
                            }
                        })
                    .tint(PBTheme.accent)
                    Text(timeText(controller.duration))
                        .font(.caption.monospacedDigit())
                }
                HStack(spacing: 26) {
                    Color.clear.frame(width: 48, height: 1)
                    Spacer()
                    Button { togglePlayWithHUD() } label: {
                        Image(systemName: controller.isPlaying
                              ? "pause.fill" : "play.fill")
                            .font(.system(size: isRegular ? 46 : 34))
                            .frame(width: 64, height: 56)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(controller.isPlaying ? "暂停" : "播放")
                    .accessibilityIdentifier("player-play-pause")
                    Spacer()
                    rateMenu
                        .frame(width: 48, alignment: .trailing)
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, barPadding)
            .padding(.bottom, isRegular ? 24 : 14)
            .pbContentWidth(PBLayout.playerBar)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.65)],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom))
        }
    }

    private var kernelMenu: some View {
        Menu {
            ForEach(PlayerKernel.allCases) { kernel in
                Button {
                    preference = kernel
                    PlayerKernel.stored = kernel
                    controller.switchKernel(kernel)
                    flashHUD("内核：\(kernel.label)")
                } label: {
                    Label(kernel.label,
                          systemImage: preference == kernel
                          ? "checkmark" : "circle")
                }
                .accessibilityIdentifier("player-kernel-\(kernel.rawValue)")
            }
        } label: {
            Text("内核 \(controller.kernel.label)")
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.white.opacity(0.18), in: Capsule())
        }
        .accessibilityIdentifier("player-kernel-menu")
    }

    private var rateMenu: some View {
        Menu {
            ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2, 3],
                    id: \.self) { rate in
                Button {
                    controller.setRate(rate)
                    flashHUD("倍速 \(String(format: "%g", rate))x")
                } label: {
                    Label("\(rate, specifier: "%g")x",
                          systemImage: controller.rate == rate
                          ? "checkmark" : "circle")
                }
            }
        } label: {
            Text("\(controller.rate, specifier: "%g")x")
                .font(.subheadline.bold())
                .frame(width: 48, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("倍速")
        .accessibilityIdentifier("player-rate-menu")
    }

    /// Secondary controls (screenshot / PiP / aspect / tracks / lock)
    /// folded into one menu so the top bar stays back+title+kernel.
    private var moreMenu: some View {
        Menu {
            Button { takeScreenshot() } label: {
                Label("截图", systemImage: "camera")
            }
            .accessibilityIdentifier("player-screenshot")
            if controller.kernel == .system {
                Button { startPiP() } label: {
                    Label("画中画", systemImage: "pip.enter")
                }
                .accessibilityIdentifier("player-pip")
            }
            Menu {
                ForEach(PlayerAspect.allCases) { aspect in
                    Button {
                        controller.setAspect(aspect)
                        flashHUD("画面比例：\(aspect.label)")
                    } label: {
                        Label(aspect.label,
                              systemImage: controller.aspect == aspect
                              ? "checkmark" : "circle")
                    }
                }
            } label: {
                Label("画面比例", systemImage: "aspectratio")
            }
            Menu {
                trackMenuContent
            } label: {
                Label("音轨/字幕", systemImage: "captions.bubble")
            }
            Button {
                locked = true
                controlsVisible = false
                flashHUD("已锁屏，点锁图标解锁")
            } label: {
                Label("锁屏", systemImage: "lock.open")
            }
            .accessibilityIdentifier("player-lock")
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.headline)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
        .accessibilityIdentifier("player-more-menu")
    }

    @ViewBuilder
    private var trackMenuContent: some View {
        let audio = controller.backend?.audioTracks() ?? []
        let subs = controller.backend?.subtitleTracks() ?? []
        if audio.isEmpty && subs.isEmpty {
            Text("无可选音轨/字幕")
        }
        if !audio.isEmpty {
            Section("音轨") {
                ForEach(audio) { track in
                    Button(track.name) {
                        controller.backend?
                            .selectAudioTrack(track.id)
                        flashHUD("音轨：\(track.name)")
                    }
                }
            }
        }
        if !subs.isEmpty {
            Section("字幕") {
                Button("关闭字幕") {
                    controller.backend?.selectSubtitleTrack(-1)
                    flashHUD("字幕已关闭")
                }
                ForEach(subs) { track in
                    Button(track.name) {
                        controller.backend?
                            .selectSubtitleTrack(track.id)
                        flashHUD("字幕：\(track.name)")
                    }
                }
            }
        }
    }

    private func errorOverlay(_ error: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text(error)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            HStack(spacing: 14) {
                Button("重试") {
                    controller.retry()
                    flashHUD("正在重试…")
                }
                .accessibilityIdentifier("player-retry")
                    .buttonStyle(.pbProminent())
                Menu("换内核") {
                    ForEach([PlayerKernel.system, .vlc, .mpv]) { kernel in
                        Button(kernel.label) {
                            preference = kernel
                            PlayerKernel.stored = kernel
                            controller.switchKernel(kernel)
                            flashHUD("内核：\(kernel.label)")
                        }
                    }
                }
                .buttonStyle(.pbBordered())
                Button("返回") { dismiss() }
                    .buttonStyle(.pbBordered())
            }
        }
        .padding(24)
        .background(.black.opacity(0.6),
                    in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 32)
    }

    private func hud(_ text: String) -> some View {
        Text(text)
            .font(.headline.monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.black.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Actions

    private func flashHUD(_ text: String) {
        hudText = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if hudText == text { hudText = nil }
        }
    }

    private func scheduleHideControls() {
        // Simulator self-test (--uitest-player): keep controls up
        // so the kernel menu assertion is deterministic instead
        // of racing the 4s auto-hide (CI run #18 failure).
        guard !ProcessInfo.processInfo.arguments
            .contains("--uitest-player") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if controller.isPlaying, !locked {
                controlsVisible = false
            }
        }
    }

    private func takeScreenshot() {
        guard let view = controller.backend?.view else {
            PBHaptics.warning()
            flashHUD("截图失败：画面还没准备好")
            return
        }
        let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
        let image = renderer.image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        screenshot = image
        // Keep a copy in Documents/Screenshots as well as sharing.
        if let data = image.pngData(),
           let docs = FileManager.default.urls(
               for: .documentDirectory, in: .userDomainMask).first {
            let dir = docs.appendingPathComponent("Screenshots")
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            let name = "shot-\(Int(Date().timeIntervalSince1970)).png"
            try? data.write(to: dir.appendingPathComponent(name))
        }
        PBHaptics.success()
        flashHUD("截图已保存")
        showShare = true
    }

    private func startPiP() {
        guard let pip = (controller.backend as? AVBackend)?
            .pipController, pip.isPictureInPicturePossible else {
            PBHaptics.warning()
            flashHUD("画中画暂不可用（仅系统内核且需系统支持）")
            return
        }
        pip.startPictureInPicture()
        flashHUD("正在进入画中画")
    }

    private func togglePlayWithHUD() {
        let wasPlaying = controller.isPlaying
        controller.togglePlay()
        flashHUD(wasPlaying ? "已暂停" : "播放中")
        scheduleHideControls()
    }

    private func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first
        else { return }
        scene.requestGeometryUpdate(
            .iOS(interfaceOrientations: mask)) { _ in }
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d",
                          total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

private struct BackendView: UIViewRepresentable {
    let backend: PlayerBackend
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        embed(backend.view, in: container)
        return container
    }
    /// v1.5.2 freeze fix: updateUIView used to be empty, so after
    /// a kernel switch / auto-fallback the screen kept showing
    /// the torn-down backend's view (black, frozen) while the new
    /// kernel played invisibly. Swap the embedded view whenever
    /// the backend instance changes.
    func updateUIView(_ uiView: UIView, context: Context) {
        guard uiView.subviews.first !== backend.view else { return }
        uiView.subviews.forEach { $0.removeFromSuperview() }
        embed(backend.view, in: uiView)
    }
    private func embed(_ view: UIView, in container: UIView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(
                equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(
                equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(
                equalTo: container.bottomAnchor),
        ])
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(
        context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items,
                                 applicationActivities: nil)
    }
    func updateUIViewController(
        _ vc: UIActivityViewController, context: Context) {}
}


/// UIKit gesture recognizers (single tap waits for double tap to
/// fail; pan for scrub/brightness/volume). Avoids iOS 17-only
/// SwiftUI tap-location APIs.
private struct GestureLayer: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGFloat) -> Void
    var onDrag: (CGSize, CGFloat, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let single = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.singleTap))
        let double = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let pan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.pan(_:)))
        view.addGestureRecognizer(single)
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject {
        var parent: GestureLayer
        private var panStartX: CGFloat = 0
        init(_ parent: GestureLayer) { self.parent = parent }

        @objc func singleTap() { parent.onSingleTap() }
        @objc func doubleTap(_ recognizer: UITapGestureRecognizer) {
            parent.onDoubleTap(
                recognizer.location(in: recognizer.view).x)
        }
        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            if recognizer.state == .began {
                panStartX = recognizer.location(in: view).x
            }
            let translation = recognizer.translation(in: view)
            let ended = recognizer.state == .ended
                || recognizer.state == .cancelled
            if abs(translation.x) > 24 || abs(translation.y) > 24
                || ended {
                parent.onDrag(
                    CGSize(width: translation.x, height: translation.y),
                    panStartX, ended)
            }
        }
    }
}
