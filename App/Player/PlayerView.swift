import Combine
import AVFoundation
import MediaPlayer
import SwiftUI
import UIKit

/// Full-screen player (v1.6 UI redo): system / VLC / mpv kernels
/// behind one glass control surface, modelled on Infuse /
/// nPlayer / Bilibili. Top bar: back + title + kernel + more.
/// Bottom bar: play, times, custom progress (buffered + scrub
/// thumb), rate, aspect cycle, fullscreen toggle.
/// Gestures: tap toggles controls, double-tap sides seek ±10s
/// (centre = play/pause) with ripple HUD, left-half vertical
/// drag = brightness, right-half = volume (side indicator +
/// percent), horizontal drag = scrub with preview.
///
/// v1.6 gesture fixes (user device report: brightness/volume
/// drags "not implemented"): the old code (1) set volume through
/// a throwaway MPVolumeView that was never in the view
/// hierarchy, so the slider changed nothing; (2) applied the
/// pan's *cumulative* translation scaled by 0.02 on every event,
/// so brightness crawled; (3) the controls overlay was a
/// full-screen VStack that swallowed touches. Now drags are
/// anchored to the value at drag start, volume goes through an
/// embedded MPVolumeView, and the bars only cover their own
/// strips so the middle of the screen always receives gestures.
private enum PlayerPanel: Equatable {
    case kernel, rate, more
}

struct PlayerView: View {
    /// Nil while a cloud signed URL is still being fetched: the
    /// player opens *immediately* on tap with a loading stage
    /// instead of leaving the user on the file list for seconds
    /// (v1.8 slow-start fix).
    let url: URL?
    var headers: [String: String] = [:]
    var title: String = ""
    var resolveURL: (() async throws
        -> (url: URL, headers: [String: String]))?
    /// Episode playlist (选集播放): prev/next buttons,
    /// auto-advance on finish, vertical swipe in portrait
    /// short-drama mode. Empty for single videos.
    var episodes: [Episode] = []
    var resolveEpisode: ((Episode) async throws -> URL)?

    init(url: URL, headers: [String: String] = [:],
         title: String = "") {
        self.url = url
        self.headers = headers
        self.title = title
        self.resolveURL = nil
        _resolving = State(initialValue: false)
    }

    init(title: String,
         resolve: @escaping () async throws
            -> (url: URL, headers: [String: String])) {
        self.url = nil
        self.title = title
        self.resolveURL = resolve
        // Loading stage from the very first frame (CI run #28:
        // resolving only flipped in onAppear, after backend
        // prepare, so the loading stage could miss its window
        // entirely on a slow simulator — and on device the user
        // saw a buffering spinner instead of 获取地址).
        _resolving = State(initialValue: true)
    }

    init(cloudItem item: CloudPlayItem) {
        self.url = item.url
        self.headers = item.headers
        self.title = item.title
        self.resolveURL = item.resolve
        _resolving = State(initialValue: item.resolve != nil)
    }

    @StateObject private var controller = PlayerController()
    @State private var preference = PlayerKernel.stored
    @State private var controlsVisible = true
    @State private var locked = false
    @State private var scrubPreview: Double?
    @State private var hudText: String?
    @State private var hudGeneration = 0
    @State private var hideGeneration = 0
    @State private var levelHUD: LevelHUD?
    /// Bumped every time the level HUD is (re)set, so a clear
    /// timer scheduled by an earlier drag cannot wipe a newer
    /// HUD (CI run #26: the brightness drag's 3s clear fired
    /// after the volume drag ended and removed the volume HUD
    /// before XCUI's first snapshot landed).
    @State private var levelHUDGeneration = 0
    @State private var lastObservedVolume: Float?
    @State private var seekFlash: SeekFlash?
    @State private var isLandscape = false
    /// Fullscreen state machine (v1.8 freeze fix): `isLandscape`
    /// is synced from the *scene's* interface orientation, never
    /// blindly toggled; `rotating` debounces taps while a geometry
    /// update is in flight; iPad uses `immersive` (hide bars)
    /// instead of rotating at all.
    @State private var rotating = false
    /// Bumped per fullscreen tap; a stale geometry-update
    /// completion (or the debounce fallback) from an earlier tap
    /// must not clear a newer tap's state.
    @State private var rotationGeneration = 0
    /// Manual fullscreen pin (v1.8.28): after a fullscreen tap
    /// the orientation mask stays pinned to the target until
    /// the *device* is physically rotated to that family.
    /// Before, the pin released 1.2s after the tap back to
    /// allButUpsideDown auto-rotate, so tapping 退出全屏 while
    /// still holding the phone landscape rotated to portrait
    /// and immediately snapped back to landscape following
    /// the device — "退出全屏失败" on device. Once the device
    /// aligns with the pin, auto-rotate resumes.
    @State private var manualPinLandscape: Bool?
    @State private var immersive = false
    @State private var resolving = false
    @State private var resolveError: String?
    @State private var resolveTask: Task<Void, Never>?
    /// Cached track lists: querying mediaSelectionGroup on every
    /// body render (poll publishes 2x/s) can synchronously wait
    /// on a remote asset and stall the main thread.
    @State private var cachedAudioTracks: [PlayerTrack] = []
    @State private var cachedSubtitleTracks: [PlayerTrack] = []
    /// Which custom glass panel is open (kernel / rate / more).
    /// SwiftUI Menu was dropped for these (CI runs #43-#45):
    /// presented menu items duplicate their accessibility
    /// identifier with a hidden zero-frame copy, so taps and
    /// hittability checks resolved to the dead copy — and on
    /// device the nested 音轨/字幕 submenu was fiddly. A plain
    /// overlay panel has one copy of every row.
    @State private var openPanel: PlayerPanel?
    @State private var panelHighlight: Int?
    @State private var screenshot: UIImage?
    @State private var showShare = false
    @State private var showSubtitles = false
    @State private var showDanmaku = false
    @State private var danmakuTask: Task<Void, Never>?
    @State private var dragAnchor: DragAnchor?
    @State private var episodeIndex = 0
    @State private var episodeTitle = ""
    @State private var boostRate: Float?
    /// VR转2D: single-eye crop of a side-by-side / top-bottom
    /// VR frame, applied as one affine transform on the
    /// backend view (see VRMath / BackendContainerView), so
    /// AVPlayerLayer, the VLC drawable and mpv's Metal view
    /// all behave the same. Upper-half drag pans the crop
    /// window, lower-half drag keeps scrub/brightness/volume,
    /// pinch zooms. Off = identity transform, fully restored.
    @State private var vrEnabled = false
    @State private var vrLayout: VRLayout = .sideBySide
    @State private var vrZoom: CGFloat = 1
    @State private var vrPanOffset: CGSize = .zero
    /// Zoom captured when the pinch began (scale is relative
    /// to pinch start); non-nil also marks "pinching" so taps
    /// and long-press boost stay out of the way.
    @State private var vrPinchAnchorZoom: CGFloat?
    /// A pan that was in flight when a pinch took over must
    /// not resume afterwards: its cumulative translation
    /// would jump the crop window / scrub position.
    @State private var vrSuppressDrag = false
    @State private var autoAdvancedFrom = -1
    @State private var subtitleTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    // Pad only: a Max/Plus iPhone in landscape is regular
    // width, and treating it as iPad made fullscreen mean
    // immersive-hide-bars instead of rotate (and, with the
    // old ContentView size-class branch, dismissed the
    // player entirely on rotate, v1.8.18 device report).
    private var isRegular: Bool {
        // Idiom only (v1.8.67): requiring regular size
        // class made iPad in a compact-width cover fall
        // into the phone paths — short-drama vertical
        // swipe ate the left brightness drag, and
        // fullscreen went down the orientation-pin path
        // so 退出全屏 did nothing. iPad is always iPad;
        // bar padding still follows size class below.
        UIDevice.current.userInterfaceIdiom == .pad
    }
    @State private var lastFullscreenTap = Date.distantPast
    private var barPadding: CGFloat {
        sizeClass == .regular ? 32 : 16
    }

    private var displayTitle: String {
        if !episodeTitle.isEmpty { return episodeTitle }
        return title.isEmpty
            ? (url?.lastPathComponent ?? "") : title
    }
    private var hasPrevEpisode: Bool {
        episodeIndex > 0
    }
    private var hasNextEpisode: Bool {
        episodeIndex + 1 < episodes.count
    }
    /// Portrait + playlist = short-drama mode: fill screen,
    /// vertical swipe switches episode.
    private var shortDramaMode: Bool {
        episodes.count > 1 && !isLandscape && !isRegular
    }

    private var effectiveFullscreen: Bool {
        isRegular ? immersive : isLandscape
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Incoming kernel loads underneath the retained
            // last frame during a switch (needs a window for
            // VLC/mpv vout), then swaps in with picture.
            if let incoming = controller.incomingBackend {
                BackendView(backend: incoming, hasPicture: false,
                            vrEnabled: vrEnabled,
                            vrLayout: vrLayout,
                            vrZoom: vrZoom, vrPan: vrPanOffset,
                            videoSize: controller.videoInfo?.size,
                            aspect: controller.aspect)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .ignoresSafeArea()
            }
            if let backend = controller.backend {
                BackendView(backend: backend,
                            hasPicture: controller.hasVideoOutput,
                            vrEnabled: vrEnabled,
                            vrLayout: vrLayout,
                            vrZoom: vrZoom, vrPan: vrPanOffset,
                            videoSize: controller.videoInfo?.size,
                            aspect: controller.aspect)
                    .frame(maxWidth: .infinity,
                           maxHeight: .infinity)
                    .ignoresSafeArea()
            }
            gestureLayer
            // Embedded (invisible) volume view: the system-volume
            // slider only works while in the hierarchy.
            VolumeSliderHost()
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
            if resolving {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.4)
                    Text("正在获取播放地址…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("正在获取播放地址")
                .accessibilityIdentifier("player-loading")
            } else if controller.isSwitchingKernel {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.4)
                    Text("正在切换内核：\(controller.switchingToLabel)…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(20)
                .background(.black.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: 18))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("player-switching")
            } else if controller.isBuffering,
                      controller.errorText == nil {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.4)
                    Text("正在缓冲…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("player-buffering")
            }
            if let seekFlash {
                seekRipple(seekFlash)
            }
            if let preview = scrubPreview {
                hud("\(timeText(preview)) / \(timeText(controller.duration))")
            } else if let hudText {
                hud(hudText)
            }
            if boostRate != nil {
                Text("2x 倍速播放中")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial,
                                in: Capsule())
                    .accessibilityLabel("2x 倍速播放中")
                    .accessibilityIdentifier("player-boost")
            }
            if let error = resolveError ?? controller.errorText {
                errorOverlay(error)
            }
            // Back must stay visible/tappable while resolving and
            // on the error overlay (CI runs #28/#29: kernel menu
            // was found, then player-back vanished — the error
            // overlay replaced both bars, and the auto-hide timer
            // could also fire mid-resolve). Top bar therefore
            // shows whenever resolving/error, regardless of the
            // auto-hide state; bottom bar follows controlsVisible.
            // Bars are overlays sized to their own strips (see
            // .overlay modifiers below), not full-screen
            // VStack+Spacer stacks: the old bottom bar's Spacer
            // covered the whole screen above the top bar in the
            // ZStack, swallowing taps meant for the back button
            // and the gesture layer.
        }
        .overlay(alignment: .top) {
            if !locked,
               controlsVisible || resolving
                || resolveError != nil
                || controller.errorText != nil {
                topBar
            }
        }
        // Realtime level tip pinned to the top as an overlay
        // (v1.8.64): inside the ZStack it could sit behind the
        // bars / centred, so volume-key changes showed nothing
        // at the top on device.
        .overlay(alignment: .top) {
            if let levelHUD {
                levelIndicator(levelHUD)
            }
        }
        // v1.8.65: net speed is not resident — it shows and
        // hides together with the controls (tap screen).
        .overlay(alignment: .topLeading) {
            if !locked, controlsVisible {
                VStack(alignment: .leading, spacing: 6) {
                    netSpeedCapsule
                    videoInfoCapsule
                }
                .padding(.leading, barPadding)
                .padding(.top, isRegular ? 76 : 64)
            }
        }
        .overlay(alignment: .bottom) {
            // Keep the bottom bar on a kernel error too
            // (CI #121): hiding it removed rate/aspect/
            // fullscreen exactly when the user needs a way
            // out, and after switching back to a working
            // kernel the bar only returned once the new
            // backend produced picture. The error card is
            // centred, the bar is its own bottom strip.
            if controlsVisible, !locked,
               resolveError == nil {
                bottomBar
            }
        }
        // v1.8.31 external subtitle overlay (all kernels),
        // sits above the bottom bar when controls show.
        .overlay(alignment: .bottom) {
            SubtitleOverlay(currentTime: controller.currentTime)
                .padding(.bottom, controlsVisible ? 118 : 36)
        }
        .overlay {
            DanmakuOverlay(
                currentTime: controller.currentTime)
        }
        .overlay {
            if let openPanel, !locked {
                panelOverlay(openPanel)
            }
        }
        // v1.8.57: lock button on the left edge of the video
        // (was buried in the more panel; unlock was bottom
        // centre). Visible with controls, and stays as the
        // unlock affordance while locked. Declared after the
        // every other overlay, panel included (CI #117 lock
        // never hittable; CI #118 coordinate taps on it only
        // toggled controls via the gesture layer, i.e. the
        // button never received the touch). Topmost + the
        // gesture layer rejecting touches in the lock zone
        // (see GestureLayer.lockZoneActive) makes the tap
        // land on the button itself.
        .overlay(alignment: .leading) {
            if controlsVisible || locked {
                glassButton(
                    systemImage: locked ? "lock.fill" : "lock.open",
                    size: 48) {
                    if locked {
                        locked = false
                        controlsVisible = true
                        flashHUD("已解锁")
                        scheduleHideControls()
                    } else {
                        locked = true
                        controlsVisible = false
                        flashHUD("已锁屏，点左侧锁图标解锁")
                    }
                }
                .accessibilityLabel(locked ? "解锁" : "锁屏")
                .accessibilityIdentifier(
                    locked ? "player-unlock" : "player-lock")
                .padding(.leading, barPadding)
                .allowsHitTesting(true)
            }
        }
        .preferredColorScheme(.dark)
        .navigationBarHidden(true)
        .toolbar(.hidden, for: .tabBar)
        .statusBarHidden(!controlsVisible)
        // Physical volume keys: MPVolumeView suppresses the
        // system HUD, so observe outputVolume and show our
        // top tip instead (v1.8.64; previously nothing showed).
        .onReceive(AVAudioSession.sharedInstance()
            .publisher(for: \.outputVolume)) { volume in
            defer { lastObservedVolume = volume }
            guard let last = lastObservedVolume,
                  abs(volume - last) > 0.001 else { return }
            showLevelHUD(kind: .volume, value: CGFloat(volume))
        }
        .onAppear {
            // Keep the screen awake while on the player page
            // (v1.8.72: 进入播放页自己熄屏了); restored on exit.
            UIApplication.shared.isIdleTimerDisabled = true
            // v1.8: do NOT force landscape on open. The old code
            // rotated to landscape and set isLandscape=true
            // unconditionally, so the first fullscreen tap
            // "exited" to portrait and the second tap raced a
            // geometry update against the fullScreenCover and
            // froze (user device report). Open in the current
            // orientation; the button enters landscape.
            isLandscape = currentInterfaceOrientation.isLandscape
            if let url,
               let index = episodes.firstIndex(where: {
                   $0.url == url.absoluteString
               }) {
                episodeIndex = index
            }
            // Aspect default per content, not persisted
            // (v1.8.66 device report: 已下载界面点视频播放
            // 画面比例不对偏左 — short-drama 填充裁剪 was
            // persisted globally, so a downloaded single
            // video opened fill-cropped/off-centre instead
            // of fit). Episodes fill in portrait; a single
            // video always starts 适应 centred. Manual
            // aspect taps still persist for the session.
            if episodes.count > 1, !isLandscape {
                controller.setAspect(.fill, persist: false)
            } else {
                controller.setAspect(.fit, persist: false)
            }
            if !isRegular { OrientationLock.playerEntered() }
            if let url {
                controller.start(url: url, headers: headers,
                                 title: displayTitle,
                                 preference: preference)
            } else if resolveURL != nil {
                // Fetch first, then backend init overlaps it
                // (prepare must not delay the resolve task).
                startResolve()
                controller.prepare(title: displayTitle,
                                   preference: preference)
            }
            scheduleHideControls()
            autoMountSubtitle()
            autoMountDanmaku()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            resolveTask?.cancel()
            resolveTask = nil
            subtitleTask?.cancel()
            danmakuTask?.cancel()
            DanmakuStore.shared.clear(owner: displayTitle)
            // v1.8.59: leaving the video deletes its subtitle.
            SubtitleStore.shared.clearIfOwner(displayTitle)
            controller.stop()
            if !isRegular {
                OrientationLock.restorePortrait()
            }
        }
        // No orientation-notification resync: the notification
        // fires for the rotation we requested, and on a slow
        // simulator/device it can land after the debounce
        // released while the scene still reports the old
        // orientation — syncing then undoes the toggle intent,
        // so the next tap re-requests the same orientation
        // and flashes 全屏 again instead of 退出全屏 (CI run
        // #39 round 1; same shape as the device freeze).
        // isLandscape is intent state: set on appear and by
        // the fullscreen button only.
        // Auto-rotate (v1.8.19): inside the player the mask
        // allows device rotation; sync the fullscreen button
        // state after a physical rotation. Guarded against
        // the requested-rotation notification undoing a manual
        // toggle: only sync when no fullscreen tap happened
        // in the last 1.5s and no transition is debouncing
        // (the run #39 resync bug).
        .onReceive(NotificationCenter.default.publisher(
            for: UIDevice.orientationDidChangeNotification)) { _ in
            guard !isRegular, !locked else { return }
            // Manual pin active: only release it once the
            // device itself has been rotated to the pinned
            // family; rotations away from the pin are ignored
            // (the mask holds the interface anyway).
            if let pin = manualPinLandscape {
                let device = UIDevice.current.orientation
                guard device.isValidInterfaceOrientation,
                      device.isLandscape == pin else { return }
                manualPinLandscape = nil
                OrientationLock.release()
                return
            }
            guard !rotating,
                  Date().timeIntervalSince(lastFullscreenTap) > 1.5
            else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard manualPinLandscape == nil, !rotating,
                      Date().timeIntervalSince(lastFullscreenTap) > 1.5
                else { return }
                isLandscape =
                    currentInterfaceOrientation.isLandscape
            }
        }
        .onChange(of: locked) { isLocked in
            // Controls lock also locks orientation; unlock
            // returns to the manual pin if one is active,
            // otherwise device auto-rotate.
            guard !isRegular else { return }
            if isLocked {
                OrientationLock.pin(
                    isLandscape ? .landscape : .portrait)
            } else if let pin = manualPinLandscape {
                OrientationLock.pin(pin ? .landscape : .portrait)
            } else {
                OrientationLock.release()
            }
        }
        .onChange(of: controller.currentTime) { time in
            guard controller.duration > 0,
                  time >= controller.duration - 0.6
            else { return }
            if hasNextEpisode {
                guard autoAdvancedFrom != episodeIndex
                else { return }
                autoAdvancedFrom = episodeIndex
                switchEpisode(to: episodeIndex + 1)
            } else {
                // v1.8.59: video finished — its subtitle
                // auto-deletes with it.
                SubtitleStore.shared.clearIfOwner(displayTitle)
            }
        }
        .onChange(of: controller.stallHint) { hint in
            if let hint { flashHUD(hint) }
        }
        .onChange(of: openPanel) { panel in
            // Panel closed: restart the auto-hide countdown
            // that was suppressed while it was open.
            if panel == nil, controlsVisible {
                scheduleHideControls()
            }
        }
        .onChange(of: controller.duration) { duration in
            if duration > 0, cachedAudioTracks.isEmpty,
               cachedSubtitleTracks.isEmpty {
                cachedAudioTracks = controller.backend?
                    .audioTracks() ?? []
                cachedSubtitleTracks = controller.backend?
                    .subtitleTracks() ?? []
            }
        }
        .background { keyboardShortcuts }
        .sheet(isPresented: $showShare) {
            if let screenshot {
                ShareSheet(items: [screenshot])
            }
        }
        .sheet(isPresented: $showSubtitles) {
            SubtitleSheetView(videoTitle: displayTitle)
        }
        .sheet(isPresented: $showDanmaku) {
            DanmakuSheetView(
                videoTitle: episodeTitle.isEmpty
                    ? displayTitle
                    : "\(DanmakuStore.splitTitle(title).0) \(episodeTitle)")
        }
    }

    /// Hardware-keyboard shortcuts (iPad): space play/pause,
    /// ←/→ seek ±10s, ↑/↓ volume, F fullscreen, Esc exit.
    private var keyboardShortcuts: some View {
        Group {
            Button("") { if !locked { togglePlayWithHUD() } }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { if !locked { seekFlashHUD(by: -10) } }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { if !locked { seekFlashHUD(by: 10) } }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { adjustVolume(by: 0.05) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("") { adjustVolume(by: -0.05) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button("") { toggleFullscreen() }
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
            lockZoneActive: controlsVisible || locked,
            onSingleTap: {
                guard !locked, vrPinchAnchorZoom == nil
                else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    controlsVisible.toggle()
                }
                if controlsVisible { scheduleHideControls() }
            },
            onDoubleTap: { x in
                guard !locked, vrPinchAnchorZoom == nil
                else { return }
                let width = UIScreen.main.bounds.width
                if x < width / 3 {
                    seekFlashHUD(by: -10)
                } else if x > width * 2 / 3 {
                    seekFlashHUD(by: 10)
                } else {
                    togglePlayWithHUD()
                }
            },
            onLongPress: { began in
                // Only the start is blocked while pinching:
                // the end must always restore the rate.
                guard !locked else { return }
                if began, vrPinchAnchorZoom != nil { return }
                if began {
                    boostRate = controller.rate
                    controller.setRate(2)
                    PBHaptics.tap()
                } else if let previous = boostRate {
                    controller.setRate(previous)
                    boostRate = nil
                    // Confirm the restore: the boost capsule
                    // vanishes on release, so without this the
                    // user (and CI #118's XCUI press, which can
                    // only assert after release) sees no trace
                    // that the long-press ever boosted.
                    flashHUD(
                        "倍速 \(String(format: "%g", previous))x")
                }
            },
            onPinch: { scale, viewSize, ended in
                guard vrEnabled, !locked else {
                    vrPinchAnchorZoom = nil
                    if ended { vrSuppressDrag = false }
                    return
                }
                if vrPinchAnchorZoom == nil {
                    vrPinchAnchorZoom = vrZoom
                    // Pinch takes over: cancel any in-flight
                    // drag without committing its scrub, and
                    // swallow the rest of that pan.
                    dragAnchor = nil
                    scrubPreview = nil
                    vrSuppressDrag = true
                }
                if let anchorZoom = vrPinchAnchorZoom {
                    vrZoom = min(max(anchorZoom * scale, 0.5), 4)
                    vrPanOffset = VRMath.clampedPan(
                        vrPanOffset, container: viewSize,
                        videoSize: controller.videoInfo?.size,
                        aspect: controller.aspect,
                        layout: vrLayout, zoom: vrZoom)
                }
                if ended { vrPinchAnchorZoom = nil }
            },
            onDrag: { translation, start, viewSize, ended in
                guard !locked else { return }
                if vrSuppressDrag {
                    if ended {
                        vrSuppressDrag = false
                        dragAnchor = nil
                        scrubPreview = nil
                    }
                    return
                }
                if ended, shortDramaMode, !vrEnabled,
                   abs(translation.height) > 90,
                   abs(translation.height)
                       > abs(translation.width) * 1.5 {
                    dragAnchor = nil
                    if translation.height < 0, hasNextEpisode {
                        switchEpisode(to: episodeIndex + 1)
                    } else if translation.height > 0,
                              hasPrevEpisode {
                        switchEpisode(to: episodeIndex - 1)
                    }
                    return
                }
                if ended {
                    if let preview = scrubPreview {
                        controller.seek(to: preview)
                    }
                    scrubPreview = nil
                    dragAnchor = nil
                    // Keep the level HUD briefly after release so
                    // the final percent is readable (and testable;
                    // longer under --uitest-player, see flashHUD).
                    let hold: TimeInterval =
                        TaskStore.isUITest ? 8 : 0.9
                    let generation = levelHUDGeneration
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + hold) {
                        if dragAnchor == nil,
                           levelHUDGeneration == generation {
                            withAnimation(.easeOut(duration: 0.25)) {
                                levelHUD = nil
                            }
                        }
                    }
                } else {
                    handleDrag(translation: translation,
                               start: start, viewSize: viewSize)
                }
            })
    }

    /// Drags anchor to the value captured when the drag's mode
    /// locked, so the level tracks the finger 1:1 instead of
    /// accumulating per-event deltas.
    private func handleDrag(translation: CGSize, start: CGPoint,
                            viewSize: CGSize) {
        let dx = translation.width
        let dy = translation.height
        if dragAnchor == nil {
            guard max(abs(dx), abs(dy)) > 18 else { return }
            // Short-drama portrait: vertical drags are
            // episode swipes, not brightness/volume (VR mode
            // disables the episode swipe: upper half is the
            // viewpoint, lower half keeps the level drags).
            if shortDramaMode, !vrEnabled, abs(dy) > abs(dx) {
                return
            }
            // Gesture partition. VR on: a drag starting in
            // the upper half pans the single-eye crop window
            // (any direction); the lower half keeps the
            // existing horizontal scrub and vertical
            // brightness (left) / volume (right). VR off:
            // exactly the old behaviour everywhere. Sizes
            // come from the gesture view itself, not
            // UIScreen, so landscape partitions are right.
            let mode: DragAnchor.Mode
            if vrEnabled, start.y < viewSize.height / 2 {
                mode = .vrPan
            } else if abs(dx) > abs(dy) * 1.3,
                      controller.duration > 0 {
                mode = .scrub
            } else {
                mode = start.x < viewSize.width / 2
                    ? .brightness : .volume
            }
            dragAnchor = DragAnchor(
                mode: mode,
                startBrightness: UIScreen.main.brightness,
                startVolume: AVAudioSession.sharedInstance().outputVolume,
                startTime: controller.currentTime,
                startVRPan: vrPanOffset)
        }
        guard let anchor = dragAnchor else { return }
        let height = max(viewSize.height, 1)
        switch anchor.mode {
        case .vrPan:
            // Content follows the finger, clamped so the
            // crop window never leaves the single eye.
            vrPanOffset = VRMath.clampedPan(
                CGSize(width: anchor.startVRPan.width + dx,
                       height: anchor.startVRPan.height + dy),
                container: viewSize,
                videoSize: controller.videoInfo?.size,
                aspect: controller.aspect,
                layout: vrLayout, zoom: vrZoom)
        case .scrub:
            let width = max(viewSize.width, 1)
            let delta = Double(dx / width) * 120
            scrubPreview = min(max(anchor.startTime + delta, 0),
                               controller.duration)
        case .brightness:
            // Full-height swipe ≈ full brightness range.
            let level = min(max(
                anchor.startBrightness - dy / height, 0.01), 1)
            UIScreen.main.brightness = level
            showLevelHUD(kind: .brightness, value: level)
        case .volume:
            let level = min(max(
                anchor.startVolume - Float(dy / height), 0), 1)
            setSystemVolume(level)
            showLevelHUD(kind: .volume, value: CGFloat(level))
        }
    }

    private func adjustVolume(by delta: Float) {
        let level = min(max(
            AVAudioSession.sharedInstance().outputVolume + delta, 0), 1)
        setSystemVolume(level)
        showLevelHUD(kind: .volume, value: CGFloat(level))
    }

    /// Show the top realtime level tip and schedule its clear;
    /// generation-guarded so rapid changes keep it up.
    private func showLevelHUD(kind: LevelHUD.Kind, value: CGFloat) {
        levelHUDGeneration += 1
        levelHUD = LevelHUD(kind: kind, value: value)
        let generation = levelHUDGeneration
        let hold: TimeInterval = TaskStore.isUITest ? 8 : 1.2
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
            if levelHUDGeneration == generation, dragAnchor == nil {
                withAnimation(.easeOut(duration: 0.25)) {
                    levelHUD = nil
                }
            }
        }
    }

    private func setSystemVolume(_ level: Float) {
        VolumeSliderHost.setVolume(level)
    }

    private func seekFlashHUD(by delta: Double) {
        controller.seek(by: delta)
        seekFlash = SeekFlash(forward: delta > 0)
        flashHUD(delta > 0 ? "+10 秒" : "-10 秒")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            withAnimation(.easeOut(duration: 0.2)) { seekFlash = nil }
        }
    }

    // MARK: Bars

    /// Realtime download rate, top-left (user request
    /// v1.8.19). Local files show 本地 instead of a rate.
    private var netSpeedCapsule: some View {
        HStack(spacing: 5) {
            Image(systemName: controller.isLocalFile
                  ? "internaldrive" : "arrow.down.circle")
                .font(.system(size: 11, weight: .semibold))
            Text(controller.isLocalFile
                 ? "本地"
                 : Self.speedText(controller.netSpeedBytesPerSecond))
                .font(.caption2.bold().monospacedDigit())
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(
            .white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(controller.isLocalFile
            ? "本地文件"
            : "网速 \(Self.speedText(controller.netSpeedBytesPerSecond))")
        .accessibilityIdentifier("player-netspeed")
    }

    /// Decoded video parameters under the net-speed capsule
    /// (same top-left group, same show/hide with controls):
    /// kernel · 分辨率 · 帧率 · 编码 · 码率, placeholders
    /// while the kernel has not reported them (mpv reports
    /// none yet — see PlayerBackend.videoInfo).
    private var videoInfoCapsule: some View {
        HStack(spacing: 5) {
            Image(systemName: "film")
                .font(.system(size: 11, weight: .semibold))
            Text("\(controller.kernel.label) · \(controller.videoInfo?.label ?? "—×— · --fps")")
                .font(.caption2.bold().monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(
            .white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "视频参数 \(controller.videoInfo?.label ?? "未知")")
        .accessibilityIdentifier("player-video-info")
    }

    static func speedText(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1f MB/s",
                          bytesPerSecond / 1024 / 1024)
        }
        if bytesPerSecond >= 1024 {
            return String(format: "%.0f KB/s",
                          bytesPerSecond / 1024)
        }
        return "0 KB/s"
    }

    private var topBar: some View {
            HStack(spacing: 12) {
                glassButton(systemImage: "chevron.left", size: 40) {
                    dismiss()
                }
                .accessibilityLabel("返回")
                .accessibilityIdentifier("player-back")
                Text(displayTitle)
                    .font(isRegular ? .title3.bold() : .headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.5), radius: 4, y: 1)
                Spacer(minLength: 8)
                kernelMenu
                moreMenu
            }
            .padding(.horizontal, barPadding)
            .padding(.top, isRegular ? 16 : 8)
            .padding(.bottom, 14)
            .pbContentWidth(PBLayout.playerBar)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0.65), .clear],
                    startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .top))
        .transition(.opacity)
    }

    private var bottomBar: some View {
            VStack(spacing: 10) {
                progressBar
                // Compact episode mode adds prev/next buttons;
                // without tighter spacing the time label was
                // squeezed into a vertical one-char-per-line
                // column (run #95 screenshot 38-episode-player,
                // also present in delivered 1.8.54).
                HStack(spacing: isRegular ? 22
                       : (episodes.count > 1 ? 8 : 10)) {
                    Button { togglePlayWithHUD() } label: {
                        Image(systemName: controller.isPlaying
                              ? "pause.fill" : "play.fill")
                            .font(.system(size: isRegular ? 30 : 24,
                                          weight: .semibold))
                            .frame(width: isRegular ? 44 : 40,
                                   height: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(controller.isPlaying
                                        ? "暂停" : "播放")
                    .accessibilityIdentifier("player-play-pause")
                    if episodes.count > 1 {
                        Button {
                            switchEpisode(to: episodeIndex - 1)
                        } label: {
                            Image(systemName:
                                "backward.end.fill")
                                .frame(width: 30, height: 40)
                                .contentShape(Rectangle())
                        }
                        .disabled(!hasPrevEpisode)
                        .opacity(hasPrevEpisode ? 1 : 0.35)
                        .accessibilityLabel("上一集")
                        .accessibilityIdentifier(
                            "player-prev-episode")
                        Button {
                            switchEpisode(to: episodeIndex + 1)
                        } label: {
                            Image(systemName:
                                "forward.end.fill")
                                .frame(width: 30, height: 40)
                                .contentShape(Rectangle())
                        }
                        .disabled(!hasNextEpisode)
                        .opacity(hasNextEpisode ? 1 : 0.35)
                        .accessibilityLabel("下一集")
                        .accessibilityIdentifier(
                            "player-next-episode")
                    }
                    Text("\(timeText(scrubPreview ?? controller.currentTime)) / \(timeText(controller.duration))")
                        .font((!isRegular && episodes.count > 1
                               ? Font.caption : Font.subheadline)
                            .monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .fixedSize(horizontal: true,
                                   vertical: false)
                        .accessibilityIdentifier("player-time")
                    Spacer(minLength: 4)
                    rateMenu
                    aspectButton
                    fullscreenButton
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, barPadding)
            .padding(.top, 18)
            .padding(.bottom, isRegular ? 22 : 12)
            .pbContentWidth(PBLayout.playerBar)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.7)],
                    startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom))
        .transition(.opacity)
    }

    /// Custom progress: buffered track under played track, thumb
    /// grows while scrubbing. Drag anywhere on the bar.
    private var progressBar: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let duration = max(controller.duration, 0.001)
            let played = min(max(
                (scrubPreview ?? controller.currentTime) / duration,
                0), 1)
            let scrubbing = scrubPreview != nil
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.28))
                    .frame(height: scrubbing ? 6 : 4)
                Capsule()
                    .fill(.white.opacity(0.45))
                    .frame(width: width * controller.bufferedFraction,
                           height: scrubbing ? 6 : 4)
                Capsule()
                    .fill(PBTheme.accent)
                    .frame(width: width * played,
                           height: scrubbing ? 6 : 4)
                Circle()
                    .fill(.white)
                    .frame(width: scrubbing ? 18 : 13,
                           height: scrubbing ? 18 : 13)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    .offset(x: width * played
                            - (scrubbing ? 9 : 6.5))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = min(max(
                            value.location.x / width, 0), 1)
                        if scrubPreview == nil { PBHaptics.tap() }
                        scrubPreview = fraction * controller.duration
                    }
                    .onEnded { _ in
                        if let preview = scrubPreview {
                            controller.seek(to: preview)
                        }
                        scrubPreview = nil
                    })
        }
        .frame(height: 24)
        .accessibilityIdentifier("player-progress")
    }

    private var aspectButton: some View {
        Button {
            let next = controller.aspect.next
            controller.setAspect(next)
            PBHaptics.tap()
            flashHUD("画面比例：\(next.label)")
            scheduleHideControls()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "aspectratio")
                    .font(.system(size: 15, weight: .semibold))
                // Icon-only in compact episode mode: the
                // 4-char label plus prev/next buttons left
                // no room for the time label (run #95).
                // Tap still flashes the label in the HUD.
                if isRegular || episodes.count <= 1 {
                    Text(controller.aspect.label)
                        .font(.caption.bold())
                        .lineLimit(1)
                        .fixedSize(horizontal: true,
                                   vertical: false)
                }
            }
            .padding(.horizontal,
                     !isRegular && episodes.count > 1 ? 8 : 10)
            .frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
            .contentShape(Capsule())
        }
        .accessibilityLabel("画面比例 \(controller.aspect.label)")
        .accessibilityIdentifier("player-aspect")
    }

    private var fullscreenButton: some View {
        Button { toggleFullscreen() } label: {
            Image(systemName: effectiveFullscreen
                  ? "arrow.down.right.and.arrow.up.left"
                  : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: isRegular ? 44 : 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
                .contentShape(Circle())
        }
        .accessibilityLabel(effectiveFullscreen ? "退出全屏" : "全屏")
        .accessibilityIdentifier("player-fullscreen")
        .disabled(rotating)
        .opacity(rotating ? 0.5 : 1)
    }

    /// Fullscreen toggle, v1.8 redo. Root causes of the freeze:
    /// state was blindly toggled (desynced from the real
    /// interface orientation), geometry updates were fired with
    /// no completion handling or debounce (a second tap raced
    /// the first rotation inside fullScreenCover), and there was
    /// no app-delegate orientation mask, so requests could be
    /// silently dropped mid-transition. Now: one source of truth
    /// (scene orientation), taps debounced while rotating, mask
    /// pinned to the target during the transition then released,
    /// errors revert state. iPad never rotates: fullscreen =
    /// immersive (bars hidden).
    private func toggleFullscreen() {
        PBHaptics.tap()
        if isRegular {
            immersive.toggle()
            // Keep the bars up after entering immersive so the
            // button visibly flips to 退出全屏 (and stays
            // tappable to exit); scheduleHideControls fades
            // them out while playing. Hiding them instantly
            // (run #46 iPad) removed the button from the
            // hierarchy the moment it was tapped, so neither
            // the user nor the UI test could see the flip —
            // exiting then depended on knowing to tap centre
            // first.
            controlsVisible = true
            flashHUD(immersive ? "全屏" : "退出全屏")
            scheduleHideControls()
            return
        }
        guard !rotating else { return }
        // Toggle the *intended* state, not the scene's current
        // orientation: on a slow device/simulator the scene can
        // still report portrait seconds after a landscape
        // request, so deriving the target from the scene made
        // the second tap re-request landscape and flash 全屏
        // again instead of exiting (CI run #33 round 1 never
        // saw 退出全屏). isLandscape flips immediately so the
        // button icon/label always matches the last tap; the
        // orientation notification re-syncs it when the user
        // physically rotates while not debouncing.
        let targetLandscape = !isLandscape
        lastFullscreenTap = Date()
        isLandscape = targetLandscape
        rotating = true
        rotationGeneration += 1
        let generation = rotationGeneration
        // Pin and KEEP pinned (see manualPinLandscape): the
        // old 1.2s release back to auto-rotate is what made
        // 退出全屏 snap back to landscape in the user's hand.
        manualPinLandscape = targetLandscape
        OrientationLock.pin(targetLandscape ? .landscape : .portrait)
        flashHUD(targetLandscape ? "全屏" : "退出全屏")
        controlsVisible = true
        // Debounce fallback: requestGeometryUpdate's completion
        // is not guaranteed to fire promptly (or at all when
        // the requested orientation is already in effect), and
        // a stuck `rotating` leaves the button disabled — the
        // "second tap does nothing" freeze. Re-enable the
        // button after 0.8s regardless; the pin stays.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard rotationGeneration == generation, rotating
            else { return }
            rotating = false
            scheduleHideControls()
        }
        requestOrientation(targetLandscape ? .landscape : .portrait) { error in
            DispatchQueue.main.async {
                guard rotationGeneration == generation else { return }
                if error == nil
                    || currentInterfaceOrientation.isLandscape
                        == targetLandscape {
                    rotating = false
                    return
                }
                retryOrientation(targetLandscape: targetLandscape,
                                 generation: generation, attempt: 1)
            }
        }
    }

    private func retryOrientation(targetLandscape: Bool,
                                  generation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (attempt == 1 ? 0.45 : 0.9)) {
            guard rotationGeneration == generation else { return }
            if currentInterfaceOrientation.isLandscape
                == targetLandscape {
                rotating = false
                return
            }
            OrientationLock.pin(
                targetLandscape ? .landscape : .portrait)
            requestOrientation(
                targetLandscape ? .landscape : .portrait
            ) { retryError in
                DispatchQueue.main.async {
                    guard rotationGeneration == generation
                    else { return }
                    if retryError == nil
                        || currentInterfaceOrientation.isLandscape
                            == targetLandscape {
                        rotating = false
                        return
                    }
                    if attempt < 3 {
                        retryOrientation(
                            targetLandscape: targetLandscape,
                            generation: generation,
                            attempt: attempt + 1)
                    } else {
                        // All retries failed and the scene never
                        // reached the target: roll the state
                        // back to reality so the button label
                        // and HUD tell the truth, and drop the
                        // pin back to auto-rotate.
                        manualPinLandscape = nil
                        OrientationLock.release()
                        isLandscape =
                            currentInterfaceOrientation.isLandscape
                        rotating = false
                        flashHUD("旋转失败，请再试一次")
                    }
                }
            }
        }
    }

    private var currentInterfaceOrientation: UIInterfaceOrientation {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first?.interfaceOrientation ?? .portrait
    }

    /// Fetch the cloud signed URL inside the already-open player.
    /// Back/cancel dismisses the cover, which cancels this task
    /// in onDisappear; failure lands on the error overlay with
    /// retry instead of a dead spinner.
    private func startResolve() {
        guard let resolveURL, resolveTask == nil else { return }
        resolving = true
        resolveError = nil
        resolveTask = Task {
            do {
                let result = try await resolveURL()
                guard !Task.isCancelled else { return }
                resolving = false
                resolveTask = nil
                controlsVisible = true
                controller.start(url: result.url,
                                 headers: result.headers,
                                 title: displayTitle,
                                 preference: preference)
            } catch is CancellationError {
                resolving = false
                resolveTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                resolving = false
                resolveTask = nil
                resolveError = "获取播放地址失败：\(error.localizedDescription)"
            }
        }
    }

    private var kernelMenu: some View {
        Button {
            openPanel = openPanel == .kernel ? nil : .kernel
        } label: {
            Text("内核 \(controller.kernel.label)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 36)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
                .contentShape(Capsule())
        }
        .buttonStyle(.pbPlain)
        .accessibilityIdentifier("player-kernel-menu")
    }

    private var rateMenu: some View {
        Button {
            openPanel = openPanel == .rate ? nil : .rate
        } label: {
            Text("\(controller.rate, specifier: "%g")x")
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 48, height: 36)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
                .contentShape(Capsule())
        }
        .buttonStyle(.pbPlain)
        .accessibilityLabel("倍速")
        .accessibilityIdentifier("player-rate-menu")
    }

    /// Secondary controls (screenshot / PiP / tracks)
    /// folded into one panel; aspect moved to the bottom bar.
    private var moreMenu: some View {
        Button {
            openPanel = openPanel == .more ? nil : .more
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
                .contentShape(Circle())
        }
        .buttonStyle(.pbPlain)
        .accessibilityLabel("更多")
        .accessibilityIdentifier("player-more-menu")
    }

    // MARK: Custom glass panels (replacing SwiftUI Menu)

    private func panelOverlay(_ panel: PlayerPanel) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { openPanel = nil }
            VStack {
                if panel == .rate { Spacer() }
                HStack {
                    Spacer()
                    panelCard(panel)
                }
                if panel != .rate { Spacer() }
            }
            .padding(.horizontal, barPadding)
            .padding(.top, 64)
            .padding(.bottom, 84)
        }
        .transition(.opacity)
    }

    private func panelCard(_ panel: PlayerPanel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                switch panel {
                case .kernel:
                    dragSelectRows(
                        count: PlayerKernel.allCases.count
                    ) { index in
                        let kernel =
                            PlayerKernel.allCases[index]
                        preference = kernel
                        PlayerKernel.stored = kernel
                        controller.switchKernel(kernel)
                        flashHUD("内核：\(kernel.label)")
                    } row: { index in
                        let kernel =
                            PlayerKernel.allCases[index]
                        panelRow(
                            kernel.label,
                            icon: preference == kernel
                                ? "checkmark" : "circle",
                            identifier:
                                "player-kernel-\(kernel.rawValue)",
                            highlighted:
                                panelHighlight == index)
                    }
                    Text(PlayerKernel.allCases
                        .map(\.strengthNote)
                        .joined(separator: "\n"))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.65))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("player-kernel-notes")
                case .rate:
                    dragSelectRows(count: Self.rates.count) {
                        index in
                        let rate = Self.rates[index]
                        controller.setRate(rate)
                        flashHUD(
                            "倍速 \(String(format: "%g", rate))x")
                    } row: { index in
                        let rate = Self.rates[index]
                        panelRow(
                            "\(String(format: "%g", rate))x",
                            icon: controller.rate == rate
                                ? "checkmark" : "circle",
                            identifier:
                                "player-rate-\(String(format: "%g", rate))",
                            highlighted:
                                panelHighlight == index)
                    }
                case .more:
                    panelItem("截图", icon: "camera",
                              identifier: "player-screenshot") {
                        takeScreenshot()
                    }
                    if controller.kernel == .system {
                        panelItem("画中画", icon: "pip.enter",
                                  identifier: "player-pip") {
                            startPiP()
                        }
                    }
                    panelItem(
                        vrEnabled ? "VR转2D：开" : "VR转2D：关",
                        icon: "eyeglasses",
                        identifier: "player-vr-toggle") {
                        toggleVR()
                    }
                    if vrEnabled {
                        panelItem(
                            "VR布局：\(vrLayout.label)",
                            icon: vrLayout == .sideBySide
                                ? "rectangle.split.2x1"
                                : "rectangle.split.1x2",
                            identifier: "player-vr-layout") {
                            toggleVRLayout()
                        }
                        panelItem("VR视角复位",
                                  icon: "arrow.counterclockwise",
                                  identifier: "player-vr-reset") {
                            vrZoom = 1
                            vrPanOffset = .zero
                            flashHUD("VR视角已复位")
                        }
                    }
                    trackPanelContent
                    panelItem("外挂/在线字幕",
                              icon: "captions.bubble",
                              identifier: "player-subtitles") {
                        showSubtitles = true
                    }
                    panelItem("弹幕",
                              icon: "text.bubble",
                              identifier: "player-danmaku") {
                        showDanmaku = true
                    }
                }
            }
            .padding(8)
        }
        .frame(width: 240, height: panelHeight(panel))
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
        .accessibilityIdentifier("player-panel")
    }

    /// ScrollView is greedy, so size the card to its rows
    /// (44pt each + padding), capped so long track lists
    /// scroll instead of covering the screen.
    private func panelHeight(_ panel: PlayerPanel) -> CGFloat {
        let rows: Int
        switch panel {
        case .kernel:
            rows = PlayerKernel.allCases.count
        case .rate:
            rows = 7
        case .more:
            // screenshot + VR toggle + subtitles + danmaku
            var count = 4
            if vrEnabled { count += 2 } // layout + reset
            if controller.kernel == .system { count += 1 }
            let audio = cachedAudioTracks.count
            let subs = cachedSubtitleTracks.count
            if audio == 0 && subs == 0 {
                count += 2 // header + empty note
            } else {
                if audio > 0 { count += 1 + audio }
                if subs > 0 { count += 2 + subs }
            }
            rows = count
        }
        return min(440, CGFloat(rows) * 44 + 24)
    }

    static let rates: [Float] =
        [0.5, 0.75, 1, 1.25, 1.5, 2, 3]

    /// Press-and-slide selection (v1.8.67, iOS glass
    /// style): touch down on the list, slide, the glass
    /// highlight follows the finger with haptic ticks,
    /// release selects. A tap is a zero-distance slide,
    /// so existing tap behaviour (and UI tests) hold.
    private func dragSelectRows<Row: View>(
        count: Int,
        select: @escaping (Int) -> Void,
        @ViewBuilder row: @escaping (Int) -> Row
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                row(index)
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let index = min(
                        max(Int(value.location.y / 46), 0),
                        count - 1)
                    if panelHighlight != index {
                        panelHighlight = index
                        PBHaptics.tap()
                    }
                }
                .onEnded { _ in
                    if let index = panelHighlight {
                        openPanel = nil
                        select(index)
                    }
                    panelHighlight = nil
                })
    }

    private func panelRow(_ title: String, icon: String,
                          identifier: String,
                          highlighted: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background {
                if highlighted {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.ultraThinMaterial)
                        .overlay(RoundedRectangle(
                            cornerRadius: 12)
                            .stroke(.white.opacity(0.35)))
                }
            }
            .scaleEffect(highlighted ? 1.03 : 1)
            .animation(.spring(response: 0.3,
                               dampingFraction: 0.7),
                       value: highlighted)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityIdentifier(identifier)
            .accessibilityAddTraits(.isButton)
    }

    private func panelItem(_ title: String, icon: String,
                           identifier: String,
                           action: @escaping () -> Void) -> some View {
        Button {
            openPanel = nil
            action()
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pbPlain)
        .accessibilityIdentifier(identifier)
    }

    private func panelHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.bold())
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    @ViewBuilder
    private var trackPanelContent: some View {
        let audio = cachedAudioTracks
        let subs = cachedSubtitleTracks
        if audio.isEmpty && subs.isEmpty {
            panelHeader("音轨/字幕")
            Text("无可选音轨/字幕")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .padding(.horizontal, 12)
                .frame(height: 40, alignment: .leading)
        }
        if !audio.isEmpty {
            panelHeader("音轨")
            ForEach(audio) { track in
                panelItem(track.name, icon: "waveform",
                          identifier: "player-audio-\(track.id)") {
                    controller.backend?.selectAudioTrack(track.id)
                    flashHUD("音轨：\(track.name)")
                }
            }
        }
        if !subs.isEmpty {
            panelHeader("字幕")
            panelItem("关闭字幕", icon: "captions.bubble",
                      identifier: "player-subtitle-off") {
                controller.backend?.selectSubtitleTrack(-1)
                flashHUD("字幕已关闭")
            }
            ForEach(subs) { track in
                panelItem(track.name, icon: "captions.bubble",
                          identifier: "player-subtitle-\(track.id)") {
                    controller.backend?.selectSubtitleTrack(track.id)
                    flashHUD("字幕：\(track.name)")
                }
            }
        }
    }

    // MARK: HUDs & overlays

    private func glassButton(systemImage: String, size: CGFloat,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(PBTheme.isGlass ? 0.32 : 0.18)))
                .contentShape(Circle())
        }
    }

    private func seekRipple(_ flash: SeekFlash) -> some View {
        HStack {
            if flash.forward { Spacer() }
            Image(systemName: flash.forward
                  ? "goforward.10" : "gobackward.10")
                .font(.system(size: 54, weight: .semibold))
                .foregroundStyle(.white)
                .padding(22)
                .background(.black.opacity(0.35), in: Circle())
                .padding(.horizontal, 48)
            if !flash.forward { Spacer() }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    /// Realtime level tip at the TOP of the player
    /// (v1.8.57, was side vertical bars): icon + horizontal
    /// bar + percent for brightness / volume.
    private func levelIndicator(_ hud: LevelHUD) -> some View {
            HStack(spacing: 10) {
                Image(systemName: hud.kind == .brightness
                      ? "sun.max.fill"
                      : (hud.value <= 0.01
                         ? "speaker.slash.fill" : "speaker.wave.2.fill"))
                    .font(.system(size: 15, weight: .semibold))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(width: 130, height: 6)
                    Capsule()
                        .fill(.white)
                        .frame(width: 130 * min(max(hud.value, 0), 1),
                               height: 6)
                }
                Text("\(Int(hud.value * 100))%")
                    .font(.caption.bold().monospacedDigit())
                    .frame(width: 42, alignment: .trailing)
            }
            .foregroundStyle(.white)
            .padding(.vertical, 10)
            .padding(.horizontal, 16)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.15)))
        .padding(.top, isRegular ? 84 : 72)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(hud.kind == .brightness
                            ? "亮度 \(Int(hud.value * 100))%"
                            : "音量 \(Int(hud.value * 100))%")
        .accessibilityIdentifier(hud.kind == .brightness
                                 ? "player-brightness-hud"
                                 : "player-volume-hud")
        .transition(.opacity)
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
                    if resolveError != nil {
                        flashHUD("正在重试…")
                        startResolve()
                    } else {
                        controller.retry()
                        flashHUD("正在重试…")
                    }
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
        .background(.ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20)
            .stroke(.white.opacity(0.15)))
        .padding(.horizontal, 32)
    }

    private func hud(_ text: String) -> some View {
        Text(text)
            .font(.headline.monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(.white.opacity(0.15)))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
            .accessibilityLabel(text)
            .accessibilityIdentifier("player-hud")
    }

    // MARK: Actions

    private func flashHUD(_ text: String) {
        hudText = text
        hudGeneration += 1
        let generation = hudGeneration
        // Simulator self-test: keep the HUD up long enough for
        // XCUI polling to observe it (CI run #25: the 6s sample
        // had already ended and the 1.6s HUD was gone before the
        // first accessibility snapshot landed). Same rationale
        // as scheduleHideControls keeping controls up.
        let hold: TimeInterval =
            TaskStore.isUITest ? 10 : 1.6
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
            // Generation, not text equality: flashing 全屏,
            // 退出全屏, 全屏 in quick succession must not let
            // the first timer clear the third HUD early.
            if hudGeneration == generation { hudText = nil }
        }
    }

    private func scheduleHideControls() {
        // Simulator self-test (--uitest-player): keep controls up
        // so assertions are deterministic instead of racing the
        // auto-hide (CI run #18 failure).
        guard !TaskStore.isUITest else { return }
        // 3s without interaction hides controls (v1.8.72).
        // Generation: every interaction reschedules, and a
        // timer from an earlier interaction must not hide
        // controls 3s after the FIRST tap instead of the last.
        hideGeneration += 1
        let generation = hideGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard hideGeneration == generation else { return }
            // Never auto-hide while resolving a cloud URL or
            // showing an error: the back button must stay
            // reachable (CI runs #28/#29, user freeze reports).
            if controller.isPlaying, !locked, !resolving,
               openPanel == nil, !showSubtitles, !showDanmaku,
               resolveError == nil, controller.errorText == nil {
                withAnimation(.easeInOut(duration: 0.25)) {
                    controlsVisible = false
                }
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
        if let pip = (controller.backend as? AVBackend)?
            .pipController, pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
            flashHUD("正在进入画中画")
            return
        }
        // VLC/mpv have no AVPlayerLayer for PiP (v1.8.72:
        // 画中画做上）: switch to the system kernel at the
        // same position, then start PiP once it is ready.
        // If the system kernel cannot play the format, the
        // existing switch rollback restores the old kernel.
        guard controller.backend != nil,
              !controller.isSwitchingKernel else {
            PBHaptics.warning()
            flashHUD("画中画暂不可用（画面还没准备好）")
            return
        }
        flashHUD("切换系统内核进入画中画…")
        controller.switchKernel(.system)
        for delay in [1.0, 2.0, 3.5, 5.5, 8.0, 11.0] {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay) {
                guard let pip = (controller.backend
                    as? AVBackend)?.pipController,
                      pip.isPictureInPicturePossible,
                      !pip.isPictureInPictureActive else {
                    if delay == 11.0,
                       !controller.isSwitchingKernel {
                        flashHUD("画中画暂不可用（该格式系统内核不支持）")
                    }
                    return
                }
                pip.startPictureInPicture()
                flashHUD("正在进入画中画")
            }
        }
    }

    /// v1.8.59: auto-mount the matching subtitle (local
    /// file by filename, else online by title) for the
    /// video that just started.
    private func autoMountSubtitle() {
        subtitleTask?.cancel()
        let title = displayTitle
        guard title.count >= 2 else { return }
        subtitleTask = Task {
            if let name = await AutoSubtitle.mount(
                videoTitle: title), !Task.isCancelled {
                flashHUD("已自动挂载字幕：\(name)")
            }
        }
    }

    private func autoMountDanmaku(
        titleOverride: String? = nil) {
        danmakuTask?.cancel()
        let title = titleOverride ?? displayTitle
        guard title.count >= 2 else { return }
        danmakuTask = Task {
            if let name = await DanmakuStore.shared
                .autoMount(videoTitle: title),
               !Task.isCancelled {
                flashHUD("已自动挂载弹幕：\(name)")
            }
        }
    }

    private func switchEpisode(to index: Int) {
        guard episodes.indices.contains(index),
              index != episodeIndex else { return }
        let episode = episodes[index]
        // v1.8.59: previous episode's subtitle dies with it;
        // the new episode auto-mounts its own below.
        SubtitleStore.shared.clearIfOwner(displayTitle)
        episodeIndex = index
        episodeTitle = episode.name
        autoMountSubtitle()
        DanmakuStore.shared.clear()
        autoMountDanmaku(
            titleOverride: "\(DanmakuStore.splitTitle(title).0) \(episode.name)")
        flashHUD(episode.name)
        PBHaptics.tap()
        if let resolveEpisode {
            Task {
                do {
                    let url = try await resolveEpisode(episode)
                    controller.start(
                        url: url, headers: headers,
                        title: episode.name,
                        preference: preference)
                } catch {
                    flashHUD("解析失败：\(error.localizedDescription)")
                }
            }
        } else if let url = URL(string: episode.url) {
            controller.start(url: url, headers: headers,
                             title: episode.name,
                             preference: preference)
        }
        scheduleHideControls()
    }

    private func toggleVR() {
        vrEnabled.toggle()
        // Entering starts centred at cover zoom; leaving
        // drops the transform entirely (identity), so the
        // picture is exactly as before VR.
        vrZoom = 1
        vrPanOffset = .zero
        vrPinchAnchorZoom = nil
        vrSuppressDrag = false
        dragAnchor = nil
        flashHUD(vrEnabled
            ? "VR转2D：上拖视角·下拖进度·双指缩放"
            : "VR转2D已关")
        scheduleHideControls()
    }

    private func toggleVRLayout() {
        vrLayout = vrLayout == .sideBySide
            ? .topBottom : .sideBySide
        vrZoom = 1
        vrPanOffset = .zero
        flashHUD("VR布局：\(vrLayout.label)")
        scheduleHideControls()
    }

    private func togglePlayWithHUD() {
        let wasPlaying = controller.isPlaying
        controller.togglePlay()
        flashHUD(wasPlaying ? "已暂停" : "播放中")
        scheduleHideControls()
    }

    private func requestOrientation(
        _ mask: UIInterfaceOrientationMask,
        completion: @escaping (Error?) -> Void) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first
        else { completion(nil); return }
        // Make UIKit re-read the app-delegate mask we just
        // pinned before asking for the geometry change;
        // without this the request can be judged against the
        // stale mask and dropped (exit-fullscreen failure).
        scene.keyWindow?.rootViewController?
            .setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(
            .iOS(interfaceOrientations: mask)) { error in
            completion(error)
        }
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

private struct DragAnchor {
    enum Mode { case scrub, brightness, volume, vrPan }
    var mode: Mode
    var startBrightness: CGFloat
    var startVolume: Float
    var startTime: Double
    var startVRPan: CGSize = .zero
}

/// Which half of a VR frame is the single eye shown in
/// VR转2D: side-by-side takes the left half, top-bottom
/// takes the top half.
private enum VRLayout {
    case sideBySide, topBottom
    var label: String {
        switch self {
        case .sideBySide: return "左右眼（取左）"
        case .topBottom: return "上下眼（取上）"
        }
    }
}

/// Single-eye crop geometry, shared by the drag clamp and
/// the render transform so they can never disagree. The
/// eye rect is computed in backend-view coordinates: the
/// video as actually displayed (fit letterbox / fill cover
/// of the full frame), halved per layout. Unknown video
/// size (mpv, or not decoded yet) assumes the canonical
/// VR frame shape for the layout (SBS 2:1, TB 1:1) so the
/// crop still lands on the letterboxed frame.
private enum VRMath {
    static func eyeRect(container: CGSize, videoSize: CGSize?,
                        aspect: PlayerAspect,
                        layout: VRLayout) -> CGRect {
        let frameSize: CGSize
        if let videoSize, videoSize.width > 0,
           videoSize.height > 0 {
            frameSize = videoSize
        } else {
            frameSize = layout == .sideBySide
                ? CGSize(width: 2, height: 1)
                : CGSize(width: 1, height: 1)
        }
        let scale = aspect == .fill
            ? max(container.width / frameSize.width,
                  container.height / frameSize.height)
            : min(container.width / frameSize.width,
                  container.height / frameSize.height)
        let width = frameSize.width * scale
        let height = frameSize.height * scale
        let displayed = CGRect(
            x: (container.width - width) / 2,
            y: (container.height - height) / 2,
            width: width, height: height)
        switch layout {
        case .sideBySide:
            return CGRect(x: displayed.minX, y: displayed.minY,
                          width: displayed.width / 2,
                          height: displayed.height)
        case .topBottom:
            return CGRect(x: displayed.minX, y: displayed.minY,
                          width: displayed.width,
                          height: displayed.height / 2)
        }
    }

    /// Cover scale (eye fills the container, overflow
    /// cropped) times the user's pinch zoom.
    static func scale(container: CGSize, eye: CGRect,
                      zoom: CGFloat) -> CGFloat {
        max(container.width / eye.width,
            container.height / eye.height) * zoom
    }

    /// Pan is the eye centre's offset from the container
    /// centre; clamp it so the crop window stays inside
    /// the eye (never reveals the other eye or letterbox).
    static func clampedPan(_ pan: CGSize, container: CGSize,
                           videoSize: CGSize?,
                           aspect: PlayerAspect,
                           layout: VRLayout,
                           zoom: CGFloat) -> CGSize {
        guard container.width > 0, container.height > 0
        else { return .zero }
        let eye = eyeRect(container: container,
                          videoSize: videoSize,
                          aspect: aspect, layout: layout)
        guard eye.width > 0, eye.height > 0 else { return .zero }
        let scale = scale(container: container, eye: eye,
                          zoom: zoom)
        let maxX = max(0, (eye.width * scale
                           - container.width) / 2)
        let maxY = max(0, (eye.height * scale
                           - container.height) / 2)
        return CGSize(
            width: min(max(pan.width, -maxX), maxX),
            height: min(max(pan.height, -maxY), maxY))
    }

    /// Affine transform for the backend view (anchor =
    /// its centre, which the constraints pin to the
    /// container centre): scale about the centre, then
    /// translate so the eye centre lands on container
    /// centre + pan.
    static func transform(container: CGSize,
                          videoSize: CGSize?,
                          aspect: PlayerAspect,
                          layout: VRLayout, zoom: CGFloat,
                          pan: CGSize) -> CGAffineTransform {
        guard container.width > 0, container.height > 0
        else { return .identity }
        let eye = eyeRect(container: container,
                          videoSize: videoSize,
                          aspect: aspect, layout: layout)
        guard eye.width > 0, eye.height > 0
        else { return .identity }
        let scale = scale(container: container, eye: eye,
                          zoom: zoom)
        let pan = clampedPan(pan, container: container,
                             videoSize: videoSize,
                             aspect: aspect, layout: layout,
                             zoom: zoom)
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: pan.width
                - scale * (eye.midX - container.width / 2),
            ty: pan.height
                - scale * (eye.midY - container.height / 2))
    }
}

private struct LevelHUD: Equatable {
    enum Kind { case brightness, volume }
    var kind: Kind
    var value: CGFloat
}

private struct SeekFlash: Equatable {
    var forward: Bool
}

/// Hosts the MPVolumeView in the hierarchy (invisible) so its
/// slider actually drives the system volume, and suppresses the
/// system volume HUD while present.
private struct VolumeSliderHost: UIViewRepresentable {
    private static weak var slider: UISlider?

    static func setVolume(_ level: Float) {
        guard let slider else { return }
        slider.value = level
        slider.sendActions(for: .valueChanged)
    }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0,
                                              width: 1, height: 1))
        view.showsRouteButton = false
        view.isUserInteractionEnabled = false
        if let slider = view.subviews.compactMap(
            { $0 as? UISlider }).first {
            Self.slider = slider
        }
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        if Self.slider == nil,
           let slider = uiView.subviews.compactMap(
            { $0 as? UISlider }).first {
            Self.slider = slider
        }
    }
}

private struct BackendView: UIViewRepresentable {
    let backend: PlayerBackend
    /// Live video surface exists (not audio-only black).
    /// Exposed as the accessibility value so UI tests assert
    /// picture after kernel switch / rotation, which control
    /// existence alone never proved (VLC first-open black
    /// screen shipped through green tests).
    var hasPicture: Bool
    /// VR转2D single-eye crop, applied uniformly to every
    /// kernel's render view (AVPlayerLayer view / VLC
    /// drawable container / mpv Metal view) as a transform
    /// on the backend view inside a clipping container.
    /// The kernels keep rendering the full frame into their
    /// own surface; the transform scales/translates that
    /// surface so only the one eye is visible. Off restores
    /// identity + no clipping.
    var vrEnabled: Bool = false
    var vrLayout: VRLayout = .sideBySide
    var vrZoom: CGFloat = 1
    var vrPan: CGSize = .zero
    var videoSize: CGSize?
    var aspect: PlayerAspect = .fit
    func makeUIView(context: Context) -> BackendContainerView {
        let container = BackendContainerView()
        container.backgroundColor = .black
        container.isAccessibilityElement = true
        container.accessibilityIdentifier = "player-video-surface"
        container.accessibilityValue = hasPicture
            ? "picture" : "no-picture"
        configure(container)
        embed(backend.view, in: container)
        return container
    }
    private func configure(_ container: BackendContainerView) {
        container.vrEnabled = vrEnabled
        container.vrLayout = vrLayout
        container.vrZoom = vrZoom
        container.vrPan = vrPan
        container.videoSize = videoSize
        container.aspect = aspect
        container.applyVRTransform()
    }
    /// v1.5.2 freeze fix: swap the embedded view whenever the
    /// backend instance changes (kernel switch / fallback).
    func updateUIView(_ uiView: BackendContainerView,
                      context: Context) {
        configure(uiView)
        let hadPicture = uiView.accessibilityValue == "picture"
        uiView.accessibilityValue = hasPicture
            ? "picture" : "no-picture"
        // First decoded frame: re-centre/re-apply aspect
        // against the final full-screen bounds (the view
        // may have been laid out mid fullScreenCover
        // presentation at a narrower size, leaving the
        // picture squeezed toward the left, v1.8.66).
        if hasPicture, !hadPicture {
            DispatchQueue.main.async { [backend] in
                backend.relayout()
            }
        }
        guard uiView.subviews.first !== backend.view else { return }
        uiView.subviews.forEach { $0.removeFromSuperview() }
        embed(backend.view, in: uiView)
    }
    private func embed(_ view: UIView,
                       in container: BackendContainerView) {
        // A swapped-in backend view may carry a transform
        // from its previous container; start clean, the
        // container re-applies VR below.
        view.transform = .identity
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        container.contentView = view
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(
                equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(
                equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(
                equalTo: container.bottomAnchor),
        ])
        container.applyVRTransform()
    }
}

/// Clipping container that owns the VR transform. It
/// recomputes in layoutSubviews so rotation / resize
/// re-derives the crop for the final bounds (pan is
/// re-clamped there, never mutated), and on every SwiftUI
/// update so pan/zoom/layout/aspect/video-size changes
/// apply immediately.
private final class BackendContainerView: UIView {
    var vrEnabled = false
    var vrLayout: VRLayout = .sideBySide
    var vrZoom: CGFloat = 1
    var vrPan: CGSize = .zero
    var videoSize: CGSize?
    var aspect: PlayerAspect = .fit
    weak var contentView: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        applyVRTransform()
    }

    func applyVRTransform() {
        clipsToBounds = vrEnabled
        guard let contentView else { return }
        contentView.transform = vrEnabled
            ? VRMath.transform(container: bounds.size,
                               videoSize: videoSize,
                               aspect: aspect,
                               layout: vrLayout,
                               zoom: vrZoom, pan: vrPan)
            : .identity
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
/// fail; pan for scrub/brightness/volume and, in VR mode,
/// upper-half viewpoint pan; pinch for VR zoom). Avoids
/// iOS 17-only SwiftUI tap-location APIs.
private struct GestureLayer: UIViewRepresentable {
    /// True while the left-edge lock/unlock button is on
    /// screen: touches starting in its zone must not be
    /// claimed by these recognizers (CI #118: the single-tap
    /// recognizer toggled the controls instead of the lock
    /// button ever receiving the tap).
    var lockZoneActive: Bool = false
    var onSingleTap: () -> Void
    var onDoubleTap: (CGFloat) -> Void
    var onLongPress: (Bool) -> Void = { _ in }
    var onPinch: (CGFloat, CGSize, Bool) -> Void = { _, _, _ in }
    /// translation, start point, view size, ended
    var onDrag: (CGSize, CGPoint, CGSize, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        let single = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.singleTap))
        let double = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.doubleTap(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let pan = UIPanGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.pan(_:)))
        let longPress = UILongPressGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.longPress(_:)))
        longPress.minimumPressDuration = 0.45
        let pinch = UIPinchGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.pinch(_:)))
        // Pinch must be able to take over from a one-finger
        // pan already in flight (second finger lands while
        // dragging); every other pair keeps the default
        // exclusive behaviour.
        coordinator.pinchRecognizer = pinch
        single.delegate = coordinator
        double.delegate = coordinator
        pan.delegate = coordinator
        longPress.delegate = coordinator
        pinch.delegate = coordinator
        view.addGestureRecognizer(single)
        view.addGestureRecognizer(double)
        view.addGestureRecognizer(pan)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject,
        UIGestureRecognizerDelegate {
        var parent: GestureLayer
        weak var pinchRecognizer: UIPinchGestureRecognizer?
        private var panStart: CGPoint = .zero
        init(_ parent: GestureLayer) { self.parent = parent }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            guard parent.lockZoneActive,
                  let view = gestureRecognizer.view
            else { return true }
            let point = touch.location(in: view)
            // Lock button: 48pt at leading barPadding (16/32),
            // vertically centred. Reject a slightly larger
            // zone so edge taps still reach the button.
            let inLockZone = point.x < 96
                && abs(point.y - view.bounds.height / 2) < 48
            return !inLockZone
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith
                otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === pinchRecognizer
                || otherGestureRecognizer === pinchRecognizer
        }

        private var isPinching: Bool {
            pinchRecognizer?.state == .began
                || pinchRecognizer?.state == .changed
        }

        @objc func singleTap() { parent.onSingleTap() }
        @objc func doubleTap(_ recognizer: UITapGestureRecognizer) {
            parent.onDoubleTap(
                recognizer.location(in: recognizer.view).x)
        }
        @objc func longPress(
            _ recognizer: UILongPressGestureRecognizer) {
            // A held pinch is not a long-press boost.
            if recognizer.state == .began, isPinching { return }
            switch recognizer.state {
            case .began: parent.onLongPress(true)
            case .ended, .cancelled, .failed:
                parent.onLongPress(false)
            default: break
            }
        }
        @objc func pinch(_ recognizer: UIPinchGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let ended = recognizer.state == .ended
                || recognizer.state == .cancelled
                || recognizer.state == .failed
            guard recognizer.state == .began
                    || recognizer.state == .changed || ended
            else { return }
            parent.onPinch(recognizer.scale, view.bounds.size,
                           ended)
        }
        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view else { return }
            if recognizer.state == .began {
                panStart = recognizer.location(in: view)
            }
            let translation = recognizer.translation(in: view)
            let ended = recognizer.state == .ended
                || recognizer.state == .cancelled
                || recognizer.state == .failed
            if abs(translation.x) > 12 || abs(translation.y) > 12
                || ended {
                parent.onDrag(
                    CGSize(width: translation.x,
                           height: translation.y),
                    panStart, view.bounds.size, ended)
            }
        }
    }
}
