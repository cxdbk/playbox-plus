import XCTest
@testable import PlayBoxPlus

/// VR batch 1 (rPlayer route): the dedicated FFmpeg pipeline
/// must demux + decode the bundled sample and vend a real
/// NV12 frame, not just compile.
final class VRFFmpegPipelineTests: XCTestCase {
    func testPipelineVendsFrameFromBundledSample() throws {
        let url = try XCTUnwrap(Bundle.main.url(
            forResource: "uitest-sample", withExtension: "mp4"))
        let backend = VRBackend()
        backend.load(url: url, headers: [:], startAt: 0)
        defer { backend.teardown() }
        let deadline = Date().addingTimeInterval(20)
        var frame: CVPixelBuffer?
        while Date() < deadline {
            if let error = backend.errorText {
                XCTFail("VR pipeline error: \(error)")
                return
            }
            frame = backend.panoramaPixelBuffer()
            if frame != nil, backend.duration > 0 { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let buffer = try XCTUnwrap(frame, "no VR frame vended")
        XCTAssertGreaterThan(CVPixelBufferGetWidth(buffer), 0)
        XCTAssertGreaterThan(CVPixelBufferGetHeight(buffer), 0)
        XCTAssertGreaterThan(backend.duration, 0)
        XCTAssertTrue(backend.hasVideoOutput)
        XCTAssertNotNil(backend.videoInfo)
    }
}
