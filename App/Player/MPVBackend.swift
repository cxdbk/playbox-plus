import CoreVideo
import Foundation
import Libmpv
import Metal
import QuartzCore
import UIKit

/// libmpv backend (MPVKit binary package, LGPL build).
/// Normal rendering: mpv gpu-next over Vulkan/MoltenVK into a
/// CAMetalLayer. Panorama (VR) rendering: the libmpv render
/// API (MPV_RENDER_API_TYPE_SW, vo=libmpv) renders decoded
/// frames into BGRA CVPixelBuffers for the Metal panorama
/// shader — the render API owns the VO, so the two modes are
/// chosen at init and the controller recreates the backend
/// when VR toggles. Hardware decode via VideoToolbox (copy
/// variant, see setup()). Control goes through the mpv
/// client API (properties + commands), polled by
/// PlayerController.
final class MPVBackend: PlayerBackend, PanoramaFrameProviding {
    /// True: render-API frame tap for VR, no on-screen VO.
    /// False: gpu-next/MoltenVK into the metal layer.
    private let panoramaTap: Bool
    private let metalView = MPVMetalView()
    /// Captured on main in init(): setup() runs on the
    /// lifecycle queue and must never touch metalView —
    /// UIView.layer is main-thread-only and the checker
    /// aborts the process (CI run #70: SIGABRT in
    /// MPVMetalView.metalLayer.getter on
    /// playbox.mpv.lifecycle, both failing UI tests).
    /// The CAMetalLayer itself is what mpv/MoltenVK reads.
    private let metalLayer: CAMetalLayer
    var view: UIView { metalView }
    private var mpv: OpaquePointer?
    private let queue = DispatchQueue(label: "playbox.mpv",
                                      qos: .userInitiated)
    private(set) var errorText: String?
    private var pendingStart: Double = 0
    private var pendingLoad: (url: URL, headers: [String: String],
                              startAt: Double)?
    private var loaded = false
    /// Last mpv log lines (warn level), shown in the error
    /// overlay so a device failure says why instead of the
    /// generic 文件损坏或网络中断 (v1.8.7 user report: mpv
    /// unusable, no diagnosable reason on screen).
    private var recentLog: [String] = []
    private var aspect: PlayerAspect = .fit
    private let relayouts = DelayedRelayout()
    /// mpv_create + mpv_initialize (Vulkan/MoltenVK bring-up)
    /// took long enough on the main thread to freeze the UI
    /// for seconds on kernel switch (v1.8.29 report). Init
    /// and terminate run on this serial queue instead; the
    /// handle is lock-guarded because poll reads it on main.
    private static let lifecycleQueue = DispatchQueue(
        label: "playbox.mpv.lifecycle", qos: .userInitiated)
    private let handleLock = NSLock()
    private var pendingRate: Float = 1
    private var tornDown = false
    /// Last load, for in-backend recovery reloads (VO never
    /// configured / frame-upload failure) at the same spot.
    private var lastLoad: (url: URL, headers: [String: String])?
    /// Staged hwdec fallback per load (normal mode):
    /// 0 = videotoolbox zero-copy (8-bit first try),
    /// 1 = videotoolbox-copy, 2 = software. A frame
    /// upload / hwdec mapping failure (10-bit/HDR
    /// zero-copy black screen) advances one stage —
    /// never straight to software decode.
    private var hwdecStage = 0
    /// performLoad from the hwdec fallback keeps
    /// the advanced stage instead of resetting to
    /// zero-copy and looping the failure.
    private var preserveHWDecStage = false
    /// Real presented-frame count: distinct
    /// video-pts values sampled by hasVideoOutput.
    /// vo-configured + dwidth alone was a false
    /// positive (8K P010: ready logged, screen
    /// black with audio, watchdog disarmed).
    private var presentFrameCount = 0
    private var lastPresentPTS: Double = -1
    private var lastDiagLogAt: TimeInterval = 0
    // Render-API tap state (panoramaTap only). renderLock
    // serialises panoramaPixelBuffer() against teardown's
    // mpv_render_context_free; renderReady is the
    // handleLock-guarded flag poll reads via hasVideoOutput.
    private var renderContext: OpaquePointer?
    private let renderLock = NSLock()
    private var renderReady = false
    private let framePool = BGRAPixelBufferPool()
    /// Async tap render: the SW render (scale + colour
    /// conversion, CPU) used to run on the main thread
    /// inside the Metal draw — every rendered frame
    /// blocked touch/UI for tens of ms ("全景可以但是
    /// 很卡"). Now panoramaPixelBuffer() only vends the
    /// last completed buffer and schedules the next
    /// render on this queue; the draw never waits.
    private let tapRenderQueue = DispatchQueue(
        label: "playbox.mpv.tap-render",
        qos: .userInitiated)
    /// Guards the tap state below. Lock order:
    /// renderLock -> tapStateLock, never the reverse.
    private let tapStateLock = NSLock()
    private var lastTapBuffer: CVPixelBuffer?
    private var tapRenderScheduled = false
    /// An update callback arrived while a render was
    /// queued/running: render once more after it, instead
    /// of queueing unbounded renders or dropping the
    /// newest frame until the next draw poll.
    private var tapRenderPending = false
    private var tapRenderRetryScheduled = false
    /// When the last render *started*. The interval gate
    /// must measure from the start: measuring from
    /// completion (the old lastTapRenderAt) made the
    /// period cost+interval ≈ 2×cost, halving the frame
    /// rate exactly when renders were slow (mpv VR帧率低).
    private var lastTapRenderStartedAt: TimeInterval = 0
    /// Measured SW-render cost (actual renders only —
    /// no-new-frame polls must not dilute it); the
    /// schedule interval and the adaptive tap width both
    /// key off it so a slow render cannot saturate every
    /// core and starve the decoder.
    private var tapRenderCost: TimeInterval = 0
    /// Adaptive tap width levels (panoramaTapLevel):
    /// start at the proven 2048, earn 2560画质 only with
    /// measured headroom, drop to 1600 rather than卡.
    private static let tapWidthLevels = [960, 1280, 1600]
    // Start at 960, earn up to 1600 max: 2048/30fps
    // crashed mpv VR outright on iPhone
    // (v1.8.139), 1600 still crashed/heated
    // (v1.8.142/150, 机身发烫严重). MPEG-4 VR
    // sources may soft-decode, so the tap starts
    // cheap and only earns width with headroom.
    private var tapWidthLevel = 0
    private var tapRendersSinceLevelChange = 0
    /// Total actual tap renders, for the periodic
    /// pacing diag log (device verification that the
    /// tap really runs at draw rate, not the old
    /// 20fps cap).
    private var tapRenderTotal = 0
    /// Decoded size/fps cached on the main thread by
    /// panoramaPixelBuffer(): calling the mpv property
    /// API from the render thread can deadlock against
    /// the core (render.h threading rules; made non-fatal
    /// with timeouts that look exactly like卡顿), and
    /// renderTapFrame used to read dwidth/dheight there
    /// on every frame.
    private var cachedVideoWidth = 0
    private var cachedVideoHeight = 0
    private var cachedVideoFPS: Double = 0
    private var cachedVideoSizeAt: TimeInterval = 0
    /// "bgr0" for MPV_RENDER_PARAM_SW_FORMAT, allocated
    /// once instead of strdup/free per rendered frame.
    private var tapFormat: [CChar] = [98, 103, 114, 48, 0]

    /// Normal-playback (non-VR) mpv options, applied in
    /// setup() after the shared block so demuxer-max-bytes
    /// overrides the shared 64MiB. Pure list so the exact
    /// normal-path config is unit-testable and the tap
    /// options (vo=libmpv, profile=sw-fast, video-timing-
    /// offset) provably cannot leak into normal playback.
    ///
    /// Why: normal mpv卡 while VLC was smooth on the same
    /// file/link. gpu-next defaults are desktop-grade —
    /// lanczos upscale (chroma follows), hermite downscale,
    /// sigmoid/correct/linear scaling tricks and per-frame
    /// HDR peak compute — rendered through MoltenVK into a
    /// full nativeScale drawable, on top of the
    /// videotoolbox-copy frame copy + upload every frame.
    /// VLC's vout is a plain bilinear pass over a zero-copy
    /// surface. This is profile=fast minus its dither-off
    /// (the target is an 8-bit SDR layer; dither keeps HDR
    /// tone-mapped gradients from banding), so normal mpv
    /// costs about what VLC costs. Trade-off: bilinear
    /// upscale is softer than lanczos.
    static let normalPlaybackOptions: [(String, String)] = [
        ("scale", "bilinear"),
        ("cscale", "bilinear"),
        ("dscale", "bilinear"),
        ("sigmoid-upscaling", "no"),
        ("correct-downscaling", "no"),
        ("linear-downscaling", "no"),
        // Static metadata peak instead of a compute pass
        // per frame; output is SDR bt.709/srgb anyway.
        ("hdr-compute-peak", "no"),
        // Default framedrop=vo still decodes + copies +
        // uploads every late frame, so a render-bound
        // stream snowballs. decoder+vo with nonref drops
        // only non-reference frames before the copy-back.
        ("framedrop", "decoder+vo"),
        ("vd-lavc-framedrop", "nonref"),
        // Explicit defaults: presentation follows the audio
        // clock, no interpolation — the tap's pacing must
        // never leak in here, and display-fps is not
        // needed (or known) under audio sync.
        ("video-sync", "audio"),
        ("interpolation", "no"),
        // cache=yes means cache-secs (default ~1000h)
        // overrides demuxer-readahead-secs; the real
        // network buffer bound is demuxer-max-bytes.
        // 64MiB (1.8.240, was 128MiB): an 8192x4096
        // P010 source at videotoolbox-copy held
        // footprint 2631MB — cache + back-buffer +
        // copy frames resident together. 64MiB still
        // covers seconds of high-bitrate jitter;
        // back-bytes small so seek-back cache does
        // not pin another slab.
        ("demuxer-max-bytes", "64MiB"),
        ("demuxer-max-back-bytes", "8MiB"),
        // Decoder threads / extra hwdec surfaces are
        // resident-frame multipliers at 8K (96MiB a
        // P010 frame): keep both minimal.
        ("vd-lavc-threads", "2"),
        ("hwdec-extra-frames", "2"),
        // Explicit HDR->SDR tone mapping for the
        // 8-bit sRGB layer (target-prim/trc in
        // setup): without it HDR PQ frames can land
        // as raw code values — near-black picture,
        // normal audio.
        ("tone-mapping", "bt.2390"),
        ("target-peak", "203"),
        // Resume after a stall with 2s buffered instead of
        // the 1s default, so a jittery link does not
        // pause/resume in a stutter cycle (VLC buffers
        // 1.5s on network streams).
        ("cache-pause-wait", "2"),
    ]

    /// hwdec value per fallback stage (normal mode).
    static func hwdecValue(stage: Int) -> String {
        switch stage {
        case 0: return "videotoolbox"
        case 1: return "videotoolbox-copy"
        default: return "no"
        }
    }

    /// Next stage after a hwdec/upload failure, or
    /// nil when already at software decode.
    static func nextHWDecStage(_ stage: Int) -> Int? {
        stage < 2 ? stage + 1 : nil
    }

    /// Drawable pixel cap for large normal sources
    /// (width > 4096): ~2Mpx instead of iPad's full
    /// 2388x1668 (3.98Mpx) gpu-next pass per frame.
    static func drawableMaxPixels(
        sourceWidth: Int) -> CGFloat {
        sourceWidth > 4096 ? 2_000_000 : 0
    }

    init(panoramaTap: Bool = false) {
        self.panoramaTap = panoramaTap
        metalLayer = metalView.metalLayer
        // Normal VO only: cap the drawable at 2x (see
        // MPVMetalView.drawableScale). Tap mode renders
        // into pixel buffers, never this layer.
        metalView.capsDrawableScale = !panoramaTap
        metalView.frame = UIScreen.main.bounds
        metalView.syncDrawableSize()
        metalView.onWindow = { [weak self] in
            self?.flushPendingLoad()
        }
        metalView.onLayout = { [weak self] in
            guard let self else { return }
            // First real layout may be what a deferred load
            // was waiting for (window arrived at zero size).
            self.flushPendingLoad()
            self.relayout()
        }
        Self.lifecycleQueue.async { [weak self] in
            self?.setup()
        }
    }

    var hasVideoOutput: Bool {
        // vo-configured + a decoded size is not enough: a VO
        // that failed to initialise (or whose frames fail to
        // upload) can leave both set while the screen stays
        // black with audio — the watchdog then counted it as
        // picture and never recovered. current-vo names the
        // live VO driver; empty means no output surface.
        // Tap mode has no VO surface: a created render
        // context plus a decoded size is the equivalent.
        guard getDouble("dwidth") > 0,
              getDouble("dheight") > 0 else { return false }
        if panoramaTap {
            handleLock.lock()
            let ready = renderReady
            handleLock.unlock()
            tapStateLock.lock()
            let hasFrame = lastTapBuffer != nil
            tapStateLock.unlock()
            return ready && hasFrame
        }
        guard getFlag("vo-configured"),
              let vo = getString("current-vo"),
              !vo.isEmpty else { return false }
        // Real present evidence: video-pts (PTS of
        // the frame the VO is displaying) must have
        // advanced to a real value. Counting
        // distinct sampled values gives the present
        // frame count the diag log prints; a VO that
        // configured but never presented (8K P010
        // black-with-audio) stays not-ready, so the
        // switch timeout / no-picture watchdog fire
        // instead of logging a false ready.
        if let pts = getDoubleIfAvailable("video-pts"),
           pts >= 0, pts != lastPresentPTS {
            lastPresentPTS = pts
            presentFrameCount += 1
        }
        return presentFrameCount > 0
    }

    /// Presented-frame count (see hasVideoOutput).
    var presentedFrames: Int { presentFrameCount }

    private var cachedVideoInfo: VideoStreamInfo?
    private var cachedVideoInfoAt = Date.distantPast

    /// Top-left video parameters for the mpv kernel.
    /// Cached 5s: six synchronous mpv_get_property
    /// calls on the main thread per poll was
    /// periodic main-thread work (一卡一卡).
    var videoInfo: VideoStreamInfo? {
        if let cachedVideoInfo,
           Date().timeIntervalSince(cachedVideoInfoAt) < 5 {
            return cachedVideoInfo
        }
        let info = queryVideoInfo()
        if info != nil {
            cachedVideoInfo = info
            cachedVideoInfoAt = Date()
        }
        return info
    }

    private func queryVideoInfo() -> VideoStreamInfo? {
        let width = Int(getDouble("dwidth"))
        let height = Int(getDouble("dheight"))
        guard width > 0, height > 0 else { return nil }
        var info = VideoStreamInfo(width: width, height: height)
        info.frameRate = getDouble("container-fps")
        if info.frameRate <= 0 {
            info.frameRate = getDouble("estimated-vf-fps")
        }
        if let codec = getString("video-codec"), !codec.isEmpty {
            info.codec = codec.uppercased()
        }
        info.bitrate = getDouble("video-bitrate")
        return info
    }

    func recoverVideoOutput() {
        // Tap mode has no drawable to re-hang; a missing
        // frame there is a decode problem, handled by the
        // log retry / controller fallback.
        guard !panoramaTap else { return }
        // VO configured but nothing ever presented:
        // zero-copy mapping black screen. Advance
        // the hwdec stage (copy, then software) and
        // reload at the same spot instead of only
        // re-hanging the drawable over black.
        if loaded, presentFrameCount == 0,
           Self.nextHWDecStage(hwdecStage) != nil,
           lastLoad != nil {
            advanceHWDecStage(
                reason: "recover no presented frame")
            return
        }
        relayout()
        // Playing with audio but no configured VO: the VO
        // died at open (stale/zero drawable, swapchain
        // failure) and a panscan nudge cannot resurrect it.
        // Reload the same file at the current position so
        // mpv opens a fresh VO against the laid-out layer.
        // The controller watchdog bounds how often this runs.
        if loaded, !getFlag("vo-configured"),
           let last = lastLoad {
            performLoad(url: last.url, headers: last.headers,
                        startAt: currentTime)
        }
    }

    func relayout() {
        guard !panoramaTap else { return }
        // Re-sync the Metal drawable and re-apply panscan /
        // aspect for the FINAL bounds, repeated after the
        // rotation animation settles. Without this, exiting
        // fullscreen left mpv rendering the portrait fill
        // into a stale landscape/intermediate viewport: video
        // stuck in the top strip, black below (v1.8.28
        // device screenshot).
        relayouts.schedule { [weak self] in
            guard let self else { return }
            self.metalView.syncDrawableSize()
            self.applyAspect(self.aspect, force: true)
        }
    }

    private func setup() {
        guard let handle = mpv_create() else {
            DispatchQueue.main.async {
                self.errorText = "mpv 内核初始化失败"
            }
            return
        }
        mpv_request_log_messages(handle, "info")
        if panoramaTap {
            // Render API owns the VO (vo=libmpv); there is no
            // window surface. The context is created after
            // initialize, before any loadfile.
            setOption(handle, "vo", "libmpv")
            // Presentation is driven by our render calls at
            // panorama draw rate, not by a display vsync.
            setOption(handle, "video-sync", "audio")
            // Without this, mpv_render_context_render()
            // blocks until the frame's supposed display
            // time (render.h) — on our serial tap queue
            // that serialised every frame behind a sleep,
            // inflated the measured render cost, and held
            // renderLock against teardown. We pace from
            // the update callback + draw vend instead.
            setOption(handle, "video-timing-offset", "0")
            setOption(handle, "video-latency-hacks", "yes")
            // Drop late frames rather than accumulating
            // lag the panorama then shows as judder while
            // audio runs ahead. decoder+vo (tap only):
            // when the SW render falls behind, dropping
            // before decode also skips that frame's
            // VideoToolbox copy-back + swscale pass —
            // the two costs that made it fall behind.
            // Normal playback keeps mpv's default.
            setOption(handle, "framedrop", "decoder+vo")
            // Network VR streams: mpv's default 1s
            // demuxer readahead starved the tap on
            // cloud direct links (VLC buffers 1.5s and
            // was smooth on the same link). 5s ahead,
            // still bounded by demuxer-max-bytes below.
            setOption(handle, "demuxer-readahead-secs",
                      "5")
            // SW render scales 4K equirect down on CPU
            // every frame. fast-bilinear alone was not
            // enough: without sws-fast, mpv still ORs in
            // the HQ swscale flags (full chroma
            // interpolation + accurate rounding) on every
            // conversion — the sw-fast profile's whole
            // point. The FOV slice hides the difference.
            // sw-fast profile (mpv render.h recommends
            // it for the SW renderer): bilinear +
            // sws-fast + zimg bilinear/no-dither in
            // one switch. The SW conversion is CPU
            // single-threaded, so every HQ flag left
            // on is frame rate lost (v1.8.137 device:
            // mpv VR卡/帧率非常低).
            setOption(handle, "profile", "sw-fast")
            // No OSD/subtitle compositing into tap
            // frames: another full-frame CPU pass.
            setOption(handle, "osc", "no")
            setOption(handle, "osd-level", "0")
            setOption(handle, "sid", "no")
            setOption(handle, "interpolation", "no")
        } else {
            // Hand mpv the metal layer to render into (wid
            // option). MPV_FORMAT_INT64 wants an int64_t*: pass
            // the layer pointer's bit pattern as a real Int64,
            // not the address of a pointer variable (same bits
            // on arm64, but the typed form cannot drift).
            var wid = Int64(Int(bitPattern:
                Unmanaged.passUnretained(metalLayer)
                    .toOpaque()))
            mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
            setOption(handle, "vo", "gpu-next")
            setOption(handle, "gpu-api", "vulkan")
            setOption(handle, "gpu-context", "moltenvk")
            // The layer is an 8-bit sRGB surface (see
            // MPVMetalView). Without an explicit SDR target,
            // HDR (PQ/BT.2020) frames can be written into it
            // as raw PQ code values — nearly black picture,
            // normal audio ("有些视频黑屏只有声音"). Naming
            // the target makes libplacebo tone-map HDR to
            // SDR instead. Set before initialize, and never
            // flip the layer format/colorspace afterwards:
            // MoltenVK built its swapchain against them.
            setOption(handle, "target-prim", "bt.709")
            setOption(handle, "target-trc", "srgb")
        }
        // Normal mode: zero-copy videotoolbox FIRST
        // (8-bit sources present without the
        // 96MiB/frame RAM copy that held footprint
        // 2631MB on 8192x4096 P010 copy mode).
        // Zero-copy frames reach gpu-next through
        // mpv's VideoToolbox-to-Vulkan interop,
        // which rejects some 10-bit/HDR formats —
        // those fail mapping / present nothing, and
        // the staged fallback (retryHWDecFallback)
        // drops to videotoolbox-copy, then software,
        // logging each step. Tap mode keeps copy:
        // it is the only hwdec the SW render API
        // can consume.
        setOption(handle, "hwdec",
                  panoramaTap
                    ? "videotoolbox-copy"
                    : Self.hwdecValue(stage: hwdecStage))
        // NV12 copy-back in BOTH modes: half the
        // bytes of BGRA, feeds swscale/gpu-next
        // upload directly (audit 1.8.240).
        setOption(handle, "hwdec-image-format", "nv12")
        // iOS has no coreaudio AO; without this mpv can fail
        // audio init and abort playback on some files.
        setOption(handle, "ao", "avfoundation,audiounit")
        // No force-window: it opened the VO inside
        // mpv_initialize, i.e. on the lifecycle queue before
        // the view had a window or its final bounds, baking
        // a swapchain against the init-time screen-size
        // drawable (MoltenVK swapchains do not resize in
        // place). Without it the VO opens on loadfile, which
        // load() defers until the layer is in a window with
        // a real size.
        setOption(handle, "keep-open", "yes")
        setOption(handle, "video-rotate", "no")
        setOption(handle, "subs-match-os-language", "yes")
        setOption(handle, "subs-fallback", "yes")
        setOption(handle, "cache", "yes")
        setOption(handle, "demuxer-max-bytes", "64MiB")
        if !panoramaTap {
            // After the shared block on purpose: the
            // normal list raises demuxer-max-bytes to
            // 128MiB over the shared VR-sized 64MiB.
            for (name, value) in Self.normalPlaybackOptions {
                setOption(handle, name, value)
            }
        }
        if mpv_initialize(handle) < 0 {
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async {
                self.errorText = "mpv 内核初始化失败"
            }
            return
        }
        if panoramaTap, !createRenderContext(handle) {
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async {
                self.errorText = "mpv 全景取帧初始化失败"
            }
            return
        }
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let backend = Unmanaged<MPVBackend>.fromOpaque(ctx)
                .takeUnretainedValue()
            backend.readEvents()
        }, Unmanaged.passUnretained(self).toOpaque())
        handleLock.lock()
        let dead = tornDown
        if !dead { mpv = handle }
        handleLock.unlock()
        if dead {
            mpv_set_wakeup_callback(handle, nil, nil)
            freeRenderContext()
            mpv_terminate_destroy(handle)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setRate(self.pendingRate)
            self.applyAspect(self.aspect, force: true)
            self.flushPendingLoad()
        }
    }

    /// MPV_RENDER_API_TYPE_SW context. Must exist before
    /// playback starts (before a VO is created), so it is
    /// made in setup() right after mpv_initialize.
    private func createRenderContext(
        _ handle: OpaquePointer) -> Bool {
        // API type is a C string ("sw"); pass a literal
        // instead of the MPV_RENDER_API_TYPE_SW macro, whose
        // Swift import form varies.
        guard let apiType = strdup("sw") else { return false }
        defer { free(apiType) }
        var params = [
            mpv_render_param(
                type: MPV_RENDER_PARAM_API_TYPE,
                data: UnsafeMutableRawPointer(apiType)),
            mpv_render_param(
                type: MPV_RENDER_PARAM_INVALID, data: nil),
        ]
        var context: OpaquePointer?
        guard mpv_render_context_create(
            &context, handle, &params) >= 0,
            let context else { return false }
        // render.h: "Correct functionality is impossible
        // if the update callback is not set, or not set
        // soon enough after mpv_render_context_create" —
        // the core paces frame delivery around it. The
        // old code never set one and polled from the
        // 60fps Metal draw, so renders were scheduled
        // late, duplicated, or gated by the draw. The
        // callback itself must not call any mpv API; it
        // only coalesces a render onto tapRenderQueue.
        // ctx is passUnretained like the wakeup callback:
        // teardown retains self until freeRenderContext
        // clears this, and the dispatched work is weak.
        mpv_render_context_set_update_callback(context, { ctx in
            guard let ctx else { return }
            let backend = Unmanaged<MPVBackend>.fromOpaque(ctx)
                .takeUnretainedValue()
            backend.scheduleTapRender()
        }, Unmanaged.passUnretained(self).toOpaque())
        renderLock.lock()
        renderContext = context
        renderLock.unlock()
        handleLock.lock()
        renderReady = true
        handleLock.unlock()
        return true
    }

    /// Free the render context. Must run before
    /// mpv_terminate_destroy and never concurrently with a
    /// render call — renderLock is the same lock
    /// panoramaPixelBuffer() renders under.
    private func freeRenderContext() {
        renderLock.lock()
        let context = renderContext
        renderContext = nil
        tapStateLock.lock()
        lastTapBuffer = nil
        tapRenderScheduled = false
        tapRenderPending = false
        tapRenderRetryScheduled = false
        tapRenderTotal = 0
        cachedVideoWidth = 0
        cachedVideoHeight = 0
        cachedVideoFPS = 0
        cachedVideoSizeAt = 0
        tapStateLock.unlock()
        framePool.reset()
        if let context {
            // Stop update callbacks before freeing; one
            // already in flight only dispatches weak work
            // that then sees the nil context and drops.
            mpv_render_context_set_update_callback(
                context, nil, nil)
            mpv_render_context_free(context)
        }
        renderLock.unlock()
        handleLock.lock()
        renderReady = false
        handleLock.unlock()
    }

    /// Latest decoded frame for the panorama shader, via
    /// the render API into a BGRA pixel buffer (bgr0 memory
    /// layout; the 4th byte is undefined, the shader forces
    /// alpha to 1). Called on the main thread at draw rate:
    /// never renders here — vends the last completed buffer.
    /// Renders are driven by mpv's update callback (new
    /// frame ready); this call only refreshes the cached
    /// decoded size (property API stays off the render
    /// thread) and polls as a fallback in case a callback
    /// was coalesced away. Subtitles/OSD are part of the
    /// rendered frame, as with any mpv VO.
    func panoramaPixelBuffer() -> CVPixelBuffer? {
        guard panoramaTap else { return nil }
        let now = CACurrentMediaTime()
        tapStateLock.lock()
        let latest = lastTapBuffer
        let sizeStale = cachedVideoWidth == 0
            || now - cachedVideoSizeAt >= 1
        tapStateLock.unlock()
        if sizeStale {
            let width = Int(getDouble("dwidth"))
            let height = Int(getDouble("dheight"))
            var fps = getDouble("container-fps")
            if fps <= 0 { fps = getDouble("estimated-vf-fps") }
            tapStateLock.lock()
            if width > 0, height > 0 {
                cachedVideoWidth = width
                cachedVideoHeight = height
            }
            if fps > 0 { cachedVideoFPS = fps }
            cachedVideoSizeAt = now
            tapStateLock.unlock()
        }
        scheduleTapRender(newFrame: false)
        return latest
    }

    /// Coalescing render scheduler, called from mpv's
    /// update callback (any thread, newFrame: true),
    /// the draw poll (main, newFrame: false) and
    /// render completion (tap queue). At most one
    /// render queued/running; a new frame arriving
    /// during a render sets pending and runs once
    /// more after it. The draw poll must not set
    /// pending: at 30 draws/s it forced a render
    /// attempt after every render even when mpv had
    /// no new frame, churning the queue against the
    /// decoder. The interval gate (from render
    /// *start*) paces at the 30fps draw rate via
    /// panoramaTapInterval — the old hard 20fps cap
    /// (12 under serious thermal) spread 20 unique
    /// frames over 30 draws, the uneven cadence
    /// behind "mpv VR 一卡一卡, VLC 正常" (VLC vmem
    /// pushes unthrottled at source rate).
    private func scheduleTapRender(newFrame: Bool = true) {
        let now = CACurrentMediaTime()
        tapStateLock.lock()
        if tapRenderScheduled {
            if newFrame { tapRenderPending = true }
            tapStateLock.unlock()
            return
        }
        let interval = panoramaTapInterval(
            renderCost: tapRenderCost,
            thermalState: ProcessInfo.processInfo
                .thermalState)
        let wait = lastTapBuffer == nil
            ? 0
            : interval - (now - lastTapRenderStartedAt)
        // Sub-2ms waits are timer noise: rendering now
        // keeps the cadence even instead of slipping a
        // whole draw tick behind the retry timer.
        if wait > 0.002 {
            tapRenderPending = true
            if tapRenderRetryScheduled {
                tapStateLock.unlock()
                return
            }
            tapRenderRetryScheduled = true
            tapStateLock.unlock()
            tapRenderQueue.asyncAfter(
                deadline: .now() + wait) { [weak self] in
                guard let self else { return }
                self.tapStateLock.lock()
                self.tapRenderRetryScheduled = false
                let pending = self.tapRenderPending
                self.tapStateLock.unlock()
                if pending { self.scheduleTapRender() }
            }
            return
        }
        tapRenderScheduled = true
        tapRenderPending = false
        tapStateLock.unlock()
        tapRenderQueue.async { [weak self] in
            self?.renderTapFrame()
        }
    }

    /// One SW render on tapRenderQueue. renderLock
    /// serialises against freeRenderContext(); a render
    /// scheduled before teardown sees a nil context and
    /// drops out.
    private func renderTapFrame() {
        defer {
            tapStateLock.lock()
            tapRenderScheduled = false
            let pending = tapRenderPending
            tapStateLock.unlock()
            if pending { scheduleTapRender() }
        }
        renderLock.lock()
        defer { renderLock.unlock() }
        guard let context = renderContext, handle != nil
        else { return }
        tapStateLock.lock()
        let videoWidth = cachedVideoWidth
        let videoHeight = cachedVideoHeight
        let videoFPS = cachedVideoFPS
        let maxWidth = Self.tapWidthLevels[tapWidthLevel]
        tapStateLock.unlock()
        let size = panoramaTapSize(
            videoWidth: videoWidth, videoHeight: videoHeight,
            maxWidth: maxWidth)
        guard size.width > 0, size.height > 0 else { return }
        let flags = mpv_render_context_update(context)
        let hasNewFrame = flags
            & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0
        tapStateLock.lock()
        let last = lastTapBuffer
        tapStateLock.unlock()
        if !hasNewFrame {
            // No new frame: only a size change (adaptive
            // level / first decoded size) justifies a
            // redraw. Rendering with no frame at all would
            // vend a black buffer as the "first frame" and
            // defeat the coordinator's capture-failure
            // timeout/auto-switch.
            guard let last,
                  CVPixelBufferGetWidth(last) != size.width
                    || CVPixelBufferGetHeight(last)
                        != size.height
            else { return }
        }
        guard let buffer = framePool.makeBuffer(
            width: size.width, height: size.height)
        else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)
        else { return }
        var dimensions: [Int32] = [Int32(size.width),
                                   Int32(size.height)]
        var stride = UInt(CVPixelBufferGetBytesPerRow(buffer))
        // Target size matches the video aspect exactly, so
        // mpv adds no letterbox bars into the equirect
        // frame. Panscan/aspect override are never applied
        // in tap mode for the same reason (applyAspect).
        let renderStartedAt = CACurrentMediaTime()
        tapStateLock.lock()
        lastTapRenderStartedAt = renderStartedAt
        tapStateLock.unlock()
        let rendered = dimensions
            .withUnsafeMutableBufferPointer { dimensionBuffer in
                withUnsafeMutablePointer(to: &stride) {
                    stridePointer in
                    tapFormat.withUnsafeMutableBufferPointer {
                        formatBuffer in
                        var params = [
                            mpv_render_param(
                                type: MPV_RENDER_PARAM_SW_SIZE,
                                data: UnsafeMutableRawPointer(
                                    dimensionBuffer.baseAddress)),
                            mpv_render_param(
                                type: MPV_RENDER_PARAM_SW_FORMAT,
                                data: UnsafeMutableRawPointer(
                                    formatBuffer.baseAddress)),
                            mpv_render_param(
                                type: MPV_RENDER_PARAM_SW_STRIDE,
                                data: UnsafeMutableRawPointer(
                                    stridePointer)),
                            mpv_render_param(
                                type: MPV_RENDER_PARAM_SW_POINTER,
                                data: base),
                            mpv_render_param(
                                type: MPV_RENDER_PARAM_INVALID,
                                data: nil),
                        ]
                        return mpv_render_context_render(
                            context, &params) >= 0
                    }
                }
            }
        guard rendered else { return }
        let cost = CACurrentMediaTime() - renderStartedAt
        tapStateLock.lock()
        lastTapBuffer = buffer
        tapRenderCost = tapRenderCost == 0
            ? cost
            : tapRenderCost * 0.7 + cost * 0.3
        tapRenderTotal += 1
        // Pacing diag every ~10s at draw rate: cost,
        // width and the gate interval it produces, so
        // a device log proves the tap fps instead of
        // another round of guessing at judder.
        let diag: String? = tapRenderTotal % 300 == 0
            ? "mpv VR tap renders=\(tapRenderTotal) "
                + "width=\(Self.tapWidthLevels[tapWidthLevel]) "
                + "costMs=\(Int(tapRenderCost * 1000)) "
                + "intervalMs="
                + "\(Int(panoramaTapInterval(renderCost: tapRenderCost, thermalState: ProcessInfo.processInfo.thermalState) * 1000)) "
                + "srcFPS=\(videoFPS)"
            : nil
        // Adaptive width, re-evaluated every ~45 rendered
        // frames so a level change (pool + texture realloc,
        // one redraw) never thrashes.
        tapRendersSinceLevelChange += 1
        if tapRendersSinceLevelChange >= 45 {
            tapRendersSinceLevelChange = 0
            let next = panoramaTapLevel(
                current: tapWidthLevel,
                levels: Self.tapWidthLevels,
                renderCost: tapRenderCost,
                sourceFPS: videoFPS,
                sourceWidth: videoWidth)
            if next != tapWidthLevel {
                tapWidthLevel = next
                // Cost scales with pixels; re-measure at
                // the new level instead of carrying the
                // old level's EMA into the next verdict.
                tapRenderCost = 0
                let width = Self.tapWidthLevels[next]
                let costMs = Int(cost * 1000)
                tapStateLock.unlock()
                AppLog.log(
                    "mpv VR tap width -> \(width) "
                        + "(render \(costMs)ms)",
                    category: "player")
                return
            }
        }
        tapStateLock.unlock()
        if let diag {
            AppLog.log(diag, category: "player")
        }
    }

    private func setOption(_ handle: OpaquePointer,
                           _ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    private var handle: OpaquePointer? {
        handleLock.lock()
        defer { handleLock.unlock() }
        return mpv
    }

    /// Layer is usable as a VO surface only in a window
    /// with a real laid-out size. didMoveToWindow can fire
    /// at zero/stale bounds (mid-presentation, incoming
    /// kernel underneath), and opening the VO then baked a
    /// wrong-size MoltenVK swapchain: black or top-strip
    /// picture with normal audio.
    private var surfaceReady: Bool {
        panoramaTap
            || (metalView.window != nil
                && metalView.bounds.width > 1
                && metalView.bounds.height > 1)
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        // Same window guard as VLC: activate() loads before
        // SwiftUI swaps this view into the hierarchy, and mpv
        // opening its VO against a layer with no window /
        // stale drawable is the leading suspect for the
        // on-device mpv failures. Defer loadfile until the
        // surface is ready (didMoveToWindow / first layout /
        // setup completion, whichever completes the set).
        // Tap mode has no surface and only waits for setup.
        if !surfaceReady || handle == nil {
            pendingLoad = (url, headers, startAt)
            return
        }
        performLoad(url: url, headers: headers, startAt: startAt)
    }

    private func flushPendingLoad() {
        guard handle != nil, surfaceReady,
              let pending = pendingLoad else { return }
        pendingLoad = nil
        metalView.syncDrawableSize()
        performLoad(url: pending.url, headers: pending.headers,
                    startAt: pending.startAt)
    }

    private func performLoad(url: URL, headers: [String: String],
                             startAt: Double) {
        pendingStart = startAt
        errorText = nil
        lastLoad = (url, headers)
        if !preserveHWDecStage {
            hwdecStage = 0
            setPropertyString(
                "hwdec",
                panoramaTap
                    ? "videotoolbox-copy"
                    : Self.hwdecValue(stage: 0))
        }
        preserveHWDecStage = false
        presentFrameCount = 0
        lastPresentPTS = -1
        metalView.syncDrawableSize()
        // Runtime options must go through properties:
        // mpv_set_option_string after mpv_initialize silently
        // fails for these, so cloud direct links were fetched
        // without the required UA/headers and the CDN refused.
        if !headers.isEmpty {
            let joined = headers
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ",")
            setPropertyString("http-header-fields", joined)
        }
        setPropertyString("user-agent",
                          headers["User-Agent"] ?? "PlayBoxPlus")
        // Local files: plain path (file:// with percent-escapes
        // breaks mpv's demuxer probe for names with spaces/CJK).
        let target = url.isFileURL ? url.path : url.absoluteString
        command(["loadfile", target, "replace"])
        loaded = true
        if !panoramaTap {
            // Device diag: prove the normal-path config and
            // capped drawable actually applied (mpv普通卡
            // fix), instead of guessing from smoothness.
            let drawable = metalLayer.drawableSize
            AppLog.log(
                "mpv normal vo=gpu-next scale=bilinear "
                    + "framedrop=decoder+vo cache=64MiB "
                    + "hwdec="
                    + Self.hwdecValue(stage: hwdecStage)
                    + " hwdec-image-format=nv12 "
                    + "tone-mapping=bt.2390 "
                    + "target-peak=203 "
                    + "drawable=\(Int(drawable.width))x"
                    + "\(Int(drawable.height))",
                category: "player")
        }
    }

    private func setPropertyString(_ name: String, _ value: String) {
        guard let mpv = handle else { return }
        mpv_set_property_string(mpv, name, value)
    }

    private func readEvents() {
        queue.async { [weak self] in
            guard let self, let mpv = self.handle else { return }
            while true {
                guard let event = mpv_wait_event(mpv, 0),
                      event.pointee.event_id != MPV_EVENT_NONE
                else { break }
                switch event.pointee.event_id {
                case MPV_EVENT_LOG_MESSAGE:
                    if let data = event.pointee.data {
                        let log = data.assumingMemoryBound(
                            to: mpv_event_log_message.self).pointee
                        if let text = log.text {
                            let line = String(cString: text)
                                .trimmingCharacters(
                                    in: .whitespacesAndNewlines)
                            if !line.isEmpty {
                                self.recentLog.append(line)
                                if self.recentLog.count > 6 {
                                    self.recentLog.removeFirst()
                                }
                                self.retrySoftwareDecodeIfNeeded(
                                    logLine: line)
                            }
                        }
                    }
                case MPV_EVENT_END_FILE:
                    if let data = event.pointee.data {
                        let end = data.assumingMemoryBound(
                            to: mpv_event_end_file.self).pointee
                        if end.reason == MPV_END_FILE_REASON_ERROR {
                            let code = end.error
                            let reason = mpv_error_string(code)
                                .map { String(cString: $0) } ?? ""
                            let detail = self.recentLog.last ?? reason
                            DispatchQueue.main.async {
                                self.errorText = detail.isEmpty
                                    ? "mpv 内核播放失败（文件损坏或网络中断）"
                                    : "mpv 播放失败：\(String(detail.prefix(90)))"
                            }
                        }
                    }
                case MPV_EVENT_FILE_LOADED:
                    DispatchQueue.main.async {
                        self.errorText = nil
                        if self.pendingStart > 0 {
                            self.seek(to: self.pendingStart)
                            self.pendingStart = 0
                        }
                        self.applyLargeSourceLimits()
                        // Diag after 1.5s of playback:
                        // hwdec-current/format/cache/
                        // drops/present count, so a
                        // device log proves which hwdec
                        // actually engaged.
                        DispatchQueue.main.asyncAfter(
                            deadline: .now() + 1.5) {
                            [weak self] in
                            self?.logDiag(
                                reason: "file-loaded")
                        }
                    }
                default:
                    break
                }
            }
        }
    }

    /// Frame-upload / hwdec-mapping failures are the
    /// black-screen-with-audio signature: mpv keeps
    /// playing (no END_FILE error for the controller
    /// to fall back on) but no frame reaches the VO.
    /// Advance ONE hwdec stage per failure —
    /// zero-copy -> copy -> software, never straight
    /// to software — reload at the same position,
    /// and write the transition to AppLog (the mpv
    /// log line that triggered it included).
    private func retrySoftwareDecodeIfNeeded(logLine: String) {
        guard loaded, !panoramaTap,
              Self.nextHWDecStage(hwdecStage) != nil,
              lastLoad != nil else { return }
        let lowered = logLine.lowercased()
        let markers = [
            "failed uploading", "failed to upload",
            "error mapping", "failed to map",
            "could not initialize video chain",
            "video output initialization failed",
            "failed to initialize video",
            "hwdec", // only with a failure word, below
        ]
        let isFailure = lowered.contains("fail")
            || lowered.contains("error")
        guard isFailure,
              markers.contains(where: { lowered.contains($0) })
        else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.loaded else { return }
            self.advanceHWDecStage(
                reason: "mpv log: "
                    + String(logLine.prefix(90)))
        }
    }

    /// Advance the hwdec fallback stage and reload
    /// at the current position. Main thread.
    private func advanceHWDecStage(reason: String) {
        guard let next = Self.nextHWDecStage(hwdecStage),
              let last = lastLoad else { return }
        let from = Self.hwdecValue(stage: hwdecStage)
        hwdecStage = next
        let to = Self.hwdecValue(stage: next)
        AppLog.log(
            "mpv hwdec fallback \(from) -> \(to) "
            + "hwdec-current="
            + (getString("hwdec-current") ?? "?")
            + " presentFrames=\(presentFrameCount) "
            + "reason=\(reason)",
            category: "player", level: .warning)
        setPropertyString("hwdec", to)
        preserveHWDecStage = true
        performLoad(url: last.url, headers: last.headers,
                    startAt: currentTime)
    }

    /// Large normal source (>4096 wide): cap the
    /// drawable at ~2Mpx (gpu-next pass cost) once
    /// the decoded size is known. Main thread.
    private func applyLargeSourceLimits() {
        guard !panoramaTap else { return }
        let width = Int(getDouble("dwidth"))
        let cap = Self.drawableMaxPixels(
            sourceWidth: width)
        if cap > 0, metalView.maxDrawablePixels != cap {
            metalView.maxDrawablePixels = cap
            metalView.syncDrawableSize()
            relayout()
            AppLog.log(
                "mpv normal large source width=\(width) "
                + "drawable capped ~2Mpx drawable="
                + "\(Int(metalLayer.drawableSize.width))x"
                + "\(Int(metalLayer.drawableSize.height))",
                category: "player")
        }
    }

    /// Exportable diag: actual hwdec engaged,
    /// format, cache state, drop counts and the
    /// presented-frame count. Throttled.
    func logDiag(reason: String) {
        let now = CACurrentMediaTime()
        guard now - lastDiagLogAt >= 2 else { return }
        lastDiagLogAt = now
        AppLog.log(
            "mpv diag[\(reason)] hwdec-current="
            + (getString("hwdec-current") ?? "?")
            + " stage=\(hwdecStage) format="
            + (getString("video-format") ?? "?")
            + " codec="
            + (getString("video-codec") ?? "?")
            + " \(Int(getDouble("dwidth")))x"
            + "\(Int(getDouble("dheight"))) "
            + "fps=\(getDouble("container-fps")) "
            + "cache=\(Int(getDouble("cache-buffering-state")))% "
            + "cacheDuration="
            + "\(getDouble("demuxer-cache-duration"))s "
            + "frameDrop="
            + "\(Int(getDouble("frame-drop-count"))) "
            + "decoderDrop="
            + "\(Int(getDouble("decoder-frame-drop-count"))) "
            + "presentFrames=\(presentFrameCount) "
            + "footprint=\(VRBackend.footprintMB())MB",
            category: "player")
    }

    // MARK: PlayerBackend

    var currentTime: Double { getDouble("time-pos") }
    var duration: Double { getDouble("duration") }
    var isPlaying: Bool { loaded && !getFlag("pause") }
    var isBuffering: Bool {
        getFlag("paused-for-cache") || (loaded && duration == 0)
    }
    var bufferedFraction: Double {
        min(max(getDouble("cache-buffering-state") / 100, 0), 1)
    }
    var netSpeedBytesPerSecond: Double {
        // cache-speed: bytes/s over a 1s window (INT64).
        guard let mpv = handle else { return 0 }
        var value = Int64()
        mpv_get_property(mpv, "cache-speed", MPV_FORMAT_INT64, &value)
        return Double(max(value, 0))
    }

    func play() {
        setFlag("mute", false)
        setFlag("pause", false)
    }
    func pause() { setFlag("pause", true) }
    func silenceForSwitch() {
        setFlag("mute", true)
        setFlag("pause", true)
    }
    func seek(to seconds: Double) {
        // Keyframe seek, not exact: exact seeks
        // on long-GOP HLS decode forward from the
        // previous keyframe and slow drags sit
        // black (same fix as AV's 2s tolerance).
        command(["seek", String(seconds),
                 "absolute+keyframes"])
    }
    func setRate(_ rate: Float) {
        pendingRate = rate
        setDouble("speed", Double(rate))
    }
    func setAspect(_ aspect: PlayerAspect) {
        self.aspect = aspect
        applyAspect(aspect, force: false)
    }

    private func applyAspect(_ aspect: PlayerAspect, force: Bool) {
        // Tap mode must vend the whole equirect frame:
        // panscan/aspect override would crop it before the
        // panorama shader ever sees it.
        guard !panoramaTap else { return }
        // Properties, not options: set_option after initialize
        // is a no-op for these (same bug as http headers).
        switch aspect {
        case .fit:
            setPropertyString("video-aspect-override", "no")
            setDouble("panscan", 0)
        case .fill:
            setPropertyString("video-aspect-override", "no")
            if force {
                // Nudge through a different value so mpv
                // reconfigures the VO viewport for the new
                // window size; re-setting panscan=1 alone is
                // a no-change write mpv can ignore after
                // rotation.
                setDouble("panscan", 0.99)
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.05) { [weak self] in
                    guard let self, self.aspect == .fill else { return }
                    self.setDouble("panscan", 1)
                }
            } else {
                setDouble("panscan", 1)
            }
        }
    }

    func audioTracks() -> [PlayerTrack] { tracks(type: "audio") }
    func subtitleTracks() -> [PlayerTrack] { tracks(type: "sub") }

    private func tracks(type: String) -> [PlayerTrack] {
        let count = Int(getDouble("track-list/count"))
        var result: [PlayerTrack] = []
        for index in 0..<count {
            guard getString("track-list/\(index)/type") == type
            else { continue }
            let id = Int(getDouble("track-list/\(index)/id"))
            let title = getString("track-list/\(index)/title")
            let lang = getString("track-list/\(index)/lang")
            let name = [title, lang].compactMap { $0 }
                .filter { !$0.isEmpty }.joined(separator: " · ")
            result.append(PlayerTrack(
                id: id, name: name.isEmpty ? "轨道 \(id)" : name))
        }
        return result
    }

    func selectAudioTrack(_ id: Int) {
        setDouble("aid", Double(id))
    }
    func selectSubtitleTrack(_ id: Int) {
        setDouble("sid", Double(id))
    }

    func teardown() {
        pendingLoad = nil
        relayouts.cancel()
        metalView.onWindow = nil
        metalView.onLayout = nil
        handleLock.lock()
        tornDown = true
        let handle = mpv
        mpv = nil
        handleLock.unlock()
        guard let handle else { return }
        mpv_set_wakeup_callback(handle, nil, nil)
        // terminate_destroy joins mpv's threads; on main it
        // froze the UI for seconds per switch (v1.8.29).
        // Strong capture (CI #122): the queued kernel switch
        // now really tears mpv down mid-playback, and with a
        // weak capture the backend — metalView/metalLayer
        // included — could dealloc while mpv was still
        // destroying/rendering into that layer, and the
        // wakeup callback ctx is passUnretained(self). The
        // app died before the next screenshot ("cannot
        // request screenshot data because it does not
        // exist"). Retain self until destroy completes.
        Self.lifecycleQueue.async { [self] in
            command(on: handle, ["quit"])
            // Render context must be freed before the mpv
            // handle is destroyed.
            freeRenderContext()
            mpv_terminate_destroy(handle)
        }
    }

    // MARK: mpv helpers

    private func command(_ args: [String]) {
        guard let mpv = handle else { return }
        command(on: mpv, args)
    }

    private func command(on handle: OpaquePointer, _ args: [String]) {
        var cargs: [UnsafePointer<CChar>?] = args.map {
            UnsafePointer(strdup($0))
        }
        cargs.append(nil)
        defer {
            for ptr in cargs where ptr != nil {
                free(UnsafeMutablePointer(mutating: ptr!))
            }
        }
        mpv_command(handle, &cargs)
    }

    private func getDouble(_ name: String) -> Double {
        getDoubleIfAvailable(name) ?? 0
    }
    /// nil when mpv has no such property / no value
    /// yet — getDouble's 0 would read as a presented
    /// frame at PTS 0.
    private func getDoubleIfAvailable(
        _ name: String) -> Double? {
        guard let mpv = handle else { return nil }
        var value = Double()
        let rc = mpv_get_property(
            mpv, name, MPV_FORMAT_DOUBLE, &value)
        return rc >= 0 ? value : nil
    }
    private func setDouble(_ name: String, _ value: Double) {
        guard let mpv = handle else { return }
        var value = value
        mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
    }
    private func getFlag(_ name: String) -> Bool {
        guard let mpv = handle else { return false }
        var value = Int64()
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value)
        return value > 0
    }
    private func setFlag(_ name: String, _ flag: Bool) {
        guard let mpv = handle else { return }
        var value: Int64 = flag ? 1 : 0
        mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &value)
    }
    private func getString(_ name: String) -> String? {
        guard let mpv = handle,
              let cstr = mpv_get_property_string(mpv, name)
        else { return nil }
        defer { mpv_free(cstr) }
        return String(cString: cstr)
    }
}

/// CAMetalLayer that refuses degenerate drawable sizes:
/// MoltenVK can set the drawable to 1x1 to force a
/// presentation through, which flickers and can stick as a
/// black surface (MPVKit demo carries the same guard,
/// mpv-player/mpv#13651).
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if newValue.width > 1, newValue.height > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

/// UIView backed by a CAMetalLayer for mpv's MoltenVK rendering.
final class MPVMetalView: UIView {
    override class var layerClass: AnyClass { MPVMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onWindow: (() -> Void)?
    var onLayout: (() -> Void)?
    private var lastSize: CGSize = .zero
    /// Normal VO only (set by MPVBackend when not tap):
    /// cap the drawable scale at 2x.
    var capsDrawableScale = false
    /// Large-source drawable pixel budget (0 = none),
    /// set by MPVBackend for width > 4096.
    var maxDrawablePixels: CGFloat = 0

    /// Drawable scale for the mpv VO surface. At
    /// nativeScale 3 (iPhone Pro Max) gpu-next/MoltenVK
    /// renders ~3.57Mpx every frame — upscale, colour
    /// conversion and present — which is the render cost
    /// behind normal-mode mpv卡/发热 while VLC (simple
    /// bilinear vout) stayed smooth. 2x is ~1.59Mpx
    /// (-55%), still above 1080p across in landscape and
    /// retina-sharp for mpv-rendered subtitles; iPad is
    /// nativeScale 2 already and unchanged. Pure so the
    /// cap is unit-testable.
    static func drawableScale(native: CGFloat,
                              capped: Bool) -> CGFloat {
        capped ? min(native, 2) : native
    }

    /// Drawable size for bounds at a scale cap and
    /// an optional pixel budget. Pure, unit-tested:
    /// iPad 1194x834 @2x = 2388x1668 (3.98Mpx);
    /// a 2Mpx budget brings it to ~1692x1182.
    static func drawableSize(
        bounds: CGSize, nativeScale: CGFloat,
        capped: Bool, maxPixels: CGFloat) -> CGSize {
        guard bounds.width > 1, bounds.height > 1
        else { return .zero }
        var scale = drawableScale(
            native: nativeScale, capped: capped)
        if maxPixels > 0 {
            let pixels = bounds.width * bounds.height
                * scale * scale
            if pixels > maxPixels {
                scale *= sqrt(maxPixels / pixels)
            }
        }
        return CGSize(
            width: (bounds.width * scale).rounded(),
            height: (bounds.height * scale).rounded())
    }

    func syncDrawableSize() {
        // No bounds yet: keep the previous drawable instead
        // of guessing UIScreen.main.bounds, which is the
        // portrait full-screen size even in landscape /
        // iPad split view and baked a transposed swapchain.
        guard bounds.width > 1, bounds.height > 1 else { return }
        let native = window?.screen.nativeScale
            ?? UIScreen.main.nativeScale
        let scale = Self.drawableScale(
            native: native, capped: capsDrawableScale)
        if metalLayer.contentsScale != scale {
            metalLayer.contentsScale = scale
        }
        let target = Self.drawableSize(
            bounds: bounds.size, nativeScale: native,
            capped: capsDrawableScale,
            maxPixels: maxDrawablePixels)
        // Only write on a real change: every drawableSize
        // write can force MoltenVK to recreate its
        // swapchain, and layoutSubviews fires far more
        // often than the size actually changes.
        if abs(metalLayer.drawableSize.width - target.width) > 1
            || abs(metalLayer.drawableSize.height
                   - target.height) > 1 {
            metalLayer.drawableSize = target
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            syncDrawableSize()
            onWindow?()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isOpaque = true
        metalLayer.device = MTLCreateSystemDefaultDevice()
        // Fixed for the layer's whole life and matched by
        // mpv's target-prim/target-trc in setup(): flipping
        // pixelFormat/colorspace after MoltenVK created its
        // swapchain produces black screens or garbage
        // colours. Explicit sRGB (not nil) so the
        // compositor interprets the 8-bit SDR output mpv
        // tone-mapped to, instead of guessing.
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = UIScreen.main.nativeScale
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        // MoltenVK swapchain follows drawableSize; without
        // updating it on rotation/resize mpv renders into a
        // stale (or zero) surface and playback errors out.
        syncDrawableSize()
        if bounds.size != lastSize {
            lastSize = bounds.size
            onLayout?()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
}
