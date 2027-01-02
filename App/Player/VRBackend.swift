import CoreVideo
import Darwin
import UIKit

/// VR pipeline backend (rPlayer route): own FFmpeg
/// demux + VideoToolbox hardware decode, NV12/P010
/// frames zero-copy into PanoramaView's Metal
/// shader, audio-clock sync via AVAudioEngine.
/// Serves panorama mode AND normal mode for
/// >=6144-wide sources (flat rendering — the three
/// kernels' VOs black-screen on 8K P010); falls
/// back to the original kernel if it errors.
///
/// Sustained-decode monitor: two consecutive 5s
/// windows decoding below 60% of the expected rate
/// (min(source, tier)) WITH sync lag > 1.6s — or
/// below 35% regardless of lag (decoded collapse;
/// lag reads small when the clock froze with the
/// picture) — auto-downgrade one width tier (cap
/// 4096, then 3072). Footprint alone never
/// downgrades: 1.8.293 device log shows every
/// pipeline rebuild's first window at 878-950MB
/// (normal 8K P010 residency, ~3.1GB available)
/// with healthy decoded 23-27/s and syncLag ~0,
/// and the old first-window >850MB rule capped
/// 4096 every time — post-decode transfer then
/// RAISED footprint to ~1000MB, syncLag to
/// 0.32-0.41s, clockCorr to ~0.97 and dropped
/// up: the downgrade was the judder. Width cap
/// does not reduce VT decode cost at all; it
/// only breaks zero-copy. Memory pressure has
/// its own warning path.
/// Decoded ~28/s at tier30 on a 59.94 source with
/// 0.5-0.8s lag is stable降帧 success (skip_nonref
/// + clock correction), not a downgrade trigger:
/// the old 75%/0.5s thresholds fired on resync
/// windows, and the 4096 cap's per-frame transfer
/// then decoded even slower (7-16/s, present
/// 5-20fps in the 2026-12-31 log) — a second
/// self-exciting loop. Downgrade is a last resort
/// for collapse, aligned with the resync lag
/// bound. Pure, unit-tested.
struct VRDecodeWindowMonitor {
    private(set) var strikes = 0
    private(set) var windowsSeen = 0
    mutating func record(decodedFPS: Double,
                         sourceFPS: Double,
                         tier: Int,
                         syncLag: Double,
                         footprintMB: Int = 0) -> Bool {
        let expected = min(
            sourceFPS > 0 ? sourceFPS : Double(tier),
            tier > 0 ? Double(tier) : sourceFPS)
        guard expected > 0 else { return false }
        windowsSeen += 1
        _ = footprintMB // logged by caller; see above
        // Decoded collapse strikes regardless of
        // syncLag: below 35% of tier the picture
        // is effectively frozen, and lag can read
        // small precisely because the audio clock
        // froze with it (t=0 shape) — requiring
        // lag > 1.6 there never downgrades.
        // 1.8.295: width cap never cuts VT decode
        // cost, it only breaks zero-copy, so a
        // merely-below-tier rate (28/s at tier60)
        // must not downgrade. Collapse only.
        _ = syncLag
        if decodedFPS < expected * 0.35 {
            strikes += 1
        } else {
            strikes = 0
        }
        if strikes >= 2 {
            strikes = 0
            return true
        }
        return false
    }
}
final class VRBackend: PlayerBackend, PanoramaFrameProviding {
    private let player = PBVRFFmpegPlayer()
    /// Opaque black backing view. The picture is
    /// PanoramaView's Metal layer (360 or flat)
    /// above it; PlayerView orders incoming kernels
    /// above this view during a switch so it never
    /// covers a presenting VO.
    private let blankView = UIView()
    private var lastBytes: Int64 = 0
    private var lastBytesAt = Date()
    private var speed: Double = 0
    private var loggedFirstFrame = false
    private var lastFrameLogAt = Date()
    private var lastDecoded: Int64 = 0
    private var lastQualityNotice: String?
    private var lastQuality: VRQuality?
    private var didLoad = false
    private var decodeMonitor = VRDecodeWindowMonitor()
    private var seenResyncCount: Int64 = 0
    private var seenClockFreezeCount: Int64 = 0
    private var seenSeekEventCount: Int64 = 0
    /// Seek watchdog: drag time + frame sequence
    /// then; no sequence advance for 6s while
    /// playing = seek froze the pipeline, fail
    /// over to the original kernel instead of a
    /// frozen picture until the user kills it.
    private var seekWatchdogAt: Date?
    private var seekWatchdogSeq: Int64 = 0
    private var seekWatchdogFired = false

    private var memoryObserver: NSObjectProtocol?
    init() {
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication
                .didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { _ in
            AppLog.log(
                "VR memory warning footprint="
                + "\(Self.footprintMB())MB",
                category: "player", level: .warning)
        }
    }
    deinit {
        if let memoryObserver {
            NotificationCenter.default
                .removeObserver(memoryObserver)
        }
    }
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size
            / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(
                to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_,
                          task_flavor_t(TASK_VM_INFO),
                          $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1_048_576)
    }
    /// Jetsam headroom left for this process, in MB
    /// (os_proc_available_memory). Feeds the
    /// early-release pressure arm in
    /// PlayerController.shouldReleaseOldBackendEarly:
    /// under 300MB the outgoing backend goes before
    /// the incoming one allocates, on any switch.
    static func availableMB() -> Int {
        Int(os_proc_available_memory() / 1_048_576)
    }
    var view: UIView { blankView }
    var currentTime: Double { player.currentTime }
    var duration: Double { player.duration }
    var isPlaying: Bool { player.isPlaying }
    var isBuffering: Bool { player.isBuffering }
    var bufferedFraction: Double { 0 }
    var errorText: String? { player.errorText }
    var hasVideoOutput: Bool { player.hasVideoOutput }
    /// Stage/counters for the exportable app log
    /// (open/probe/seek/read/decode + bytes/packets):
    /// a pre-first-frame stall must name where it
    /// stalled, not just "timeout no frame".
    var diagnosticText: String { player.diagnosticText }
    var bytesRead: Int64 { player.bytesRead }
    var packetsRead: Int64 { player.packetsRead }
    var netSpeedBytesPerSecond: Double {
        let now = Date()
        let dt = now.timeIntervalSince(lastBytesAt)
        if dt >= 1 {
            speed = Double(max(0, player.bytesRead - lastBytes)) / dt
            lastBytes = player.bytesRead
            lastBytesAt = now
        }
        return speed
    }
    var videoInfo: VideoStreamInfo? {
        guard player.videoWidth > 0 else { return nil }
        return VideoStreamInfo(
            width: Int(player.videoWidth),
            height: Int(player.videoHeight),
            frameRate: player.frameRate,
            codec: player.codecName.map { name in
                switch name.lowercased() {
                case "h264": return "H.264"
                case "hevc": return "HEVC"
                case "mpeg4": return "MPEG-4"
                default: return name.uppercased()
                }
            },
            bitrate: 0)
    }

    func load(url: URL, headers: [String: String], startAt: Double) {
        // One backend, one pipeline: a duplicate load
        // (double VR entry) must not spawn a second
        // demux/decode pair resident beside the first
        // — two 8K pipelines is the ~1.2GB footprint
        // jetsam shape in the 2026-12-30 mpv VR log.
        guard !didLoad else {
            AppLog.log("VR pipeline duplicate load ignored",
                       category: "player", level: .warning)
            return
        }
        didLoad = true
        blankView.backgroundColor = .black
        let scheme = url.scheme ?? "?"
        AppLog.log(
            "VR pipeline load scheme=\(scheme) "
            + "startAt=\(Int(startAt))s",
            category: "player")
        player.load(url, headers: headers, startAt: startAt)
    }
    func play() { player.play() }
    func pause() { player.pause() }
    /// PBVR pause silences the node synchronously.
    func silenceForSwitch() { player.pause() }
    func seek(to seconds: Double) {
        AppLog.log(
            "VR seek request to=\(Int(seconds))s "
            + "from=\(Int(player.currentTime))s "
            + "seq=\(player.currentFrameSequence) "
            + "footprint=\(Self.footprintMB())MB",
            category: "player")
        seekWatchdogAt = Date()
        seekWatchdogSeq = player.currentFrameSequence
        seekWatchdogFired = false
        player.seek(to: seconds)
        // Independent watchdog: panoramaPixelBuffer may
        // stop being called when the UI freezes, so the
        // 6s check there never fired (1.8.281: seek,
        // no landed, app restarted 34s later). A
        // background timer falls back at 4s regardless.
        let seqAtSeek = seekWatchdogSeq
        DispatchQueue.global(qos: .utility)
            .asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self,
                      self.player.currentFrameSequence
                        == seqAtSeek,
                      self.player.isPlaying
                else { return }
                AppLog.log(
                    "VR seek watchdog(background): no new "
                    + "frame 4s after drag, fallback",
                    category: "player", level: .warning)
                self.player.failSeekStall()
            }
    }
    func setRate(_ rate: Float) { player.setRate(rate) }
    /// Presentation tier from PanoramaView (60 for
    /// >40fps sources, 30 otherwise, 20 thermal):
    /// post-decode thinning follows it, so a 59fps
    /// source is not queued in full for a 30fps tier.
    /// Sequence of the frame last vended (recycled
    /// buffer objects are indistinguishable by identity).
    var frameSequence: Int64 { player.currentFrameSequence }
    /// Diag logs from panoramaPixelBuffer run on
    /// the MTKView draw (main) thread; AppLog
    /// appends to file synchronously, so a 2s/5s
    /// diag write is a fixed-interval hitch in
    /// the present path. Serial utility queue
    /// keeps diag order; first-frame/seek logs
    /// stay synchronous anchors.
    private static let diagLogQueue = DispatchQueue(
        label: "playbox.vr.diaglog", qos: .utility)
    private func logDiag(_ message: String,
                         level: AppLogLevel = .info) {
        Self.diagLogQueue.async {
            AppLog.log(message, category: "player",
                       level: level)
        }
    }
    func setPresentationFPS(_ fps: Int) {
        player.setPresentationFPS(Int32(fps))
    }
    func setQuality(_ quality: VRQuality) {
        // Dedupe: syncDrawableSize re-sends quality on
        // thermal tier changes too, and the player
        // treats a forwarded call as an explicit user
        // re-choice that clears the memory-warning cap.
        guard quality != lastQuality else { return }
        lastQuality = quality
        player.setUserScaleCapWidth(
            Int32(quality.sourceCapWidth))
    }
    func setAspect(_ aspect: PlayerAspect) {}
    func audioTracks() -> [PlayerTrack] {
        zip(player.audioTrackIDs, player.audioTrackNames).map {
            PlayerTrack(id: $0.intValue, name: $1)
        }
    }
    func subtitleTracks() -> [PlayerTrack] { [] }
    func selectAudioTrack(_ id: Int) {
        player.selectAudioTrack(Int32(id))
    }
    func selectSubtitleTrack(_ id: Int) {}
    func teardown() { player.teardown() }
    func recoverVideoOutput() {}
    func relayout() {}
    func panoramaPixelBuffer() -> CVPixelBuffer? {
        // Drain resync events into the exportable
        // AppLog ([PBVR] NSLog never reaches it).
        let resyncs = player.resyncCount
        if resyncs != seenResyncCount {
            seenResyncCount = resyncs
            logDiag(
                (player.lastResyncEvent
                    ?? "VR resync event")
                + " resyncs=\(resyncs) "
                + "footprint=\(Self.footprintMB())MB",
                level: .warning)
        }
        // Clock-freeze circuit breaker events
        // (restart / wall-clock fallback) likewise
        // only exist as [PBVR] NSLog inside the
        // pipeline; drain them so the exported
        // log shows the freeze and the breaker.
        let freezes = player.clockFreezeCount
        if freezes != seenClockFreezeCount {
            seenClockFreezeCount = freezes
            logDiag(
                (player.lastClockFreezeEvent
                    ?? "VR clock freeze event")
                + " freezes=\(freezes) "
                + "footprint=\(Self.footprintMB())MB",
                level: .warning)
        }
        let seekEvents = player.seekEventCount
        if seekEvents != seenSeekEventCount {
            seenSeekEventCount = seekEvents
            logDiag(
                (player.lastSeekEvent ?? "VR seek event")
                + " footprint=\(Self.footprintMB())MB")
        }
        if let at = seekWatchdogAt, !seekWatchdogFired {
            if player.currentFrameSequence
                != seekWatchdogSeq {
                seekWatchdogAt = nil
                logDiag(
                    "VR seek landed, new frame seq="
                    + "\(player.currentFrameSequence) "
                    + "after "
                    + String(format: "%.2f",
                             Date().timeIntervalSince(at))
                    + "s")
            } else if player.isPlaying,
                      Date().timeIntervalSince(at) > 6 {
                seekWatchdogFired = true
                seekWatchdogAt = nil
                logDiag(
                    "VR seek watchdog: no new frame "
                    + "6s after drag, fallback",
                    level: .warning)
                player.failSeekStall()
            }
        }
        let frame = player.nextPanoramaFrame()
        if let frame, !loggedFirstFrame {
            loggedFirstFrame = true
            lastFrameLogAt = Date()
            lastDecoded = player.framesDecoded
            let codec = player.codecName ?? "?"
            // Actual vended format, not the assumed
            // one: OSType fourcc ('x420' P010 /
            // '420v' NV12), plane strides and depth,
            // plus the app build — a log line reading
            // bare "NV12-GPU" with no depth suffix
            // cannot come from this build (the label
            // is NV12-8V-GPU / P010-10V-GPU), so the
            // build stamp separates a stale binary or
            // an old log segment from a live fault.
            let ostype = CVPixelBufferGetPixelFormatType(
                frame)
            let planes = CVPixelBufferGetPlaneCount(frame)
            let strideY = planes > 0
                ? CVPixelBufferGetBytesPerRowOfPlane(
                    frame, 0)
                : CVPixelBufferGetBytesPerRow(frame)
            let strideUV = planes > 1
                ? CVPixelBufferGetBytesPerRowOfPlane(
                    frame, 1)
                : 0
            let depth = panoramaColorConversion(
                pixelFormat: ostype,
                matrixName: nil)?.bitDepth ?? 0
            let version = Bundle.main.infoDictionary?[
                "CFBundleShortVersionString"] as? String
                ?? "?"
            let build = Bundle.main.infoDictionary?[
                "CFBundleVersion"] as? String ?? "?"
            AppLog.log(
                "VR pipeline first frame "
                + "\(player.videoWidth)x\(player.videoHeight) "
                + "codec=\(codec) "
                + "hw=\(player.hardwareDecoded) "
                + "fps=\(player.frameRate) "
                + "ostype='\(panoramaOSTypeFourCC(ostype))' "
                + "depth=\(depth) planes=\(planes) "
                + "strideY=\(strideY) strideUV=\(strideUV) "
                + "presentTier=\(player.presentFPS) "
                + "cap=\(player.scaleCapWidth) "
                + "app=\(version)(\(build))",
                category: "player")
        } else if frame != nil,
                  Date().timeIntervalSince(lastFrameLogAt) >= 5 {
            let now = Date()
            let dt = now.timeIntervalSince(lastFrameLogAt)
            let decoded = player.framesDecoded
            // Real A/V sync error: audio clock minus
            // the PTS of the frame on screen.
            // audioAhead below is only the scheduled
            // PCM cushion (~2s by design), not sync.
            let framePTS = player.currentFramePTS
            let syncLag = framePTS >= 0
                ? player.currentTime - framePTS : -1
            let decodedFPS = Double(decoded - lastDecoded)
                / dt
            logDiag(
                "VR pipeline fps decoded="
                + "\(Int(Double(decoded - lastDecoded) / dt)) "
                + "dropped=\(player.framesDropped) "
                + "presentTier=\(player.presentFPS) "
                + "cap=\(player.scaleCapWidth) "
                + "hw=\(player.hardwareDecoded) "
                + "syncLag="
                + "\(String(format: "%.2f", syncLag))s "
                + "skipNonRef=\(player.catchupSkipActive) "
                + "clockCorr="
                + "\(String(format: "%.3f", player.clockCorrection)) "
                + "queued=\(player.queuedFrameCount) "
                + "t=\(Int(player.currentTime))s "
                + "audioAhead="
                + "\(String(format: "%.2f", player.audioAheadSeconds))s "
                + "audioUnderruns=\(player.audioUnderruns) "
                + "pktQueue=\(player.videoPacketQueueBytes / 1024)KB "
                + "footprint=\(Self.footprintMB())MB")
            lastFrameLogAt = now
            lastDecoded = decoded
            let footprint = Self.footprintMB()
            if decodeMonitor.record(
                decodedFPS: decodedFPS,
                sourceFPS: player.frameRate,
                tier: Int(player.presentFPS),
                syncLag: syncLag,
                footprintMB: footprint) {
                let cap = player.applyAutoDowngrade()
                logDiag(
                    "VR auto downgrade: decoded="
                    + "\(Int(decodedFPS))/s "
                    + "syncLag="
                    + "\(String(format: "%.2f", syncLag))s "
                    + "cap=\(cap) "
                    + "footprint=\(footprint)MB",
                    level: .warning)
            }
        }
        // Quality-tier notice (budget estimate / thermal
        // or memory downgrade): log once per change so a
        // device log shows why width changed, if it did.
        if let notice = player.qualityNotice,
           notice != lastQualityNotice {
            lastQualityNotice = notice
            logDiag("VR pipeline quality: \(notice)")
        }
        return frame
    }
}
