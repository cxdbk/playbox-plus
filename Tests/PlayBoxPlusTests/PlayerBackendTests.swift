import XCTest
@testable import PlayBoxPlus

/// VLC black-screen rule: a decoded video size with
/// no vout is not picture. Counting it as output
/// disarmed the no-picture watchdog on downloaded
/// files (audio advancing, black screen forever).
final class VLCVideoOutputTests: XCTestCase {
    private let size = CGSize(width: 1920, height: 1080)

    func testSizeWithoutVideoOutIsNotPicture() {
        XCTAssertFalse(VLCBackend.hasVideoOutput(
            hasVideoOut: false, videoSize: size,
            vmemHasFrame: nil))
    }

    func testVideoOutWithSizeIsPicture() {
        XCTAssertTrue(VLCBackend.hasVideoOutput(
            hasVideoOut: true, videoSize: size,
            vmemHasFrame: nil))
    }

    func testVideoOutWithoutSizeIsNotPicture() {
        XCTAssertFalse(VLCBackend.hasVideoOutput(
            hasVideoOut: true, videoSize: .zero,
            vmemHasFrame: nil))
    }

    func testVmemFrameIsPicture() {
        XCTAssertTrue(VLCBackend.hasVideoOutput(
            hasVideoOut: false, videoSize: .zero,
            vmemHasFrame: true))
        XCTAssertFalse(VLCBackend.hasVideoOutput(
            hasVideoOut: false, videoSize: size,
            vmemHasFrame: false))
    }
}

/// VLC caching by scheme (1.8.222): local
/// files get no network buffer (first frame
/// / seek not delayed 1.5s), network streams
/// keep 1500ms.
final class VLCNetworkCachingTests: XCTestCase {
    func testLocalFileCachingIsZero() {
        XCTAssertEqual(
            VLCBackend.networkCaching(
                for: URL(fileURLWithPath: "/tmp/a.mkv")),
            0)
        XCTAssertEqual(
            VLCBackend.networkCaching(
                for: URL(string: "file:///tmp/a.mkv")!),
            0)
    }

    func testNetworkCachingStays1500() {
        for raw in ["https://example.com/a.mkv",
                    "http://127.0.0.1:8080/stream",
                    "rtsp://example.com/live"] {
            XCTAssertEqual(
                VLCBackend.networkCaching(
                    for: URL(string: raw)!),
                1500, raw)
        }
    }
}

/// mpv normal (non-VR) playback smoothness: gpu-next
/// desktop defaults (lanczos + HDR peak compute at 3x
/// drawable) made normal mpv卡 while VLC stayed smooth.
/// The normal option list must stay cheap, and tap-only
/// options must never leak into it.
final class MPVNormalPlaybackTests: XCTestCase {
    private var options: [String: String] {
        Dictionary(uniqueKeysWithValues:
            MPVBackend.normalPlaybackOptions)
    }

    func testCheapScalingAndNoHDRPeakCompute() {
        XCTAssertEqual(options["scale"], "bilinear")
        XCTAssertEqual(options["cscale"], "bilinear")
        XCTAssertEqual(options["dscale"], "bilinear")
        XCTAssertEqual(options["sigmoid-upscaling"], "no")
        XCTAssertEqual(options["correct-downscaling"], "no")
        XCTAssertEqual(options["linear-downscaling"], "no")
        XCTAssertEqual(options["hdr-compute-peak"], "no")
    }

    func testFramedropDropsNonrefAtDecoder() {
        XCTAssertEqual(options["framedrop"], "decoder+vo")
        XCTAssertEqual(options["vd-lavc-framedrop"], "nonref")
    }

    func testAudioSyncNoInterpolation() {
        XCTAssertEqual(options["video-sync"], "audio")
        XCTAssertEqual(options["interpolation"], "no")
    }

    func testNetworkCacheAboveSharedVRCap() {
        // cache=yes: demuxer-max-bytes is the real bound
        // (cache-secs overrides readahead), so normal
        // playback raises it over the shared 64MiB.
        XCTAssertEqual(options["demuxer-max-bytes"], "128MiB")
        XCTAssertEqual(options["cache-pause-wait"], "2")
    }

    func testNoTapOptionsLeakIntoNormal() {
        for tapOnly in ["vo", "profile", "video-timing-offset",
                        "video-latency-hacks", "osc",
                        "osd-level", "sid",
                        "demuxer-readahead-secs",
                        "hwdec", "hwdec-image-format"] {
            XCTAssertNil(options[tapOnly], tapOnly)
        }
    }

    func testDrawableScaleCappedAt2xForNormalOnly() {
        XCTAssertEqual(
            MPVMetalView.drawableScale(native: 3, capped: true),
            2)
        XCTAssertEqual(
            MPVMetalView.drawableScale(native: 2, capped: true),
            2)
        XCTAssertEqual(
            MPVMetalView.drawableScale(native: 3, capped: false),
            3)
    }
}
