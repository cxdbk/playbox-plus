import Foundation
import Libmpv
import Metal
import UIKit

/// libmpv backend (MPVKit binary package, LGPL build).
/// Rendering: mpv gpu-next over Vulkan/MoltenVK into a CAMetalLayer,
/// hardware decode via VideoToolbox. Control goes through the mpv
/// client API (properties + commands), polled by PlayerController.
final class MPVBackend: PlayerBackend {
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

    init() {
        metalLayer = metalView.metalLayer
        metalView.frame = UIScreen.main.bounds
        metalView.syncDrawableSize()
        metalView.onWindow = { [weak self] in
            self?.flushPendingLoad()
        }
        metalView.onLayout = { [weak self] in
            self?.relayout()
        }
        Self.lifecycleQueue.async { [weak self] in
            self?.setup()
        }
    }

    var hasVideoOutput: Bool {
        getFlag("vo-configured") && getDouble("dwidth") > 0
    }

    /// Top-left video parameters for the mpv kernel.
    var videoInfo: VideoStreamInfo? {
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

    func recoverVideoOutput() { relayout() }

    func relayout() {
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
        // Hand mpv the metal layer to render into (wid option).
        // The view was framed + drawable-sized on main in
        // init(): a 0x0 drawable made VO init fail on device.
        var layerPointer = Unmanaged.passUnretained(metalLayer)
            .toOpaque()
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerPointer)
        setOption(handle, "vo", "gpu-next")
        setOption(handle, "gpu-api", "vulkan")
        setOption(handle, "gpu-context", "moltenvk")
        setOption(handle, "hwdec", "videotoolbox")
        // iOS has no coreaudio AO; without this mpv can fail
        // audio init and abort playback on some files.
        setOption(handle, "ao", "avfoundation,audiounit")
        setOption(handle, "force-window", "yes")
        setOption(handle, "keep-open", "yes")
        setOption(handle, "video-rotate", "no")
        setOption(handle, "subs-match-os-language", "yes")
        setOption(handle, "subs-fallback", "yes")
        setOption(handle, "cache", "yes")
        setOption(handle, "demuxer-max-bytes", "64MiB")
        if mpv_initialize(handle) < 0 {
            mpv_terminate_destroy(handle)
            DispatchQueue.main.async {
                self.errorText = "mpv 内核初始化失败"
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

    private func setOption(_ handle: OpaquePointer,
                           _ name: String, _ value: String) {
        mpv_set_option_string(handle, name, value)
    }

    private var handle: OpaquePointer? {
        handleLock.lock()
        defer { handleLock.unlock() }
        return mpv
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        // Same window guard as VLC: activate() loads before
        // SwiftUI swaps this view into the hierarchy, and mpv
        // opening its VO against a layer with no window /
        // stale drawable is the leading suspect for the
        // on-device mpv failures. Defer loadfile to didMoveToWindow.
        if metalView.window == nil || handle == nil {
            pendingLoad = (url, headers, startAt)
            return
        }
        performLoad(url: url, headers: headers, startAt: startAt)
    }

    private func flushPendingLoad() {
        guard handle != nil, metalView.window != nil,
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
                    }
                default:
                    break
                }
            }
        }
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

    func play() { setFlag("pause", false) }
    func pause() { setFlag("pause", true) }
    func seek(to seconds: Double) {
        command(["seek", String(seconds), "absolute"])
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
        guard let mpv = handle else { return 0 }
        var value = Double()
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
        return value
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

/// UIView backed by a CAMetalLayer for mpv's MoltenVK rendering.
final class MPVMetalView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onWindow: (() -> Void)?
    var onLayout: (() -> Void)?
    private var lastSize: CGSize = .zero

    func syncDrawableSize() {
        let scale = UIScreen.main.nativeScale
        metalLayer.contentsScale = scale
        let size = bounds.size.width > 0
            ? bounds.size : UIScreen.main.bounds.size
        metalLayer.drawableSize = CGSize(
            width: size.width * scale, height: size.height * scale)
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
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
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
