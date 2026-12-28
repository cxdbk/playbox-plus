import CoreVideo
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

    var view: UIView { blankView }
    var currentTime: Double { player.currentTime }
    var duration: Double { player.duration }
    var isPlaying: Bool { player.isPlaying }
    var isBuffering: Bool { player.isBuffering }
    var bufferedFraction: Double { 0 }
    var errorText: String? { player.errorText }
    var hasVideoOutput: Bool { player.hasVideoOutput }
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
        blankView.backgroundColor = .black
        player.load(url, headers: headers, startAt: startAt)
    }
    func play() { player.play() }
    func pause() { player.pause() }
    func seek(to seconds: Double) { player.seek(to: seconds) }
    func setRate(_ rate: Float) { player.setRate(rate) }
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
        player.nextPanoramaFrame()
    }
}
