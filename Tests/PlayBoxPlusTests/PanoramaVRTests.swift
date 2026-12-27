import XCTest
@testable import PlayBoxPlus

/// VR 360 全景 pure maths: format cycle / UV regions,
/// yaw wrap, pitch clamp, FOV clamp, drag sensitivity and
/// the snapshot crop rect. The Metal projection itself
/// needs a GPU + real equirect material and is exercised
/// on device, not here (CI has no VR素材).
final class PanoramaVRTests: XCTestCase {

    func testLayoutCycle() {
        XCTAssertEqual(VRLayout.full.next, .sideBySide)
        XCTAssertEqual(VRLayout.sideBySide.next, .topBottom)
        XCTAssertEqual(VRLayout.topBottom.next, .full)
    }

    func testLayoutUVRects() {
        XCTAssertEqual(VRLayout.full.uvRect,
                       CGRect(x: 0, y: 0, width: 1, height: 1))
        // 左右眼360: left half is the whole panorama.
        XCTAssertEqual(VRLayout.sideBySide.uvRect,
                       CGRect(x: 0, y: 0, width: 0.5, height: 1))
        // 上下眼360: top half is the whole panorama.
        XCTAssertEqual(VRLayout.topBottom.uvRect,
                       CGRect(x: 0, y: 0, width: 1, height: 0.5))
    }

    func testYawWrapsFullCircle() {
        XCTAssertEqual(VRMath.wrappedYaw(0), 0)
        XCTAssertEqual(VRMath.wrappedYaw(.pi * 1.5),
                       -.pi / 2, accuracy: 1e-9)
        XCTAssertEqual(VRMath.wrappedYaw(-.pi * 1.5),
                       .pi / 2, accuracy: 1e-9)
        XCTAssertEqual(VRMath.wrappedYaw(.pi * 4),
                       0, accuracy: 1e-9)
    }

    func testPitchClampsShortOfPoles() {
        XCTAssertEqual(VRMath.clampedPitch(10), VRMath.maxPitch)
        XCTAssertEqual(VRMath.clampedPitch(-10), -VRMath.maxPitch)
        XCTAssertLessThan(VRMath.maxPitch, .pi / 2)
        XCTAssertEqual(VRMath.clampedPitch(0.3), 0.3)
    }

    func testFOVClamp() {
        XCTAssertEqual(VRMath.clampedFOV(1), VRMath.minFOV)
        XCTAssertEqual(VRMath.clampedFOV(999), VRMath.maxFOV)
        XCTAssertEqual(VRMath.clampedFOV(VRMath.defaultFOV),
                       VRMath.defaultFOV)
    }

    func testDragLookAround() {
        // One view-height of drag sweeps one vertical FOV.
        let right = VRMath.look(yaw: 0, pitch: 0,
                                dx: 400, dy: 0,
                                viewHeight: 400,
                                fovDegrees: 90)
        XCTAssertEqual(right.yaw, .pi / 2, accuracy: 1e-9)
        XCTAssertEqual(right.pitch, 0, accuracy: 1e-9)
        // Dragging down looks up, clamped at the pole limit.
        let down = VRMath.look(yaw: 0, pitch: 0,
                               dx: 0, dy: 4000,
                               viewHeight: 400,
                               fovDegrees: 90)
        XCTAssertEqual(down.pitch, VRMath.maxPitch,
                       accuracy: 1e-9)
        // Yaw keeps wrapping past ±180 instead of clamping.
        let wrapped = VRMath.look(yaw: 3.0, pitch: 0,
                                  dx: 400, dy: 0,
                                  viewHeight: 400,
                                  fovDegrees: 90)
        XCTAssertEqual(wrapped.yaw, 3.0 + .pi / 2 - 2 * .pi,
                       accuracy: 1e-9)
        // Narrower FOV (zoomed in) looks around slower.
        let zoomed = VRMath.look(yaw: 0, pitch: 0,
                                 dx: 400, dy: 0,
                                 viewHeight: 400,
                                 fovDegrees: 45)
        XCTAssertEqual(zoomed.yaw, .pi / 4, accuracy: 1e-9)
    }

    func testDisplayedRectCropsLetterbox() {
        // 2:1 equirect in a 400x400 fit view: bars top/bottom.
        let rect = VRMath.displayedRect(
            container: CGSize(width: 400, height: 400),
            videoSize: CGSize(width: 3840, height: 1920),
            aspect: .fit)
        XCTAssertEqual(rect, CGRect(x: 0, y: 100,
                                    width: 400, height: 200))
        // Fill covers the whole view (already clipped).
        XCTAssertEqual(
            VRMath.displayedRect(
                container: CGSize(width: 400, height: 400),
                videoSize: CGSize(width: 3840, height: 1920),
                aspect: .fill),
            CGRect(x: 0, y: 0, width: 400, height: 400))
        // Unknown size assumes canonical 2:1.
        XCTAssertEqual(
            VRMath.displayedRect(
                container: CGSize(width: 400, height: 400),
                videoSize: nil, aspect: .fit),
            CGRect(x: 0, y: 100, width: 400, height: 200))
    }

    // MARK: - Performance caps

    func testTapSizeCappedAt2048() {
        let big = panoramaTapSize(videoWidth: 3840,
                                  videoHeight: 1920)
        XCTAssertEqual(big.width, 2048)
        XCTAssertEqual(big.height, 1024)
        let small = panoramaTapSize(videoWidth: 1280,
                                    videoHeight: 640)
        XCTAssertEqual(small.width, 1280)
        XCTAssertEqual(small.height, 640)
    }

    /// VLC vmem: libvlc may display the same picture
    /// twice (paused redraw); the repeat must not
    /// over-release lockBuffer's retain (VLC VR闪退).
    func testVMemDoubleDisplayDoesNotOverRelease() {
        let tap = VLCVMemTap()
        var chroma: [CChar] = [0, 0, 0, 0]
        var width: UInt32 = 3840
        var height: UInt32 = 1920
        var pitches: [UInt32] = [9, 9, 9, 9]
        var lines: [UInt32] = [9, 9, 9, 9]
        let count = chroma.withUnsafeMutableBufferPointer {
            chromaBuffer in
            pitches.withUnsafeMutableBufferPointer {
                pitchBuffer in
                lines.withUnsafeMutableBufferPointer {
                    lineBuffer in
                    tap.setupFormat(
                        chroma: chromaBuffer.baseAddress,
                        width: &width, height: &height,
                        pitches: pitchBuffer.baseAddress,
                        lines: lineBuffer.baseAddress)
                }
            }
        }
        XCTAssertEqual(count, 3)
        // RV32, capped size, other planes cleared.
        XCTAssertEqual(chroma, [82, 86, 51, 50])
        XCTAssertEqual(width, 2048)
        XCTAssertEqual(height, 1024)
        XCTAssertEqual(Array(pitches[1...]), [0, 0, 0])
        XCTAssertEqual(Array(lines[1...]), [0, 0, 0])
        var planes: [UnsafeMutableRawPointer?] =
            [nil, nil, nil, nil]
        let picture = planes.withUnsafeMutableBufferPointer {
            tap.lockBuffer(planes: $0.baseAddress)
        }
        XCTAssertNotNil(picture)
        XCTAssertNotNil(planes[0])
        XCTAssertNil(planes[1])
        tap.unlockBuffer(picture: picture)
        tap.display(picture: picture)
        XCTAssertTrue(tap.hasFrame)
        // Repeat display/unlock of the retired picture:
        // no-ops, no over-release, frame stays.
        tap.display(picture: picture)
        tap.unlockBuffer(picture: picture)
        XCTAssertTrue(tap.hasFrame)
        tap.invalidate()
        XCTAssertFalse(tap.hasFrame)
    }

    func testDrawableSizeCappedForIPad() {
        // iPad Pro 11" landscape native: 2388×1668.
        let size = panoramaDrawableSize(
            bounds: CGSize(width: 1194, height: 834),
            scale: 2)
        XCTAssertEqual(size.width, 1920, accuracy: 1)
        XCTAssertLessThan(size.height, 1400)
        // Phone native stays under the cap, untouched.
        let phone = panoramaDrawableSize(
            bounds: CGSize(width: 852, height: 393),
            scale: 3)
        XCTAssertEqual(phone.width, 1920, accuracy: 1)
        let small = panoramaDrawableSize(
            bounds: CGSize(width: 400, height: 300),
            scale: 2)
        XCTAssertEqual(small, CGSize(width: 800, height: 600))
        // Degenerate bounds never bake a drawable.
        XCTAssertEqual(panoramaDrawableSize(
            bounds: .zero, scale: 2), .zero)
    }

    // MARK: - Frame-capture failure fallback

    func testFallbackAutoSwitchesOnceFromVLCMpv() {
        for kernel in [PlayerKernel.vlc, .mpv] {
            XCTAssertEqual(
                VRFrameFallback.action(
                    kernel: kernel,
                    alreadyAutoSwitched: false,
                    isSwitchingKernel: false),
                .autoSwitchToSystem)
            // Second failure must not loop kernels.
            XCTAssertEqual(
                VRFrameFallback.action(
                    kernel: kernel,
                    alreadyAutoSwitched: true,
                    isSwitchingKernel: false),
                .showOriginal)
            // Never pile onto an in-flight switch.
            XCTAssertEqual(
                VRFrameFallback.action(
                    kernel: kernel,
                    alreadyAutoSwitched: false,
                    isSwitchingKernel: true),
                .showOriginal)
        }
        // System kernel already vends frames; failure
        // there keeps the original picture + prompt.
        XCTAssertEqual(
            VRFrameFallback.action(
                kernel: .system,
                alreadyAutoSwitched: false,
                isSwitchingKernel: false),
            .showOriginal)
    }

    func testNearlyBlackDetection() {
        let pixels = 10_000
        // Uniform black = failed GPU-surface capture.
        XCTAssertTrue(VRMath.isNearlyBlack(
            bgra: [UInt8](repeating: 0, count: pixels * 4),
            pixelCount: pixels))
        // Faint uniform capture noise still counts black
        // (the old any-pixel->1 test called this "live").
        var noisy = [UInt8](repeating: 2, count: pixels * 4)
        for i in stride(from: 3, to: noisy.count, by: 4) {
            noisy[i] = 255
        }
        XCTAssertTrue(VRMath.isNearlyBlack(
            bgra: noisy, pixelCount: pixels))
        // A real dark scene with highlights is not black.
        var scene = [UInt8](repeating: 0, count: pixels * 4)
        for i in stride(from: 0, to: pixels / 10, by: 1) {
            scene[i * 4] = 200
            scene[i * 4 + 1] = 180
            scene[i * 4 + 2] = 160
            scene[i * 4 + 3] = 255
        }
        XCTAssertFalse(VRMath.isNearlyBlack(
            bgra: scene, pixelCount: pixels))
        // Normal bright frame.
        XCTAssertFalse(VRMath.isNearlyBlack(
            bgra: [UInt8](repeating: 128, count: pixels * 4),
            pixelCount: pixels))
        // Degenerate input never reports black.
        XCTAssertFalse(VRMath.isNearlyBlack(
            bgra: [], pixelCount: 0))
    }
}
