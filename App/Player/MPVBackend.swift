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
    var view: UIView { metalView }
    private var mpv: OpaquePointer?
    private let queue = DispatchQueue(label: "playbox.mpv",
                                      qos: .userInitiated)
    private(set) var errorText: String?
    private var pendingStart: Double = 0
    private var loaded = false

    init() {
        setup()
    }

    private func setup() {
        guard let handle = mpv_create() else {
            errorText = "mpv 内核初始化失败"
            return
        }
        mpv = handle
        mpv_request_log_messages(handle, "no")
        // Hand mpv the metal layer to render into (wid option).
        var layerPointer = Unmanaged.passUnretained(metalView.metalLayer)
            .toOpaque()
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &layerPointer)
        setOption("vo", "gpu-next")
        setOption("gpu-api", "vulkan")
        setOption("gpu-context", "moltenvk")
        setOption("hwdec", "videotoolbox")
        setOption("video-rotate", "no")
        setOption("subs-match-os-language", "yes")
        setOption("subs-fallback", "yes")
        setOption("cache", "yes")
        setOption("demuxer-max-bytes", "64MiB")
        if mpv_initialize(handle) < 0 {
            errorText = "mpv 内核初始化失败"
            return
        }
        mpv_set_wakeup_callback(handle, { ctx in
            guard let ctx else { return }
            let backend = Unmanaged<MPVBackend>.fromOpaque(ctx)
                .takeUnretainedValue()
            backend.readEvents()
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private func setOption(_ name: String, _ value: String) {
        guard let mpv else { return }
        mpv_set_option_string(mpv, name, value)
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        pendingStart = startAt
        if !headers.isEmpty {
            let joined = headers
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ",")
            setOption("http-header-fields", joined)
            if let ua = headers["User-Agent"] {
                setOption("user-agent", ua)
            }
        }
        command(["loadfile", url.absoluteString, "replace"])
        loaded = true
    }

    private func readEvents() {
        queue.async { [weak self] in
            guard let self, let mpv = self.mpv else { return }
            while true {
                guard let event = mpv_wait_event(mpv, 0),
                      event.pointee.event_id != MPV_EVENT_NONE
                else { break }
                switch event.pointee.event_id {
                case MPV_EVENT_END_FILE:
                    if let data = event.pointee.data {
                        let end = data.assumingMemoryBound(
                            to: mpv_event_end_file.self).pointee
                        if end.reason == MPV_END_FILE_REASON_ERROR {
                            DispatchQueue.main.async {
                                self.errorText =
                                    "mpv 内核播放失败（文件损坏或网络中断）"
                            }
                        }
                    }
                case MPV_EVENT_FILE_LOADED:
                    DispatchQueue.main.async {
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

    func play() { setFlag("pause", false) }
    func pause() { setFlag("pause", true) }
    func seek(to seconds: Double) {
        command(["seek", String(seconds), "absolute"])
    }
    func setRate(_ rate: Float) {
        setDouble("speed", Double(rate))
    }
    func setAspect(_ aspect: PlayerAspect) {
        switch aspect {
        case .fit:
            setOption("video-aspect-override", "no")
            setDouble("panscan", 0)
        case .fill:
            setOption("video-aspect-override", "no")
            setDouble("panscan", 1)
        case .stretch:
            let size = UIScreen.main.bounds.size
            setOption("video-aspect-override",
                      "\(size.width / max(size.height, 1))")
            setDouble("panscan", 0)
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
        guard let mpv else { return }
        self.mpv = nil
        command(on: mpv, ["quit"])
        mpv_terminate_destroy(mpv)
    }

    // MARK: mpv helpers

    private func command(_ args: [String]) {
        guard let mpv else { return }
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
        guard let mpv else { return 0 }
        var value = Double()
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
        return value
    }
    private func setDouble(_ name: String, _ value: Double) {
        guard let mpv else { return }
        var value = value
        mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &value)
    }
    private func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var value = Int64()
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &value)
        return value > 0
    }
    private func setFlag(_ name: String, _ flag: Bool) {
        guard let mpv else { return }
        var value: Int64 = flag ? 1 : 0
        mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &value)
    }
    private func getString(_ name: String) -> String? {
        guard let mpv,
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

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.contentsScale = UIScreen.main.nativeScale
    }
    required init?(coder: NSCoder) { fatalError("init(coder:)") }
}
