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
