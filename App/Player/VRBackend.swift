import CoreVideo
import Darwin
import UIKit

/// VR-only backend (rPlayer route, batch 1): own FFmpeg
/// demux + VideoToolbox hardware decode, NV12 frames
/// zero-copy into PanoramaView's Metal shader, audio-clock
/// sync via AVAudioEngine. Normal playback never uses it;
/// the controller creates it only while panorama mode is on
/// and falls back to the original kernel if it errors.
final class VRBackend: PlayerBackend, PanoramaFrameProviding {
    private let player = PBVRFFmpegPlayer()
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
    func seek(to seconds: Double) { player.seek(to: seconds) }
    func setRate(_ rate: Float) { player.setRate(rate) }
    /// Presentation tier from PanoramaView (60 for
    /// >40fps sources, 30 otherwise, 20 thermal):
    /// post-decode thinning follows it, so a 59fps
    /// source is not queued in full for a 30fps tier.
    /// Sequence of the frame last vended (recycled
    /// buffer objects are indistinguishable by identity).
    var frameSequence: Int64 { player.currentFrameSequence }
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
            AppLog.log(
                "VR pipeline fps decoded="
                + "\(Int(Double(decoded - lastDecoded) / dt)) "
                + "dropped=\(player.framesDropped) "
                + "presentTier=\(player.presentFPS) "
                + "cap=\(player.scaleCapWidth) "
                + "hw=\(player.hardwareDecoded) "
                + "syncLag="
                + "\(String(format: "%.2f", syncLag))s "
                + "skipNonRef=\(player.catchupSkipActive) "
                + "queued=\(player.queuedFrameCount) "
                + "t=\(Int(player.currentTime))s "
                + "audioAhead="
                + "\(String(format: "%.2f", player.audioAheadSeconds))s "
                + "audioUnderruns=\(player.audioUnderruns) "
                + "pktQueue=\(player.videoPacketQueueBytes / 1024)KB "
                + "footprint=\(Self.footprintMB())MB",
                category: "player")
            lastFrameLogAt = now
            lastDecoded = decoded
        }
        // Quality-tier notice (budget estimate / thermal
        // or memory downgrade): log once per change so a
        // device log shows why width changed, if it did.
        if let notice = player.qualityNotice,
           notice != lastQualityNotice {
            lastQualityNotice = notice
            AppLog.log("VR pipeline quality: \(notice)",
                       category: "player")
        }
        return frame
    }
}
