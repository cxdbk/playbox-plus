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
