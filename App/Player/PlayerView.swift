import Combine
import AVFoundation
import AVKit
import CoreVideo
import MediaPlayer
import Metal
import MetalKit
import QuartzCore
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
    case kernel, rate, more, timer, episodes, audioTracks

    /// Accessibility identity of the open card, so a UI
    /// test can prove *which* panel a button opened
    /// instead of merely that some panel appeared.
    var accessibilityID: String {
        switch self {
        case .kernel: return "player-panel-kernel"
        case .rate: return "player-panel-rate"
        case .more: return "player-panel-more"
        case .timer: return "player-panel-timer"
        case .episodes: return "player-panel-episodes"
        case .audioTracks: return "player-panel-audio"
        }
    }

    var title: String {
        switch self {
        case .kernel: return "内核"
        case .rate: return "倍速"
        case .more: return "更多设置"
        case .timer: return "定时关闭"
        case .episodes: return "选集"
        case .audioTracks: return "音轨"
        }
    }
}

/// One sheet at a time, one case per page. The old
/// three independent `show*` booleans could stack /
/// cross-present (subtitle sheet over danmaku sheet),
/// which read on device as "tap danmaku, get the font
/// page". A single enum state makes that impossible:
/// setting a new case replaces the page.
///
/// 1.8.296: the enum alone was not enough on device —
/// tap the circled-D danmaku button, get the subtitle
/// sheet again. `sheet(item:)` keyed by the enum case
/// lets SwiftUI reuse the previous presentation's
/// content (both pages are NavigationStack+List, so
/// the old page's identity survives), and setting a
/// new case while the old sheet is still dismissing
/// is dropped/replayed as the old page. Every tap now
/// creates a presentation with a fresh UUID identity,
/// and a tap that lands while a sheet is up (or still
/// dismissing) is queued and presented from onDismiss
/// — the page shown is always the page tapped.
private enum PlayerSheetKind {
    case share, subtitles, danmaku
    var logName: String {
        switch self {
        case .share: return "share"
        case .subtitles: return "subtitles"
        case .danmaku: return "danmaku"
        }
    }
}

private struct PlayerSheetPresentation: Identifiable {
    let kind: PlayerSheetKind
    let id = UUID()
}

/// Single source of truth for one player control:
/// identifier, accessibility label, icon and action
/// live on the same element, so an icon row can never
/// drift one slot away from its action array (the
/// 1.8.293 report: 音轨 opened 更多设置, its neighbour
/// opened the subtitle font page). Bars render arrays
/// of these; there is no parallel icon/action list.
private struct PlayerControl: Identifiable {
    enum Icon {
        case system(String)
        /// SenPlayer's circled "D" danmaku glyph.
        case danmaku
    }
    let id: String
    let label: String
    let icon: Icon
    var isEnabled: Bool = true
    var fontSize: CGFloat?
    let action: () -> Void

    init(id: String, label: String, systemImage: String,
         isEnabled: Bool = true, fontSize: CGFloat? = nil,
         action: @escaping () -> Void) {
        self.id = id
        self.label = label
        self.icon = .system(systemImage)
        self.isEnabled = isEnabled
        self.fontSize = fontSize
        self.action = action
    }

    init(id: String, label: String, icon: Icon,
         action: @escaping () -> Void) {
        self.id = id
        self.label = label
        self.icon = icon
        self.action = action
    }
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
    @State private var sleepWork: DispatchWorkItem?
    @State private var sleepMinutes = 0
    @State private var scrubPreview: Double?
    @State private var scrubPreviewImage: UIImage?
    @State private var scrubPreviewBucket = -1
    @State private var scrubPreviewWork: DispatchWorkItem?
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
    /// update is in flight. iPad fullscreen now rotates like
    /// iPhone (enter = landscape + `immersive`, exit = back to
    /// portrait): immersive-only meant 退出全屏 never restored
    /// portrait on iPad, and physical rotation was ignored
    /// entirely (see the orientation handler), leaving the
    /// picture off-centre (偏上 / 位置错) after rotating.
    @State private var rotating = false
    /// Last root size seen by the geometry probe below; a
    /// change means rotation / resize, which must re-centre
    /// every kernel surface against the final bounds.
    @State private var lastSurfaceSize: CGSize = .zero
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
    @State private var activeSheet: PlayerSheetPresentation?
    /// Sheet tapped while another sheet was still up /
    /// dismissing; presented from onDismiss so the tap
    /// is never replayed as the previous page.
    @State private var pendingSheetKind: PlayerSheetKind?
    /// On-picture subtitle position panel (opened from
    /// the subtitle sheet): while up, a sample subtitle
    /// is overlaid on the picture and follows the
    /// panel's sliders live.
    @State private var adjustingSubtitlePosition = false
    @State private var danmakuTask: Task<Void, Never>?
    /// Count from a manual mount inside the danmaku
    /// sheet; flashed as 「已挂载 N 条弹幕」 on the video
    /// when the sheet closes (flashing immediately
    /// would expire underneath the sheet).
    @State private var danmakuMountNoticeCount: Int?
    @State private var dragAnchor: DragAnchor?
    @State private var episodeIndex = 0
    @State private var episodeTitle = ""
    @State private var boostRate: Float?
    /// VR 360 全景: the frame is treated as an
    /// equirectangular panorama and re-projected by a Metal
    /// shader (see PanoramaView) — drag in the upper half to
    /// look around (yaw wraps 360°, pitch clamps), lower
    /// half keeps scrub/brightness/volume, pinch changes
    /// the field of view. Off removes the panorama layer
    /// entirely, so the original picture is exactly restored.
    @State private var vrEnabled = false
    @State private var vrLayout: VRLayout = .full
    @AppStorage("vrQuality") private var vrQualityRaw = VRQuality.balanced.rawValue
    private var vrQuality: VRQuality {
        VRQuality(rawValue: vrQualityRaw) ?? .balanced
    }
    /// Viewpoint box (see VRViewpoint): held in
    /// @State only for identity; mutating its
    /// fields does not re-render the player.
    @State private var vrViewpoint = VRViewpoint()
    /// Panorama texture state: the layer stays transparent
    /// (original picture visible) until the first real frame
    /// lands, and again if frame capture fails, instead
    /// of covering the
    /// picture with black.
    @State private var vrFrameState: VRFrameState = .waiting
    /// One automatic switch to the system kernel per VR
    /// session when frame capture fails on VLC/mpv; a
    /// second failure (system kernel, or the switch rolled
    /// back) keeps the original picture + prompt instead
    /// of looping between kernels.
    @State private var vrAutoSwitchedToSystem = false
    /// FOV captured when the pinch began (scale is relative
    /// to pinch start); non-nil also marks "pinching" so taps
    /// and long-press boost stay out of the way.
    @State private var vrPinchAnchorFOV: Double?
    /// A pan that was in flight when a pinch took over must
    /// not resume afterwards: its cumulative translation
    /// would jump the viewpoint / scrub position.
    @State private var vrSuppressDrag = false
    /// Normal (non-VR) pinch zoom: scale 1...4, kept
    /// after release, one-finger drag pans the enlarged
    /// picture, double-tap resets (double-tap seek/pause
    /// only applies at 1x, so the two never conflict).
    @State private var zoomScale: CGFloat = 1
    @State private var zoomOffset: CGSize = .zero
    @State private var pinchAnchorScale: CGFloat?
    @State private var zoomPanAnchorOffset: CGSize?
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
        // iPad: landscape (however reached — button or
        // physical rotation) or immersive counts as
        // fullscreen, so the button always offers
        // 退出全屏 back to portrait instead of toggling
        // immersive while stuck landscape.
        isRegular ? (immersive || isLandscape) : isLandscape
    }

    @ViewBuilder
    private var incomingLayer: some View {
        if let incoming = controller.incomingBackend {
            BackendView(backend: incoming, hasPicture: false)
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .scaleEffect(vrEnabled ? 1 : zoomScale)
                .offset(vrEnabled ? .zero : zoomOffset)
                .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var backendLayer: some View {
        if let backend = controller.backend {
            BackendView(backend: backend,
                        hasPicture: controller.hasVideoOutput)
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .scaleEffect(vrEnabled ? 1 : zoomScale)
                .offset(vrEnabled ? .zero : zoomOffset)
                .ignoresSafeArea()
        }
    }

    /// Metal frame layer: 360 panorama while VR is
    /// on; FLAT rendering whenever the live backend
    /// is the VR pipeline in normal mode (8K source,
    /// three kernels cannot present it) and while
    /// an exit-VR switch is in flight (retained
    /// until incoming ready, then backend swaps and
    /// this layer goes with it). Transparent until
    /// a real frame arrives.
    @ViewBuilder
    private var panoramaLayer: some View {
        if let backend = controller.backend,
           vrEnabled || backend is VRBackend {
            PanoramaView(
                backend: backend,
                layout: vrEnabled ? vrLayout : .flat,
                quality: vrQuality,
                viewpoint: vrViewpoint,
                videoSize: controller.videoInfo?.size,
                aspect: controller.aspect,
                isPlaying: controller.isPlaying,
                captureSuspended:
                    controller.isSwitchingKernel
                    || controller.isBuffering,
                frameState: vrFrameState,
                onFrameState: { state in
                    handleVRFrameState(state)
                })
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .scaleEffect(vrEnabled ? 1 : zoomScale)
                .offset(vrEnabled ? .zero : zoomOffset)
                .ignoresSafeArea()
                .opacity(vrEnabled
                    ? (vrFrameState == .live ? 1 : 0)
                    : 1)
                .allowsHitTesting(false)
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Layer order during a switch: incoming
            // normally loads UNDER the retained last
            // frame. Exception: outgoing is the VR
            // pipeline, whose own view is an opaque
            // black blankView — under it the incoming
            // kernel presented into a covered surface
            // and ready false-positived over black
            // (exit-VR black-with-audio, all three
            // kernels). Then incoming goes ABOVE the
            // blankView but BELOW the retained
            // panorama/flat layer, which stays up
            // until the incoming is ready and swaps.
            if controller.backend is VRBackend {
                backendLayer
                incomingLayer
                panoramaLayer
            } else {
                incomingLayer
                backendLayer
                panoramaLayer
            }
            gestureLayer
            // Embedded (invisible) volume view: the system-volume
            // slider only works while in the hierarchy.
            VolumeSliderHost()
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
            // Centre indicators are display-only: without
            // allowsHitTesting(false) the buffering/loading
            // card sits over the gesture layer and eats the
            // long-press boost (CI #128 iPad, where buffering
            // outlasted the next-episode tap).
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
                .allowsHitTesting(false)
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
                .allowsHitTesting(false)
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
                .allowsHitTesting(false)
            }
            if let seekFlash {
                seekRipple(seekFlash)
            }
            if let preview = scrubPreview {
                VStack(spacing: 6) {
                    if let scrubPreviewImage {
                        Image(uiImage: scrubPreviewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 160, height: 90)
                            .clipShape(RoundedRectangle(
                                cornerRadius: 8))
                    }
                    Text("\(timeText(preview)) / \(timeText(controller.duration))")
                        .font(.subheadline.bold()
                            .monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(8)
                // Plain fill, not material: a blur
                // pass over playing video every
                // drag tick is main/GPU work the
                // scrub does not need.
                .background(Color.black.opacity(0.55),
                            in: RoundedRectangle(
                                cornerRadius: 12))
                .allowsHitTesting(false)
                .accessibilityIdentifier("player-scrub-preview")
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
                    .allowsHitTesting(false)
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
        // VR frame-capture failure stays visible (not just
        // a transient HUD): the panorama layer is
        // transparent and the original picture shows, and
        // this badge says why dragging does nothing.
        .overlay(alignment: .top) {
            if vrEnabled, vrFrameState == .failed {
                Label("全景取帧失败 · 已显示原画面",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.55),
                                in: Capsule())
                    .padding(.top, isRegular ? 76 : 64)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("player-vr-failed")
            }
        }
        // v1.8.65: net speed is not resident — it shows and
        // hides together with the controls (tap screen).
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
        // sits above the bottom bar when controls show;
        // user position offset applies inside the overlay.
        .overlay {
            SubtitleOverlay(
                currentTime: controller.currentTime,
                bottomPadding: controlsVisible ? 118 : 36,
                // Sample line while the subtitle sheet /
                // position panel is open, so position
                // sliders move it on the picture live
                // (visible around the iPad sheet, and in
                // full once the on-picture panel replaces
                // the sheet on iPhone).
                previewText: activeSheet?.kind == .subtitles
                    || adjustingSubtitlePosition
                    ? "字幕预览 Preview" : nil)
        }
        // Danmaku above backend/gesture/bars/subtitle on
        // every kernel (system/VLC/mpv share this one
        // overlay); only the panel + lock sit above it.
        // isPlaying/rate drive its smooth clock between
        // the controller's 0.5s polls; paused freezes it
        // with the picture.
        .overlay {
            DanmakuOverlay(
                currentTime: controller.currentTime,
                isPlaying: controller.isPlaying,
                rate: Double(controller.rate))
        }
        .overlay {
            if let openPanel, !locked {
                panelOverlay(openPanel)
            }
        }
        // Subtitle position panel pinned to the top, so
        // the sample subtitle at the bottom of the
        // picture stays visible while its sliders move.
        .overlay(alignment: .top) {
            if adjustingSubtitlePosition, !locked {
                SubtitlePositionPanel {
                    adjustingSubtitlePosition = false
                    scheduleHideControls()
                }
                .padding(.top, isRegular ? 76 : 64)
                .transition(.opacity)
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
        .overlay(alignment: .bottomLeading) {
            if locked {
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
                .padding(.bottom, isRegular ? 22 : 12)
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
                if url.isFileURL {
                    MountedVideoThumbnailer.shared
                        .setPlaybackPaused(true)
                }
                DiskPrecache.prefetchHead(url)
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
            MountedVideoThumbnailer.shared
                .setPlaybackPaused(false)
            UIApplication.shared.isIdleTimerDisabled = false
            cancelScrubPreview()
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
            } else if immersive,
                      UIDevice.current.orientation.isPortrait {
                // Fullscreen forced landscape while the iPad
                // itself is held portrait; leaving the player
                // must not strand the shell sideways (the
                // pad mask is .all, so nothing else rotates
                // it back). Device held landscape: leave it.
                requestOrientation(.portrait) { _ in }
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
            // Any rotation re-centres the kernel surfaces
            // against the final bounds (each backend's
            // relayout repeats after the animation settles).
            // This was missing on iPad — the handler returned
            // before doing anything — so a surface laid out
            // for the old orientation stayed 偏上/错位.
            relayoutSurfaces()
            if isRegular {
                // Sync the fullscreen button with physical
                // rotation, guarded like iPhone so the
                // notification for a button-requested rotation
                // cannot undo the tap's intent (run #39).
                guard !rotating,
                      Date().timeIntervalSince(
                        lastFullscreenTap) > 1.5
                else { return }
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.4) {
                    guard !rotating,
                          Date().timeIntervalSince(
                            lastFullscreenTap) > 1.5
                    else { return }
                    isLandscape =
                        currentInterfaceOrientation.isLandscape
                    if !isLandscape { immersive = false }
                }
                return
            }
            guard !locked else { return }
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
        .onChange(of: controller.kernel) { _ in
            // New kernel = new frame source; a previous
            // kernel's capture failure must not stick.
            if vrEnabled { vrFrameState = .waiting }
            // Track ids are per-backend; never offer the
            // old kernel's audio/subtitle tracks.
            cachedAudioTracks = []
            cachedSubtitleTracks = []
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
        // Root-size probe: rotation/resize changes this size
        // even when no @State flips (iPad portrait<->landscape
        // keeps the regular size class, so SwiftUI may not
        // re-render at all) — the missing trigger behind the
        // iPad picture staying off-centre after rotating.
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { noteSurfaceSize(geo.size) }
                    .onChange(of: geo.size) { size in
                        noteSurfaceSize(size)
                    }
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            if let count = danmakuMountNoticeCount {
                danmakuMountNoticeCount = nil
                flashHUD(
                    DanmakuStore.mountNoticeText(count: count),
                    hold: 2.5)
            }
            // A button tapped while this sheet was up /
            // dismissing queued its page; present it now
            // that the old page is fully gone.
            if let pending = pendingSheetKind {
                pendingSheetKind = nil
                activeSheet = PlayerSheetPresentation(
                    kind: pending)
                AppLog.log(
                    "player sheet presented (queued): "
                    + pending.logName,
                    category: "player")
            }
        }) { sheet in
            switch sheet.kind {
            case .share:
                if let screenshot {
                    ShareSheet(items: [screenshot])
                }
            case .subtitles:
                SubtitleSheetView(
                    videoTitle: displayTitle,
                    embeddedTracks: cachedSubtitleTracks,
                    onSelectEmbedded: { trackID in
                        controller.backend?
                            .selectSubtitleTrack(trackID)
                        if trackID >= 0 {
                            // Embedded + external overlay
                            // together double-print every
                            // line; picking an embedded
                            // track drops the external one.
                            SubtitleStore.shared.clear()
                        }
                    },
                    onAdjustPosition: {
                        // Panel goes up under the sheet; the
                        // sheet's dismiss reveals it over the
                        // picture with the sample subtitle.
                        adjustingSubtitlePosition = true
                        controlsVisible = true
                    })
            case .danmaku:
                DanmakuSheetView(
                    videoTitle: episodeTitle.isEmpty
                        ? displayTitle
                        : "\(DanmakuStore.splitTitle(title).0) \(episodeTitle)",
                    ownerTitle: displayTitle,
                    onMounted: { count in
                        danmakuMountNoticeCount = count
                    })
            }
        }
    }

    /// Present a player sheet page. Fresh UUID identity
    /// per tap (no stale-content reuse), and if a sheet
    /// is already up the request queues behind its
    /// dismissal instead of being dropped or replayed
    /// as the previous page (D button opening 字幕).
    private func presentSheet(_ kind: PlayerSheetKind) {
        AppLog.log("player sheet requested: "
                   + kind.logName, category: "player")
        if activeSheet != nil {
            pendingSheetKind = kind
            activeSheet = nil
        } else {
            activeSheet = PlayerSheetPresentation(
                kind: kind)
        }
    }

    /// Hardware-keyboard shortcuts (iPad): space play/pause,
    /// ←/→ seek ±10s, ↑/↓ volume, F fullscreen, Esc exit.
    private var keyboardShortcuts: some View {
        Group {
            Button("") { if !locked { togglePlayWithHUD() } }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { if !locked { seekFlashHUD(by: -SeekStepSettings.seconds) } }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { if !locked { seekFlashHUD(by: SeekStepSettings.seconds) } }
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
                guard !locked, vrPinchAnchorFOV == nil,
                      pinchAnchorScale == nil
                else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    controlsVisible.toggle()
                }
                if controlsVisible { scheduleHideControls() }
            },
            onDoubleTap: { x in
                guard !locked, vrPinchAnchorFOV == nil,
                      pinchAnchorScale == nil
                else { return }
                // Zoomed in: double-tap resets the picture
                // instead of seek/pause. At 1x the old
                // left/right seek, centre pause applies.
                if !vrEnabled, zoomScale > 1.01 {
                    resetZoom(animated: true)
                    flashHUD("画面已复位")
                    scheduleHideControls()
                    return
                }
                let width = UIScreen.main.bounds.width
                if x < width / 3 {
                    seekFlashHUD(by: -SeekStepSettings.seconds)
                } else if x > width * 2 / 3 {
                    seekFlashHUD(by: SeekStepSettings.seconds)
                } else {
                    togglePlayWithHUD()
                }
            },
            onLongPress: { began in
                // Only the start is blocked while pinching:
                // the end must always restore the rate.
                guard !locked else { return }
                if began, (vrPinchAnchorFOV != nil
                    || pinchAnchorScale != nil) { return }
                if began {
                    boostRate = controller.rate
                    controller.setRate(2, persist: false)
                    PBHaptics.tap()
                } else if let previous = boostRate {
                    controller.setRate(previous, persist: false)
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
                guard !locked else {
                    vrPinchAnchorFOV = nil
                    pinchAnchorScale = nil
                    if ended { vrSuppressDrag = false }
                    return
                }
                if vrEnabled {
                    // VR panorama: pinch changes FOV.
                    if vrPinchAnchorFOV == nil {
                        vrPinchAnchorFOV = vrViewpoint.fovDegrees
                        dragAnchor = nil
                        scrubPreview = nil
                        vrSuppressDrag = true
                    }
                    if let anchorFOV = vrPinchAnchorFOV {
                        // Pinch out = zoom in = narrower FOV.
                        vrViewpoint.fovDegrees = VRMath.clampedFOV(
                            anchorFOV / Double(scale))
                    }
                    if ended { vrPinchAnchorFOV = nil }
                    return
                }
                // Normal playback: pinch zooms the picture,
                // kept after release.
                if pinchAnchorScale == nil {
                    pinchAnchorScale = zoomScale
                    dragAnchor = nil
                    scrubPreview = nil
                    zoomPanAnchorOffset = nil
                    vrSuppressDrag = true
                }
                if let anchor = pinchAnchorScale {
                    zoomScale = ZoomMath.clampedScale(
                        anchor * scale)
                    zoomOffset = ZoomMath.clampedOffset(
                        zoomOffset, scale: zoomScale,
                        viewSize: viewSize)
                }
                if ended {
                    pinchAnchorScale = nil
                    if zoomScale < 1.05 {
                        resetZoom(animated: true)
                    } else {
                        flashHUD(String(
                            format: "画面 %.1fx · 双击复位",
                            Double(zoomScale)))
                    }
                }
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
                // Zoomed picture: one-finger drag pans it
                // (scrub/brightness/volume return at 1x).
                // BUT a drag starting in the bottom
                // controls strip (progress bar area)
                // must scrub, never pan (device
                // 2026-12-28: after pinch zoom the
                // progress bar was unusable, drags
                // panned the picture). The progress
                // bar's own high-priority gesture does
                // the scrub; the gesture layer stands
                // down for that strip entirely.
                if !vrEnabled, zoomScale > 1.01,
                   ZoomMath.isControlsZone(
                       start: start, viewSize: viewSize) {
                    if ended { zoomPanAnchorOffset = nil }
                    return
                }
                if !vrEnabled, zoomScale > 1.01 {
                    if zoomPanAnchorOffset == nil {
                        zoomPanAnchorOffset = zoomOffset
                    }
                    if let anchor = zoomPanAnchorOffset {
                        zoomOffset = ZoomMath.clampedOffset(
                            CGSize(
                                width: anchor.width
                                    + translation.width,
                                height: anchor.height
                                    + translation.height),
                            scale: zoomScale,
                            viewSize: viewSize)
                    }
                    if ended { zoomPanAnchorOffset = nil }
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
                    cancelScrubPreview()
                    if let preview = scrubPreview {
                        controller.seek(to: preview)
                    }
                    scrubPreview = nil
                    dragAnchor = nil
                    vrViewpoint.isDragging = false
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
            // disables the episode swipe: upper half looks
            // around the panorama, lower half keeps the
            // level drags).
            if shortDramaMode, !vrEnabled, abs(dy) > abs(dx) {
                return
            }
            // Gesture partition. VR on: a drag starting in
            // the upper half looks around the 360 panorama
            // (any direction); the lower half keeps the
            // existing horizontal scrub and vertical
            // brightness (left) / volume (right). VR off:
            // exactly the old behaviour everywhere. Sizes
            // come from the gesture view itself, not
            // UIScreen, so landscape partitions are right.
            let mode: DragAnchor.Mode
            if vrEnabled, start.y < viewSize.height / 2 {
                mode = .vrLook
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
                startVRYaw: vrViewpoint.yaw,
                startVRPitch: vrViewpoint.pitch)
        }
        guard let anchor = dragAnchor else { return }
        let height = max(viewSize.height, 1)
        switch anchor.mode {
        case .vrLook:
            // Content follows the finger (grab the world):
            // yaw wraps the full 360°, pitch clamps short
            // of the poles. Sensitivity scales with FOV so
            // a zoomed-in view moves slower.
            let look = VRMath.look(
                yaw: anchor.startVRYaw,
                pitch: anchor.startVRPitch,
                dx: dx, dy: dy,
                viewHeight: viewSize.height,
                fovDegrees: vrViewpoint.fovDegrees)
            vrViewpoint.isDragging = true
            vrViewpoint.yaw = look.yaw
            vrViewpoint.pitch = look.pitch
        case .scrub:
            let width = max(viewSize.width, 1)
            let delta = Double(dx / width) * 120
            scrubPreview = min(max(anchor.startTime + delta, 0),
                               controller.duration)
            updateScrubPreviewImage()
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

    /// Debounced preview: only extract when the
    /// drag pauses on a bucket for 250ms. The
    /// 1.8.277 version fired a generator per
    /// bucket crossed, piling decoders onto the
    /// playing video until the app froze. VR
    /// keeps the time-only preview (8K frame
    /// extraction fights the panorama pipeline).
    private func updateScrubPreviewImage() {
        guard let preview = scrubPreview, let url,
              !vrEnabled
        else { return }
        let bucket = Int(preview / 5)
        guard bucket != scrubPreviewBucket else { return }
        scrubPreviewBucket = bucket
        scrubPreviewWork?.cancel()
        let work = DispatchWorkItem {
            guard scrubPreview != nil else { return }
            DiskPrecache.previewImage(
                url: url, at: preview) { img in
                if let img, scrubPreview != nil {
                    scrubPreviewImage = img
                }
            }
        }
        scrubPreviewWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.25, execute: work)
    }

    /// Scrub ended: kill pending/in-flight
    /// preview work before the seek so nothing
    /// competes with seek landing.
    private func cancelScrubPreview() {
        scrubPreviewWork?.cancel()
        scrubPreviewWork = nil
        scrubPreviewBucket = -1
        scrubPreviewImage = nil
        DiskPrecache.cancelPreview()
    }

    /// Re-read track lists at tap time (once, not per
    /// render): the duration-change cache fill can run
    /// before the backend knows its tracks, and episode
    /// switches change them under a warm cache.
    private func refreshTracks() {
        guard let backend = controller.backend else { return }
        cachedAudioTracks = backend.audioTracks()
        cachedSubtitleTracks = backend.subtitleTracks()
    }

    private func setSleepTimer(_ minutes: Int) {
        sleepWork?.cancel()
        sleepWork = nil
        sleepMinutes = minutes
        openPanel = nil
        if minutes > 0 {
            let work = DispatchWorkItem {
                if controller.isPlaying {
                    controller.togglePlay()
                }
                sleepMinutes = 0
                flashHUD("定时关闭：已暂停")
            }
            sleepWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now()
                    + Double(minutes) * 60,
                execute: work)
            flashHUD("\(minutes) 分钟后暂停")
        } else {
            flashHUD("定时已关闭")
        }
        scheduleHideControls()
    }

    private func seekFlashHUD(by delta: Double) {
        controller.seek(by: delta)
        seekFlash = SeekFlash(forward: delta > 0)
        flashHUD(delta > 0 ? "+\(Int(delta)) 秒" : "\(Int(delta)) 秒")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            withAnimation(.easeOut(duration: 0.2)) { seekFlash = nil }
        }
    }

    // MARK: Bars

    // MARK: Control descriptors (single source)
    //
    // Every bar button is one PlayerControl value:
    // id + label + icon + action together. Rendering
    // iterates these arrays, so icon order and action
    // order cannot drift apart.

    private var backControl: PlayerControl {
        PlayerControl(id: "player-back", label: "返回",
                      systemImage: "xmark") { dismiss() }
    }

    private var rotateControl: PlayerControl {
        // Label names the action the tap performs and
        // flips with state (it used to stay 旋转屏幕
        // while the fullscreen UI test — and the user —
        // expected 全屏/退出全屏).
        PlayerControl(
            id: "player-fullscreen",
            label: effectiveFullscreen ? "退出全屏" : "全屏",
            systemImage: "arrow.triangle.2.circlepath",
            isEnabled: !rotating) {
            toggleFullscreen()
        }
    }

    private var topRightControls: [PlayerControl] {
        [
            PlayerControl(
                id: "player-vr-toggle",
                label: vrEnabled ? "退出全景" : "全景模式",
                systemImage: vrEnabled
                    ? "view.3d" : "eyeglasses") { toggleVR() },
            PlayerControl(id: "player-pip", label: "画中画",
                          systemImage: "pip.enter") {
                startPiP()
            },
            PlayerControl(id: "player-screenshot",
                          label: "截图",
                          systemImage: "camera") {
                takeScreenshot()
            },
            PlayerControl(
                id: "player-sleep-timer", label: "定时关闭",
                systemImage: sleepMinutes > 0
                    ? "timer.circle.fill" : "timer") {
                openPanel = openPanel == .timer
                    ? nil : .timer
            },
        ]
    }

    /// Bottom-right row, left to right: 音轨 / 字幕 /
    /// 弹幕 / 更多. Each opens its own panel or sheet —
    /// 音轨 used to open the 更多设置 panel with the
    /// track rows buried under 倍速/内核/截图, and the
    /// subtitle button (a playlist-looking icon) opened
    /// a sheet whose first screen was font settings
    /// with no embedded-track choice at all.
    private var bottomRightControls: [PlayerControl] {
        [
            PlayerControl(id: "player-audio-tracks",
                          label: "音轨",
                          systemImage: "waveform") {
                if openPanel == .audioTracks {
                    openPanel = nil
                } else {
                    refreshTracks()
                    openPanel = .audioTracks
                }
            },
            PlayerControl(id: "player-subtitles",
                          label: "字幕",
                          systemImage: "captions.bubble") {
                refreshTracks()
                openPanel = nil
                presentSheet(.subtitles)
            },
            PlayerControl(id: "player-danmaku",
                          label: "弹幕", icon: .danmaku) {
                openPanel = nil
                presentSheet(.danmaku)
            },
            // 画面适应 outside 更多 (user 2027-01-03):
            // one tap cycles 适应/填充裁剪 right here.
            PlayerControl(
                id: "player-aspect",
                label: "画面适应：\(controller.aspect.label)",
                systemImage: "aspectratio") {
                controller.setAspect(
                    controller.aspect.next)
                flashHUD(
                    "画面比例：\(controller.aspect.label)")
            },
            PlayerControl(id: "player-more-menu",
                          label: "更多",
                          systemImage: "ellipsis.circle") {
                openPanel = openPanel == .more
                    ? nil : .more
            },
        ]
    }

    private var transportControls: [PlayerControl] {
        let step = Int(SeekStepSettings.seconds)
        return [
            PlayerControl(id: "player-prev-episode",
                          label: "上一集",
                          systemImage: "backward.end.fill",
                          isEnabled: hasPrevEpisode) {
                switchEpisode(to: episodeIndex - 1)
            },
            PlayerControl(
                id: "player-seek-back",
                label: "快退 \(step) 秒",
                systemImage: "arrow.counterclockwise") {
                seekFlashHUD(
                    by: -SeekStepSettings.seconds)
            },
            PlayerControl(
                id: "player-play-pause",
                label: controller.isPlaying ? "暂停" : "播放",
                systemImage: controller.isPlaying
                    ? "pause.fill" : "play.fill",
                fontSize: isRegular ? 30 : 26) {
                togglePlayWithHUD()
            },
            PlayerControl(
                id: "player-seek-forward",
                label: "快进 \(step) 秒",
                systemImage: "arrow.clockwise") {
                seekFlashHUD(
                    by: SeekStepSettings.seconds)
            },
            PlayerControl(id: "player-next-episode",
                          label: "下一集",
                          systemImage: "forward.end.fill",
                          isEnabled: hasNextEpisode) {
                switchEpisode(to: episodeIndex + 1)
            },
        ]
    }

    private var lockControl: PlayerControl {
        PlayerControl(id: "player-lock", label: "锁屏",
                      systemImage: "lock.open") {
            locked = true
            controlsVisible = false
            flashHUD("已锁屏，点左下锁图标解锁")
        }
    }

    private var episodeListControl: PlayerControl {
        PlayerControl(id: "player-episode-list",
                      label: "选集列表",
                      systemImage: "list.bullet") {
            openPanel = openPanel == .episodes
                ? nil : .episodes
        }
    }

    /// SenPlayer-style top bar (user screenshot
    /// 2027-01-01): left close / AirPlay / rotate,
    /// centre file name, right panorama / PiP /
    /// screenshot / sleep timer. Plain white icons
    /// with shadow, no glass circles.
    private var topBar: some View {
            HStack(spacing: isRegular ? 14 : 2) {
                senIcon(backControl)
                AirPlayButton()
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("投屏")
                    .accessibilityIdentifier("player-airplay")
                senIcon(rotateControl)
                Spacer(minLength: 4)
                Text(displayTitle)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .shadow(color: .black.opacity(0.5),
                            radius: 4, y: 1)
                Spacer(minLength: 4)
                ForEach(topRightControls) { control in
                    senIcon(control)
                }
            }
            .padding(.horizontal, barPadding)
            .padding(.top, isRegular ? 16 : 8)
            .padding(.bottom, 14)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0.45), .clear],
                    startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .top))
        .transition(.opacity)
    }

    /// One control, one 44x44pt hit area (HIG minimum;
    /// the old 36pt frames with 18pt spacing let a
    /// thumb land between two buttons and hit the
    /// neighbour). Frames never overlap: bar spacing
    /// is added *between* the 44pt frames.
    private func senIcon(
        _ control: PlayerControl
    ) -> some View {
        Button {
            // Every bar tap is logged with the control's
            // own id+label, so a device log shows exactly
            // which button was hit vs which page opened
            // (D-vs-字幕 report, 1.8.296).
            AppLog.log("player control tapped: "
                       + "\(control.id) (\(control.label))",
                       category: "player")
            control.action()
        } label: {
            Group {
                switch control.icon {
                case .system(let systemImage):
                    Image(systemName: systemImage)
                        .font(.system(
                            size: control.fontSize
                                ?? (isRegular ? 22 : 19),
                            weight: .regular))
                case .danmaku:
                    Text("D")
                        .font(.system(size: 15,
                                      weight: .semibold))
                        .frame(width: 26, height: 26)
                        .overlay(Circle().stroke(
                            .white.opacity(0.9),
                            lineWidth: 1.4))
                }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5),
                    radius: 4, y: 1)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pbPlain)
        .disabled(!control.isEnabled)
        .opacity(control.isEnabled ? 1 : 0.35)
        .accessibilityLabel(control.label)
        .accessibilityIdentifier(control.id)
    }

    /// SenPlayer-style bottom (user screenshot
    /// 2027-01-01): stream info left + track /
    /// subtitle / danmaku / more right; thin
    /// progress flanked by times; lock left,
    /// prev / seek-back / play / seek-forward /
    /// next centre, episode list right.
    private var bottomBar: some View {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Text(controller.videoInfo?.senLabel
                         ?? "HW")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.5),
                                radius: 4, y: 1)
                        .lineLimit(1)
                        .accessibilityIdentifier(
                            "player-video-info")
                    Spacer(minLength: 8)
                    ForEach(bottomRightControls) { control in
                        senIcon(control)
                    }
                }
                HStack(spacing: 10) {
                    Text(timeText(
                        scrubPreview
                        ?? controller.currentTime))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                        .accessibilityIdentifier("player-time")
                    progressBar
                    Text(timeText(controller.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .accessibilityIdentifier(
                            "player-duration")
                }
                HStack(spacing: 0) {
                    senIcon(lockControl)
                    Spacer(minLength: 0)
                    HStack(spacing: isRegular ? 24 : 8) {
                        ForEach(transportControls) { control in
                            senIcon(control)
                        }
                    }
                    Spacer(minLength: 0)
                    senIcon(episodeListControl)
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, barPadding)
            .padding(.top, 18)
            .padding(.bottom, isRegular ? 22 : 12)
            .background(
                LinearGradient(
                    colors: [.clear, .black.opacity(0.45)],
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
                    .fill(.white.opacity(0.35))
                    .frame(height: scrubbing ? 5 : 3)
                Capsule()
                    .fill(.white.opacity(0.5))
                    .frame(width: width * controller.bufferedFraction,
                           height: scrubbing ? 5 : 3)
                Capsule()
                    .fill(.white)
                    .frame(width: width * played,
                           height: scrubbing ? 5 : 3)
                Circle()
                    .fill(.white)
                    .frame(width: scrubbing ? 16 : 0,
                           height: scrubbing ? 16 : 0)
                    .shadow(color: .black.opacity(0.4), radius: 3, y: 1)
                    .offset(x: width * played
                            - (scrubbing ? 8 : 0))
            }
            .frame(height: 24)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let fraction = min(max(
                            value.location.x / width, 0), 1)
                        if scrubPreview == nil { PBHaptics.tap() }
                        scrubPreview = fraction * controller.duration
                        updateScrubPreviewImage()
                    }
                    .onEnded { _ in
                        cancelScrubPreview()
                        if let preview = scrubPreview {
                            controller.seek(to: preview)
                        }
                        scrubPreview = nil
                    })
        }
        .frame(height: 24)
        .accessibilityIdentifier("player-progress")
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
    /// errors revert state. iPad runs the same rotation
    /// path (plus immersive): immersive-only fullscreen
    /// never rotated, so 退出全屏 could not restore portrait
    /// once the iPad was landscape. The pad orientation
    /// mask is .all, so the geometry request is honoured
    /// without OrientationLock pinning.
    private func toggleFullscreen() {
        PBHaptics.tap()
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
        // iPad toggles against effectiveFullscreen so a
        // physically-rotated landscape (immersive off) also
        // exits back to portrait; iPhone against isLandscape
        // exactly as before.
        let targetLandscape = isRegular
            ? !effectiveFullscreen : !isLandscape
        lastFullscreenTap = Date()
        isLandscape = targetLandscape
        if isRegular { immersive = targetLandscape }
        rotating = true
        rotationGeneration += 1
        let generation = rotationGeneration
        // Pin and KEEP pinned (see manualPinLandscape): the
        // old 1.2s release back to auto-rotate is what made
        // 退出全屏 snap back to landscape in the user's hand.
        // iPad has no pin (mask is .all; a pin would only
        // make the orientation handler ignore real physical
        // rotation and leave isLandscape stale).
        manualPinLandscape = isRegular ? nil : targetLandscape
        if !isRegular {
            OrientationLock.pin(
                targetLandscape ? .landscape : .portrait)
        }
        flashHUD(targetLandscape ? "全屏" : "退出全屏")
        // Keep bars up so the button visibly flips (run #46
        // iPad), then auto-hide while playing.
        controlsVisible = true
        scheduleHideControls()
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
            relayoutSurfaces()
            scheduleHideControls()
        }
        requestOrientation(targetLandscape ? .landscape : .portrait) { error in
            DispatchQueue.main.async {
                guard rotationGeneration == generation else { return }
                if error == nil
                    || currentInterfaceOrientation.isLandscape
                        == targetLandscape {
                    rotating = false
                    relayoutSurfaces()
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
                relayoutSurfaces()
                return
            }
            if !isRegular {
                OrientationLock.pin(
                    targetLandscape ? .landscape : .portrait)
            }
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
                        relayoutSurfaces()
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
                        if !isRegular {
                            OrientationLock.release()
                        }
                        isLandscape =
                            currentInterfaceOrientation.isLandscape
                        if isRegular {
                            immersive = isLandscape
                        }
                        rotating = false
                        relayoutSurfaces()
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

    /// Re-centre the active (and incoming, mid kernel-switch)
    /// surfaces. Each backend repeats its relayout after the
    /// rotation animation settles, and repeat calls collapse
    /// into the latest schedule, so calling this on every
    /// intermediate size is safe.
    private func relayoutSurfaces() {
        controller.backend?.relayout()
        controller.incomingBackend?.relayout()
    }

    private func noteSurfaceSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
              size != lastSurfaceSize else { return }
        lastSurfaceSize = size
        relayoutSurfaces()
        // iPad only: keep isLandscape truthful across
        // physical rotation / window resize. iPhone keeps
        // its intent+pin semantics untouched — syncing from
        // intermediate animation sizes there is the run #39
        // undo-the-toggle bug. The tap-recency guard covers
        // the same race for button-requested iPad rotation,
        // whose intent toggleFullscreen already set.
        guard isRegular, !rotating,
              Date().timeIntervalSince(lastFullscreenTap) > 1.5
        else { return }
        let landscape = size.width > size.height
        if isLandscape != landscape {
            isLandscape = landscape
            if !landscape { immersive = false }
        }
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
                // Resolved to a local file: retry
                // auto-mount with the URL so its
                // same-directory sidecar can match
                // (the onAppear attempt had no URL).
                if result.url.isFileURL {
                    autoMountSubtitle(
                        videoURL: result.url)
                }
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

    // MARK: Custom glass panels (replacing SwiftUI Menu)

    private func panelOverlay(_ panel: PlayerPanel) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { openPanel = nil }
            // Anchor near the opening button: timer is
            // top-right; 音轨/更多/选集 live in the bottom
            // bar, so their cards rise from the bottom
            // instead of appearing at the opposite corner
            // (选集 used to open top-right).
            VStack {
                if panel != .timer { Spacer() }
                HStack {
                    Spacer()
                    panelCard(panel)
                }
                if panel == .timer { Spacer() }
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
                // Every card names itself: the user (and
                // the UI test) can see which panel a
                // button opened, not just a list of rows.
                panelHeader(panel.title,
                            identifier: panel.accessibilityID
                                + "-title")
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
                case .timer:
                    ForEach([0, 15, 30, 45, 60, 90],
                            id: \.self) { minutes in
                        panelItem(
                            minutes == 0 ? "关闭定时"
                                : "\(minutes) 分钟后暂停",
                            icon: sleepMinutes == minutes
                                ? "checkmark" : "timer",
                            identifier:
                                "player-sleep-\(minutes)") {
                            setSleepTimer(minutes)
                        }
                    }
                case .episodes:
                    if episodes.isEmpty {
                        Text("无选集")
                            .font(.caption)
                            .foregroundStyle(
                                .white.opacity(0.65))
                            .padding(14)
                    }
                    ForEach(Array(episodes.enumerated()),
                            id: \.offset) { index, ep in
                        panelItem(
                            ep.name.isEmpty
                                ? "第\(index + 1)集" : ep.name,
                            icon: index == episodeIndex
                                ? "checkmark" : "play.circle",
                            identifier:
                                "player-episode-\(index)") {
                            switchEpisode(to: index)
                            openPanel = nil
                        }
                    }
                case .more:
                    panelItem("倍速 \(String(format: "%g", controller.rate))x",
                              icon: "speedometer",
                              identifier: "player-more-rate") {
                        openPanel = .rate
                    }
                    panelItem("画面比例：\(controller.aspect.label)",
                              icon: "aspectratio",
                              identifier: "player-more-aspect",
                              closesPanel: false) {
                        controller.setAspect(
                            controller.aspect.next)
                        flashHUD("画面比例：\(controller.aspect.label)")
                    }
                    panelItem("内核：\(controller.kernel.label)",
                              icon: "cpu",
                              identifier: "player-more-kernel") {
                        openPanel = .kernel
                    }
                    panelItem("截图", icon: "camera",
                              identifier: "player-more-screenshot") {
                        takeScreenshot()
                    }
                    if let url, url.isFileURL {
                        Button {
                            openPanel = nil
                            FileSharePresenter.present(
                                url: url)
                        } label: {
                            panelRow("分享文件",
                                     icon: "square.and.arrow.up",
                                     identifier: "player-share-file",
                                     highlighted: false)
                        }
                        .buttonStyle(.pbPlain)
                    }
                    if controller.kernel == .system {
                        panelItem("画中画", icon: "pip.enter",
                                  identifier: "player-more-pip") {
                            startPiP()
                        }
                    }
                    panelItem(
                        vrEnabled ? "VR全景360：开" : "VR全景360：关",
                        icon: "eyeglasses",
                        identifier: "player-more-vr") {
                        toggleVR()
                    }
                    if vrEnabled {
                        panelItem(
                            "全景格式：\(vrLayout.label)",
                            icon: vrLayout.icon,
                            identifier: "player-more-vr-layout",
                              closesPanel: false) {
                            toggleVRLayout()
                        }
                        panelItem(
                            "VR画质：\(vrQuality.label)",
                            icon: "slider.horizontal.3",
                            identifier: "player-more-vr-quality",
                              closesPanel: false) {
                            vrQualityRaw = vrQuality.next.rawValue
                            flashHUD("VR画质：\(vrQuality.label)"
                                + (vrQuality == .smooth
                                   ? "（4096源·30帧）"
                                   : "（原画源）"))
                            scheduleHideControls()
                        }
                        panelItem("视角复位",
                                  icon: "arrow.counterclockwise",
                                  identifier: "player-more-vr-reset") {
                            resetVRViewpoint()
                            flashHUD("视角已复位")
                        }
                    }
                    panelItem("音轨",
                              icon: "waveform",
                              identifier: "player-more-audio") {
                        refreshTracks()
                        openPanel = .audioTracks
                    }
                    panelItem("字幕（内嵌/外挂/在线）",
                              icon: "captions.bubble",
                              identifier: "player-more-subtitles") {
                        refreshTracks()
                        presentSheet(.subtitles)
                    }
                    panelItem("弹幕",
                              icon: "text.bubble",
                              identifier: "player-more-danmaku") {
                        presentSheet(.danmaku)
                    }
                case .audioTracks:
                    audioPanelContent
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
        .accessibilityIdentifier(panel.accessibilityID)
    }

    /// ScrollView is greedy, so size the card to its rows
    /// (44pt each + padding), capped so long track lists
    /// scroll instead of covering the screen.
    private func panelHeight(_ panel: PlayerPanel) -> CGFloat {
        let rows: Int
        switch panel {
        case .kernel:
            rows = PlayerKernel.allCases.count + 2
            // header + strength notes
        case .rate:
            rows = Self.rates.count + 1
        case .timer:
            rows = 6 + 1
        case .episodes:
            rows = max(1, episodes.count) + 1
        case .audioTracks:
            rows = max(1, cachedAudioTracks.count) + 1
        case .more:
            // 倍速/比例/内核/截图/VR/音轨/字幕/弹幕 + header
            var count = 9
            if let url, url.isFileURL { count += 1 }
            if vrEnabled { count += 3 } // layout+quality+reset
            if controller.kernel == .system { count += 1 }
            rows = count
        }
        // Cap to the screen: a fixed 440pt card in
        // landscape phone height overflowed both bars.
        let cap = max(200,
                      UIScreen.main.bounds.height - 150)
        return min(cap, CGFloat(rows) * 44 + 24)
    }

    static let rates: [Float] = PlayerRateMemory.offeredRates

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
                           closesPanel: Bool = true,
                           action: @escaping () -> Void) -> some View {
        Button {
            // Cycling rows （画面比例/VR格式/VR画质） stay
            // open so the label update is visible and a
            // second tap does not need reopening the
            // panel; everything else closes first, then
            // acts (sheet/panel replacement).
            if closesPanel { openPanel = nil }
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

    private func panelHeader(_ title: String,
                             identifier: String? = nil)
        -> some View {
        Text(title)
            .font(.caption.bold())
            .foregroundStyle(.white.opacity(0.6))
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityIdentifier(identifier ?? "")
    }

    /// 音轨 panel body: audio tracks only. Embedded
    /// subtitle tracks live in the 字幕 sheet (first
    /// section), not buried here or in 更多设置.
    @ViewBuilder
    private var audioPanelContent: some View {
        if cachedAudioTracks.isEmpty {
            Text("无可选音轨")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .padding(.horizontal, 12)
                .frame(height: 44, alignment: .leading)
                .accessibilityIdentifier("player-audio-empty")
        }
        ForEach(cachedAudioTracks) { track in
            panelItem(track.name, icon: "waveform",
                      identifier: "player-audio-\(track.id)") {
                controller.backend?.selectAudioTrack(track.id)
                flashHUD("音轨：\(track.name)")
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
                .accessibilityIdentifier("player-error-kernel")
                Button("返回") { dismiss() }
                    .buttonStyle(.pbBordered())
                    .accessibilityIdentifier("player-error-back")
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

    private func flashHUD(_ text: String,
                          hold requestedHold: TimeInterval? = nil) {
        hudText = text
        hudGeneration += 1
        let generation = hudGeneration
        // Simulator self-test: keep the HUD up long enough for
        // XCUI polling to observe it (CI run #25: the 6s sample
        // had already ended and the 1.6s HUD was gone before the
        // first accessibility snapshot landed). Same rationale
        // as scheduleHideControls keeping controls up.
        let hold: TimeInterval =
            TaskStore.isUITest ? 10 : (requestedHold ?? 1.6)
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
               openPanel == nil, activeSheet == nil,
               !adjustingSubtitlePosition,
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
        presentSheet(.share)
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
    /// video that just started. 1.8.222: the
    /// video URL rides along so a mounted/local
    /// file first matches its same-directory
    /// sidecar subtitle (same stem
    /// .srt/.ass/.vtt); episode/resolve callers
    /// pass their URL explicitly.
    private func autoMountSubtitle() {
        autoMountSubtitle(videoURL: url)
    }

    private func autoMountSubtitle(videoURL: URL?) {
        subtitleTask?.cancel()
        let title = displayTitle
        // Explicit URL (possibly nil while an
        // episode resolves): never fall back to
        // the player's initial URL, whose
        // sidecar belongs to another video.
        let target = videoURL
        guard title.count >= 2
                || target?.isFileURL == true
        else { return }
        subtitleTask = Task {
            if let name = await AutoSubtitle.mount(
                videoTitle: title,
                videoURL: target), !Task.isCancelled {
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
                .autoMount(videoTitle: title,
                           owner: displayTitle),
               !Task.isCancelled {
                let count = DanmakuStore.shared
                    .comments.count
                flashHUD("已自动挂载弹幕：\(name)"
                         + "（\(count) 条）", hold: 2.5)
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
        resetZoom(animated: false)
        episodeIndex = index
        episodeTitle = episode.name
        autoMountSubtitle(
            videoURL: resolveEpisode == nil
                ? URL(string: episode.url) : nil)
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
                    if url.isFileURL {
                        autoMountSubtitle(videoURL: url)
                    }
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

    private func resetZoom(animated: Bool) {
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) {
                zoomScale = 1
                zoomOffset = .zero
            }
        } else {
            zoomScale = 1
            zoomOffset = .zero
        }
        pinchAnchorScale = nil
        zoomPanAnchorOffset = nil
    }

    private func resetVRViewpoint() {
        vrViewpoint.reset()
    }

    private func toggleVR() {
        // No VR toggle while a kernel switch is in
        // flight: the 2026-12-30 log shows VR entry
        // at 14:35:46 and again at 14:35:47 (the
        // picture does not change until the pipeline
        // swaps in ~2.5s later, so it reads as a dead
        // tap and invites a second one). The second
        // tap flips vrEnabled off/on against the
        // in-flight switch and queues recreates
        // behind it — extra 8K pipelines resident
        // beside the first is the jetsam shape. The
        // switch is bounded (progress-aware timeout);
        // the tap works again the moment it settles.
        guard !controller.isSwitchingKernel else {
            AppLog.log(
                "VR toggle ignored while kernel switching",
                category: "player", level: .warning)
            flashHUD("正在切换内核，稍后再点VR")
            scheduleHideControls()
            return
        }
        resetZoom(animated: false)
        vrEnabled.toggle()
        // Entering starts looking at the panorama centre;
        // leaving removes the panorama layer entirely, so
        // the picture is exactly as before VR.
        resetVRViewpoint()
        vrFrameState = .waiting
        vrAutoSwitchedToSystem = false
        vrPinchAnchorFOV = nil
        vrSuppressDrag = false
        dragAnchor = nil
        // VLC/mpv must be recreated in frame-tap mode (mpv
        // render API / VLC vmem) to vend decoded frames —
        // their normal GPU surfaces cannot be captured,
        // which was the 取帧失败 on every non-system
        // kernel. The controller keeps the old picture up
        // until the tap backend has frames and rolls back
        // on failure. System kernel needs no recreate.
        // GPU path first: for AVPlayer-compatible
        // sources (mp4/mov/m4v/HLS) the system kernel
        // vends NV12 zero-copy frames straight to the
        // Metal panorama shader — no CPU copy/scale/
        // convert. mpv SW render and VLC vmem both
        // crashed VR on iPhone (v1.8.139); they remain
        // for formats the system kernel cannot play.
        // v1.8.143: ALWAYS try the system GPU path
        // first on VR entry, whatever the extension.
        // The extension gate left cloud/stream URLs
        // (no .mp4 suffix) on the VLC vmem software
        // pipeline, which still crashed and heated
        // the phone (log 13:37 RV32 1600x800, app
        // relaunched 6s later). If the system kernel
        // cannot play the format, the switch rolls
        // back and VR turns itself off with a clear
        // HUD instead of silently cooking on VLC.
        // rPlayer route (batch 1): VR always enters the
        // dedicated FFmpeg pipeline (own demux +
        // VideoToolbox hard decode, NV12 zero-copy,
        // audio-clock sync) whatever the codec/container;
        // if it cannot open the source the controller
        // falls back to the original kernel's tap path.
        if vrEnabled {
            AppLog.log(
                "VR entry: FFmpeg pipeline from=\(controller.kernel) "
                + "codec=\(controller.videoInfo?.codec ?? "unknown")",
                category: "player")
        }
        controller.setPanoramaMode(vrEnabled)
        if vrEnabled {
            flashHUD("VR全景360：硬解零拷贝渲染，上拖看四周·下拖进度·双指缩放")
        } else {
            flashHUD(vrEnabled
                ? "VR全景360：上拖看四周·下拖进度·双指缩放"
                : "VR全景360已关")
        }
        scheduleHideControls()
    }

    /// Panorama frame state changes. On failure the
    /// layer is already transparent (never a black
    /// cover): VLC/mpv get ONE automatic switch to the
    /// system kernel, whose AVPlayerItemVideoOutput
    /// always vends frames when it can play the format
    /// at all. If that fails too (or rolls back to the
    /// tap backend, whose own view is black), VR turns
    /// itself off and the normal backend is recreated so
    /// the original picture really does come back —
    /// the badge must not claim 已显示原画面 over a
    /// black tap surface. System-kernel failure keeps
    /// VR on over the visible original picture.
    private func handleVRFrameState(_ state: VRFrameState) {
        guard vrFrameState != state else { return }
        vrFrameState = state
        guard state == .failed, vrEnabled else { return }
        switch VRFrameFallback.action(
            kernel: controller.kernel,
            alreadyAutoSwitched: vrAutoSwitchedToSystem,
            isSwitchingKernel: controller.isSwitchingKernel) {
        case .autoSwitchToSystem:
            vrAutoSwitchedToSystem = true
            flashHUD("全景取帧失败，自动切系统内核…")
            controller.switchKernel(.system)
        case .showOriginal:
            if controller.kernel == .system {
                flashHUD("全景取帧失败，已显示原画面")
            } else {
                vrEnabled = false
                controller.setPanoramaMode(false)
                flashHUD("全景取帧失败，已恢复原画面")
            }
        }
        scheduleHideControls()
    }

    private func toggleVRLayout() {
        // 整幅360 -> 左右眼360（取左半幅）-> 上下眼360
        // （取上半幅）-> 整幅360 … Viewpoint is kept: it is
        // the same scene, only the source region changes.
        // A format switch also retries frame capture after
        // a capture failure.
        vrLayout = vrLayout.next
        if vrFrameState == .failed {
            vrFrameState = .waiting
        }
        flashHUD("全景格式：\(vrLayout.label)")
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
    enum Mode { case scrub, brightness, volume, vrLook }
    var mode: Mode
    var startBrightness: CGFloat
    var startVolume: Float
    var startTime: Double
    var startVRYaw: Double = 0
    var startVRPitch: Double = 0
}

/// Panorama texture state (see PlayerView.vrFrameState).
enum VRFrameState: Equatable {
    case waiting, live, failed
}

/// What to do when panorama frame capture fails
/// (unit-tested): one automatic switch to the system
/// kernel from VLC/mpv, otherwise keep the original
/// picture with a prompt. Never switch twice, never
/// pile onto an in-flight kernel switch.
/// Which kernel serves VR for a codec (unit-tested).
/// AVPlayer decodes H.264/HEVC only in practice;
/// MPEG-4 Part 2 / VP9 / AV1 / WMV / RealVideo must
/// not be forced onto it.
enum VRKernelRoute: Equatable {
    case systemGPU
    case mpvTap

    static func route(codec: String?) -> VRKernelRoute {
        guard let codec, !codec.isEmpty else {
            return .systemGPU
        }
        switch codec.uppercased() {
        case "H.264", "HEVC", "H265", "AVC1",
             "HVC1", "HEV1":
            return .systemGPU
        default:
            return .mpvTap
        }
    }
}

enum VRFrameFallback {
    enum Action: Equatable {
        case autoSwitchToSystem
        case showOriginal
    }

    static func action(kernel: PlayerKernel,
                       alreadyAutoSwitched: Bool,
                       isSwitchingKernel: Bool) -> Action {
        guard kernel != .system,
              !alreadyAutoSwitched,
              !isSwitchingKernel else {
            return .showOriginal
        }
        return .autoSwitchToSystem
    }
}

/// Which region of the frame is the equirectangular
/// panorama: the whole frame, the left half of a
/// side-by-side (左右眼） frame, or the top half of a
/// top-bottom （上下眼） frame. Internal (not private) so
/// unit tests can cover the format cycle / UV regions.
enum VRLayout {
    case full, sideBySide, topBottom
    /// Flat (non-panorama) rendering of the VR
    /// pipeline's frames for >=6144-wide sources in
    /// normal mode. Not in allCases / the layout
    /// cycle: it is a render mode, not a VR format.
    case flat
    static var allCases: [VRLayout] {
        [.full, .sideBySide, .topBottom]
    }
    var label: String {
        switch self {
        case .full: return "整幅360"
        case .sideBySide: return "左右眼360（取左）"
        case .topBottom: return "上下眼360（取上）"
        case .flat: return "平铺"
        }
    }
    var icon: String {
        switch self {
        case .full: return "globe"
        case .sideBySide: return "rectangle.split.2x1"
        case .topBottom: return "rectangle.split.1x2"
        case .flat: return "rectangle"
        }
    }
    /// 整幅 -> 左右眼 -> 上下眼 -> 整幅 …
    var next: VRLayout {
        switch self {
        case .full: return .sideBySide
        case .sideBySide: return .topBottom
        case .topBottom, .flat: return .full
        }
    }
    /// Source region in normalised texture UV (origin
    /// top-left): the shader maps the full 360°×180°
    /// equirect UV into this rect, so a half-frame eye is
    /// itself treated as a complete panorama.
    var uvRect: CGRect {
        switch self {
        case .full:
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        case .sideBySide:
            return CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .topBottom:
            return CGRect(x: 0, y: 0, width: 1, height: 0.5)
        case .flat:
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
    }
}

/// 360 viewpoint maths, shared by the drag handler and
/// the Metal renderer so they can never disagree.
/// Angles are radians; yaw wraps the full circle, pitch
/// clamps short of the poles (the equirect poles pinch
/// to a point, so looking straight up/down is useless
/// and numerically touchy).
/// Normal-playback pinch zoom maths.
enum ZoomMath {
    static let minScale: CGFloat = 1
    static let maxScale: CGFloat = 4

    static func clampedScale(_ scale: CGFloat) -> CGFloat {
        min(max(scale, minScale), maxScale)
    }

    /// Bottom controls strip (progress bar + buttons):
    /// drags starting here belong to the controls,
    /// never to zoom pan. 150pt covers progress bar,
    /// button row and safe-area padding on phone/iPad.
    static func isControlsZone(start: CGPoint,
                               viewSize: CGSize) -> Bool {
        viewSize.height > 0
            && start.y > viewSize.height - 150
    }

    /// Keep the enlarged picture covering the view:
    /// offset may not exceed half the overflow.
    static func clampedOffset(_ offset: CGSize,
                              scale: CGFloat,
                              viewSize: CGSize) -> CGSize {
        let s = clampedScale(scale)
        let maxX = max(viewSize.width * (s - 1) / 2, 0)
        let maxY = max(viewSize.height * (s - 1) / 2, 0)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY))
    }
}

/// VR viewpoint in a plain reference box, NOT
/// SwiftUI @State: yaw/pitch/fov change at touch
/// rate while dragging, and as @State every pan
/// event re-evaluated the whole PlayerView body
/// (bars, materials, danmaku/subtitle overlays,
/// updateUIView) on the main thread the MTKView
/// draw also runs on — 滑动卡住 while the 0.5s
/// progress poll still moved. The coordinator
/// reads the box in draw(); mutations here never
/// invalidate SwiftUI. Main-thread only (gesture
/// handlers + draw), like the state it replaces.
final class VRViewpoint {
    var yaw: Double = 0
    var pitch: Double = 0
    var fovDegrees: Double = VRMath.defaultFOV
    var isDragging = false
    func reset() {
        yaw = 0
        pitch = 0
        fovDegrees = VRMath.defaultFOV
    }
}

enum VRMath {
    static let defaultFOV: Double = 90
    static let minFOV: Double = 30
    static let maxFOV: Double = 120
    /// ±85°.
    static let maxPitch: Double = 85 * .pi / 180

    static func wrappedYaw(_ yaw: Double) -> Double {
        var wrapped = yaw.truncatingRemainder(
            dividingBy: 2 * .pi)
        if wrapped > .pi { wrapped -= 2 * .pi }
        if wrapped < -.pi { wrapped += 2 * .pi }
        return wrapped
    }

    static func clampedPitch(_ pitch: Double) -> Double {
        min(max(pitch, -maxPitch), maxPitch)
    }

    static func clampedFOV(_ fovDegrees: Double) -> Double {
        min(max(fovDegrees, minFOV), maxFOV)
    }

    /// Drag -> viewpoint. Content follows the finger
    /// (grab the world): dragging right turns the view
    /// left, dragging down looks up. One view-height of
    /// drag sweeps roughly one vertical FOV, so zooming
    /// in (narrower FOV) slows the look-around 1:1.
    static func look(yaw: Double, pitch: Double,
                     dx: CGFloat, dy: CGFloat,
                     viewHeight: CGFloat,
                     fovDegrees: Double)
        -> (yaw: Double, pitch: Double) {
        let height = max(Double(viewHeight), 1)
        let radiansPerPoint =
            clampedFOV(fovDegrees) * .pi / 180 / height
        return (
            yaw: wrappedYaw(
                yaw + Double(dx) * radiansPerPoint),
            pitch: clampedPitch(
                pitch + Double(dy) * radiansPerPoint))
    }

    /// Legacy helper from the removed view-snapshot
    /// capture path, kept (unit-tested) for diagnosing
    /// black frames. Is a BGRA snapshot (premultipliedFirst +
    /// byteOrder32Little, so bytes are B,G,R,A) a failed
    /// GPU-surface capture rather than a real picture?
    /// A failed capture is uniformly (near) black; a real
    /// dark scene still carries highlights / noise
    /// somewhere. Sampled: mean of the brightest channel
    /// <= 3 AND under 0.1% of samples brighter than 16.
    /// (The old any-pixel->1 test let faint capture noise
    /// count as "live" and pinned a black panorama.)
    static func isNearlyBlack(bgra: [UInt8],
                              pixelCount: Int) -> Bool {
        guard pixelCount > 0,
              bgra.count >= pixelCount * 4 else {
            return false
        }
        let step = max(1, pixelCount / 1024)
        var samples = 0
        var bright = 0
        var sum = 0
        var index = 0
        while index < pixelCount {
            let offset = index * 4
            let peak = max(bgra[offset],
                           bgra[offset + 1],
                           bgra[offset + 2])
            sum += Int(peak)
            if peak > 16 { bright += 1 }
            samples += 1
            index += step
        }
        guard samples > 0 else { return false }
        return Double(sum) / Double(samples) <= 3
            && Double(bright) / Double(samples) < 0.001
    }

    /// Legacy helper from the removed view-snapshot
    /// capture path (unit-tested). Where the video
    /// actually sits inside the backend view (fit
    /// letterbox / fill cover): a snapshot includes
    /// the black bars, and feeding those into the
    /// equirect projection would squash the panorama.
    /// Unknown video size assumes the canonical 2:1
    /// equirect shape. Fill already covers (and clips)
    /// the whole view, so its rect is the full container.
    static func displayedRect(container: CGSize,
                              videoSize: CGSize?,
                              aspect: PlayerAspect) -> CGRect {
        guard container.width > 0, container.height > 0
        else { return .zero }
        if aspect == .fill {
            return CGRect(origin: .zero, size: container)
        }
        let frameSize: CGSize
        if let videoSize, videoSize.width > 0,
           videoSize.height > 0 {
            frameSize = videoSize
        } else {
            frameSize = CGSize(width: 2, height: 1)
        }
        let scale = min(container.width / frameSize.width,
                        container.height / frameSize.height)
        let width = frameSize.width * scale
        let height = frameSize.height * scale
        return CGRect(x: (container.width - width) / 2,
                      y: (container.height - height) / 2,
                      width: width, height: height)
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
/// SenPlayer-style AirPlay route picker,
/// white icon over video.
private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .white
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view: AVRoutePickerView,
                      context: Context) {}
}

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
    func makeUIView(context: Context) -> UIView {
        let container = BackendContainerView()
        container.backgroundColor = .black
        container.isAccessibilityElement = true
        container.accessibilityIdentifier = "player-video-surface"
        container.accessibilityValue = hasPicture
            ? "picture" : "no-picture"
        // Container bounds are the ground truth for the
        // surface size: on iPad rotation SwiftUI may not
        // re-render (regular size class both ways), so
        // updateUIView alone never re-centred the picture.
        container.onLayout = { [weak backend] in
            backend?.relayout()
        }
        embed(backend.view, in: container)
        return container
    }
    /// v1.5.2 freeze fix: swap the embedded view whenever the
    /// backend instance changes (kernel switch / fallback).
    func updateUIView(_ uiView: UIView, context: Context) {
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
        // Point the layout trigger at the incoming kernel.
        (uiView as? BackendContainerView)?.onLayout =
            { [weak backend] in backend?.relayout() }
        embed(backend.view, in: uiView)
    }
    private func embed(_ view: UIView, in container: UIView) {
        view.transform = .identity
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

/// Video-surface container that reports real bounds changes
/// (rotation / resize / presentation) so the backend can
/// re-centre against the final size. Backend relayouts are
/// delayed+collapsed, so the stream of intermediate sizes
/// during a rotation animation is safe.
private final class BackendContainerView: UIView {
    var onLayout: (() -> Void)?
    private var lastSize: CGSize = .zero
    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize {
            lastSize = bounds.size
            onLayout?()
        }
    }
}

/// VR 360 全景 layer: a Metal view that samples the
/// current frame as an equirectangular texture and
/// re-projects it for the yaw/pitch/FOV viewpoint — a
/// real spherical projection, not a crop. Per pixel the
/// shader builds the camera ray, rotates it by
/// pitch then yaw, and converts the direction back to
/// equirect UV (longitude wraps via repeat sampling, so
/// the ±180° seam is invisible).
///
/// Frame source per kernel, one shader for all — always
/// real decoded frames via PanoramaFrameProviding, into a
/// Metal texture (CVMetalTextureCache) every draw:
/// - 系统 (AVPlayer): AVPlayerItemVideoOutput, zero-copy.
/// - mpv: libmpv render API (SW) in a tap-mode backend.
/// - VLC: libvlc vmem callbacks in a tap-mode backend
///   (public snapshot API only if vmem cannot install).
/// The old drawHierarchy view-snapshot path is gone: GPU
/// surfaces (MoltenVK CAMetalLayer, VLC drawable) do not
/// composite into snapshots, so it captured uniform black
/// and VR failed on every non-system kernel. No first
/// frame within 5s of playing is still reported .failed;
/// PlayerView keeps this layer transparent over the
/// original picture, prompts, and auto-switches once to
/// the system kernel instead of showing black.
private struct PanoramaView: UIViewRepresentable {
    let backend: PlayerBackend
    var layout: VRLayout
    var quality: VRQuality = .balanced
    /// Live viewpoint box, read in draw() (see
    /// VRViewpoint for why this is not @State).
    var viewpoint: VRViewpoint
    var videoSize: CGSize?
    var aspect: PlayerAspect
    var isPlaying: Bool
    /// A kernel/mode switch is in flight: the live backend
    /// is the old one (no tap yet) and owes no frame, so
    /// the first-frame deadline is paused instead of
    /// failing VR before the tap backend even swaps in.
    var captureSuspended: Bool
    /// PlayerView's copy of the frame state, so the
    /// coordinator can re-sync after PlayerView resets it
    /// (kernel switch) or asks for a capture retry
    /// (format switch after a failure).
    var frameState: VRFrameState
    var onFrameState: (VRFrameState) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let coordinator = context.coordinator
        let view = MTKView(frame: .zero,
                           device: coordinator.device)
        view.delegate = coordinator
        // Transparent until a real frame is drawn: even
        // if the SwiftUI opacity gate races, this layer
        // can never cover the picture with black.
        view.isOpaque = false
        view.backgroundColor = .clear
        view.clearColor = MTLClearColor(
            red: 0, green: 0, blue: 0, alpha: 0)
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.framebufferOnly = true
        // Triple-buffered drawable: at the 60fps tier a
        // 2-deep queue stalls the draw on compositor
        // latency and judders (rPlayer presents off
        // CADisplayLink with a full drawable queue).
        (view.layer as? CAMetalLayer)?
            .maximumDrawableCount = 3
        // Never block the main thread waiting for a
        // drawable: when the GPU falls behind (8K
        // texture + full-screen atan2/asin pass),
        // currentDrawable otherwise stalls draw AND
        // touch handling — the picture froze while
        // dragging （滑动卡住） and only the 0.5s
        // progress poll moved. With the timeout,
        // currentDrawable vends nil and this draw
        // is skipped; the next display-link tick
        // retries with the newest frame/viewpoint.
        (view.layer as? CAMetalLayer)?
            .allowsNextDrawableTimeout = true
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        // Drawable size is managed explicitly (capped,
        // see syncDrawableSize): MTKView's automatic
        // resize uses bounds × native scale, which on
        // iPad is 2732×2048 — 5.6M fragment-shader
        // invocations per frame, and a view created at
        // .zero could keep a degenerate drawable and
        // stay black on iPad while the phone worked.
        view.autoResizeDrawable = false
        // 30 fps cap (v1.8.143 heat fix): sources
        // vend ≤30fps, and 60fps full-screen fragment
        // passes beside a 4K decode heated the phone
        // badly on device. Thermal state drops it
        // further in syncDrawableSize.
        view.preferredFramesPerSecond = 30
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "player-vr-panorama"
        coordinator.configure(from: self, view: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.configure(from: self, view: uiView)
        context.coordinator.syncDrawableSize(uiView)
    }

    static func dismantleUIView(_ uiView: MTKView,
                                coordinator: Coordinator) {
        uiView.isPaused = true
        uiView.delegate = nil
        coordinator.teardown()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        let device: MTLDevice? =
            MTLCreateSystemDefaultDevice()
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var textureCache: CVMetalTextureCache?
        private var texture: MTLTexture?
        private var textureUV: MTLTexture?
        private var isNV12 = false
        /// Negotiated biplanar layout/colour for the
        /// current texture (8/10-bit, range, matrix).
        private var colorConversion:
            PanoramaColorConversion?
        /// VR pipeline frame sequence: VT recycles
        /// pixel-buffer objects, so buffer identity
        /// alone cannot tell a re-vended frame from a
        /// recycled new one (present-skip froze on it).
        private var frameSequence: Int64 = 0
        /// Presented-frame diagnostics for device
        /// verification, logged every 2s while live.
        /// Counts actual presents in draw(), not new
        /// texture acquisitions: the old counter only
        /// incremented when acquireFrame saw a new
        /// buffer object, so VT surface recycling
        /// (same object, new frame via sequence) and
        /// same-buffer re-vends undercounted it — a
        /// 60fps tier could log "present 19-25fps".
        private var diagPresents = 0
        private var diagDrawableNil = 0
        private var diagSince: TimeInterval = 0
        private var diagSeqStart: Int64 = 0
        /// Last acquired frame's actual format/size,
        /// for the present diag line.
        private var lastFrameOSType: OSType = 0
        private var lastFrameWidth = 0
        private var lastFrameHeight = 0
        private var textureOSType: OSType = 0
        /// Presentation tier last applied to the
        /// MTKView + backend, and the backend it was
        /// applied to (a backend swap must re-send
        /// the tier even when it does not change).
        private var appliedTier = 0
        private var appliedTierBackendID: ObjectIdentifier?
        private var currentTier = 30
        private var currentSourceFPS: Double = 0
        /// Identity of the pixel buffer `texture` was made
        /// from: taps re-vend the same buffer between
        /// frames (30 fps tap, 60 fps draw, paused), and
        /// recreating the CVMetalTexture every draw was
        /// pure allocation churn.
        private var textureBufferID: ObjectIdentifier?
        private var retainedCVTexture: CVMetalTexture?
        /// NV12 chroma CVMetalTexture, retained for
        /// the same reason as retainedCVTexture:
        /// releasing it while the GPU samples the UV
        /// plane is undefined (v1.8.150 VR crash
        /// after forcing system GPU path, no diag).
        private var retainedUVTexture: CVMetalTexture?
        /// The pixel buffer behind `texture`, retained
        /// until the GPU finishes sampling it. Without
        /// this, a tap pool (VLC vmem / mpv frame pool)
        /// could recycle and overwrite the buffer while a
        /// submitted command buffer was still reading its
        /// IOSurface — intermittent tearing/闪屏 that no
        /// amount of callback care fixes.
        private var retainedPixelBuffer: CVPixelBuffer?
        /// CVMetalTexture cache by buffer identity:
        /// VT recycles a handful of surfaces; creating
        /// 2 textures + flushing cache every frame was
        /// main-thread churn at 60fps.
        /// Values carry frame size + estimated bytes:
        /// identity alone is unsafe (a deallocated
        /// buffer's address is reused by a different-
        /// sized frame after a cap change, and the
        /// cached texture then wraps the wrong surface
        /// size), and count alone is not a memory bound
        /// (3 cached 8K P010 surfaces pin ~288MB of VT
        /// output pool — part of the 1.8.186 footprint
        /// blow-up / decoder surface exhaustion).
        private var textureCacheByBuffer:
            [ObjectIdentifier: (OSType, Int, Int, Int,
                                CVMetalTexture,
                                CVMetalTexture?)] = [:]
        private var textureCacheOrder: [ObjectIdentifier] = []
        private var textureCacheBytes = 0
        /// Skip-present bookkeeping: at 60fps draw with a
        /// ≤30fps tap and a still viewpoint, half the
        /// presents redraw the identical quad. Each one
        /// acquires a drawable (blocking main when the
        /// compositor is behind) and burns GPU/thermal
        /// headroom the decoder + SW conversion need.
        private var lastPresentedKey: PresentKey?
        private var lastPresentAt: TimeInterval = 0
        private var presentGeneration = 0

        private struct PresentKey: Equatable {
            var bufferID: ObjectIdentifier?
            var frameSequence: Int64
            var yaw: Double
            var pitch: Double
            var fovDegrees: Double
            var layout: VRLayout
            var drawableWidth: CGFloat
            var drawableHeight: CGFloat
            var generation: Int
        }
        private var reportedState: VRFrameState = .waiting
        private var failed = false
        /// Once a real frame has landed the capture
        /// channel is proven: later black frames are
        /// content (fade to black), not capture failure.
        private var hasBeenLive = false
        /// When the current backend started owing us a
        /// first frame; no live frame within the timeout
        /// while playing = capture failure (a tap that
        /// never vends a frame must not wait silently
        /// forever over a transparent layer).
        private var waitingSince: TimeInterval?
        private static let firstFrameTimeout: TimeInterval = 5

        private weak var backend: PlayerBackend?
        private var backendID: ObjectIdentifier?
        private var layout: VRLayout = .full
        private var quality: VRQuality = .balanced
        private var appliedQuality: VRQuality?
        private var viewpoint = VRViewpoint()
        private var videoSize: CGSize?
        private var aspect: PlayerAspect = .fit
        private var isPlaying = false
        private var captureSuspended = false
        private var onFrameState: (VRFrameState) -> Void = { _ in }

        override init() {
            super.init()
            guard let device else { return }
            queue = device.makeCommandQueue()
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(
                kCFAllocatorDefault, nil, device, nil, &cache)
            textureCache = cache
            do {
                // atan2/asin per pixel: fast math is the
                // difference between a capped drawable
                // holding 60fps and thermal throttling
                // next to a 4K decode. Explicit, not
                // relying on the compile-options default.
                let compileOptions = MTLCompileOptions()
                compileOptions.fastMathEnabled = true
                let library = try device.makeLibrary(
                    source: Self.shaderSource,
                    options: compileOptions)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction =
                    library.makeFunction(name: "vr_vertex")
                descriptor.fragmentFunction =
                    library.makeFunction(name: "vr_fragment")
                descriptor.colorAttachments[0].pixelFormat =
                    .bgra8Unorm
                pipeline = try device.makeRenderPipelineState(
                    descriptor: descriptor)
            } catch {
                pipeline = nil
            }
        }

        func configure(from parent: PanoramaView,
                       view: MTKView) {
            if backendID != ObjectIdentifier(parent.backend) {
                // Backend swap (kernel switch / 1.8.283
                // drag-seek pipeline rebuild): keep the
                // last presented frame on screen until
                // the new backend vends its first frame.
                // Clearing the texture here presented a
                // transparent layer over the black
                // blankView for the whole rebuild load —
                // and if that load outlasted the
                // first-frame deadline the capture was
                // marked failed and never retried, so
                // the picture stayed black after drag
                // (1.8.283 device: 拖动不卡了但是黑屏）.
                // textureBufferID is cleared so the new
                // backend's first buffer always builds a
                // fresh texture; the retained old frame
                // is replaced then.
                backend = parent.backend
                backendID = ObjectIdentifier(parent.backend)
                frameSequence = 0
                textureBufferID = nil
                textureOSType = 0
                diagPresents = 0
                diagSince = 0
                appliedTier = 0
                appliedTierBackendID = nil
                textureCacheByBuffer = [:]
                textureCacheOrder = []
                textureCacheBytes = 0
                if let textureCache {
                    CVMetalTextureCacheFlush(textureCache, 0)
                }
                // Force one present of the retained
                // last frame under the new backend
                // (see above: no black gap on rebuild).
                presentGeneration += 1
                failed = false
                hasBeenLive = false
                waitingSince = nil
                reportedState = .waiting
            }
            layout = parent.layout
            quality = parent.quality
            viewpoint = parent.viewpoint
            videoSize = parent.videoSize
            aspect = parent.aspect
            isPlaying = parent.isPlaying
            captureSuspended = parent.captureSuspended
            onFrameState = parent.onFrameState
            view.accessibilityValue = reportedState == .live
                ? "live" : (failed ? "failed" : "waiting")
            if failed, parent.frameState == .waiting {
                // PlayerView asked for a retry (format
                // switch): clear the failure verdict.
                presentGeneration += 1
                failed = false
                hasBeenLive = false
                waitingSince = nil
                reportedState = .waiting
            } else if reportedState == .live,
                      parent.frameState != .live {
                // PlayerView reset to .waiting after this
                // coordinator already went live (kernel
                // switch ordering): re-report, async so
                // state never changes mid view-update.
                let callback = onFrameState
                DispatchQueue.main.async { callback(.live) }
            }
            if device == nil || pipeline == nil {
                failed = true
                let callback = onFrameState
                DispatchQueue.main.async {
                    callback(.failed)
                }
            }
        }

        func teardown() {
            // dismantleUIView runs on main during the
            // dismiss animation: dropping the cached
            // 8K textures/surfaces synchronously here
            // is part of the exit-page freeze shape.
            // Nil the fields now (no new draw can use
            // them; the view is paused and delegate
            // detached by dismantle), release the
            // captured surfaces off-main.
            let surfaces: [Any?] = [
                texture, textureUV, retainedCVTexture,
                retainedUVTexture, retainedPixelBuffer,
                Array(textureCacheByBuffer.values),
            ]
            texture = nil
            textureUV = nil
            textureBufferID = nil
            retainedCVTexture = nil
            retainedUVTexture = nil
            retainedPixelBuffer = nil
            textureCacheByBuffer = [:]
            textureCacheOrder = []
            textureCacheBytes = 0
            lastPresentedKey = nil
            backend = nil
            backendID = nil
            DispatchQueue.global(
                qos: .userInitiated).async {
                withExtendedLifetime(surfaces) {}
            }
        }

        private func report(_ state: VRFrameState) {
            if state == .live { hasBeenLive = true }
            guard reportedState != state else { return }
            reportedState = state
            onFrameState(state)
        }

        private func failCapture() {
            guard !failed else { return }
            failed = true
            report(.failed)
        }

        /// Keep the drawable at the capped size for the
        /// view's current bounds (rotation / resize /
        /// first real layout after a .zero creation).
        /// Writing only on a real change: every
        /// drawableSize write reallocates the drawable.
        func syncDrawableSize(_ view: MTKView) {
            let scale = view.window?.screen.nativeScale
                ?? UIScreen.main.nativeScale
            // Thermal downshift: serious/critical
            // heat halves the drawable and caps fps,
            // so VR degrades gracefully instead of
            // throttling the decoder into stutter.
            let thermal = ProcessInfo.processInfo
                .thermalState
            // Presentation tier follows the source rate
            // (rPlayer renderFpsLimit / 流畅度档位): a
            // 59fps 8K source presented at a hard 30 cap
            // threw away half the decoded frames and
            // still paid their decode cost (1.8.169 log:
            // decoded 30 dropped ~35 per 5s window at
            // present 29fps). 60 tier only when the
            // source actually runs >40fps and the device
            // is not hot; serious sheds to 30, only
            // critical to 20 (see panoramaPresentTier).
            // Why a tier is not 60 must be readable in
            // the log: every change logs the source
            // rate and thermal state it used (a 0/29.97
            // metadata rate on a 59.94 stream, or
            // serious thermal, are the two pins).
            let sourceFPS = (backend as? VRBackend)?
                .videoInfo?.frameRate ?? 0
            let tier = panoramaPresentTier(
                sourceFPS: sourceFPS,
                thermalState: thermal,
                quality: quality,
                sourceWidth: (backend as? VRBackend)?
                    .videoInfo?.width ?? 0)
            currentTier = tier
            currentSourceFPS = sourceFPS
            let backendID = backend.map {
                ObjectIdentifier($0)
            }
            if tier != appliedTier
                || backendID != appliedTierBackendID
                || quality != appliedQuality {
                // Write preferredFramesPerSecond only
                // on a real change: rewriting it every
                // draw can reset the display-link
                // cadence it is meant to set.
                appliedTier = tier
                appliedTierBackendID = backendID
                appliedQuality = quality
                // Pose reprojection: render redraws
                // the latest decoded frame with the
                // newest viewpoint at display rate
                // (60/120), independent of decode
                // rate; decode thinning below still
                // follows the tier.
                let maxFPS = view.window?.screen
                    .maximumFramesPerSecond ?? 60
                view.preferredFramesPerSecond =
                    tier >= 60 ? min(120, max(60, maxFPS))
                               : tier
                // Link decode to the presentation tier:
                // the FF VR pipeline thins post-decode
                // to match (59fps source, 30/20 tier)
                // instead of queueing frames never
                // shown. Presentation cost itself stays
                // bounded by the drawable pixel cap
                // below, which is why the source frame
                // needs no default downscale.
                (backend as? VRBackend)?
                    .setPresentationFPS(tier)
                (backend as? VRBackend)?
                    .setQuality(quality)
                AppLog.log(
                    "VR panorama quality=\(quality.label) tier=\(tier) "
                    + "sourceFPS=\(sourceFPS) "
                    + "sourceWidth="
                    + "\((backend as? VRBackend)?.videoInfo?.width ?? 0) "
                    + "thermal=\(thermal.rawValue) "
                    + "backend="
                    + "\(backend.map { String(describing: type(of: $0)) } ?? "none")",
                    category: "player")
            }
            // Drawable shed matches the tier shed:
            // serious x0.85, critical x0.66. The old
            // serious x0.66 stacked on tier20 + width
            // cap and visibly degraded VR for a state
            // iPhones sit in during normal decode.
            let thermalScale: CGFloat =
                thermal == .critical ? 0.66
                : thermal == .serious ? 0.85 : 1
            let target = panoramaDrawableSize(
                bounds: view.bounds.size,
                scale: scale * thermalScale,
                quality: quality)
            guard target.width > 0, target.height > 0
            else { return }
            if abs(view.drawableSize.width - target.width) > 1
                || abs(view.drawableSize.height
                       - target.height) > 1 {
                view.drawableSize = target
            }
        }

        func mtkView(_ view: MTKView,
                     drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            syncDrawableSize(view)
            guard view.drawableSize.width > 1,
                  view.drawableSize.height > 1,
                  let queue, let pipeline
            else { return }
            // Always try to acquire, even after a
            // capture-failure verdict: a slow pipeline
            // rebuild (drag seek) can vend its first
            // frame after the deadline, and skipping
            // acquire once failed made that black
            // screen permanent (1.8.283).
            acquireFrame()
            // Identical frame + viewpoint + drawable as
            // the last present: the layer already shows
            // exactly this. Skipping avoids acquiring a
            // drawable (which blocks main when the
            // compositor is behind — touch卡顿) and a
            // full-screen fragment pass. A 0.5s heartbeat
            // present covers the system discarding layer
            // contents (background/foreground) while
            // nothing else changes.
            let yaw = viewpoint.yaw
            let pitch = viewpoint.pitch
            let fovDegrees = viewpoint.fovDegrees
            let key = PresentKey(
                bufferID: textureBufferID,
                frameSequence: frameSequence, yaw: yaw,
                pitch: pitch, fovDegrees: fovDegrees,
                layout: layout,
                drawableWidth: view.drawableSize.width,
                drawableHeight: view.drawableSize.height,
                generation: presentGeneration)
            let now = CACurrentMediaTime()
            if key == lastPresentedKey,
               now - lastPresentAt < 0.5 {
                return
            }
            // Swipe guard: cap presents at the tier
            // rate only. The old fixed 0.05s cap
            // skipped alternate tier30 ticks and
            // turning ran ~15fps uneven (转头抽);
            // see panoramaDragPresentInterval.
            if viewpoint.isDragging,
               now - lastPresentAt
                   < panoramaDragPresentInterval(
                       tier: currentTier) {
                return
            }
            guard let drawable = view.currentDrawable,
                  let pass = view.currentRenderPassDescriptor
            else {
                // GPU behind: skip, do not block
                // (allowsNextDrawableTimeout). Counted
                // in the present diag so a device log
                // separates GPU-bound present from
                // decode-bound sequence freeze.
                diagDrawableNil += 1
                return
            }
            lastPresentedKey = key
            lastPresentAt = now
            guard let commandBuffer = queue.makeCommandBuffer(),
                  let encoder = commandBuffer
                    .makeRenderCommandEncoder(descriptor: pass)
            else { return }
            if let texture {
                // Late viewpoint binding: re-read the
                // look direction at encode time, not
                // at draw entry — acquireFrame +
                // drawable vending sit between, and
                // sampling yaw/pitch before them
                // presents a viewpoint one tick stale
                // while turning (转头抽). The key
                // above only gates identical-frame
                // skips.
                let yaw = viewpoint.yaw
                let pitch = viewpoint.pitch
                let fovDegrees = viewpoint.fovDegrees
                let uv = layout.uvRect
                let tanHalf = tan(
                    VRMath.clampedFOV(fovDegrees)
                        * .pi / 360)
                let aspectRatio = view.drawableSize.height > 0
                    ? view.drawableSize.width
                        / view.drawableSize.height
                    : 1
                // Rotation precomputed on CPU: the old
                // shader ran sin/cos ×4 per pixel on top
                // of atan2/asin. Matrix = Ry(yaw)·Rx(pitch)
                // applied to the camera ray, matching the
                // old pitch-then-yaw order.
                let cp = Float(cos(pitch))
                let sp = Float(sin(pitch))
                let cy = Float(cos(yaw))
                let sy = Float(sin(yaw))
                let cc = colorConversion
                // Anisotropic sampling of an 8K texture
                // is a real GPU cost beside the decode;
                // balanced drops it for huge frames
                // (frame rate over oblique sharpness),
                // 原画 keeps it.
                let anisotropy = quality.anisotropy
                    && (quality == .original
                        || lastFrameWidth < 6144)
                // params.w packs: transfer*2 + aniso
                // + flat*8. Flat reuses rot0 for
                // (videoAspect/drawableAspect, fill).
                let flat = layout == .flat
                let videoAspect: Double = {
                    if let videoSize,
                       videoSize.height > 0 {
                        return Double(videoSize.width
                            / videoSize.height)
                    }
                    if lastFrameHeight > 0 {
                        return Double(lastFrameWidth)
                            / Double(lastFrameHeight)
                    }
                    return 2
                }()
                var uniforms = Uniforms(
                    params: SIMD4<Float>(
                        Float(tanHalf), Float(aspectRatio),
                        isNV12 ? 1 : 0,
                        Float((cc?.transfer ?? 0) * 2
                              + (anisotropy ? 1 : 0)
                              + (flat ? 8 : 0))),
                    colorR: cc?.rowR ?? SIMD4<Float>(1, 0, 0, 0),
                    colorG: cc?.rowG ?? SIMD4<Float>(1, 0, 0, 0),
                    colorB: cc?.rowB ?? SIMD4<Float>(1, 0, 0, 0),
                    uvRect: SIMD4<Float>(
                        Float(uv.minX), Float(uv.minY),
                        Float(uv.width), Float(uv.height)),
                    rot0: flat
                        ? SIMD4<Float>(
                            Float(videoAspect
                                / aspectRatio),
                            aspect == .fill ? 1 : 0, 0, 0)
                        : SIMD4<Float>(
                            cy, sp * sy, cp * sy, 0),
                    rot1: SIMD4<Float>(0, cp, -sp, 0),
                    rot2: SIMD4<Float>(-sy, sp * cy, cp * cy, 0))
                encoder.setRenderPipelineState(pipeline)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentTexture(
                    textureUV ?? texture, index: 1)
                encoder.setFragmentBytes(
                    &uniforms,
                    length: MemoryLayout<Uniforms>.stride,
                    index: 0)
                encoder.drawPrimitives(
                    type: .triangle, vertexStart: 0,
                    vertexCount: 3)
            }
            encoder.endEncoding()
            // Keep the CVMetalTexture *and* its pixel
            // buffer alive until the GPU finishes sampling:
            // the buffer retain is what stops a tap pool
            // recycling/overwriting the IOSurface mid-read.
            if let retainedPixelBuffer {
                let yTex = retainedCVTexture
                let uvTex = retainedUVTexture
                commandBuffer.addCompletedHandler { _ in
                    _ = yTex
                    _ = uvTex
                    _ = retainedPixelBuffer
                }
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
            logPresentDiagIfDue()
        }

        /// Present-rate diag: counts committed
        /// presents (see diagPresents) and names the
        /// actual frame format. The label always
        /// carries depth+range (NV12-8V-GPU /
        /// P010-10V-GPU): a bare "NV12-GPU" line in
        /// a log predates this negotiation code, i.e.
        /// a stale binary or an old log segment, not
        /// a live format decision.
        private func logPresentDiagIfDue() {
            guard texture != nil else { return }
            let now = CACurrentMediaTime()
            diagPresents += 1
            if diagSince == 0 {
                diagSince = now
                diagSeqStart = frameSequence
                diagPresents = 0
                diagDrawableNil = 0
                logPresentDiag(
                    fps: nil, newFrameFps: nil,
                    now: now)
                return
            }
            guard now - diagSince >= 2 else { return }
            let fps = Double(diagPresents)
                / (now - diagSince)
            logPresentDiag(
                fps: fps,
                newFrameFps: Double(
                    frameSequence - diagSeqStart)
                    / (now - diagSince),
                now: now)
            diagPresents = 0
            diagDrawableNil = 0
            diagSince = now
            diagSeqStart = frameSequence
        }

        private func logPresentDiag(
            fps: Double?, newFrameFps: Double?,
            now: TimeInterval) {
            let backendName = backend.map {
                String(describing: type(of: $0))
            } ?? "none"
            let format = isNV12
                ? (colorConversion?.label ?? "biplanar?")
                    + "-GPU"
                : "BGRA"
            var diag = "VR panorama "
            diag += "\(lastFrameWidth)x\(lastFrameHeight) "
            diag += "\(format) "
            diag += "ostype='\(panoramaOSTypeFourCC(lastFrameOSType))' "
            diag += "backend=\(backendName) "
            diag += "thermal=\(ProcessInfo.processInfo.thermalState.rawValue) "
            diag += "tier=\(currentTier) "
            diag += "sourceFPS=\(currentSourceFPS) "
            diag += "seqDelta=\(frameSequence - diagSeqStart) "
            diag += "drawNil=\(diagDrawableNil) "
            diag += "layout=\(layout.label) "
            if let fps {
                diag += "present \(Int(fps.rounded()))fps"
            } else {
                diag += "present first"
            }
            // Unique new frames per second (sequence
            // advance), distinct from present draws:
            // present 43fps with newFrameFps 29 is
            // repeats, not decode headroom.
            if let newFrameFps {
                diag += " newFrameFps="
                    + "\(Int(newFrameFps.rounded()))"
            }
            // Off the draw thread: AppLog appends
            // to file synchronously; a 2s diag
            // write on main is a fixed-interval
            // hitch in the present path.
            DispatchQueue.global(qos: .utility)
                .async {
                    AppLog.log(diag,
                               category: "player")
                }
        }

        private struct Uniforms {
            var params: SIMD4<Float>
            var colorR: SIMD4<Float>
            var colorG: SIMD4<Float>
            var colorB: SIMD4<Float>
            var uvRect: SIMD4<Float>
            var rot0: SIMD4<Float>
            var rot1: SIMD4<Float>
            var rot2: SIMD4<Float>
        }

        /// Refresh `texture` from the backend, reusing
        /// the existing Metal texture while the tap
        /// re-vends the same pixel buffer.
        private func acquireFrame() {
            guard let backend else { return }
            if !hasBeenLive {
                // First-frame deadline, only while playing
                // and no switch is in flight (a paused /
                // buffering / switching start owes no frame
                // yet; the layer is transparent meanwhile).
                // Only a backend that already has decoded
                // output but vends no frame is a capture
                // failure. A rebuilding pipeline still
                // loading (hasVideoOutput false) owes no
                // frame yet — failing it at 5s and never
                // retrying was the post-drag black screen.
                if isPlaying, !captureSuspended,
                   backend.hasVideoOutput {
                    let now = CACurrentMediaTime()
                    if let since = waitingSince {
                        if now - since
                            > Self.firstFrameTimeout {
                            failCapture()
                            return
                        }
                    } else {
                        waitingSince = now
                    }
                } else {
                    waitingSince = nil
                }
            }
            // Every kernel vends decoded frames through
            // PanoramaFrameProviding now (system zero-copy,
            // mpv render API, VLC vmem/snapshot). A backend
            // in the wrong mode — old backend while the tap
            // recreate is in flight — vends nil and the
            // deadline above is suspended for the switch.
            guard let provider =
                backend as? PanoramaFrameProviding,
                  let pixelBuffer =
                    provider.panoramaPixelBuffer(),
                  device != nil, let textureCache
            else { return }
            if failed {
                // Frame arrived after the deadline
                // (slow rebuild): the verdict is void,
                // present normally from here.
                failed = false
                waitingSince = nil
                AppLog.log(
                    "VR panorama frame after capture "
                    + "deadline, recovering picture",
                    category: "player")
            }
            let sequence = (backend as? VRBackend)?
                .frameSequence ?? 0
            let bufferOSType =
                CVPixelBufferGetPixelFormatType(pixelBuffer)
            if texture != nil,
               textureBufferID
                   == ObjectIdentifier(pixelBuffer),
               textureOSType == bufferOSType {
                // Same buffer object, same format:
                // either the same frame re-vended (skip)
                // or VT recycled the surface for a new
                // frame (sequence moved — texture
                // already wraps this IOSurface, only
                // the present must run). A format change
                // on a recycled object must fall through
                // and re-negotiate depth/range/matrix:
                // keeping the old conversion is exactly
                // how a P010 surface gets sampled as
                // 8-bit NV12 (green/purple mosaic).
                frameSequence = sequence
                report(.live)
                return
            }
            frameSequence = sequence
            var cvTexture: CVMetalTexture?
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let planes = CVPixelBufferGetPlaneCount(
                pixelBuffer)
            guard width > 0, height > 0 else { return }
            if planes >= 2 {
                // Biplanar zero-copy, format negotiated
                // from the buffer itself: 8-bit NV12
                // samples r8/rg8, 10-bit P010 (8K60 HEVC)
                // r16/rg16 with range/matrix conversion
                // in the shader. Assuming 8-bit for P010
                // was the green/purple mosaic花屏.
                let matrixName = CVBufferCopyAttachment(
                    pixelBuffer,
                    kCVImageBufferYCbCrMatrixKey, nil)
                    as? String
                let primariesName =
                    CVBufferCopyAttachment(
                        pixelBuffer,
                        kCVImageBufferColorPrimariesKey,
                        nil) as? String
                let transferName =
                    CVBufferCopyAttachment(
                        pixelBuffer,
                        kCVImageBufferTransferFunctionKey,
                        nil) as? String
                guard let conversion =
                    panoramaColorConversion(
                        pixelFormat:
                            CVPixelBufferGetPixelFormatType(
                                pixelBuffer),
                        matrixName: matrixName,
                        primariesName: primariesName,
                        transferName: transferName)
                else {
                    AppLog.log(
                        "VR panorama unsupported biplanar "
                        + "format ostype='"
                        + panoramaOSTypeFourCC(bufferOSType)
                        + "'",
                        category: "player",
                        level: .warning)
                    return
                }
                let tenBit = conversion.bitDepth == 10
                if let cached = textureCacheByBuffer[
                        ObjectIdentifier(pixelBuffer)],
                   cached.0 == bufferOSType,
                   cached.1 == width, cached.2 == height,
                   let yTex = CVMetalTextureGetTexture(cached.4),
                   let cachedUV = cached.5,
                   let uvTex = CVMetalTextureGetTexture(cachedUV) {
                    texture = yTex
                    textureUV = uvTex
                    isNV12 = true
                    colorConversion = conversion
                    retainedCVTexture = cached.4
                    retainedUVTexture = cachedUV
                } else {
                var uvTexture: CVMetalTexture?
                guard CVMetalTextureCacheCreateTextureFromImage(
                        kCFAllocatorDefault, textureCache,
                        pixelBuffer, nil,
                        tenBit ? .r16Unorm : .r8Unorm,
                        width, height, 0,
                        &cvTexture) == kCVReturnSuccess,
                      let cvTexture,
                      let yTexture =
                        CVMetalTextureGetTexture(cvTexture),
                      CVMetalTextureCacheCreateTextureFromImage(
                        kCFAllocatorDefault, textureCache,
                        pixelBuffer, nil,
                        tenBit ? .rg16Unorm : .rg8Unorm,
                        width / 2, height / 2, 1,
                        &uvTexture) == kCVReturnSuccess,
                      let uvTexture,
                      let chromaTexture =
                        CVMetalTextureGetTexture(uvTexture)
                else { return }
                texture = yTexture
                textureUV = chromaTexture
                isNV12 = true
                colorConversion = conversion
                retainedCVTexture = cvTexture
                retainedUVTexture = uvTexture
                // Byte-budgeted cache (48MB): a cached
                // CVMetalTexture pins its IOSurface, so
                // caching 8K P010 frames (96MB each)
                // starves the VT output pool the decoder
                // needs. Frames over budget are never
                // cached; smaller ones evict oldest-first.
                // P010 3B/px, NV12 1.5B/px.
                let frameBytes = width * height * 3
                    / (tenBit ? 1 : 2)
                let cacheBudget = 48 * 1024 * 1024
                if frameBytes <= cacheBudget {
                    let key = ObjectIdentifier(pixelBuffer)
                    if let old = textureCacheByBuffer[key] {
                        textureCacheBytes -= old.3
                        textureCacheOrder.removeAll { $0 == key }
                    }
                    while textureCacheBytes + frameBytes
                            > cacheBudget,
                          let oldest = textureCacheOrder.first {
                        textureCacheOrder.removeFirst()
                        if let evicted =
                            textureCacheByBuffer
                                .removeValue(forKey: oldest) {
                            textureCacheBytes -= evicted.3
                        }
                    }
                    textureCacheByBuffer[key] =
                        (bufferOSType, width, height,
                         frameBytes, cvTexture, uvTexture)
                    textureCacheOrder.append(key)
                    textureCacheBytes += frameBytes
                }
                }
            } else {
                guard CVMetalTextureCacheCreateTextureFromImage(
                        kCFAllocatorDefault, textureCache,
                        pixelBuffer, nil, .bgra8Unorm,
                        width, height, 0,
                        &cvTexture) == kCVReturnSuccess,
                      let cvTexture,
                      let metalTexture =
                        CVMetalTextureGetTexture(cvTexture)
                else { return }
                texture = metalTexture
                textureUV = nil
                isNV12 = false
                colorConversion = nil
                retainedCVTexture = cvTexture
                retainedUVTexture = nil
            }
            // Present diag lives in draw() (actual
            // presents); here only record the actual
            // format/size it will name.
            lastFrameOSType = bufferOSType
            lastFrameWidth = width
            lastFrameHeight = height
            textureOSType = bufferOSType
            textureBufferID = ObjectIdentifier(pixelBuffer)
            retainedPixelBuffer = pixelBuffer
            // No per-frame CVMetalTextureCacheFlush:
            // it purged the cache we now reuse and
            // cost main-thread time every frame.
            // Flush happens on backend switch only.
            report(.live)
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct Uniforms {
            float4 params;
            float4 colorR; float4 colorG; float4 colorB;
            float4 uvRect;
            float4 rot0; float4 rot1; float4 rot2;
        };
        struct VOut {
            float4 position [[position]];
            float2 ndc;
        };
        vertex VOut vr_vertex(uint vid [[vertex_id]]) {
            float2 p = float2(float((vid << 1) & 2), float(vid & 2));
            VOut out;
            out.ndc = p * 2.0 - 1.0;
            out.position = float4(out.ndc, 0.0, 1.0);
            return out;
        }
        fragment float4 vr_fragment(
            VOut in [[stage_in]],
            texture2d<float> tex [[texture(0)]],
            texture2d<float> texUV [[texture(1)]],
            constant Uniforms &u [[buffer(0)]]) {
            // Half-precision ray/trig: atan2+asin per
            // pixel at native drawable was the GPU
            // bottleneck; half doubles ALU throughput
            // on Apple GPUs, uv error < 1 texel at 8K.
            float2 uv;
            bool flat = u.params.w >= 8.0;
            if (flat) {
                // Flat rendering (8K normal mode):
                // direct UV, fit = letterbox black,
                // fill = centre crop. rot0.x =
                // videoAspect / drawableAspect,
                // rot0.y = fill flag.
                uv = float2(in.ndc.x * 0.5 + 0.5,
                            0.5 - in.ndc.y * 0.5);
                float r = u.rot0.x;
                if (u.rot0.y > 0.5) {
                    if (r > 1.0) {
                        uv.x = 0.5 + (uv.x - 0.5) / r;
                    } else if (r > 0.0) {
                        uv.y = 0.5 + (uv.y - 0.5) * r;
                    }
                } else {
                    if (r > 1.0) {
                        uv.y = 0.5 + (uv.y - 0.5) * r;
                    } else if (r > 0.0) {
                        uv.x = 0.5 + (uv.x - 0.5) / r;
                    }
                    if (uv.x < 0.0 || uv.x > 1.0
                        || uv.y < 0.0 || uv.y > 1.0) {
                        return float4(0.0, 0.0, 0.0, 1.0);
                    }
                }
            } else {
                half tanHalf = half(u.params.x);
                half aspect = half(u.params.y);
                half3 ray = normalize(half3(
                    half(in.ndc.x) * aspect * tanHalf,
                    half(in.ndc.y) * tanHalf, -1.0h));
                half3 dir = half3(
                    dot(half3(u.rot0.xyz), ray),
                    dot(half3(u.rot1.xyz), ray),
                    dot(half3(u.rot2.xyz), ray));
                half lon = atan2(dir.x, -dir.z);
                half lat = asin(clamp(dir.y, -1.0h, 1.0h));
                uv = float2(
                    float(lon) / (2.0 * M_PI_F) + 0.5,
                    0.5 - float(lat) / M_PI_F);
                uv = u.uvRect.xy + uv * u.uvRect.zw;
            }
            constexpr sampler s(
                coord::normalized, filter::linear,
                s_address::repeat,
                t_address::clamp_to_edge);
            constexpr sampler sa(
                coord::normalized, filter::linear,
                s_address::repeat,
                t_address::clamp_to_edge,
                max_anisotropy(4));
            float packed = flat
                ? u.params.w - 8.0 : u.params.w;
            bool aniso = fmod(packed, 2.0) > 0.5;
            if (u.params.z > 0.5) {
                // Biplanar YCbCr (NV12/P010): matrix +
                // range offset negotiated on CPU from
                // the buffer format/attachments, like
                // rPlayer's yuvToBGRMatrix+colorOffset.
                float3 yuv = aniso ? float3(
                    tex.sample(sa, uv).r,
                    texUV.sample(sa, uv).rg)
                    : float3(tex.sample(s, uv).r,
                             texUV.sample(s, uv).rg);
                float3 rgb = float3(
                    dot(u.colorR.xyz, yuv) + u.colorR.w,
                    dot(u.colorG.xyz, yuv) + u.colorG.w,
                    dot(u.colorB.xyz, yuv) + u.colorB.w);
                // Transfer: PQ/HLG code values shown
                // as SDR gamma wash out. Decode EOTF
                // then soft-tonemap to SDR.
                float transfer = floor(packed / 2.0);
                rgb = clamp(rgb, 0.0, 1.0);
                if (transfer > 0.5 && transfer < 1.5) {
                    // ST2084 PQ inverse, 1000-nit ref.
                    float3 e = pow(rgb, float3(1.0 / 78.84375));
                    float3 lin = pow(max(e - 0.8359375, 0.0)
                        / max(18.8515625 - 18.6875 * e, 1e-4),
                        float3(1.0 / 0.1593017578125));
                    rgb = lin * 10.0; // 1000/10000*100
                    rgb = rgb / (1.0 + rgb);
                    rgb = pow(rgb, float3(1.0 / 2.2));
                } else if (transfer > 1.5) {
                    // HLG inverse OETF approx.
                    float3 lin = select(
                        rgb * rgb / 3.0,
                        (exp((rgb - 0.55991073) / 0.17883277)
                         + 0.28466892) / 12.0,
                        rgb > 0.5);
                    rgb = pow(clamp(lin * 3.0, 0.0, 1.0),
                              float3(1.0 / 2.2));
                }
                return float4(rgb, 1.0);
            }
            // Alpha forced opaque: mpv's bgr0 tap leaves
            // the 4th byte undefined (often 0), which made
            // the whole panorama transparent over the
            // backend view.
            return float4((aniso ? tex.sample(sa, uv) : tex.sample(s, uv)).rgb, 1.0);
        }
        """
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
/// upper-half panorama look-around; pinch for VR FOV). Avoids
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
        longPress.allowableMovement = 24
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
