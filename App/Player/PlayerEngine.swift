import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import QuartzCore
import SwiftUI
import UIKit
import VLCKit

/// Playback kernels (v1.4): system AVPlayer + VLCKit (libVLC) + mpv
/// (libmpv via MPVKit). AVPlayer is best for MP4/HLS (hardware decode,
/// PiP); VLC/mpv cover MKV/HEVC/AVI/RMVB and odd codecs AVPlayer
/// refuses. All three sit behind `PlayerBackend` so the UI has one
/// control surface.
enum PlayerKernel: String, CaseIterable, Identifiable {
    case auto, system, vlc, mpv
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动"
        case .system: return "系统"
        case .vlc: return "VLC"
        case .mpv: return "mpv"
        }
    }
    /// Which kernel is "strongest" depends on the file; shown
    /// under the kernel menu so the choice is informed.
    var strengthNote: String {
        switch self {
        case .auto: return "自动：按格式选最合适的内核（推荐）"
        case .system: return "系统：MP4/HLS 硬件解码最快最省电，支持画中画"
        case .vlc: return "VLC：MKV/多音轨字幕兼容最强，硬件解码"
        case .mpv: return "mpv：格式最广画质好，但更耗电"
        }
    }
    private static let key = "playbox.playerKernel"
    static var stored: PlayerKernel {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(PlayerKernel.init(rawValue:)) ?? .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    /// Auto routing by container (title extension wins for cloud
    /// direct links whose URL has no meaningful extension).
    static func resolved(url: URL, title: String) -> PlayerKernel {
        let ext = (title as NSString).pathExtension.lowercased().isEmpty
            ? url.pathExtension.lowercased()
            : (title as NSString).pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v", "mov", "m3u8", "mp3", "m4a", "aac", "wav":
            return .system
        case "mkv", "avi", "rmvb", "rm", "flv", "wmv", "ts", "m2ts",
             "webm", "mpg", "mpeg", "vob", "asf", "divx":
            // VLC first (VideoToolbox hardware decode, proven
            // on the user's iOS 16 device); mpv errored on
            // device through 1.8.18, so it is manual-only in
            // auto routing and only a last-resort fallback.
            return .vlc
        default:
            return url.isFileURL ? .vlc : .system
        }
    }
}

enum PlayerAspect: String, CaseIterable, Identifiable {
    case fit, fill
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fit: return "适应"
        case .fill: return "填充裁剪"
        }
    }
    var next: PlayerAspect {
        switch self {
        case .fit: return .fill
        case .fill: return .fit
        }
    }
    private static let key = "playbox.playerAspect"
    static var stored: PlayerAspect {
        get {
            UserDefaults.standard.string(forKey: key)
                .flatMap(PlayerAspect.init(rawValue:)) ?? .fit
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// Playback-rate memory: the rate picked in the player
/// survives leaving the player and relaunching, like
/// PlayerAspect. Only the panel's offered rates are
/// valid stored values — anything else (corrupt defaults,
/// a transient long-press boost) falls back to the
/// nearest offered rate instead of a surprise speed.
enum PlayerRateMemory {
    static let offeredRates: [Float] =
        [0.5, 0.75, 1, 1.25, 1.5, 2, 3]
    private static let key = "playbox.playerRate"

    static func sanitized(_ rate: Float) -> Float {
        guard rate.isFinite, rate > 0 else { return 1 }
        return offeredRates.min {
            abs($0 - rate) < abs($1 - rate)
        } ?? 1
    }

    static func stored(
        defaults: UserDefaults = .standard
    ) -> Float {
        let raw = defaults.float(forKey: key)
        return raw == 0 ? 1 : sanitized(raw)
    }

    static func store(
        _ rate: Float,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(sanitized(rate), forKey: key)
    }
}

struct PlayerTrack: Identifiable, Equatable {
    var id: Int
    var name: String
}

/// Decoded video parameters of the current stream, shown
/// top-left with the controls (分辨率/帧率/编码/码率).
/// Fields a kernel cannot report stay 0/nil and render as
/// placeholders instead of hiding the capsule.
struct VideoStreamInfo: Equatable {
    var width: Int = 0
    var height: Int = 0
    var frameRate: Double = 0
    var codec: String?
    var bitrate: Double = 0 // bits per second

    var size: CGSize {
        CGSize(width: width, height: height)
    }
    /// SenPlayer bottom-left format:
    /// HW  H264  720p  24FPS  7424kbps
    var senLabel: String {
        var parts = ["HW"]
        if let codec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if height > 0 { parts.append("\(height)p") }
        if frameRate > 0 {
            parts.append("\(Int(frameRate.rounded()))FPS")
        }
        if bitrate >= 1_000 {
            parts.append("\(Int(bitrate / 1_000))kbps")
        }
        return parts.joined(separator: "  ")
    }
    var label: String {
        var parts: [String] = []
        parts.append(width > 0 && height > 0
            ? "\(width)×\(height)" : "—×—")
        if frameRate > 0 {
            let rounded = frameRate.rounded()
            parts.append(abs(frameRate - rounded) < 0.01
                ? "\(Int(rounded))fps"
                : String(format: "%.2ffps", frameRate))
        } else {
            parts.append("--fps")
        }
        if let codec, !codec.isEmpty { parts.append(codec) }
        if bitrate >= 1_000_000 {
            parts.append(String(format: "%.1f Mbps",
                                bitrate / 1_000_000))
        } else if bitrate >= 1_000 {
            parts.append(String(format: "%.0f kbps",
                                bitrate / 1_000))
        }
        return parts.joined(separator: " · ")
    }
}

/// FourCC (AVFoundation media subtype / libVLC codec) to a
/// display name; unknown printable codes pass through
/// upper-cased, non-printable ones report nil.
func playerCodecName(fourCC: UInt32) -> String? {
    let bytes: [UInt8] = [24, 16, 8, 0].map {
        UInt8((fourCC >> $0) & 0xff)
    }
    guard bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f })
    else { return nil }
    let code = String(bytes: bytes, encoding: .ascii) ?? ""
    switch code.lowercased() {
    case "avc1", "h264", "x264": return "H.264"
    case "hvc1", "hev1", "hevc", "h265": return "HEVC"
    case "vp09", "vp9": return "VP9"
    case "vp08", "vp8": return "VP8"
    case "av01": return "AV1"
    case "mp4v": return "MPEG-4"
    case "mp2v", "mpg2": return "MPEG-2"
    case "wmv3": return "WMV3"
    case "rv40": return "RealVideo"
    case "mjpeg", "jpeg": return "MJPEG"
    default:
        let trimmed = code.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed.uppercased()
    }
}

protocol PlayerBackend: AnyObject {
    var view: UIView { get }
    var currentTime: Double { get }
    var duration: Double { get }
    var isPlaying: Bool { get }
    var isBuffering: Bool { get }
    var bufferedFraction: Double { get }
    var errorText: String? { get }
    /// Current download/buffer rate, bytes per second (0 for local).
    var netSpeedBytesPerSecond: Double { get }
    /// Decoded video parameters, nil until the kernel knows
    /// them (or cannot report them at all).
    var videoInfo: VideoStreamInfo? { get }
    func load(url: URL, headers: [String: String], startAt: Double)
    func play()
    func pause()
    /// Silence immediately for a kernel switch:
    /// pause AND mute, so buffered audio draining
    /// out of the outgoing kernel cannot overlap
    /// the incoming one （双声）. play() unmutes.
    func silenceForSwitch()
    func seek(to seconds: Double)
    func setRate(_ rate: Float)
    func setAspect(_ aspect: PlayerAspect)
    func audioTracks() -> [PlayerTrack]
    func subtitleTracks() -> [PlayerTrack]
    func selectAudioTrack(_ id: Int)
    func selectSubtitleTrack(_ id: Int)
    func teardown()
    /// True once the kernel actually has a video output
    /// surface with a decoded size. Audio playing with this
    /// false is the VLC first-open black screen (v1.8.28
    /// device report): duration/time advance, so the old
    /// first-frame watchdog counted it as success.
    var hasVideoOutput: Bool { get }
    /// Re-hang the video output (drawable / layer / VO) and
    /// re-apply aspect. Called by the no-picture watchdog.
    func recoverVideoOutput()
    /// Bounds changed (rotation / resize): recompute drawable
    /// frame, drawableSize and aspect/panscan for the final
    /// size, not the rotation animation's intermediate size
    /// (v1.8.28: mpv portrait fill stuck in the top strip and
    /// VLC landscape fit squeezed/off-centre after rotating).
    func relayout()
}

extension PlayerBackend {
    var videoInfo: VideoStreamInfo? { nil }
    func silenceForSwitch() { pause() }
}

/// Read-only decoded-frame access for the VR 360 panorama
/// renderer (PlayerView.PanoramaView). Every kernel vends
/// real decoded frames, never view snapshots (GPU surfaces
/// do not composite into snapshots — that was the
/// 取帧失败 on VLC/mpv):
/// - 系统： AVPlayerItemVideoOutput, zero-copy.
/// - mpv: libmpv render API (SW) in a tap-mode backend.
/// - VLC: libvlc vmem callbacks in a tap-mode backend
///   (snapshot-API fallback if vmem cannot install).
/// Tap-mode backends have no on-screen VO of their own; the
/// panorama layer is their picture. PlayerController
/// recreates VLC/mpv backends in tap mode while VR is on.
protocol PanoramaFrameProviding: AnyObject {
    /// Latest decoded frame as a BGRA, Metal-compatible
    /// pixel buffer, or nil if none is available yet.
    /// Called on the main thread at render rate; must not
    /// block. The buffer is in the track's natural
    /// orientation (preferredTransform not applied — 360
    /// sources are not rotated in practice).
    func panoramaPixelBuffer() -> CVPixelBuffer?
}

/// Rotation delivers a stream of intermediate bounds and the
/// final layout pass does not always fire (SwiftUI animates
/// the representable's frame), so a single layoutSubviews
/// re-apply can bake in a mid-animation size. Re-run the
/// relayout immediately and again after the rotation
/// animation settles; each new size cancels the pending runs.
final class DelayedRelayout {
    private var items: [DispatchWorkItem] = []
    /// `settled` runs once, after the last (0.9s) pass —
    /// for work that must only happen against the final
    /// bounds, not every intermediate animation size.
    func schedule(_ action: @escaping () -> Void,
                  settled: (() -> Void)? = nil) {
        items.forEach { $0.cancel() }
        items = [0, 0.45, 0.9].enumerated().map { index, delay in
            let item = DispatchWorkItem {
                action()
                if index == 2 { settled?() }
            }
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay, execute: item)
            return item
        }
    }
    func cancel() {
        items.forEach { $0.cancel() }
        items = []
    }
}

/// Owns the active backend, polls state for SwiftUI, remembers
/// position per URL (断点续播) and falls back to another kernel on
/// hard errors when in auto mode.
final class PlayerController: ObservableObject {
    @Published private(set) var kernel: PlayerKernel = .system
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = true
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var errorText: String?
    @Published var rate: Float = PlayerRateMemory.stored()
    @Published private(set) var bufferedFraction: Double = 0
    @Published var aspect: PlayerAspect = PlayerAspect.stored
    /// Set once when playback stalls >8s after the first frame,
    /// so the UI can hint instead of spinning silently (v1.8).
    @Published private(set) var stallHint: String?
    @Published private(set) var netSpeedBytesPerSecond: Double = 0
    /// Current kernel's decoded video parameters for the
    /// top-left capsule; nil = placeholder.
    @Published private(set) var videoInfo: VideoStreamInfo?
    @Published private(set) var isLocalFile = false
    /// Kernel has a live video surface (see PlayerBackend).
    /// Published for the surface's accessibility value so UI
    /// tests can assert picture, not just controls.
    @Published private(set) var hasVideoOutput = false
    /// Kernel switch in flight: the old backend stays on
    /// screen (paused, last frame) while the incoming one
    /// loads underneath; swapping only once it has picture
    /// keeps the UI responsive instead of freezing for
    /// seconds on synchronous teardown+init (v1.8.29 report:
    /// 切换解码整个界面卡好几秒).
    @Published private(set) var isSwitchingKernel = false
    @Published private(set) var switchingToLabel = ""
    private(set) var incomingBackend: PlayerBackend?
    private var incomingKernel: PlayerKernel?
    /// Latest kernel requested while a switch was already in
    /// flight (CI #121: tapping 系统内核 while the mpv switch
    /// was still loading was silently dropped by the
    /// isSwitchingKernel guard, so the player stayed on the
    /// errored/loading kernel and the bottom bar — rate menu
    /// included — never came back). Queued, not dropped: run
    /// it as soon as the in-flight switch settles.
    private var pendingKernel: PlayerKernel?
    private var switchStartedAt = Date()
    private var wasPlayingBeforeSwitch = false
    /// VR first-frame progress tracking: last byte
    /// count seen from the incoming pipeline and
    /// when it last grew, plus last diagnostic log.
    private var switchLastBytes: Int64 = 0
    private var switchLastProgressAt = Date()
    private var switchLastDiagLogAt = Date.distantPast
    /// VR 360 panorama is on: VLC/mpv backends must be
    /// created in frame-tap mode (render API / vmem) because
    /// their normal VO surfaces cannot be captured. The
    /// system kernel vends frames either way and is never
    /// recreated for VR. backendPanoramaMode records the
    /// mode the live backend was actually created with, so
    /// a failed/queued recreate is retried instead of
    /// assumed done.
    private(set) var panoramaMode = false
    private var backendPanoramaMode = false
    /// VR FFmpeg pipeline failed once: stay on the original
    /// kernel's tap path for this VR session (mpv/VLC兜底).
    private var vrPipelineFailed = false
    private var incomingPanoramaMode = false
    private var preparedPanoramaMode = false
    /// Decoded source width once any backend reports
    /// it (reset per start()). >= 6144 in NORMAL mode
    /// routes to the VRBackend flat renderer: the
    /// three kernels' VOs do not present 8K P010
    /// (1.8.239 iPad: VLC/mpv/系统 normal all black
    /// with audio, ready logged at footprint 75MB —
    /// less than one 96MiB frame). Three kernels
    /// serve <= 4K-class sources only.
    private(set) var knownSourceWidth = 0
    static let flatPipelineMinWidth = 6144
    var usesFlatPipeline: Bool {
        knownSourceWidth >= Self.flatPipelineMinWidth
            && !vrPipelineFailed
    }
    /// Pure routing rule, unit-tested.
    static func shouldUseVRPipeline(
        panoramaMode: Bool, sourceWidth: Int,
        vrPipelineFailed: Bool) -> Bool {
        !vrPipelineFailed
            && (panoramaMode
                || sourceWidth >= flatPipelineMinWidth)
    }

    /// Width hint from a file name / title alone:
    /// "8192x4096", "7680×3840", standalone 8192/
    /// 7680, or an 8K/6K token. 0 = no hint. Pure,
    /// unit-tested. Only ever a routing hint for
    /// local files (see probeLocalWidth): a wrong
    /// >=6144 hint sends the file to the VRBackend
    /// flat renderer, which plays <=4K sources too,
    /// while a missed hint keeps the old path.
    static func filenameWidthHint(
        _ names: [String]) -> Int {
        var best = 0
        for name in names {
            let lower = name.lowercased()
            if let regex = try? NSRegularExpression(
                pattern: "(\\d{4,5})\\s*[x×]\\s*(\\d{3,5})") {
                let range = NSRange(
                    lower.startIndex..., in: lower)
                for match in regex.matches(
                    in: lower, range: range) {
                    if let r = Range(
                        match.range(at: 1), in: lower),
                       let width = Int(lower[r]) {
                        best = max(best, width)
                    }
                }
            }
            // Token hints, word-boundaried so a
            //番号/date containing the digits does
            // not route a 4K file to the pipeline.
            for (token, width) in [
                ("8192", 8192), ("7680", 7680),
                ("8k", 7680), ("6k", 6144),
            ] where lower.range(
                of: "(?<![0-9a-z])\(token)(?![0-9a-z])",
                options: .regularExpression) != nil {
                best = max(best, width)
            }
        }
        return best
    }

    /// Cheap width probe for a LOCAL file, run in
    /// start() BEFORE any backend opens it. The
    /// old flow let mpv decode the local 8K file
    /// first (825MB footprint), learned the width
    /// from poll(), then switched to VRBackend —
    /// two VT decoders + two audio paths resident
    /// at once, footprint 1008MB, clock frozen at
    /// t=0, jetsam. Filename hint first (free);
    /// otherwise AVURLAsset track naturalSize
    /// (local container header only, no decode;
    /// MKV usually yields no track, hence the
    /// filename path). 0 = unknown, old flow.
    static func probeLocalWidth(
        url: URL, title: String) -> Int {
        guard url.isFileURL else { return 0 }
        let hint = filenameWidthHint(
            [url.lastPathComponent, title])
        if hint >= flatPipelineMinWidth { return hint }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(
            withMediaType: .video).first else {
            return hint
        }
        let display = track.naturalSize.applying(
            track.preferredTransform)
        let width = Int(abs(display.width).rounded())
        return max(hint, width)
    }

    /// Seek state machine: target of the latest
    /// seek not yet landed by the backend, plus
    /// the direction it came from and a deadline.
    /// While set, poll() must not overwrite
    /// currentTime with the backend's pre-seek
    /// clock — slow HLS seeks (Jable) report the
    /// old position for seconds, and the progress
    /// bar snapping back (then forward again)
    /// read as a frozen/black player on device.
    /// Cleared when the backend clock reaches the
    /// target (direction-aware, 2.5s slack for the
    /// AV 2s seek tolerance) or the deadline
    /// passes, so a failed seek cannot pin the
    /// displayed time forever.
    private var pendingSeekTarget: Double?
    private var pendingSeekFrom: Double = 0
    private var pendingSeekDeadline = Date.distantPast
    private var noPictureSince: Date?
    private var pictureRecoveries = 0
    private var bufferingSince: Date?
    private var stallHintShown = false
    private var preparedKernel: PlayerKernel?

    private(set) var backend: PlayerBackend?
    private var url: URL?
    private var headers: [String: String] = [:]
    private var title = ""
    private var timer: Timer?
    private var pollCount = 0
    private var seekRebuildRestorePause = false
    private var triedKernels: Set<PlayerKernel> = []
    private var autoMode = true
    /// Watchdog (v1.5.2): cloud-play freeze report — a signed URL
    /// that stalls (expired link, CDN never answers) left the
    /// player spinning forever with no error and no way out but
    /// force-quit. If no first frame / duration within the
    /// deadline, surface an error (auto mode tries next kernel).
    private var activatedAt = Date()
    private var sawFirstFrame = false
    static let firstFrameDeadline: TimeInterval = 12

    /// VR pipeline switch deadline, progress-aware.
    /// The old fixed 25s made the user stare at a
    /// paused frame for 25s twice (2026-12-30 log)
    /// even when zero bytes had arrived, and killed
    /// slow-but-progressing opens at the same mark.
    /// rPlayer/KSPlayer report buffering state
    /// instead of a blind kill; here the tap
    /// fallback works, so: no byte progress for
    /// 10s past a 12s grace -> fail fast to the
    /// fallback; progress within the last 5s ->
    /// keep waiting to a 45s hard cap; otherwise
    /// the 25s default.
    static func vrSwitchTimedOut(
        elapsed: TimeInterval,
        secondsSinceProgress: TimeInterval) -> Bool {
        if elapsed > 45 { return true }
        if elapsed >= 12, secondsSinceProgress >= 10 {
            return true
        }
        if elapsed > 25, secondsSinceProgress >= 5 {
            return true
        }
        return false
    }

    /// Backend factory honouring panoramaMode: VLC/mpv get
    /// their frame-tap variant while VR is on (their normal
    /// VO surfaces cannot be captured), the system kernel
    /// vends frames in both modes.
    private func makeBackend(_ kernel: PlayerKernel)
        -> PlayerBackend {
        // rPlayer route: while VR is on, the dedicated
        // FFmpeg pipeline serves frames for every
        // kernel (own demux + VideoToolbox hard
        // decode, NV12/P010 zero-copy). Normal mode
        // with a >=6144-wide source uses the same
        // pipeline with flat rendering (PlayerView
        // layout .flat) — the three kernels' VOs
        // black-screen on 8K P010 while logging ready.
        if Self.shouldUseVRPipeline(
            panoramaMode: panoramaMode,
            sourceWidth: knownSourceWidth,
            vrPipelineFailed: vrPipelineFailed) {
            return VRBackend()
        }
        switch kernel {
        case .vlc:
            // VLCKit is weak-linked (prebuilt SDK 26.2
            // binary): on a system where dyld could not
            // load it, its classes are absent and
            // instantiating VLCBackend would crash.
            // Fall back to mpv instead of dying.
            if NSClassFromString("VLCMediaPlayer") == nil {
                AppLog.log(
                    "VLCKit unavailable, falling back to mpv",
                    category: "player")
                return MPVBackend(panoramaTap: panoramaMode)
            }
            return VLCBackend(panoramaTap: panoramaMode)
        case .mpv: return MPVBackend(panoramaTap: panoramaMode)
        default: return AVBackend()
        }
    }

    /// VR toggled. VLC/mpv cannot switch between their VO
    /// surface and the frame tap in place (mpv's vo is fixed
    /// at initialize; libvlc copies vmem callbacks when the
    /// vout opens), so recreate the same kernel in the new
    /// mode at the current position through the existing
    /// switch machinery — old picture stays up until the
    /// tap backend has frames, and a failure rolls back to
    /// the original picture instead of black.
    /// Set the panorama flag only, without recreating
    /// the current backend — used when VR entry is
    /// about to switch kernels anyway (v1.8.143:
    /// forcing the system GPU path), so no queued
    /// same-kernel recreate switches back afterwards.
    func markPanoramaMode(_ enabled: Bool) {
        panoramaMode = enabled
    }

    /// Release the outgoing backend BEFORE the
    /// incoming one loads, instead of keeping it
    /// paused-but-resident until the swap: when
    /// either side is the VR pipeline and the other
    /// is mpv (or another VR pipeline), both hold
    /// 8K decoder surfaces at once. Device log
    /// 2026-12-30: mpv -> VR footprint 1177-1197MB
    /// vs VLC -> VR 933-940MB, app relaunched ~7s
    /// after first frame twice (jetsam shape);
    /// mpv's teardown is also async, so starting it
    /// before the VR load lets it free during the
    /// ~2.5s open instead of after the swap. The
    /// switching card covers the gap here.
    ///
    /// Pressure arms (1.8.287 P0-1) release early on
    /// ANY switch, whatever the kernel pair: past
    /// 550MB footprint (lowered from the old
    /// VR-entry-only 700MB — width may still be
    /// unknown on network entry while the outgoing
    /// kernel already holds large surfaces, and
    /// 1008MB was the frozen-clock jetsam shape),
    /// under 300MB of jetsam headroom left
    /// (os_proc_available_memory), or a >=3840-wide
    /// source (4K decoder surfaces on both sides;
    /// subsumes the old flat-8K >=6144 and
    /// incoming-mpv >4096 width arms). Below all
    /// three, only the VR<->mpv pairs release early
    /// and e.g. VLC -> VR keeps its last frame up.
    /// availableMB defaults to Int.max = unknown,
    /// which never triggers the headroom arm.
    static func shouldReleaseOldBackendEarly(
        incomingIsVRPipeline: Bool,
        oldIsVRPipeline: Bool,
        oldIsMPV: Bool,
        incomingIsMPV: Bool,
        sourceWidth: Int = 0,
        footprintMB: Int = 0,
        availableMB: Int = Int.max) -> Bool {
        if footprintMB > 550 || availableMB < 300
            || sourceWidth >= 3840 {
            return true
        }
        if incomingIsVRPipeline {
            return oldIsVRPipeline || oldIsMPV
        }
        // Leaving VR into mpv is the same peak in
        // reverse: VR surfaces resident while mpv
        // opens its own decoder.
        return oldIsVRPipeline && incomingIsMPV
    }

    func setPanoramaMode(_ enabled: Bool) {
        if isSwitchingKernel, enabled == incomingPanoramaMode {
            // Re-entry in the direction already in
            // flight (double VR tap 14:35:46 + 47 in
            // the 2026-12-30 log): the incoming
            // pipeline already serves this mode, so
            // cancel any queued opposite switch
            // instead of queueing a second recreate
            // behind it — a queued recreate is a
            // second 8K pipeline resident beside the
            // first. Only cancel the queue when the
            // mode actually flipped away and back —
            // a plain duplicate entry must not eat a
            // legitimately queued kernel switch.
            if panoramaMode != enabled {
                panoramaMode = enabled
                pendingKernel = nil
            }
            return
        }
        guard panoramaMode != enabled else { return }
        panoramaMode = enabled
        if enabled { vrPipelineFailed = false }
        guard url != nil else { return }
        // Already on the FFmpeg pipeline (flat 8K
        // normal, or VR): toggling only changes the
        // render layout flat <-> 360 in PlayerView.
        // Recreating here was the exit-VR black
        // screen: incoming normal kernel under the
        // outgoing blankView, ready false-positive,
        // picture never presented.
        if backend is VRBackend, !isSwitchingKernel {
            backendPanoramaMode = enabled
            AppLog.log(
                "panorama toggle on VR pipeline: "
                + "layout=\(enabled ? "360" : "flat") "
                + "sourceWidth=\(knownSourceWidth) "
                + "(no backend recreate)",
                category: "player")
            objectWillChange.send()
            return
        }
        if backend == nil {
            // Old backend was released early for the
            // in-flight switch: queue the recreate
            // behind it (drainPendingKernel sees the
            // panorama-mode mismatch and rebuilds),
            // or the incoming pipeline would keep
            // playing in the mode the user just left.
            if isSwitchingKernel { pendingKernel = kernel }
            return
        }
        // Recreate at the same position: entering VR swaps
        // in the FFmpeg pipeline, leaving swaps the
        // original kernel back. Queued behind an in-flight
        // switch via pendingKernel.
        switchKernel(kernel, forceRecreate: true)
    }

    /// Create the backend early (VLC/mpv init is not free) while
    /// the cloud signed URL is still being fetched, so the two
    /// waits overlap instead of stacking (v1.8 slow-start fix).
    func prepare(title: String, preference: PlayerKernel) {
        self.title = title
        autoMode = preference == .auto
        let resolved = autoMode
            ? PlayerKernel.resolved(url: URL(fileURLWithPath: title),
                                    title: title)
            : preference
        guard backend == nil else { return }
        preparedKernel = resolved
        preparedPanoramaMode = panoramaMode
        kernel = resolved
        let created = makeBackend(resolved)
        backend = created
        backendPanoramaMode = panoramaMode
        created.setAspect(aspect)
        created.setRate(rate)
        objectWillChange.send()
    }

    func start(url: URL, headers: [String: String], title: String,
               preference: PlayerKernel) {
        if self.url != url { duration = 0 }
        self.url = url
        self.headers = headers
        self.title = title
        isLocalFile = url.isFileURL
        autoMode = preference == .auto
        triedKernels = []
        knownSourceWidth = 0
        vrPipelineFailed = false
        let resolved = autoMode
            ? PlayerKernel.resolved(url: url, title: title) : preference
        // History rows store a bare file URL: the
        // mount's security scope may never have
        // been opened this launch (bookmark
        // resolution failed at init, or the scope
        // call returned false then). Re-resolve /
        // open the containing mount's scope
        // BEFORE the backend opens the file, or
        // playback of a mounted file from
        // 播放记录 dies on a permission error
        // while the same file plays fine from
        // the mount list. No-op for sandbox and
        // network URLs. start() is only ever
        // called on the main thread (SwiftUI
        // onAppear / episode switch / resolve
        // completion), like every other
        // MountedFolderStore.shared call site.
        if url.isFileURL {
            // start() is main-thread only (above);
            // store is @MainActor.
            MainActor.assumeIsolated {
                _ = MountedFolderStore.shared
                    .ensureAccess(for: url)
            }
        }
        // Local width probe BEFORE activate: a
        // >=6144 local file goes straight to
        // VRBackend (makeBackend reads
        // knownSourceWidth) instead of mpv/VLC
        // decoding 8K first and switching into a
        // second VT decoder at ~1GB footprint.
        if url.isFileURL {
            var probed = Self.probeLocalWidth(
                url: url, title: title)
            // Probe missed (HEVC Main10/FileProvider
            // AVAsset empty): a >1.5GB local video
            // is almost certainly 6K/8K VR — route
            // straight to the pipeline instead of
            // mpv decoding 8K first at ~900MB then
            // switching into a second decoder
            // (2026-12-31 mounted VR freeze).
            if probed < Self.flatPipelineMinWidth {
                let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]))?
                    .fileSize ?? 0
                if size > 1_500_000_000 {
                    probed = 7680
                }
            }
            if probed > 0 {
                knownSourceWidth = probed
            }
            AppLog.log(
                "local width probe: \(probed) "
                + "directVRPipeline="
                + "\(probed >= Self.flatPipelineMinWidth) "
                + "footprint="
                + "\(VRBackend.footprintMB())MB",
                category: "player")
        }
        PlayHistory.record(url: url, title: title,
                           position: savedPosition(for: url))
        activate(resolved, startAt: savedPosition(for: url))
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5,
                                     repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func switchKernel(_ next: PlayerKernel,
                      forceRecreate: Bool = false) {
        guard let url else { return }
        if isSwitchingKernel {
            pendingKernel = next
            return
        }
        autoMode = next == .auto
        let resolved = autoMode
            ? PlayerKernel.resolved(url: url, title: title) : next
        // Flat 8K normal: three kernels only serve
        // <=4K-class sources (their VOs black-screen
        // on 8K P010). A kernel tap keeps the flat
        // pipeline and says so, instead of recreating
        // into a black VO. forceRecreate (the initial
        // width-detected entry) is exempt: backend is
        // not VRBackend yet there.
        if !panoramaMode, usesFlatPipeline,
           backend is VRBackend, !forceRecreate {
            kernel = resolved
            stallHint = "8K片源普通模式由硬解管线平铺渲染，三内核仅支持4K及以下"
            AppLog.log(
                "kernel switch kept flat pipeline: "
                + "requested=\(resolved.label) "
                + "sourceWidth=\(knownSourceWidth)",
                category: "player")
            objectWillChange.send()
            return
        }
        // Same kernel is a no-op unless the live backend was
        // created for the other panorama mode (VR toggle) —
        // then it must be recreated in the new mode.
        let modeMismatch = backendPanoramaMode != panoramaMode
        guard resolved != kernel || forceRecreate
                || modeMismatch, backend != nil else {
            if backend == nil { activate(resolved, startAt: currentTime) }
            return
        }
        // Show the switching state and let this runloop turn
        // render before paying backend init; the old backend
        // keeps its last frame on screen meanwhile.
        isSwitchingKernel = true
        switchingToLabel = resolved.label
        AppLog.log(
            "kernel switch -> \(resolved.label) "
            + "panorama=\(panoramaMode)",
            category: "player")
        switchStartedAt = Date()
        switchLastBytes = 0
        switchLastProgressAt = switchStartedAt
        switchLastDiagLogAt = .distantPast
        // Intent, not poll state: mpv/VLC just
        // loaded (buffering, not yet playing)
        // read false here, VR pipeline autoplayed
        // ~1s, then finishSwitch paused it and
        // the clock froze at t=1s (2026-12-30).
        wasPlayingBeforeSwitch = isPlaying
            || isBuffering
            || (backend?.isPlaying ?? false)
            || panoramaMode
        let startAt = currentTime
        // Silence (pause+mute), not just pause: the
        // incoming kernel autoplays on load while
        // the outgoing one's buffered audio can
        // still be draining — the double-audio
        // overlap on VR entry. Rollback play()
        // unmutes; a successful switch tears the
        // silenced backend down.
        backend?.silenceForSwitch()
        AppLog.log(
            "kernel switch silenced outgoing backend",
            category: "player")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isSwitchingKernel else { return }
            let created = self.makeBackend(resolved)
            created.setAspect(self.aspect)
            created.setRate(self.rate)
            var releasedEarly = false
            if Self.shouldReleaseOldBackendEarly(
                incomingIsVRPipeline: created is VRBackend,
                oldIsVRPipeline: self.backend is VRBackend,
                oldIsMPV: self.backend is MPVBackend,
                incomingIsMPV: resolved == .mpv,
                sourceWidth: knownSourceWidth,
                footprintMB: VRBackend.footprintMB(),
                availableMB: VRBackend.availableMB()),
               let old = self.backend {
                releasedEarly = true
                // Free the outgoing 8K decoder before
                // the incoming pipeline allocates its
                // own (see shouldReleaseOldBackendEarly).
                // backend=nil is safe here: poll()
                // returns after finishSwitchIfReady,
                // and the failure path recreates the
                // original kernel when backend is nil.
                self.backend = nil
                old.teardown()
                AppLog.log(
                    "kernel switch released old backend "
                    + "early footprint="
                    + "\(VRBackend.footprintMB())MB "
                    + "available="
                    + "\(VRBackend.availableMB())MB "
                    + "sourceWidth=\(knownSourceWidth)",
                    category: "player")
            }
            self.incomingBackend = created
            self.incomingKernel = resolved
            self.incomingPanoramaMode = self.panoramaMode
            self.objectWillChange.send()
            // Load after the incoming view is in the hierarchy
            // (VLC/mpv defer to didMoveToWindow otherwise and
            // would never start while hidden underneath).
            // Release barrier: teardown is async in
            // mpv/VT (surfaces free on their own
            // threads), so loading the incoming 8K
            // pipeline in the same runloop turn
            // still overlaps two decoders at peak
            // footprint. Wait 0.35s after an early
            // release before load; the switching
            // card covers the gap.
            // Footprint-gated barrier: poll until
            // the outgoing decoder's surfaces are
            // actually freed (<700MB) or 2s pass —
            // a fixed 0.35s loaded VR at 979MB
            // while mpv teardown was still running
            // (2026-12-31).
            func loadWhenReleased(_ waited: Double) {
                guard self.incomingBackend === created
                else { return }
                if releasedEarly,
                   VRBackend.footprintMB() > 700,
                   waited < 2.0 {
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.2) {
                        loadWhenReleased(waited + 0.2)
                    }
                    return
                }
                if releasedEarly {
                    AppLog.log(
                        "kernel switch load after "
                        + "release barrier footprint="
                        + "\(VRBackend.footprintMB())MB "
                        + "waited=\(waited)s",
                        category: "player")
                }
                created.load(url: url, headers: self.headers,
                             startAt: startAt)
            }
            loadWhenReleased(0)
        }
    }

    /// Switch deadline: fixed 10s for kernel taps,
    /// progress-aware for the VR pipeline (see
    /// vrSwitchTimedOut). Also logs the pipeline
    /// stage every 5s while waiting, so an exported
    /// log shows open->probe->seek->read progress
    /// instead of 25s of silence.
    private func switchTimedOut(
        _ incoming: PlayerBackend) -> Bool {
        let now = Date()
        let elapsed = now.timeIntervalSince(switchStartedAt)
        guard let vr = incoming as? VRBackend else {
            return elapsed > 10
        }
        if vr.bytesRead > switchLastBytes {
            switchLastBytes = vr.bytesRead
            switchLastProgressAt = now
        }
        if elapsed >= 5,
           now.timeIntervalSince(switchLastDiagLogAt) >= 5 {
            switchLastDiagLogAt = now
            AppLog.log(
                "VR pipeline waiting "
                + vr.diagnosticText,
                category: "player")
        }
        return Self.vrSwitchTimedOut(
            elapsed: elapsed,
            secondsSinceProgress: now.timeIntervalSince(
                switchLastProgressAt))
    }

    /// Poll-driven switch completion: swap once the incoming
    /// kernel has picture, roll back on error/timeout so a
    /// bad switch never strands the user on a black player.
    private func finishSwitchIfReady() {
        guard isSwitchingKernel, let incoming = incomingBackend,
              let target = incomingKernel else { return }
        // VR pipeline: a decoded frame is proof enough
        // (live/HLS duration may stay 0, paused clock
        // may sit at startAt); requiring duration/time
        // left it un-swapped until silent rollback.
        let ready = incoming.hasVideoOutput
            && (incoming is VRBackend
                || incoming.duration > 0
                || incoming.currentTime > 0
                || incoming.isPlaying)
        if ready {
            let old = backend
            backend = incoming
            kernel = target
            backendPanoramaMode = incomingPanoramaMode
            triedKernels.insert(target)
            incomingBackend = nil
            incomingKernel = nil
            isSwitchingKernel = false
            errorText = nil
            videoInfo = nil
            activatedAt = Date()
            sawFirstFrame = true
            if wasPlayingBeforeSwitch { incoming.play() }
            else { incoming.pause() }
            old?.teardown()
            AppLog.log(
                "kernel switch ready -> \(target.label) "
                + "panorama=\(panoramaMode) "
                + "vrPipeline=\(incoming is VRBackend) "
                + "footprint=\(VRBackend.footprintMB())MB",
                category: "player")
            objectWillChange.send()
            drainPendingKernel()
        } else if incoming.errorText != nil
                    || switchTimedOut(incoming) {
            // Never fail silently (device 2026-12-28:
            // VR entry then instant VLC, no reason):
            // log it, and a failed VR pipeline marks
            // itself failed and recreates the original
            // kernel in tap mode so VR still shows.
            // The diagnostic names the stall stage
            // (open/probe/seek/read + bytes/packets);
            // [PBVR] NSLogs never reach the exported
            // log, which is why the 2026-12-30 stalls
            // showed only "timeout no frame".
            let diag = (incoming as? VRBackend)?
                .diagnosticText
            let reason = incoming.errorText
                ?? "timeout no frame"
                + (diag.map { " [\($0)]" } ?? "")
            let wasVRPipeline = incoming is VRBackend
            AppLog.log(
                "kernel switch failed vrPipeline="
                + "\(wasVRPipeline) reason=\(reason)",
                category: "player")
            incoming.teardown()
            incomingBackend = nil
            incomingKernel = nil
            isSwitchingKernel = false
            if wasVRPipeline, panoramaMode {
                vrPipelineFailed = true
                stallHint = panoramaMode
                ? "VR管线打不开，已回退\(kernel.label)内核取帧"
                : "硬解管线打不开，已回退\(kernel.label)内核"
                objectWillChange.send()
                switchKernel(kernel, forceRecreate: true)
            } else {
                stallHint = "内核切换失败，已恢复原内核"
                if !panoramaMode, backend is VRBackend,
                   !usesFlatPipeline {
                    // Rollback with panorama off but
                    // the retained backend still the VR
                    // pipeline (exit-VR switch failed):
                    // its view is a black blankView and
                    // no panorama layer renders it, so
                    // resuming it strands black-with-
                    // audio. Activate the original
                    // kernel fresh instead.
                    AppLog.log(
                        "kernel switch rollback: "
                        + "panorama off, backend still "
                        + "VRBackend, activating "
                        + kernel.label,
                        category: "player",
                        level: .warning)
                    activate(kernel, startAt: currentTime)
                } else if backend == nil {
                    // Old backend was released early
                    // (mpv/VR memory peak): there is
                    // nothing to resume, recreate the
                    // original kernel at the switch
                    // position instead of stranding a
                    // black player with no backend.
                    activate(kernel, startAt: currentTime)
                } else if wasPlayingBeforeSwitch {
                    backend?.play()
                }
                objectWillChange.send()
                drainPendingKernel()
            }
        }
    }

    private func drainPendingKernel() {
        guard let pending = pendingKernel else { return }
        pendingKernel = nil
        // switchKernel itself no-ops when the queued kernel
        // resolves to the one now active.
        switchKernel(pending)
    }

    private func activate(_ kernel: PlayerKernel, startAt: Double) {
        self.kernel = kernel
        triedKernels.insert(kernel)
        errorText = nil
        isBuffering = true
        activatedAt = Date()
        sawFirstFrame = false
        hasVideoOutput = false
        videoInfo = nil
        noPictureSince = nil
        pictureRecoveries = 0
        bufferingSince = nil
        stallHintShown = false
        stallHint = nil
        let created: PlayerBackend
        var releasedOld = false
        // A prepared backend is reusable only if it
        // is the kind makeBackend would build NOW:
        // prepare() ran before the local width
        // probe, so a prepared mpv/VLC must not be
        // reused for a probed >=6144 file (that
        // reinstates decode-8K-then-switch).
        let wantVRPipeline = Self.shouldUseVRPipeline(
            panoramaMode: panoramaMode,
            sourceWidth: knownSourceWidth,
            vrPipelineFailed: vrPipelineFailed)
        if let backend, preparedKernel == kernel,
           preparedPanoramaMode == panoramaMode,
           (backend is VRBackend) == wantVRPipeline {
            // Reuse the backend created by prepare() during the
            // signed-URL fetch instead of paying init again.
            // A prepared backend for the other panorama mode
            // cannot be reused: its VO/tap choice is fixed.
            created = backend
        } else {
            releasedOld = backend != nil
            backend?.silenceForSwitch()
            backend?.teardown()
            created = makeBackend(kernel)
        }
        preparedKernel = nil
        backend = created
        backendPanoramaMode = panoramaMode
        AppLog.log(
            "activate backend="
            + String(describing: type(of: created))
            + " kernel=\(kernel.label) "
            + "panorama=\(panoramaMode) "
            + "sourceWidth=\(knownSourceWidth) "
            + "startAt=\(Int(startAt))s",
            category: "player")
        created.setAspect(aspect)
        created.setRate(rate)
        if let url {
            // Same release barrier as switchKernel:
            // an outgoing 8K decoder's surfaces free
            // asynchronously; loading the VR
            // pipeline in the same turn overlaps
            // both at peak footprint.
            if releasedOld, created is VRBackend,
               knownSourceWidth >= Self.flatPipelineMinWidth
                || VRBackend.footprintMB() > 700 {
                let loadHeaders = headers
                AppLog.log(
                    "activate load delayed for release "
                    + "barrier footprint="
                    + "\(VRBackend.footprintMB())MB",
                    category: "player")
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.15) {
                    [weak self] in
                    guard let self,
                          self.backend === created
                    else { return }
                    AppLog.log(
                        "activate load after release "
                        + "barrier footprint="
                        + "\(VRBackend.footprintMB())MB",
                        category: "player")
                    created.load(url: url,
                                 headers: loadHeaders,
                                 startAt: startAt)
                }
            } else {
                created.load(url: url, headers: headers,
                             startAt: startAt)
            }
        }
        objectWillChange.send()
    }

    private var lastPositionSave = Date.distantPast

    private func poll() {
        finishSwitchIfReady()
        guard let backend else { return }
        // Publish only on real change: assigning every @Published
        // 2x/s re-rendered the whole player (bars, menus, gesture
        // layer) even when nothing moved, which on a slow device /
        // simulator keeps the main thread busy enough that taps
        // and XCUI snapshots time out (user: 点视频延迟数秒卡).
        let newTime = backend.currentTime
        if let target = pendingSeekTarget {
            let landed = pendingSeekFrom <= target
                ? newTime >= target - 2.5
                : newTime <= target + 2.5
            if landed || Date() >= pendingSeekDeadline {
                AppLog.log(
                    landed
                    ? "seek landed at=\(Int(newTime))s "
                        + "target=\(Int(target))s"
                    : "seek timeout target=\(Int(target))s "
                        + "clock=\(Int(newTime))s",
                    category: "player",
                    level: landed ? .info : .warning)
                pendingSeekTarget = nil
                if abs(newTime - currentTime) >= 0.25 {
                    currentTime = newTime
                }
            }
            // Not landed: keep showing the seek
            // target; the backend clock is still
            // the pre-seek position.
        } else if abs(newTime - currentTime) >= 0.25 {
            currentTime = newTime
        }
        let newDuration = backend.duration
        // Rebuild/kernel-switch backends report 0 until
        // probed; never overwrite a known total with 0
        // (drag made total time flash 00:00, 1.8.291).
        if newDuration > 0, abs(newDuration - duration) >= 0.25 {
            duration = newDuration
        }
        if backend.isPlaying != isPlaying { isPlaying = backend.isPlaying }
        if backend.isBuffering != isBuffering {
            isBuffering = backend.isBuffering
        }
        let newSpeed = isLocalFile ? 0 : backend.netSpeedBytesPerSecond
        if abs(newSpeed - netSpeedBytesPerSecond)
            > max(10240, netSpeedBytesPerSecond * 0.1) {
            netSpeedBytesPerSecond = newSpeed
        }
        let newBuffered = backend.bufferedFraction
        if abs(newBuffered - bufferedFraction) >= 0.01 {
            bufferedFraction = newBuffered
        }
        if duration > 0 || currentTime > 0 || isPlaying {
            sawFirstFrame = true
        }
        if backend.hasVideoOutput != hasVideoOutput {
            hasVideoOutput = backend.hasVideoOutput
        }
        if seekRebuildRestorePause,
           backend.hasVideoOutput {
            seekRebuildRestorePause = false
            backend.pause()
            isPlaying = false
        }
        // videoInfo is several synchronous backend
        // property queries (mpv get_property x6 on
        // the main thread); stream params do not
        // change mid-playback, so refresh at 0.25Hz
        // once known instead of every 0.5s poll —
        // periodic main-thread work read as
        // 一卡一卡 on mpv/system (1.8.283).
        pollCount += 1
        let newInfo = (videoInfo == nil
                       || pollCount % 8 == 0)
            ? backend.videoInfo : videoInfo
        if newInfo != videoInfo { videoInfo = newInfo }
        if let width = newInfo?.width, width > 0,
           width != knownSourceWidth {
            // Monotonic: the local probe may route a
            // file to the VR pipeline on a >=6144 hint
            // while the decoded frame is narrower
            // (7680 probe, 2026x1080 frame in the
            // 1.8.282 log). Writing the narrower width
            // back made the 1.8.283 drag-seek rebuild
            // create a kernel VO instead of the VR
            // pipeline that was presenting — black
            // after drag. Routing width only grows.
            knownSourceWidth = max(knownSourceWidth, width)
            AppLog.log(
                "source width known: \(width)x"
                + "\(newInfo?.height ?? 0) "
                + "panorama=\(panoramaMode) "
                + "backend="
                + String(describing: type(of: backend)),
                category: "player")
        }
        // Width-detected flat entry: normal mode,
        // >=6144 source, still on a kernel VO that
        // cannot present it. Recreate into the
        // pipeline at the current position; the
        // outgoing backend releases early (matrix
        // above) so copy frames free first.
        if !panoramaMode, usesFlatPipeline,
           !(backend is VRBackend),
           !isSwitchingKernel, url != nil {
            AppLog.log(
                "8K normal -> VRBackend flat: "
                + "sourceWidth=\(knownSourceWidth) "
                + "from=\(kernel.label) "
                + "footprint=\(VRBackend.footprintMB())MB",
                category: "player", level: .warning)
            switchKernel(kernel, forceRecreate: true)
            return
        }
        // No-picture watchdog: playing (audio/time advancing)
        // but no video surface for >3s — VLC first-open black
        // screen, mpv VO/upload failure. Re-hang the
        // drawable twice; if there is still no picture and
        // the kernel knows a decoded video size (so this is
        // not an audio-only file), give up on this kernel:
        // switch to the next untried one with a hint, even
        // in manual mode — black-with-audio forever was the
        // device report, and the error/first-frame fallback
        // never fired because time advancing counted as a
        // first frame. All kernels tried: surface the error
        // overlay instead of silent black.
        if isPlaying, currentTime > 1, !hasVideoOutput,
           errorText == nil, !isSwitchingKernel {
            if noPictureSince == nil { noPictureSince = Date() }
            if let since = noPictureSince,
               Date().timeIntervalSince(since) > 3 {
                if pictureRecoveries < 2 {
                    pictureRecoveries += 1
                    noPictureSince = Date()
                    backend.recoverVideoOutput()
                } else if backend.videoInfo != nil {
                    let failedKernel = kernel
                    if [.system, .vlc, .mpv].contains(
                        where: { !triedKernels.contains($0) }) {
                        noPictureSince = nil
                        pictureRecoveries = 0
                        fallback()
                        stallHint = "\(failedKernel.label) 内核无画面，已自动切 \(kernel.label) 内核"
                    } else {
                        errorText = "\(failedKernel.label) 内核无画面（只有声音），请换内核或重试"
                        isBuffering = false
                    }
                }
            }
        } else {
            noPictureSince = nil
        }
        // Mid-playback stall: hint once after 8s of buffering
        // past the first frame (v1.8 "很卡" report — silent
        // spinning gave the user nothing to act on).
        if sawFirstFrame, isBuffering, !isPlaying, errorText == nil {
            if bufferingSince == nil { bufferingSince = Date() }
            if let since = bufferingSince,
               Date().timeIntervalSince(since) > 8, !stallHintShown {
                stallHintShown = true
                stallHint = "网络卡顿：可稍等缓冲，或点内核换 VLC/mpv 试试"
            }
        } else {
            bufferingSince = nil
            if isPlaying { stallHintShown = false }
        }
        if let error = backend.errorText, errorText == nil,
           backend is VRBackend, !isSwitchingKernel {
            // VR pipeline cannot open this source: fall back
            // to the original kernel's tap path, VR stays on.
            vrPipelineFailed = true
            AppLog.log("VR pipeline failed, fallback: \(error)",
                       category: "player")
            stallHint = panoramaMode
                ? "VR管线打不开，已回退\(kernel.label)内核取帧"
                : "硬解管线打不开，已回退\(kernel.label)内核"
            activate(kernel, startAt: currentTime)
        } else if let error = backend.errorText, errorText == nil {
            // System decode failure (unsupported codec /
            // profile): switch to mpv automatically even in
            // manual mode (device request) instead of
            // parking on the error overlay.
            if kernel == .system,
               !triedKernels.contains(.mpv) {
                fallback()
                stallHint = "系统内核解码失败，已自动切 mpv 内核"
            } else {
                errorText = error
                if autoMode { fallback() }
            }
        } else if !sawFirstFrame, errorText == nil,
                  Date().timeIntervalSince(activatedAt)
                    > Self.firstFrameDeadline {
            // No frame and no error: stalled direct link. Auto
            // mode walks to the next kernel; otherwise show the
            // error overlay (retry / switch kernel / back).
            if autoMode,
               [.system, .vlc, .mpv].contains(
                   where: { !triedKernels.contains($0) }) {
                fallback()
            } else {
                errorText = "加载超时：播放地址没有响应（直链可能已过期），请重试或换内核"
                isBuffering = false
            }
        }
        // Resume position: persist at most every 5s (and on stop),
        // not on every 0.5s poll — UserDefaults writes on the main
        // thread 2x/s for the whole playback are pure churn.
        if let url, duration > 0,
           Date().timeIntervalSince(lastPositionSave) > 5 {
            lastPositionSave = Date()
            if currentTime > 5, currentTime < duration - 10 {
                UserDefaults.standard.set(
                    currentTime, forKey: positionKey(for: url))
            } else if currentTime >= duration - 10 {
                UserDefaults.standard.removeObject(
                    forKey: positionKey(for: url))
            }
            PlayHistory.record(url: url, title: title,
                               position: currentTime,
                               duration: duration)
        }
    }

    /// Auto mode error recovery: mpv failure goes straight to
    /// VLC (user report: mpv error overlay instead of playing);
    /// system → VLC → mpv, VLC → mpv → system.
    private func fallback() {
        let order: [PlayerKernel]
        switch kernel {
        case .mpv: order = [.vlc, .system]
        case .vlc: order = [.mpv, .system]
        default: order = [.mpv, .vlc]
        }
        guard let next = order.first(where: { !triedKernels.contains($0) })
        else { return }
        activate(next, startAt: currentTime)
    }

    func retry() {
        guard let url else { return }
        triedKernels = []
        activate(kernel, startAt: currentTime)
        _ = url
    }

    func togglePlay() {
        guard let backend else { return }
        if backend.isPlaying {
            backend.pause()
        } else {
            // Finished playback: play() at the end is a no-op on
            // every kernel, so the button looked dead (CI run
            // #25 sample had ended at 00:06/00:06). Restart.
            if duration > 0, currentTime >= duration - 0.5 {
                backend.seek(to: 0)
                noteSeek(to: 0)
            }
            backend.play()
        }
        poll()
    }

    /// Record a seek in the state machine (see
    /// pendingSeekTarget): displayed time moves
    /// to the target now and poll() holds it
    /// there until the backend lands or 8s pass.
    /// Repeated seeks just retarget — seek(by:)
    /// stacks off the pending target, not the
    /// backend's stale clock.
    private func noteSeek(to seconds: Double) {
        pendingSeekFrom = currentTime
        pendingSeekTarget = max(0, seconds)
        pendingSeekDeadline =
            Date().addingTimeInterval(8)
        currentTime = max(0, seconds)
    }

    func seek(to seconds: Double) {
        AppLog.log(
            "seek request to=\(Int(seconds))s "
            + "from=\(Int(currentTime))s "
            + "backend="
            + String(describing: type(of: backend)),
            category: "player")
        // 1.8.283: in-place VR seek deadlocks on
        // device (av_seek_frame ret=0, no landing
        // packet/frame, watchdog fallback, app
        // restarted — 1.8.281/282 iPad logs, both
        // 8K and 2026x1080). The startAt load path
        // lands reliably in the same logs, so a
        // drag/fast-forward on the VR pipeline
        // rebuilds it at the target instead of
        // seeking in place. activate() tears the
        // old pipeline down and loads startAt.
        if backend is VRBackend {
            let target = max(0, seconds)
            AppLog.log(
                "VR seek rebuild pipeline startAt="
                + "\(Int(target))s",
                category: "player")
            noteSeek(to: target)
            // Pipeline load autoplays; a paused drag
            // must land paused (poll restores pause
            // once the landing frame is out).
            seekRebuildRestorePause = !isPlaying
            activate(kernel, startAt: target)
            return
        }
        backend?.seek(to: max(0, seconds))
        noteSeek(to: seconds)
    }

    func seek(by delta: Double) { seek(to: currentTime + delta) }

    /// persist=false for the transient long-press 2x
    /// boost: releasing restores the remembered rate,
    /// and a kill mid-boost must not leave 2x stored.
    func setRate(_ newRate: Float, persist: Bool = true) {
        rate = newRate
        if persist { PlayerRateMemory.store(newRate) }
        backend?.setRate(newRate)
        incomingBackend?.setRate(newRate)
    }

    func setAspect(_ newAspect: PlayerAspect,
                   persist: Bool = true) {
        aspect = newAspect
        if persist { PlayerAspect.stored = newAspect }
        backend?.setAspect(newAspect)
        incomingBackend?.setAspect(newAspect)
    }

    func stop() {
        if let url {
            PlayHistory.record(url: url, title: title,
                               position: currentTime,
                               duration: duration)
        }
        if let url, duration > 0, currentTime > 5,
           currentTime < duration - 10 {
            UserDefaults.standard.set(
                currentTime, forKey: positionKey(for: url))
        }
        timer?.invalidate()
        timer = nil
        // Exit path (onDisappear, main thread, during
        // the dismiss animation): silence now, tear
        // down off-main. Synchronous teardown here
        // froze the exit page — VR engine stop +
        // resident-surface release, AVPlayer nil-ing
        // and VLC/mpv detach work all ran inside the
        // dismissal. Backends are retained by the
        // async block until teardown completes;
        // kernel-switch teardown (early release
        // before the incoming load) stays synchronous
        // at its own call sites.
        let outgoing = [backend, incomingBackend]
            .compactMap { $0 }
        outgoing.forEach { $0.silenceForSwitch() }
        backend = nil
        incomingBackend = nil
        incomingKernel = nil
        pendingKernel = nil
        pendingSeekTarget = nil
        isSwitchingKernel = false
        videoInfo = nil
        if !outgoing.isEmpty {
            DispatchQueue.global(
                qos: .userInitiated).async {
                outgoing.forEach { $0.teardown() }
            }
        }
    }

    private func positionKey(for url: URL) -> String {
        "playbox.resume." + url.absoluteString
    }
    private func savedPosition(for url: URL) -> Double {
        UserDefaults.standard.double(forKey: positionKey(for: url))
    }
}

// MARK: - AVPlayer backend

final class AVBackend: NSObject, PlayerBackend,
    AVPictureInPictureControllerDelegate,
    PanoramaFrameProviding {
    private let layerView = PlayerLayerView()
    var view: UIView { layerView }
    private var player: AVPlayer?
    private var item: AVPlayerItem?
    private(set) var errorText: String?
    var pipController: AVPictureInPictureController?
    private var aspect: PlayerAspect = .fit
    private var pendingRate: Float = 1
    private let relayouts = DelayedRelayout()
    /// Lazily attached on first panorama use so normal
    /// playback pays nothing for the VR frame tap.
    private var videoOutput: AVPlayerItemVideoOutput?
    /// Last vended panorama frame: copyPixelBuffer on
    /// every 60 fps draw copied/allocated even when the
    /// decoder had no new frame (30 fps content, paused).
    private var lastPanoramaBuffer: CVPixelBuffer?

    override init() {
        super.init()
        layerView.onLayout = { [weak self] in self?.relayout() }
    }

    func panoramaPixelBuffer() -> CVPixelBuffer? {
        guard let item else { return nil }
        if videoOutput == nil {
            // NV12 biplanar, zero-copy: VideoToolbox
            // hands the decoder's own IOSurface to the
            // Metal panorama shader (Y + UV textures,
            // GPU YUV->RGB). The old BGRA request made
            // AVFoundation convert every 4K frame on
            // CPU before the shader ever saw it.
            let output = AVPlayerItemVideoOutput(
                pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String:
                        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                    kCVPixelBufferMetalCompatibilityKey as String:
                        true,
                ])
            item.add(output)
            videoOutput = output
        }
        guard let output = videoOutput else { return nil }
        let itemTime = output.itemTime(
            forHostTime: CACurrentMediaTime())
        guard itemTime.isValid else { return lastPanoramaBuffer }
        if lastPanoramaBuffer != nil,
           !output.hasNewPixelBuffer(forItemTime: itemTime) {
            return lastPanoramaBuffer
        }
        if let buffer = output.copyPixelBuffer(
            forItemTime: itemTime, itemTimeForDisplay: nil) {
            lastPanoramaBuffer = buffer
        }
        return lastPanoramaBuffer
    }

    var hasVideoOutput: Bool {
        layerView.playerLayer.isReadyForDisplay
    }
    func recoverVideoOutput() {
        // Re-hang the player on its layer, then re-apply
        // gravity for the current bounds.
        layerView.playerLayer.player = nil
        layerView.playerLayer.player = player
        relayout()
    }
    func relayout() {
        relayouts.schedule { [weak self] in
            guard let self else { return }
            self.layerView.playerLayer.frame = self.layerView.bounds
            self.applyGravity(self.aspect)
        }
    }
    private func applyGravity(_ aspect: PlayerAspect) {
        switch aspect {
        case .fit: layerView.playerLayer.videoGravity = .resizeAspect
        case .fill: layerView.playerLayer.videoGravity = .resizeAspectFill
        }
    }

    var currentTime: Double {
        player?.currentTime().seconds ?? 0
    }
    var duration: Double {
        let value = item?.duration.seconds ?? 0
        return value.isFinite ? value : 0
    }
    var isPlaying: Bool { player?.timeControlStatus == .playing }
    var isBuffering: Bool {
        player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }
    var netSpeedBytesPerSecond: Double {
        // observedBitrate is bits/s actually delivered.
        let bits = item?.accessLog()?.events.last?.observedBitrate ?? 0
        return bits > 0 ? bits / 8 : 0
    }
    var bufferedFraction: Double {
        guard duration > 0,
              let range = item?.loadedTimeRanges.first?.timeRangeValue
        else { return 0 }
        let end = range.start.seconds + range.duration.seconds
        return min(max(end / duration, 0), 1)
    }

    /// fps/codec/bitrate from the video track, read once the
    /// item is ready (querying tracks earlier can block on a
    /// remote asset); resolution follows presentationSize
    /// live so HLS variant switches update the capsule.
    private var cachedTrackInfo: VideoStreamInfo?
    var videoInfo: VideoStreamInfo? {
        guard let item, item.status == .readyToPlay
        else { return nil }
        if cachedTrackInfo == nil {
            var info = VideoStreamInfo()
            if let track = item.tracks
                .compactMap(\.assetTrack)
                .first(where: { $0.mediaType == .video }) {
                let display = track.naturalSize.applying(
                    track.preferredTransform)
                info.width = Int(abs(display.width).rounded())
                info.height = Int(abs(display.height).rounded())
                info.frameRate = Double(track.nominalFrameRate)
                info.bitrate = Double(track.estimatedDataRate)
                if let first = track.formatDescriptions.first {
                    let description =
                        first as! CMFormatDescription
                    info.codec = playerCodecName(
                        fourCC: CMFormatDescriptionGetMediaSubType(
                            description))
                }
            }
            cachedTrackInfo = info
        }
        guard var info = cachedTrackInfo else { return nil }
        let presented = item.presentationSize
        if presented.width > 0, presented.height > 0 {
            info.width = Int(presented.width.rounded())
            info.height = Int(presented.height.rounded())
        }
        guard info.width > 0, info.height > 0 else { return nil }
        return info
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        let asset = headers.isEmpty
            ? AVURLAsset(url: url)
            : AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        // Start as soon as the first frames arrive instead of
        // waiting for a deep buffer (cloud CDN first byte is the
        // slow part); once playing, switch to minimise-stalling
        // so rebuffers are rarer. See observeValue.
        item.preferredForwardBufferDuration = 8
        // HLS variant cap 1080p: Jable-class CDNs
        // serve a 4K variant AVPlayer happily picks
        // on a fast first segment, then every seek
        // rebuffers megabytes and slow drags sit
        // black. 1080p is the app-wide playback cap
        // (PlaybackQuality). Scoped to .m3u8 so a
        // local/cloud VR file through this backend
        // (panorama tap) keeps its full resolution.
        if url.pathExtension.lowercased() == "m3u8"
            || url.absoluteString
                .lowercased().contains(".m3u8") {
            item.preferredMaximumResolution =
                CGSize(width: 1920, height: 1080)
        }
        self.item = item
        videoOutput = nil
        cachedTrackInfo = nil
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        self.player = player
        player.addObserver(self, forKeyPath: "timeControlStatus",
                           options: [.new], context: nil)
        layerView.playerLayer.player = player
        item.addObserver(self, forKeyPath: "status",
                         options: [.new], context: nil)
        if startAt > 0 {
            player.seek(to: CMTime(seconds: startAt,
                                   preferredTimescale: 600))
        }
        // Playback category: PiP/background audio need an
        // active playback session, not the default solo
        // ambient one (v1.8.72 画中画）.
        try? AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        if pendingRate != 1 { player.rate = pendingRate }
        if AVPictureInPictureController.isPictureInPictureSupported() {
            pipController = AVPictureInPictureController(
                playerLayer: layerView.playerLayer)
            pipController?.delegate = self
            // Swipe home while playing -> PiP automatically.
            pipController?
                .canStartPictureInPictureAutomaticallyFromInline
                = true
        }
    }

    override func observeValue(forKeyPath keyPath: String?,
                               of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?,
                               context: UnsafeMutableRawPointer?) {
        if item?.status == .failed {
            errorText = item?.error?.localizedDescription
                ?? "系统内核无法播放该文件"
        }
        // Guard on the current value: assigning
        // automaticallyWaitsToMinimizeStalling makes AVPlayer
        // fire a timeControlStatus KVO notification even when
        // the value is unchanged, so an unconditional assignment
        // here re-enters observeValue forever and overflows the
        // stack (CI run #31: all three crashes are this exact
        // recursion, SIGSEGV in os_log under the setter).
        if keyPath == "timeControlStatus",
           let player,
           player.timeControlStatus == .playing,
           !player.automaticallyWaitsToMinimizeStalling {
            player.automaticallyWaitsToMinimizeStalling = true
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController:
            AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
            completionHandler: @escaping (Bool) -> Void
    ) {
        // The player page is still presented underneath;
        // nothing to rebuild.
        completionHandler(true)
    }

    func play() {
        player?.isMuted = false
        player?.play()
    }
    func pause() { player?.pause() }
    func silenceForSwitch() {
        player?.isMuted = true
        player?.pause()
    }
    func seek(to seconds: Double) {
        // 2s tolerance, never zero: exact seeks on
        // long-GOP HLS (Jable) force decode from
        // the previous keyframe and the picture
        // stays black through a slow drag's
        // landing. Landing within ±2s of the
        // target is indistinguishable in use.
        // cancelPendingSeeks first so a rapid
        // re-drag supersedes the in-flight seek
        // instead of queueing behind it.
        item?.cancelPendingSeeks()
        let tolerance = CMTime(seconds: 2,
                               preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: seconds,
                                preferredTimescale: 600),
                     toleranceBefore: tolerance,
                     toleranceAfter: tolerance)
    }
    func setRate(_ rate: Float) {
        pendingRate = rate
        if isPlaying || rate != 1 { player?.rate = rate }
    }
    func setAspect(_ aspect: PlayerAspect) {
        self.aspect = aspect
        applyGravity(aspect)
    }
    func audioTracks() -> [PlayerTrack] { tracks(.audible) }
    func subtitleTracks() -> [PlayerTrack] { tracks(.legible) }
    private func tracks(
        _ characteristic: AVMediaCharacteristic) -> [PlayerTrack] {
        // mediaSelectionGroup can synchronously wait for the
        // remote asset to load; only query once ready so opening
        // the track menu never stalls the main thread.
        guard item?.status == .readyToPlay,
              let group = item?.asset.mediaSelectionGroup(
            forMediaCharacteristic: characteristic) else { return [] }
        return group.options.enumerated().map {
            PlayerTrack(id: $0.offset,
                        name: $0.element.displayName)
        }
    }
    func selectAudioTrack(_ id: Int) { select(id, .audible) }
    func selectSubtitleTrack(_ id: Int) { select(id, .legible) }
    private func select(_ id: Int,
                        _ characteristic: AVMediaCharacteristic) {
        guard item?.status == .readyToPlay,
              let group = item?.asset.mediaSelectionGroup(
            forMediaCharacteristic: characteristic),
              group.options.indices.contains(id) else { return }
        item?.select(group.options[id], in: group)
    }
    func teardown() {
        relayouts.cancel()
        item?.removeObserver(self, forKeyPath: "status")
        player?.removeObserver(self, forKeyPath: "timeControlStatus")
        player?.pause()
        player = nil
        item = nil
        videoOutput = nil
    }
}

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var onLayout: (() -> Void)?
    private var lastSize: CGSize = .zero
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        playerLayer.videoGravity = .resizeAspect
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
        if bounds.size != lastSize {
            lastSize = bounds.size
            onLayout?()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
}

// MARK: - VLCKit backend

final class VLCBackend: NSObject, PlayerBackend,
    VLCMediaPlayerDelegate, PanoramaFrameProviding {
    // Stored subtype does not satisfy `var view: UIView { get }`
    // (run #37 compile error); expose it computed, like AV/MPV.
    private let videoView = VLCVideoView()
    var view: UIView { videoView }
    /// Inner drawable libVLC renders into. 填充裁剪 is done
    /// by sizing THIS view to the video's aspect scaled to
    /// cover the container and letting the container clip
    /// the overflow (v1.8.28): videoFitMode Larger +
    /// setCropRatio never took effect on device (v1.8.27
    /// report — 拉伸 worked, 填充裁剪 did not), while plain
    /// view geometry cannot be ignored by the vout.
    private let drawableView = UIView()
    private let player = VLCMediaPlayer()
    private(set) var errorText: String?
    private var pendingStart: Double = 0
    /// Aspect is (re)applied after the video output exists:
    /// setAspect runs in activate() before load(), and libVLC
    /// resets crop/aspect when the vout is created, so 填充裁剪/
    /// 拉伸 silently did nothing on device (v1.8.7 report).
    private var aspect: PlayerAspect = .fit
    /// Last aspect/size actually pushed into libVLC, so repeat
    /// calls (load, .playing, every layout) are no-ops instead
    /// of re-setting crop/aspect on a live vout each time.
    private var appliedAspect: PlayerAspect?
    private var appliedSize: CGSize = .zero
    private var appliedVideoSize: CGSize = .zero
    /// Fill needs the decoded video size; if it is still
    /// zero when the user taps 填充裁剪, retry briefly
    /// instead of silently staying letterboxed.
    private var fillRetryCount = 0
    /// activate() calls load() before SwiftUI swaps the new
    /// backend view into the hierarchy; starting libVLC with a
    /// drawable that has no window can kill the app when the
    /// vout opens (CI run #38: died right after kernel switch
    /// to VLC). Defer play() until the view is in a window.
    private var pendingPlay = false
    private let relayouts = DelayedRelayout()
    /// VR frame tap: libvlc vmem callbacks replace the
    /// drawable vout (installed in init, before any media,
    /// because libvlc copies the callbacks when the vout
    /// opens). If installation fails on this VLCKit build
    /// (no exposed player pointer / symbols), the drawable
    /// stays and panorama frames come from the public
    /// snapshot API instead — slower, still real frames.
    private let panoramaTap: Bool
    private var vmem: VLCVMemInstallation?
    private var snapshotPool = BGRAPixelBufferPool()
    /// Guards snapshotBuffer / snapshotConverting: the
    /// CGImage->pixel-buffer conversion runs off main
    /// (below), panoramaPixelBuffer() vends on main.
    private let snapshotLock = NSLock()
    private var snapshotBuffer: CVPixelBuffer?
    private var snapshotConverting = false
    private var snapshotRequestedAt: TimeInterval = 0
    private var lastSnapshotID: ObjectIdentifier?

    init(panoramaTap: Bool = false) {
        self.panoramaTap = panoramaTap
        super.init()
        videoView.backgroundColor = .black
        videoView.clipsToBounds = true
        drawableView.backgroundColor = .black
        // Frame is set explicitly (centred) in applyAspect;
        // autoresizing would shift it left on bounds change.
        drawableView.autoresizingMask = []
        videoView.addSubview(drawableView)
        if panoramaTap {
            vmem = VLCVMemInstaller.install(player: player)
            // Which tap path the device actually took is
            // the first thing a VLC VR闪退/闪屏 report
            // needs: vmem and the snapshot fallback have
            // completely different failure modes, and
            // until now nothing recorded the choice.
            AppLog.log(
                vmem != nil
                    ? "VLC VR tap: vmem installed"
                    : "VLC VR tap: vmem unavailable, "
                        + "snapshot fallback",
                category: "player")
        }
        if vmem == nil {
            // Normal mode, or tap mode on the snapshot
            // fallback: libvlc renders into the drawable.
            // With vmem installed the drawable must stay
            // unset or libvlc prefers it over the callbacks.
            player.drawable = drawableView
        }
        player.delegate = self
        videoView.onLayout = { [weak self] in
            // Defer out of layoutSubviews: pushing crop/aspect
            // into libVLC synchronously during layout can resize
            // the drawable mid-layout (CI run #38: app died right
            // after switching to the VLC kernel).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.flushPendingPlay()
                self.relayout()
            }
        }
        videoView.onWindow = { [weak self] in
            guard let self else { return }
            // didMoveToWindow fires before the first layout:
            // bounds can still be zero/stale here, and libVLC
            // opening its vout against a zero-size drawable is
            // the first-open black screen (audio only, v1.8.28
            // device report). Force layout, then only play
            // with a real size; onLayout flushes otherwise.
            self.videoView.layoutIfNeeded()
            self.flushPendingPlay()
        }
    }

    /// Drawable is usable only in a window with a non-zero
    /// laid-out size. Vmem tap mode needs no drawable at
    /// all — frames go to memory, so playback can start
    /// before the view is in a window.
    private var drawableReady: Bool {
        vmem != nil
            || (videoView.window != nil
                && videoView.bounds.width > 0
                && videoView.bounds.height > 0)
    }

    private func flushPendingPlay() {
        guard pendingPlay, drawableReady else { return }
        pendingPlay = false
        if vmem == nil {
            drawableView.frame = videoView.bounds
            player.drawable = drawableView
        }
        player.play()
        appliedAspect = nil
        applyAspect()
    }

    /// Pure form of the hasVideoOutput decision, so
    /// the black-screen rule is unit-testable without
    /// a live VLCKit player. A decoded size alone is
    /// NOT picture: libVLC reports videoSize as soon
    /// as the track is parsed, even when the vout
    /// never opened against the drawable (downloaded
    /// file, audio advancing, black screen). Counting
    /// size alone as output disarmed the controller's
    /// no-picture watchdog, so recoverVideoOutput
    /// never ran and the black screen stayed.
    static func hasVideoOutput(
        hasVideoOut: Bool, videoSize: CGSize,
        vmemHasFrame: Bool?) -> Bool {
        if let vmemHasFrame, vmemHasFrame {
            return true
        }
        return hasVideoOut
            && videoSize.width > 0
            && videoSize.height > 0
    }

    var hasVideoOutput: Bool {
        Self.hasVideoOutput(
            hasVideoOut: player.hasVideoOut,
            videoSize: player.videoSize,
            vmemHasFrame: vmem?.tap.hasFrame)
    }

    /// Latest decoded frame for the panorama shader.
    /// Vmem: the last displayed BGRA buffer. Snapshot
    /// fallback: request a snapshot at ~15 fps (async file
    /// write inside VLCKit; lastSnapshot is the image) and
    /// vend the converted buffer between requests. The
    /// conversion runs off main: at 2048×1024 the
    /// CGContext draw alone was a multi-ms main-thread
    /// hit inside the Metal draw, 30×/s —卡顿/闪屏 on
    /// exactly the path taken when vmem cannot install.
    func panoramaPixelBuffer() -> CVPixelBuffer? {
        guard panoramaTap else { return nil }
        if let vmem {
            return vmem.tap.latestFrame()
        }
        if let image = player.lastSnapshot,
           ObjectIdentifier(image) != lastSnapshotID,
           let cgImage = image.cgImage {
            lastSnapshotID = ObjectIdentifier(image)
            snapshotLock.lock()
            let converting = snapshotConverting
            if !converting { snapshotConverting = true }
            snapshotLock.unlock()
            if !converting {
                DispatchQueue.global(qos: .userInitiated)
                    .async { [weak self] in
                        guard let self else { return }
                        let buffer = self.snapshotPool
                            .makeBuffer(from: cgImage)
                        self.snapshotLock.lock()
                        if let buffer {
                            self.snapshotBuffer = buffer
                        }
                        self.snapshotConverting = false
                        self.snapshotLock.unlock()
                    }
            }
        }
        let now = CACurrentMediaTime()
        if player.isPlaying,
           now - snapshotRequestedAt >= 1.0 / 15.0 {
            snapshotRequestedAt = now
            let size = panoramaTapSize(
                videoWidth: Int(player.videoSize.width),
                videoHeight: Int(player.videoSize.height))
            if size.width > 0, size.height > 0 {
                let path = NSTemporaryDirectory()
                    + "playbox-vr-snapshot.jpg"
                player.saveVideoSnapshot(
                    at: path,
                    withWidth: Int32(size.width),
                    andHeight: Int32(size.height))
            }
        }
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshotBuffer
    }

    func recoverVideoOutput() {
        if vmem != nil {
            // No drawable to re-hang; if the vout never
            // produced a frame, a play nudge is all that is
            // safe without losing position. The controller
            // watchdog switches kernel if it stays black.
            if !player.isPlaying { player.play() }
            return
        }
        // Re-hang the drawable so libVLC recreates the vout
        // against the current, laid-out bounds.
        guard drawableReady else {
            pendingPlay = true
            return
        }
        player.drawable = nil
        drawableView.frame = videoView.bounds
        player.drawable = drawableView
        appliedAspect = nil
        appliedSize = .zero
        applyAspect()
        if !player.isPlaying { player.play() }
    }

    /// Orientation family at the last settled relayout, to
    /// detect a portrait<->landscape flip once bounds are
    /// final (intermediate animation sizes must not count).
    private var settledLandscape: Bool?

    func relayout() {
        // Vmem frames have no drawable geometry to fix, and
        // the settled pass below would re-hang a drawable
        // over the callbacks.
        guard vmem == nil else { return }
        // Force past the applied-size cache and repeat after
        // the rotation animation: the drawable frame computed
        // from an intermediate size left the picture squeezed
        // and off-centre in landscape (v1.8.28 screenshot).
        relayouts.schedule({ [weak self] in
            guard let self else { return }
            self.appliedAspect = nil
            self.applyAspect()
        }, settled: { [weak self] in
            guard let self else { return }
            let size = self.videoView.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            let landscape = size.width > size.height
            let flipped = self.settledLandscape != nil
                && self.settledLandscape != landscape
            self.settledLandscape = landscape
            // libVLC's vout can keep rendering into the
            // pre-rotation viewport inside the resized
            // drawable (iPad 横屏转竖屏画面偏上): re-hang the
            // drawable once, against the final bounds, so
            // the vout is recreated centred. Playing only —
            // re-hanging while paused can drop the held
            // frame, and recoverVideoOutput would resume.
            guard flipped, self.drawableReady,
                  self.player.isPlaying,
                  self.hasVideoOutput else { return }
            self.player.drawable = nil
            self.drawableView.frame = self.videoView.bounds
            self.player.drawable = self.drawableView
            self.appliedAspect = nil
            self.appliedSize = .zero
            self.applyAspect()
        })
    }

    var currentTime: Double {
        Double(player.time.intValue) / 1000
    }
    var duration: Double {
        Double(player.media?.length.intValue ?? 0) / 1000
    }
    var isPlaying: Bool { player.isPlaying }
    var isBuffering: Bool {
        player.state == .opening || player.state == .nothingSpecial
    }
    var bufferedFraction: Double { 0 }
    private var lastReadBytes: Int = 0
    private var lastReadAt = Date()
    private var smoothedSpeed: Double = 0
    var netSpeedBytesPerSecond: Double {
        // statistics.readBytes is cumulative input bytes; the
        // delta over poll intervals is the real download rate
        // (inputBitrate units are ambiguous across VLCKit
        // versions, the byte counter is not).
        guard let media = player.media else { return 0 }
        let bytes = Int(media.statistics.readBytes)
        let now = Date()
        let elapsed = now.timeIntervalSince(lastReadAt)
        if elapsed >= 0.4 {
            if bytes >= lastReadBytes, lastReadBytes > 0 {
                let instant = Double(bytes - lastReadBytes) / elapsed
                smoothedSpeed = smoothedSpeed == 0
                    ? instant
                    : smoothedSpeed * 0.5 + instant * 0.5
            }
            lastReadBytes = bytes
            lastReadAt = now
        }
        return smoothedSpeed
    }

    /// Resolution from the vout's videoSize (proven API in
    /// this codebase); fps/codec/bitrate from the media's
    /// tracksInformation dictionaries, reached through a
    /// responds(to:)-guarded KVC lookup because that API is
    /// not referenced anywhere else in the pinned VLCKit
    /// 4.0.0-b1 build — if it is absent or its keys differ,
    /// the fields stay placeholders instead of crashing or
    /// breaking the build. Cached once fps/codec land.
    private var cachedVideoInfo: VideoStreamInfo?
    var videoInfo: VideoStreamInfo? {
        if let cachedVideoInfo { return cachedVideoInfo }
        let size = player.videoSize
        guard size.width > 0, size.height > 0,
              let media = player.media else { return nil }
        var info = VideoStreamInfo(
            width: Int(size.width.rounded()),
            height: Int(size.height.rounded()))
        if media.responds(to: Selector("tracksInformation")),
           let tracks = media.value(forKey: "tracksInformation")
               as? [[String: Any]],
           let track = tracks.first(where: {
               ($0["type"] as? String) == "video"
           }) {
            func number(_ key: String) -> Double {
                (track[key] as? NSNumber)?.doubleValue ?? 0
            }
            let rate = number("frameRate")
            let denominator = number("frameRateDenominator")
            if rate > 0 {
                info.frameRate = denominator > 0
                    ? rate / denominator : rate
            }
            if let codec = track["codec"] as? NSNumber {
                info.codec = playerCodecName(fourCC:
                    UInt32(truncatingIfNeeded: codec.intValue))
            }
            info.bitrate = number("bitrate")
        }
        if info.frameRate > 0 || info.codec != nil {
            cachedVideoInfo = info
        }
        return info
    }

    /// libVLC input caching by URL scheme
    /// (SenPlayer audit, 1.8.222): a local file
    /// needs no network buffer — 1500ms of
    /// network-caching only delays first frame
    /// and seeks on mounted/downloaded files.
    /// Network streams keep 1500ms. Pure, so
    /// the scheme split is unit-testable
    /// without a live VLCKit player.
    static func networkCaching(for url: URL) -> Int {
        url.scheme?.lowercased() == "file" ? 0 : 1500
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        pendingStart = startAt
        guard let media = VLCMedia(url: url) else {
            errorText = "VLC 内核无法打开该地址"
            return
        }
        var options: [String: Any] = [
            "network-caching": Self.networkCaching(for: url)]
        if vmem != nil {
            // Hardware decode stays ON in VR tap mode:
            // v1.8.138/139 forced software decode and
            // 4K equirect software decode + vmem CPU
            // conversion saturated CPU/memory — blue
            // screen then crash on iPhone (v1.8.139
            // device report + log: vmem format
            // negotiated, app relaunched 8s later).
            // The purple-frame cause was callback
            // order, fixed in the installer; the
            // shader forces alpha opaque.
// 2026-12-30 purple screen with RV32
            // negotiated: VT P010/BT.2020 surface
            // converted to RV32 by libvlc is the
            // remaining suspect (byte order and
            // callback order already proven). Tap
            // frames are capped 960 wide, software
            // decode at that size is sustainable;
            // normal VLC playback keeps hw.
            options["avcodec-hw"] = "none"
        }
        if let ua = headers["User-Agent"] {
            options["http-user-agent"] = ua
        }
        // Referer was dropped on the VLC path
        // (only UA forwarded): Jable/html-source
        // CDNs 403 segment requests without it,
        // so switching to VLC black-screened a
        // stream the system kernel played.
        if let referer = headers["Referer"]
            ?? headers["referer"] {
            options["http-referrer"] = referer
        }
        media.addOptions(options)
        player.media = media
        lastReadBytes = 0
        smoothedSpeed = 0
        lastReadAt = Date()
        appliedAspect = nil
        appliedSize = .zero
        appliedVideoSize = .zero
        cachedVideoInfo = nil
        snapshotLock.lock()
        snapshotBuffer = nil
        snapshotLock.unlock()
        lastSnapshotID = nil
        if drawableReady {
            pendingPlay = false
            if vmem == nil {
                drawableView.frame = videoView.bounds
                player.drawable = drawableView
            }
            player.play()
            applyAspect()
        } else {
            pendingPlay = true
        }
    }

    func mediaPlayerStateChanged(_ newState: VLCMediaPlayerState) {
        switch newState {
        case .error:
            errorText = "VLC 内核播放失败（文件损坏或网络中断）"
        case .playing:
            // Vout now exists and libVLC has reset crop/aspect
            // for it; force one re-apply, on the main queue
            // (delegate thread is not guaranteed).
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.appliedAspect = nil
                self.applyAspect()
            }
            if pendingStart > 0, duration > 0 {
                seek(to: pendingStart)
                pendingStart = 0
            }
        default:
            break
        }
    }

    func play() {
        player.audio?.isMuted = false
        // Same readiness guard as load(): never start libVLC
        // against a drawable with no window or no size yet.
        if drawableReady {
            pendingPlay = false
            player.play()
        } else {
            pendingPlay = true
        }
    }
    func pause() {
        pendingPlay = false
        player.pause()
    }
    func silenceForSwitch() {
        pendingPlay = false
        player.audio?.isMuted = true
        player.pause()
    }
    func seek(to seconds: Double) {
        player.time = VLCTime(int: Int32(seconds * 1000))
    }
    func setRate(_ rate: Float) { player.rate = rate }
    func setAspect(_ aspect: PlayerAspect) {
        self.aspect = aspect
        fillRetryCount = 0
        applyAspect()
        // First switch on iPad landed offset, second tap
        // fixed it: libVLC's vout resizes a beat after the
        // drawable frame changes. Force re-applies after
        // the resize settles, past the applied cache.
        for delay in [0.35, 0.8] {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay) { [weak self] in
                guard let self, self.aspect == aspect
                else { return }
                self.appliedAspect = nil
                self.applyAspect()
            }
        }
    }

    private func applyAspect() {
        // Vmem tap vends the whole equirect frame; crop /
        // aspect state must not cut it before the shader.
        guard vmem == nil else { return }
        // Nothing to configure before media is set (setAspect
        // runs in activate() before load()); the stored aspect
        // is applied in load() and again on .playing.
        guard player.media != nil else { return }
        // Container bounds (orientation-correct), not screen
        // bounds: in landscape UIScreen.main.bounds still
        // reported the portrait size on the user's iOS, so
        // crop/stretch used a transposed ratio.
        let size = videoView.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let videoSize = player.videoSize
        if appliedAspect == aspect, appliedSize == size,
           aspect != .fill || appliedVideoSize == videoSize {
            return
        }
        appliedAspect = aspect
        appliedSize = size
        appliedVideoSize = videoSize
        player.scaleFactor = 0
        // Always clear libVLC's own crop/fit state first:
        // videoFitMode Larger + setCropRatio never cropped on
        // device (v1.8.18 and again v1.8.27, while 拉伸 via
        // videoAspectRatio worked), so 填充裁剪 is pure view
        // geometry now and must not fight leftover vout state.
        player.setCropRatioWithNumerator(1, denominator: 0)
        player.videoFitMode = VLCMediaPlayer.VideoFitMode(rawValue: 1)!
        switch aspect {
        case .fit:
            player.videoAspectRatio = nil
            drawableView.frame = CGRect(origin: .zero, size: size)
        case .fill:
            player.videoAspectRatio = nil
            if videoSize.width > 0, videoSize.height > 0 {
                // Drawable at the video's aspect, scaled to
                // COVER the container, centred; libVLC fits
                // the frame exactly into the drawable and the
                // container clips the overflow — visible crop,
                // no distortion, effective immediately.
                let scale = max(size.width / videoSize.width,
                                size.height / videoSize.height)
                let dw = videoSize.width * scale
                let dh = videoSize.height * scale
                drawableView.frame = CGRect(
                    x: (size.width - dw) / 2,
                    y: (size.height - dh) / 2,
                    width: dw, height: dh)
            } else {
                drawableView.frame = CGRect(origin: .zero, size: size)
                // Decoded size not known yet: retry until it
                // is (bounded), instead of staying letterboxed.
                if fillRetryCount < 10 {
                    fillRetryCount += 1
                    appliedAspect = nil
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.6) { [weak self] in
                        self?.applyAspect()
                    }
                }
            }
        }
    }
    func audioTracks() -> [PlayerTrack] {
        player.audioTracks.enumerated().map {
            PlayerTrack(id: $0.offset, name: $0.element.trackName)
        }
    }
    func subtitleTracks() -> [PlayerTrack] {
        player.textTracks.enumerated().map {
            PlayerTrack(id: $0.offset, name: $0.element.trackName)
        }
    }
    func selectAudioTrack(_ id: Int) {
        player.selectTrack(at: id, type: .audio)
    }
    func selectSubtitleTrack(_ id: Int) {
        if id < 0 {
            player.deselectAllTextTracks()
        } else {
            player.selectTrack(at: id, type: .text)
        }
    }
    func teardown() {
        pendingPlay = false
        relayouts.cancel()
        player.delegate = nil
        player.drawable = nil
        // Detach vmem callbacks so no new vout picks them
        // up; a vout that already copied them may still
        // call into the tap until it closes, so the tap's
        // opaque retain is released only after stop()
        // returns (below), never here.
        let installation = vmem
        vmem = nil
        installation?.uninstall()
        // libVLC stop() joins its input/vout threads and can
        // block for seconds on a network stream; doing it on
        // the main thread froze the whole UI on every kernel
        // switch (v1.8.29 report). Detach first, stop behind.
        let stopping = player
        DispatchQueue.global(qos: .userInitiated).async {
            stopping.stop()
            guard let installation else { return }
            // stop() returning does not prove the vout
            // thread exited: releasing the tap's opaque
            // retain here while a late lock/display was
            // still in flight is a use-after-free (VLC VR
            //闪退 on kernel/VR switch). The format cleanup
            // callback is the actual "vout closed" signal;
            // wait for it (bounded). Without format
            // callbacks there is no signal, so take a grace
            // delay after stop instead. On timeout, leak
            // the tap shell deliberately — a few hundred
            // bytes beats a crash, and invalidate() has
            // already freed its buffers/pool.
            let tap = installation.tap
            if tap.cleanupSignalAvailable {
                let deadline = Date().addingTimeInterval(2)
                while !tap.voutClosedOrNeverOpened,
                      Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                // Capture before invalidate(): it clears
                // voutActive itself, which would make the
                // check below always pass.
                let voutClosed = tap.voutClosedOrNeverOpened
                tap.invalidate()
                if voutClosed {
                    installation.releaseOpaque()
                } else {
                    AppLog.log(
                        "VLC VR tap: vout cleanup not "
                            + "observed after stop; "
                            + "tap retained to avoid UAF",
                        category: "player")
                }
            } else {
                Thread.sleep(forTimeInterval: 0.5)
                tap.invalidate()
                installation.releaseOpaque()
            }
        }
    }
}

/// VLC drawable that reports layout changes so crop/stretch
/// ratios track rotation and split-view resizing.
final class VLCVideoView: UIView {
    var onLayout: (() -> Void)?
    /// Fired when the view enters a window, so a deferred
    /// VLC play() (pendingPlay) can start with a live drawable.
    var onWindow: (() -> Void)?
    private var lastSize: CGSize = .zero
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onWindow?() }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastSize {
            lastSize = bounds.size
            onLayout?()
        }
    }
}
