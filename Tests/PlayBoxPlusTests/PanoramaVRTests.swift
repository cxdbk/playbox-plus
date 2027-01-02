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
        // Adaptive mpv levels pass their own cap.
        let wide = panoramaTapSize(videoWidth: 3840,
                                   videoHeight: 1920,
                                   maxWidth: 2560)
        XCTAssertEqual(wide.width, 2560)
        XCTAssertEqual(wide.height, 1280)
        let narrow = panoramaTapSize(videoWidth: 3840,
                                     videoHeight: 1920,
                                     maxWidth: 1600)
        XCTAssertEqual(narrow.width, 1600)
        XCTAssertEqual(narrow.height, 800)
    }

    /// Adaptive mpv tap width: earn 2560 only with
    /// headroom, drop a level when the SW render eats
    /// the frame budget, never upscale past the source.
    func testAdaptiveTapLevel() {
        let levels = [1600, 2048, 2560]
        // Slow render at 30fps: step down.
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0.040, sourceFPS: 30,
                             sourceWidth: 3840), 0)
        // Fast render, wider source: step up.
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0.005, sourceFPS: 30,
                             sourceWidth: 3840), 2)
        // Fast render but source no wider than the level:
        // stay (no upscale gain).
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0.005, sourceFPS: 30,
                             sourceWidth: 2048), 1)
        // Mid cost: stay. 60fps halves the budget, so a
        // 20ms render that is fine at 30fps steps down.
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0.020, sourceFPS: 30,
                             sourceWidth: 3840), 1)
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0.020, sourceFPS: 60,
                             sourceWidth: 3840), 0)
        // Bounds and no measurement yet.
        XCTAssertEqual(
            panoramaTapLevel(current: 0, levels: levels,
                             renderCost: 0.040, sourceFPS: 30,
                             sourceWidth: 3840), 0)
        XCTAssertEqual(
            panoramaTapLevel(current: 2, levels: levels,
                             renderCost: 0.005, sourceFPS: 30,
                             sourceWidth: 3840), 2)
        XCTAssertEqual(
            panoramaTapLevel(current: 1, levels: levels,
                             renderCost: 0, sourceFPS: 30,
                             sourceWidth: 3840), 1)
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
        // VLC vmem cap is 960 since v1.8.162
        // (1280 still crashed/heated on device).
        XCTAssertEqual(width, 960)
        XCTAssertEqual(height, 480)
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

    /// VLC vmem scratch path: lock after cleanup /
    /// invalidate (late vout thread) must still return a
    /// real plane libvlc can write through, but the
    /// scratch frame must never be published — the old
    /// fallback overwrote `latest` itself (闪屏).
    /// Cleanup must also retire a stranded locked
    /// picture without leaving it locked or crashing on
    /// a late display/unlock.
    func testVMemScratchAndCleanupRetirement() {
        let tap = VLCVMemTap()
        XCTAssertTrue(tap.voutClosedOrNeverOpened)
        var chroma: [CChar] = [0, 0, 0, 0]
        var width: UInt32 = 3840
        var height: UInt32 = 1920
        var pitches: [UInt32] = [0, 0, 0, 0]
        var lines: [UInt32] = [0, 0, 0, 0]
        _ = chroma.withUnsafeMutableBufferPointer {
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
        XCTAssertFalse(tap.voutClosedOrNeverOpened)
        var planes: [UnsafeMutableRawPointer?] =
            [nil, nil, nil, nil]
        // Stranded picture: locked, never unlocked or
        // displayed, then the vout closes.
        let stranded = planes.withUnsafeMutableBufferPointer {
            tap.lockBuffer(planes: $0.baseAddress)
        }
        XCTAssertNotNil(stranded)
        XCTAssertNotNil(planes[0])
        tap.cleanup()
        XCTAssertTrue(tap.voutClosedOrNeverOpened)
        // Late callbacks for the retired picture: no-ops.
        tap.unlockBuffer(picture: stranded)
        tap.display(picture: stranded)
        XCTAssertFalse(tap.hasFrame)
        // Late lock after cleanup: scratch plane, and
        // displaying it publishes nothing.
        let scratch = planes.withUnsafeMutableBufferPointer {
            tap.lockBuffer(planes: $0.baseAddress)
        }
        XCTAssertNotNil(scratch)
        XCTAssertNotNil(planes[0])
        tap.unlockBuffer(picture: scratch)
        tap.display(picture: scratch)
        XCTAssertFalse(tap.hasFrame)
        // Same after invalidate.
        tap.invalidate()
        let late = planes.withUnsafeMutableBufferPointer {
            tap.lockBuffer(planes: $0.baseAddress)
        }
        XCTAssertNotNil(late)
        XCTAssertNotNil(planes[0])
        tap.display(picture: late)
        XCTAssertFalse(tap.hasFrame)
    }

    func testPanoramaColorConversionFormats() {
        // P010 limited BT.2020 (8K60 HEVC): black and
        // white code values must land on 0 and 1 — the
        // old fixed full-range 709 8-bit shader turned
        // this into a green/purple mosaic.
        let p010 = panoramaColorConversion(
            pixelFormat:
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            matrixName: "ITU_R_2020")
        XCTAssertEqual(p010?.bitDepth, 10)
        XCTAssertEqual(p010?.fullRange, false)
        func rgb(_ c: PanoramaColorConversion,
                 _ y: Float, _ u: Float, _ v: Float)
            -> (Float, Float, Float) {
            (c.rowR.x * y + c.rowR.y * u + c.rowR.z * v
                + c.rowR.w,
             c.rowG.x * y + c.rowG.y * u + c.rowG.z * v
                + c.rowG.w,
             c.rowB.x * y + c.rowB.y * u + c.rowB.z * v
                + c.rowB.w)
        }
        let black = rgb(p010!, 64.0 / 1023, 512.0 / 1023,
                        512.0 / 1023)
        XCTAssertEqual(black.0, 0, accuracy: 0.01)
        XCTAssertEqual(black.1, 0, accuracy: 0.01)
        XCTAssertEqual(black.2, 0, accuracy: 0.01)
        let white = rgb(p010!, 940.0 / 1023, 512.0 / 1023,
                        512.0 / 1023)
        XCTAssertEqual(white.0, 1, accuracy: 0.01)
        XCTAssertEqual(white.1, 1, accuracy: 0.01)
        XCTAssertEqual(white.2, 1, accuracy: 0.01)
        // 8-bit full-range NV12 stays full-range.
        let nv12 = panoramaColorConversion(
            pixelFormat:
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            matrixName: "ITU_R_709_2")
        XCTAssertEqual(nv12?.bitDepth, 8)
        XCTAssertEqual(nv12?.fullRange, true)
        let grey = rgb(nv12!, 0.5, 128.0 / 255, 128.0 / 255)
        XCTAssertEqual(grey.0, 0.5, accuracy: 0.01)
        // Unknown biplanar layout: refuse, never guess.
        XCTAssertNil(panoramaColorConversion(
            pixelFormat: kCVPixelFormatType_32BGRA,
            matrixName: nil))
        // Labels always carry depth+range: a bare
        // "NV12-GPU" log line predates negotiation.
        XCTAssertEqual(p010?.label, "P010-10V")
        XCTAssertEqual(nv12?.label, "NV12-8F")
    }

    func testGamutAndTransferNegotiation() {
        let hdr = panoramaColorConversion(
            pixelFormat:
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            matrixName: "ITU_R_2020",
            primariesName: "ITU_R_2020",
            transferName: "SMPTE_ST_2084_PQ")
        XCTAssertEqual(hdr?.transfer, 1)
        // 2020->709 fold changes rows vs no-gamut.
        let plain = panoramaColorConversion(
            pixelFormat:
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            matrixName: "ITU_R_2020")
        XCTAssertNotEqual(hdr?.rowR, plain?.rowR)
        XCTAssertEqual(plain?.transfer, 0)
    }

    func testOSTypeFourCCAndPresentTier() {
        XCTAssertEqual(
            panoramaOSTypeFourCC(
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
            "x420")
        XCTAssertEqual(
            panoramaOSTypeFourCC(
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            "420v")
        XCTAssertEqual(
            panoramaOSTypeFourCC(
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
            "420f")
        // 59.94 source, cool device: 60 tier.
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal), 60)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .fair), 60)
        // Serious (routine on iPhone) sheds 60 -> 30
        // only; 20 is critical-only. The old serious
        // -> 20 stacked on drawable/width sheds.
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .serious), 60)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .critical), 30)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 29.97,
                                thermalState: .critical), 30)
        // Misread/30fps source rate pins 30 — the
        // tier log prints sourceFPS to expose this.
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 29.97,
                                thermalState: .nominal), 30)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 0,
                                thermalState: .nominal), 30)
        // 原画 8K keeps tier60 (explicit choice);
        // 均衡 8K >40fps defaults tier30 (1.8.240:
        // tier60 decoded ~28/s, lag 2.76s, resync
        // dropped +243, present 2fps).
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal,
                                quality: .original,
                                sourceWidth: 8192), 60)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal,
                                quality: .balanced,
                                sourceWidth: 8192), 60)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal,
                                quality: .balanced,
                                sourceWidth: 3840), 60)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 29.97,
                                thermalState: .nominal,
                                quality: .balanced,
                                sourceWidth: 8192), 30)
    }

    /// mpv tap pacing: 30fps at the draw rate (the
    /// old hard 20fps cap spread 20 unique frames
    /// over 30 draws — 一卡一卡 while VLC vmem pushed
    /// at source rate). Heat sheds, slow renders
    /// stretch the interval by duty cycle, never
    /// below the frame interval.
    func testTapIntervalPacing() {
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0,
                                thermalState: .nominal),
            1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0.008,
                                thermalState: .fair),
            1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0.008,
                                thermalState: .serious),
            1.0 / 20, accuracy: 1e-9)
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0.008,
                                thermalState: .critical),
            1.0 / 12, accuracy: 1e-9)
        // Slow render: interval = 1.5x cost (duty
        // bound), capped at 100ms.
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0.040,
                                thermalState: .nominal),
            0.060, accuracy: 1e-9)
        XCTAssertEqual(
            panoramaTapInterval(renderCost: 0.200,
                                thermalState: .nominal),
            0.100, accuracy: 1e-9)
    }

    func testDrawableSizeCappedForIPad() {
        // iPad Pro 11" landscape native: 2388×1668.
        // Pixel budget caps it well under native.
        let size = panoramaDrawableSize(
            bounds: CGSize(width: 1194, height: 834),
            scale: 2)
        // 均衡 default: 3.4Mpx budget, near-native.
        XCTAssertLessThanOrEqual(
            size.width * size.height, 3_450_000)
        XCTAssertGreaterThan(size.width, 2000)
        // 原画: native drawable, no upscale blur.
        let native = panoramaDrawableSize(
            bounds: CGSize(width: 1194, height: 834),
            scale: 2, quality: .original)
        XCTAssertEqual(native,
                       CGSize(width: 2388, height: 1668))
        // 流畅: explicit user downgrade only.
        let smooth = panoramaDrawableSize(
            bounds: CGSize(width: 1194, height: 834),
            scale: 2, quality: .smooth)
        XCTAssertLessThanOrEqual(
            smooth.width * smooth.height, 1_450_000)
        XCTAssertEqual(VRQuality.original.sourceCapWidth, 0)
        XCTAssertEqual(VRQuality.balanced.sourceCapWidth, 0)
        XCTAssertEqual(VRQuality.smooth.sourceCapWidth, 4096)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal,
                                quality: .smooth), 30)
        XCTAssertEqual(
            panoramaPresentTier(sourceFPS: 59.94,
                                thermalState: .nominal,
                                quality: .original), 60)
        // Phone landscape native 2556×1179: capped by
        // the pixel budget, but wider than the old flat
        // 1920 long-side cap that made VR visibly soft.
        let phone = panoramaDrawableSize(
            bounds: CGSize(width: 852, height: 393),
            scale: 3)
        XCTAssertGreaterThan(phone.width, 2100)
        XCTAssertLessThanOrEqual(phone.width, 2556)
        XCTAssertLessThanOrEqual(
            phone.width * phone.height, 3_450_000)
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

final class VRKernelRouteTests: XCTestCase {
    func testMPEG4GoesToMPVTap() {
        // User's VR sources are mpg4 (MPEG-4 Part 2):
        // AVPlayer cannot decode them, forcing the
        // system kernel gave no frames + heat + crash.
        XCTAssertEqual(
            VRKernelRoute.route(codec: "MPEG-4"), .mpvTap)
        XCTAssertEqual(
            VRKernelRoute.route(codec: "VP9"), .mpvTap)
        XCTAssertEqual(
            VRKernelRoute.route(codec: "AV1"), .mpvTap)
    }

    func testH264HEVCStaySystemGPU() {
        XCTAssertEqual(
            VRKernelRoute.route(codec: "H.264"), .systemGPU)
        XCTAssertEqual(
            VRKernelRoute.route(codec: "HEVC"), .systemGPU)
        XCTAssertEqual(
            VRKernelRoute.route(codec: nil), .systemGPU)
        XCTAssertEqual(
            VRKernelRoute.route(codec: ""), .systemGPU)
    }
}

final class PinchZoomTests: XCTestCase {
    func testScaleClamps() {
        XCTAssertEqual(ZoomMath.clampedScale(0.5), 1)
        XCTAssertEqual(ZoomMath.clampedScale(2), 2)
        XCTAssertEqual(ZoomMath.clampedScale(9), 4)
    }

    func testOffsetClampsToOverflow() {
        let size = CGSize(width: 400, height: 800)
        // 2x: overflow half is 200 x 400.
        XCTAssertEqual(
            ZoomMath.clampedOffset(
                CGSize(width: 999, height: -999),
                scale: 2, viewSize: size),
            CGSize(width: 200, height: -400))
        // 1x: no pan allowed.
        XCTAssertEqual(
            ZoomMath.clampedOffset(
                CGSize(width: 50, height: 50),
                scale: 1, viewSize: size),
            .zero)
    }

    /// Device 2026-12-28: after pinch zoom, dragging
    /// the progress bar panned the picture instead of
    /// scrubbing. Bottom strip = controls zone.
    func testControlsZoneBottomStrip() {
        let size = CGSize(width: 800, height: 400)
        XCTAssertTrue(ZoomMath.isControlsZone(
            start: CGPoint(x: 400, y: 380), viewSize: size))
        XCTAssertTrue(ZoomMath.isControlsZone(
            start: CGPoint(x: 400, y: 260), viewSize: size))
        XCTAssertFalse(ZoomMath.isControlsZone(
            start: CGPoint(x: 400, y: 200), viewSize: size))
        XCTAssertFalse(ZoomMath.isControlsZone(
            start: CGPoint(x: 400, y: 40), viewSize: size))
        XCTAssertFalse(ZoomMath.isControlsZone(
            start: CGPoint(x: 400, y: 380), viewSize: .zero))
    }
}

/// FF VR frame-economy policy (1.8.166): pre-decode
/// memory budget tiers + presentation thinning. Pure
/// ObjC class methods, exercised here off device; the
/// decode loop itself needs real 8K material on device.
final class VRFFmpegPolicyTests: XCTestCase {
    func testResidentBytesEstimate() {
        // 8192x4096 NV12 = 50,331,648 B/frame; 3 resident.
        XCTAssertEqual(
            PBVRFFmpegPlayer.residentBytes(
                withWidth: 8192, height: 4096, frames: 3),
            150_994_944)
        XCTAssertEqual(
            PBVRFFmpegPlayer.residentBytes(
                withWidth: 0, height: 4096, frames: 3), 0)
        // P010 is 3B/px: 8K frame 96MiB, 2 resident
        // (queue 1 + current) = 192MiB — not the
        // 144MiB the NV12 formula logged for it.
        XCTAssertEqual(
            PBVRFFmpegPlayer.residentBytes(
                withWidth: 8192, height: 4096, frames: 2,
                bytesPerPixelX2: 6),
            201_326_592)
    }

    func testScaleCapP010BudgetTiers() {
        let mb: Int64 = 1024 * 1024
        // 8192x4096 P010, 2 resident = 192MiB: full
        // width on a 192MiB (6GB+) budget.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 8192, height: 4096,
                budgetBytes: 192 * mb,
                bytesPerPixelX2: 6, residentFrames: 2),
            0)
        // 128MiB (4GB) budget: 4096 tier.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 8192, height: 4096,
                budgetBytes: 128 * mb,
                bytesPerPixelX2: 6, residentFrames: 2),
            4096)
    }

    func testScaleCapBudgetTiers() {
        let mb: Int64 = 1024 * 1024
        // 8K fits full-width on a 256MB budget (6GB
        // device) and 192MB (4GB): no default downscale.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 8192, height: 4096,
                budgetBytes: 256 * mb), 0)
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 8192, height: 4096,
                budgetBytes: 192 * mb), 0)
        // 128MB budget (low-memory device): 4096 tier.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 8192, height: 4096,
                budgetBytes: 128 * mb), 4096)
        // 16K source drops to 4096 even on 256MB.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 15360, height: 7680,
                budgetBytes: 256 * mb), 4096)
        // Small sources never capped.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 1920, height: 960,
                budgetBytes: 128 * mb), 0)
        // Degenerate input: no cap.
        XCTAssertEqual(
            PBVRFFmpegPlayer.scaleCap(
                withWidth: 0, height: 0,
                budgetBytes: 128 * mb), 0)
    }

    func testMemoryCapEscalationAndRecovery() {
        // Burst escalation ladder with 2048 floor.
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterWarningCurrent: 0, videoWidth: 8192), 4096)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterWarningCurrent: 4096, videoWidth: 8192), 3072)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterWarningCurrent: 3072, videoWidth: 8192), 2048)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterWarningCurrent: 2048, videoWidth: 8192), 2048)
        // Small sources are never capped by warnings.
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterWarningCurrent: 0, videoWidth: 1920), 0)
        // Quiet recovery walks back to full width.
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterRecovery: 2048),
            3072)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterRecovery: 3072),
            4096)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterRecovery: 4096),
            0)
        XCTAssertEqual(
            PBVRFFmpegPlayer.memoryCap(afterRecovery: 0), 0)
    }

    func testDemuxBackpressureBound() {
        // Demux >2.5 content-seconds past the clock is
        // always backpressured (bounds scheduled audio
        // even when the video queue is empty).
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                -1, clock: 0))
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                12.5, clock: 10))
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                12.6, clock: 10))
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                3600, clock: 10))
    }

    private func keptCount(sourceFPS: Double,
                           presentFPS: Double,
                           rate: Double = 1,
                           seconds: Double = 2) -> Int {
        var kept = 0
        var lastKept = -1.0
        let total = Int(sourceFPS * seconds)
        for i in 0..<total {
            let pts = Double(i) / sourceFPS
            if PBVRFFmpegPlayer.shouldDropFrame(
                withPTS: pts, lastKeptPTS: lastKept,
                presentFPS: presentFPS, rate: rate) {
                continue
            }
            kept += 1
            lastKept = pts
        }
        return kept
    }

    func testThinning59To30KeepsHalf() {
        // 59.94 source on the 30 tier: ~30/s kept.
        let kept = keptCount(sourceFPS: 59.94,
                             presentFPS: 30)
        XCTAssertTrue((58...62).contains(kept),
                      "kept \(kept) of ~120 in 2s")
    }

    func testThinning59To20ThermalKeepsThird() {
        let kept = keptCount(sourceFPS: 59.94,
                             presentFPS: 20)
        XCTAssertTrue((38...42).contains(kept),
                      "kept \(kept) of ~120 in 2s")
    }

    func testThinning30To30KeepsAll() {
        XCTAssertEqual(
            keptCount(sourceFPS: 30, presentFPS: 30), 60)
        XCTAssertEqual(
            keptCount(sourceFPS: 25, presentFPS: 30), 50)
    }

    func testThinningRateAndSeekBack() {
        // 2x playback: content interval doubles, so a
        // 59.94 source keeps ~15 content fps = 30 shown.
        let kept = keptCount(sourceFPS: 59.94,
                             presentFPS: 30, rate: 2)
        XCTAssertTrue((28...32).contains(kept),
                      "kept \(kept) of ~120 in 2s")
        // Seek backwards never thins the landing frame.
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldDropFrame(
                withPTS: 5, lastKeptPTS: 100,
                presentFPS: 30, rate: 1))
        // No kept frame yet: never drop.
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldDropFrame(
                withPTS: 0, lastKeptPTS: -1,
                presentFPS: 30, rate: 1))
    }

    // 2026-12-30 timeout-no-frame: https load
    // startAt=5s/24s, 25s silence, fallback tap
    // ready in ~2s. Pre-first-frame stalls must
    // not be gated by presentation backpressure,
    // absolute-PTS containers must normalise, and
    // a refused range seek must retry/rebase
    // instead of lag-dropping in realtime.
    func testNoBackpressureBeforeFirstFrame() {
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                3600, clock: 5, hasVideoOutput: false))
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                3600, clock: 5, hasVideoOutput: true))
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldBackpressureDemuxPTS(
                7.5, clock: 5, hasVideoOutput: true))
    }

    // 2026-12-31 local files: pre-output demux
    // raced to audioAhead=19.52s / pktQueue=63MB
    // (8K) and ahead=7.13s at t=0 (3840, 1.8.247)
    // before the first frame. Span bound is a
    // single condition at 2.5 content seconds —
    // no packet-byte co-condition that only trips
    // after demux already raced ahead. The
    // pre-output hold timeout escape lifts it so
    // a sparse audio-only head can still demux
    // to the first video packet.
    func testPreOutputDemuxSpanBound() {
        typealias P = PBVRFFmpegPlayer
        XCTAssertTrue(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: 2.6, anchorPTS: 0,
                hasVideoOutput: false,
                holdEscaped: false))
        XCTAssertTrue(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: 19.5, anchorPTS: 0,
                hasVideoOutput: false,
                holdEscaped: false))
        // Within the 2.5s span: keep demuxing.
        XCTAssertFalse(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: 2.5, anchorPTS: 0,
                hasVideoOutput: false,
                holdEscaped: false))
        // Hold timeout escape: sparse head keeps
        // demuxing to the first video packet.
        XCTAssertFalse(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: 19.5, anchorPTS: 0,
                hasVideoOutput: false,
                holdEscaped: true))
        // After first frame the normal clock bound
        // owns pacing; span bound is inert.
        XCTAssertFalse(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: 19.5, anchorPTS: 0,
                hasVideoOutput: true,
                holdEscaped: false))
        // No packet seen yet.
        XCTAssertFalse(
            P.shouldBackpressurePreOutput(
                withDemuxPTS: -1, anchorPTS: -1,
                hasVideoOutput: false,
                holdEscaped: false))
    }

    func testNormalizedPTSStartTimeOffset() {
        XCTAssertEqual(
            PBVRFFmpegPlayer.normalizedPTS(
                3605, offset: 3600), 5)
        XCTAssertEqual(
            PBVRFFmpegPlayer.normalizedPTS(5, offset: 0), 5)
    }

    func testSeekLandingAction() {
        // Landed near target (keyframe a few s early).
        XCTAssertEqual(
            PBVRFFmpegPlayer.seekLandingAction(
                forPTS: 21, target: 24, retries: 0), 0)
        // Range seek ignored, landed at 0: retry once.
        XCTAssertEqual(
            PBVRFFmpegPlayer.seekLandingAction(
                forPTS: 0, target: 24, retries: 0), 1)
        // Still at 0 after retry: rebase clock.
        XCTAssertEqual(
            PBVRFFmpegPlayer.seekLandingAction(
                forPTS: 0, target: 24, retries: 1), 2)
        // No meaningful seek target: never act.
        XCTAssertEqual(
            PBVRFFmpegPlayer.seekLandingAction(
                forPTS: 0, target: 0, retries: 0), 0)
    }

    func testLateFrameDropDoesNotDeathSpiral() {
        // Decode below realtime: every frame >1.2s
        // late, queue empty, current staler — keep
        // the newest late frame or present freezes
        // at the 2fps heartbeat (1.8.214 log).
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 3, queuedCount: 0,
                currentPTS: 10, clock: 15,
                hasCurrent: true))
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 3, queuedCount: 0,
                currentPTS: -1, clock: 15,
                hasCurrent: false))
        // Fresher frame queued: late one drops.
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 3, queuedCount: 1,
                currentPTS: 10, clock: 15,
                hasCurrent: true))
        // Current frame still fresh: late duplicate
        // drops instead of rewinding the picture.
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 1.3, queuedCount: 0,
                currentPTS: 14.5, clock: 15,
                hasCurrent: true))
        // 1.8.237 threshold 0.35s: lag 1.2 with a
        // fresher frame queued drops (catch up).
        XCTAssertTrue(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 1.2, queuedCount: 2,
                currentPTS: 10, clock: 15,
                hasCurrent: true))
        // Within tolerance: never drop.
        XCTAssertFalse(
            PBVRFFmpegPlayer.shouldDropLateFrame(
                withLag: 0.3, queuedCount: 2,
                currentPTS: 14.8, clock: 15,
                hasCurrent: true))
    }

    func testVRViewpointBoxReset() {
        let viewpoint = VRViewpoint()
        viewpoint.yaw = 1
        viewpoint.pitch = 0.5
        viewpoint.fovDegrees = 60
        viewpoint.reset()
        XCTAssertEqual(viewpoint.yaw, 0)
        XCTAssertEqual(viewpoint.pitch, 0)
        XCTAssertEqual(viewpoint.fovDegrees,
                       VRMath.defaultFOV)
    }

    func testVRSwitchProgressAwareTimeout() {
        // Zero progress: fail fast after grace,
        // not after the old fixed 25s.
        XCTAssertFalse(PlayerController.vrSwitchTimedOut(
            elapsed: 11, secondsSinceProgress: 11))
        XCTAssertTrue(PlayerController.vrSwitchTimedOut(
            elapsed: 12, secondsSinceProgress: 10))
        // Progressing: survives past 25s, hard cap 45s.
        XCTAssertFalse(PlayerController.vrSwitchTimedOut(
            elapsed: 30, secondsSinceProgress: 2))
        XCTAssertTrue(PlayerController.vrSwitchTimedOut(
            elapsed: 46, secondsSinceProgress: 0))
        // Stalled after progress: 25s default applies.
        XCTAssertTrue(PlayerController.vrSwitchTimedOut(
            elapsed: 26, secondsSinceProgress: 6))
        XCTAssertFalse(PlayerController.vrSwitchTimedOut(
            elapsed: 26, secondsSinceProgress: 4))
    }

    func testPacketQueueBackpressureKeepsAudioFed() {
        let heavy: Int64 = 65 * 1024 * 1024
        // Byte-heavy queue + healthy audio cushion:
        // pace demux.
        XCTAssertTrue(
            PBVRFFmpegPlayer
                .shouldBackpressurePacketQueueBytes(
                    heavy, audioAhead: 1.0))
        // Audio cushion thin: demux must keep reading
        // to reach the next audio packets, whatever
        // the video packet queue looks like — pacing
        // here is what capped audio at ~0.25s and
        // stuttered it (2026-12-30 VLC VR log).
        XCTAssertFalse(
            PBVRFFmpegPlayer
                .shouldBackpressurePacketQueueBytes(
                    heavy, audioAhead: 0.25))
        // Light queue never paces demux.
        XCTAssertFalse(
            PBVRFFmpegPlayer
                .shouldBackpressurePacketQueueBytes(
                    1024 * 1024, audioAhead: 2.0))
    }

    // 1.8.232 VR音频卡变声: node played into an empty
    // queue (timeline advances through silence, clock
    // drifts) and resampler output was packed FLT
    // into planar buffers. Gate + anchor policy here;
    // FLTP is pinned in validate_parsers.py.
    func testAudioRebufferGateHysteresis() {
        typealias P = PBVRFFmpegPlayer
        // Prebuffer: hold until 0.35s scheduled (fast seek landing).
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0, holding: true, eof: false,
            demuxAhead: 0, heldSeconds: 0, rate: 1))
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.34, holding: true, eof: false,
            demuxAhead: 0.8, heldSeconds: 0, rate: 1))
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0.35, holding: true, eof: false,
            demuxAhead: 0.8, heldSeconds: 0, rate: 1))
        // Playing with cushion: no hold; re-hold only
        // as the queue is about to run dry.
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 1.5, holding: false, eof: false,
            demuxAhead: 2, heldSeconds: 0, rate: 1))
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0.2, holding: false, eof: false,
            demuxAhead: 0.3, heldSeconds: 0, rate: 1))
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.05, holding: false, eof: false,
            demuxAhead: 0.1, heldSeconds: 0, rate: 1))
        // EOF: play the tail out, never hold.
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0, holding: true, eof: true,
            demuxAhead: 0, heldSeconds: 0, rate: 1))
        // Demux >2s past clock alone never releases:
        // a local file demuxes that far in
        // milliseconds (1.8.247 ahead=7.13s at t=0),
        // so the old unconditional escape was虚设
        // exactly where holding mattered.
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0, holding: true, eof: false,
            demuxAhead: 2.5, heldSeconds: 0, rate: 1))
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.2, holding: true, eof: false,
            demuxAhead: 2.5, heldSeconds: 1.4, rate: 1))
        // Sustained hold whose demuxed window extends
        // >1.5s past the scheduled audio end: silent
        // stretch / audio ended, no cushion can form.
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0, holding: true, eof: false,
            demuxAhead: 2.5, heldSeconds: 1.5, rate: 1))
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0.5, holding: true, eof: false,
            demuxAhead: 2.5, heldSeconds: 2, rate: 1))
        // Demuxed window still contains the audio
        // end (gap <=1.5s): keep holding for it.
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.2, holding: true, eof: false,
            demuxAhead: 2.0, heldSeconds: 5, rate: 1))
        // 2x rate needs double content cushion (0.7s).
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.6, holding: true, eof: false,
            demuxAhead: 1.2, heldSeconds: 0, rate: 2))
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0.7, holding: true, eof: false,
            demuxAhead: 1.7, heldSeconds: 0, rate: 2))
    }

    /// Pre-output gate: cushion ready but no frame
    /// vended yet keeps the clock frozen (the old
    /// display-lag hold was gated on hasVideoOutput
    /// and never fired before the first frame);
    /// 4s timeout escape, latched by the caller.
    func testPreOutputHoldGate() {
        typealias P = PBVRFFmpegPlayer
        // Cushion not ready: prebuffer owns the hold,
        // pre-output timer has not started.
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 0.34,
            heldSeconds: 0, escaped: false, eof: false,
            rate: 1))
        // Cushion ready, no frame: hold.
        XCTAssertTrue(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 0.35,
            heldSeconds: 0, escaped: false, eof: false,
            rate: 1))
        XCTAssertTrue(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 2,
            heldSeconds: 3.9, escaped: false, eof: false,
            rate: 1))
        // Timeout escape at 4s; latched escape and
        // first frame / EOF all release.
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 2,
            heldSeconds: 4, escaped: false, eof: false,
            rate: 1))
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 2,
            heldSeconds: 0, escaped: true, eof: false,
            rate: 1))
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: true, audioAhead: 2,
            heldSeconds: 0, escaped: false, eof: false,
            rate: 1))
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 2,
            heldSeconds: 0, escaped: false, eof: true,
            rate: 1))
        // 2x rate: cushion threshold doubles.
        XCTAssertFalse(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 0.6,
            heldSeconds: 0, escaped: false, eof: false,
            rate: 2))
        XCTAssertTrue(P.shouldHoldPreOutput(
            withHasVideoOutput: false, audioAhead: 0.7,
            heldSeconds: 0, escaped: false, eof: false,
            rate: 2))
    }

    /// Video-lag gate: frontier lag + decode PTS
    /// rate, not display lag alone (vend-ahead pins
    /// syncLag ~0 while the frontier trails).
    func testVideoLagHoldGate() {
        typealias P = PBVRFFmpegPlayer
        func hold(frontierLag: Double = 0,
                  hasFrontier: Bool = true,
                  displayLag: Double = 0,
                  hasDisplay: Bool = true,
                  decodeRate: Double = 0,
                  hasDecodeRate: Bool = true,
                  playbackRate: Double = 1,
                  holding: Bool = false,
                  eof: Bool = false,
                  heldSeconds: Double = 0) -> Bool {
            P.shouldHoldForVideoLag(
                withFrontierLag: frontierLag,
                hasFrontier: hasFrontier,
                displayLag: displayLag,
                hasDisplay: hasDisplay,
                decodeRate: decodeRate,
                hasDecodeRate: hasDecodeRate,
                playbackRate: playbackRate,
                holding: holding, eof: eof,
                heldSeconds: heldSeconds)
        }
        // 3840 collapse shape: frontier trailing,
        // decode PTS progress far below realtime,
        // displayed frame fresh (vend-ahead).
        XCTAssertTrue(hold(frontierLag: 0.8,
                           displayLag: 0,
                           decodeRate: 0.27))
        // Frontier trailing but decode closing at
        // realtime: clock correction territory.
        XCTAssertFalse(hold(frontierLag: 0.8,
                            decodeRate: 1.0))
        XCTAssertFalse(hold(frontierLag: 0.8,
                            decodeRate: 0.9))
        // Lag past 1s holds regardless of rate.
        XCTAssertTrue(hold(frontierLag: 1.2,
                           decodeRate: 1.2))
        // Small lag never holds; unknown rate only
        // holds past the 1s bound.
        XCTAssertFalse(hold(frontierLag: 0.35,
                            decodeRate: 0))
        XCTAssertFalse(hold(frontierLag: 0.8,
                            hasDecodeRate: false))
        XCTAssertTrue(hold(frontierLag: 1.2,
                           hasDecodeRate: false))
        // No frontier yet: display lag fallback.
        XCTAssertTrue(hold(hasFrontier: false,
                           displayLag: 1.2,
                           decodeRate: 0.27))
        XCTAssertFalse(hold(hasFrontier: false,
                            hasDisplay: false,
                            decodeRate: 0))
        // Holding: hysteresis release at lag<=0.15,
        // not at the 0.35 entry threshold.
        XCTAssertTrue(hold(frontierLag: 0.2,
                           displayLag: 0.2,
                           decodeRate: 0.27,
                           holding: true,
                           heldSeconds: 1))
        XCTAssertFalse(hold(frontierLag: 0.15,
                            displayLag: 0.3,
                            decodeRate: 0.27,
                            holding: true,
                            heldSeconds: 1))
        // Decode back at playback rate releases
        // early at lag<=0.5.
        XCTAssertFalse(hold(frontierLag: 0.5,
                            decodeRate: 1.0,
                            holding: true,
                            heldSeconds: 1))
        XCTAssertTrue(hold(frontierLag: 0.6,
                           decodeRate: 1.0,
                           holding: true,
                           heldSeconds: 1))
        // 4s escape; EOF always releases.
        XCTAssertFalse(hold(frontierLag: 2,
                            decodeRate: 0,
                            holding: true,
                            heldSeconds: 4))
        XCTAssertFalse(hold(frontierLag: 2,
                            decodeRate: 0,
                            eof: true))
        // 2x playback needs 2x decode progress.
        XCTAssertTrue(hold(frontierLag: 0.8,
                           decodeRate: 1.2,
                           playbackRate: 2))
        XCTAssertFalse(hold(frontierLag: 0.8,
                            decodeRate: 1.8,
                            playbackRate: 2))
    }

    /// Ahead accounting is scheduled-end-PTS minus
    /// clock (pending/deferred/silence included in
    /// the end), independent of any clock-base
    /// re-anchoring; the scheduling cap is enforced
    /// per chunk in the scheduling path.
    func testAudioAheadAccountingAndScheduleCap() {
        typealias P = PBVRFFmpegPlayer
        XCTAssertEqual(
            P.audioAhead(withScheduledEndPTS: 102,
                         clock: 100,
                         hasScheduledEnd: true),
            2, accuracy: 1e-9)
        XCTAssertEqual(
            P.audioAhead(withScheduledEndPTS: 102,
                         clock: 100,
                         hasScheduledEnd: false),
            0, accuracy: 1e-9)
        // Clock ran past the scheduled end (underrun
        // silence): negative is the real figure the
        // rebuffer gate keys on.
        XCTAssertEqual(
            P.audioAhead(withScheduledEndPTS: 99,
                         clock: 100,
                         hasScheduledEnd: true),
            -1, accuracy: 1e-9)
        XCTAssertEqual(
            P.maxScheduledAudioAheadSeconds(), 2,
            accuracy: 1e-9)
        // Chunk fits under the cap: schedule.
        XCTAssertTrue(P.shouldScheduleAudio(
            withNodeAhead: 1.9, chunkDuration: 0.085))
        XCTAssertTrue(P.shouldScheduleAudio(
            withNodeAhead: 0, chunkDuration: 0.085))
        XCTAssertTrue(P.shouldScheduleAudio(
            withNodeAhead: -0.5, chunkDuration: 0.085))
        // Chunk would cross the cap: defer, however
        // it arrived (burst frame, gap silence).
        XCTAssertFalse(P.shouldScheduleAudio(
            withNodeAhead: 1.95, chunkDuration: 0.085))
        XCTAssertFalse(P.shouldScheduleAudio(
            withNodeAhead: 2, chunkDuration: 0.021))
        XCTAssertFalse(P.shouldScheduleAudio(
            withNodeAhead: 7.13, chunkDuration: 0.021))
        // One oversized chunk into a dry queue
        // schedules, or it would defer forever;
        // into a cushioned queue it still defers.
        XCTAssertTrue(P.shouldScheduleAudio(
            withNodeAhead: 0, chunkDuration: 3))
        XCTAssertFalse(P.shouldScheduleAudio(
            withNodeAhead: 0.5, chunkDuration: 3))
        XCTAssertFalse(P.shouldScheduleAudio(
            withNodeAhead: 0, chunkDuration: 0))
    }

    func testAudioClockAnchor() {
        // First frame after a backward seek lands at
        // 21.5 for a 24 target: base is the landing
        // PTS, not the target.
        XCTAssertEqual(
            PBVRFFmpegPlayer.audioClockBase(
                forFramePTS: 21.5, scheduledFrames: 0),
            21.5)
        // 0.5s already scheduled ahead of the frame.
        XCTAssertEqual(
            PBVRFFmpegPlayer.audioClockBase(
                forFramePTS: 21.5, scheduledFrames: 24000),
            21.0)
    }

    func testAudioClockUsesPlayerSampleRate() {
        // 44.1k route: 44100 node samples = 1s, not
        // 44100/48000 = 0.91875s (the 8.8% skew).
        XCTAssertEqual(
            PBVRFFmpegPlayer.seconds(
                forSampleTime: 44100, sampleRate: 44100),
            1.0, accuracy: 0.0001)
        XCTAssertEqual(
            PBVRFFmpegPlayer.seconds(
                forSampleTime: 48000, sampleRate: 48000),
            1.0, accuracy: 0.0001)
        // Unknown rate falls back to 48k PCM rate.
        XCTAssertEqual(
            PBVRFFmpegPlayer.seconds(
                forSampleTime: 24000, sampleRate: 0),
            0.5, accuracy: 0.0001)
        // Explicit-rate anchor: 22050 frames at
        // 44.1k = 0.5s ahead of the frame PTS.
        XCTAssertEqual(
            PBVRFFmpegPlayer.audioClockBase(
                forFramePTS: 21.5, scheduledFrames: 22050,
                sampleRate: 44100),
            21.0, accuracy: 0.0001)
    }

    func testAudioClockReanchorAfterConfigChange() {
        // Clock captured at 100s; node timeline
        // reset to 0 across the restart: base must
        // become 100 so playback continues at 100.
        XCTAssertEqual(
            PBVRFFmpegPlayer.reanchoredClockBase(
                forClock: 100, sampleTime: 0,
                sampleRate: 44100),
            100, accuracy: 0.0001)
        // Node kept 2s of timeline at 44.1k: base
        // 98, base + node seconds = captured clock.
        let base = PBVRFFmpegPlayer.reanchoredClockBase(
            forClock: 100, sampleTime: 88200,
            sampleRate: 44100)
        XCTAssertEqual(base, 98, accuracy: 0.0001)
        XCTAssertEqual(
            base + PBVRFFmpegPlayer.seconds(
                forSampleTime: 88200, sampleRate: 44100),
            100, accuracy: 0.0001)
    }

    func testReleaseOldBackendEarlyMatrix() {
        typealias C = PlayerController
        // mpv -> VR and VR -> VR: two 8K decoders
        // resident was the ~1.2GB jetsam shape.
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: true,
            incomingIsMPV: false))
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: true, oldIsMPV: false,
            incomingIsMPV: true))
        // VLC -> VR stayed at ~940MB on device: keep
        // the old picture up until the swap.
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: false))
        // Leaving VR into mpv is the same peak in
        // reverse; into VLC/system is not.
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: true, oldIsMPV: false,
            incomingIsMPV: true))
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: true, oldIsMPV: false,
            incomingIsMPV: false))
        // Normal kernel switches untouched.
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: false, oldIsMPV: true,
            incomingIsMPV: false))
        // Flat 8K entry releases any outgoing kernel
        // early (copy frames at 2.6GB footprint).
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: false, sourceWidth: 8192))
        // Incoming mpv with a large source frees the
        // outgoing backend first.
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: true, sourceWidth: 5120))
        // 3840 exactly trips the >=3840 pressure arm
        // (1.8.287); 3839 does not.
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: true, sourceWidth: 3840))
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: false,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: true, sourceWidth: 3839))
        // Unknown width but footprint already past
        // 550MB (1.8.287, was 700): outgoing kernel
        // holds large surfaces, release before the
        // pipeline allocates. 550 exactly does not
        // trip the arm.
        XCTAssertTrue(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: false, footprintMB: 825))
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: false, footprintMB: 550))
    }

    /// 1.8.287 P0-1 pressure arms: footprint >550MB,
    /// available <300MB, or source width >=3840 each
    /// release the old backend early on ANY switch —
    /// including pairs the kernel matrix keeps resident
    /// (VLC -> VR, VR -> VLC, plain kernel switches).
    /// Boundaries are strict: 550 / 300 / 3839 do not
    /// trip, 551 / 299 / 3840 do. Unknown available
    /// (default Int.max) never trips.
    func testReleaseOldBackendEarlyPressureArms() {
        typealias C = PlayerController
        // (incomingVR, oldVR, oldMPV, incomingMPV):
        // every pair, resident-keeping ones included.
        let pairs: [(Bool, Bool, Bool, Bool)] = [
            (true, false, false, false),   // VLC -> VR
            (false, true, false, false),   // VR -> VLC
            (false, false, true, false),   // mpv -> VLC
            (false, false, false, true),   // VLC -> mpv
            (false, false, false, false),  // system -> VLC
            (true, true, false, false),    // VR -> VR
        ]
        for (inVR, oldVR, oldMPV, inMPV) in pairs {
            XCTAssertTrue(C.shouldReleaseOldBackendEarly(
                incomingIsVRPipeline: inVR,
                oldIsVRPipeline: oldVR, oldIsMPV: oldMPV,
                incomingIsMPV: inMPV, footprintMB: 551),
                "footprint 551 must release early")
            XCTAssertTrue(C.shouldReleaseOldBackendEarly(
                incomingIsVRPipeline: inVR,
                oldIsVRPipeline: oldVR, oldIsMPV: oldMPV,
                incomingIsMPV: inMPV, availableMB: 299),
                "available 299 must release early")
            XCTAssertTrue(C.shouldReleaseOldBackendEarly(
                incomingIsVRPipeline: inVR,
                oldIsVRPipeline: oldVR, oldIsMPV: oldMPV,
                incomingIsMPV: inMPV, sourceWidth: 3840),
                "width 3840 must release early")
        }
        // Just under every threshold, the resident-
        // keeping pairs stay resident (old matrix).
        for (inVR, oldVR, oldMPV, inMPV) in [
            (true, false, false, false),
            (false, true, false, false),
            (false, false, true, false),
            (false, false, false, false),
        ] {
            XCTAssertFalse(C.shouldReleaseOldBackendEarly(
                incomingIsVRPipeline: inVR,
                oldIsVRPipeline: oldVR, oldIsMPV: oldMPV,
                incomingIsMPV: inMPV, sourceWidth: 3839,
                footprintMB: 550, availableMB: 300),
                "550/300/3839 must not trip any arm")
        }
        // A failed footprint sample (-1) and unknown
        // available never trip on their own.
        XCTAssertFalse(C.shouldReleaseOldBackendEarly(
            incomingIsVRPipeline: true,
            oldIsVRPipeline: false, oldIsMPV: false,
            incomingIsMPV: false, footprintMB: -1))
    }

    /// 8K normal routing: >=6144 uses the pipeline
    /// (flat) in normal mode; three kernels <=4K.
    func testFlatPipelineRouting() {
        typealias C = PlayerController
        XCTAssertTrue(C.shouldUseVRPipeline(
            panoramaMode: false, sourceWidth: 8192,
            vrPipelineFailed: false))
        XCTAssertTrue(C.shouldUseVRPipeline(
            panoramaMode: false, sourceWidth: 6144,
            vrPipelineFailed: false))
        XCTAssertFalse(C.shouldUseVRPipeline(
            panoramaMode: false, sourceWidth: 3840,
            vrPipelineFailed: false))
        XCTAssertFalse(C.shouldUseVRPipeline(
            panoramaMode: false, sourceWidth: 8192,
            vrPipelineFailed: true))
        XCTAssertTrue(C.shouldUseVRPipeline(
            panoramaMode: true, sourceWidth: 3840,
            vrPipelineFailed: false))
        XCTAssertEqual(VRLayout.flat.next, .full)
        XCTAssertFalse(
            VRLayout.allCases.contains(.flat))
    }

    func testSkipNonRefHysteresis() {
        // Tier below source alone never skips:
        // full-rate decode is tried first.
        XCTAssertFalse(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: -1, presentFPS: 30,
            sourceFPS: 59.94, currentlySkipping: false))
        // Measured lag engages >0.25.
        XCTAssertFalse(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: 0.2, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: false))
        XCTAssertTrue(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: 0.4, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: false))
        XCTAssertFalse(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: 0.05, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: false))
        // Hysteresis: stays on until 0.3s ahead.
        XCTAssertTrue(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: 0, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: true))
        XCTAssertTrue(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: -0.2, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: true))
        XCTAssertFalse(PBVRFFmpegPlayer.shouldSkipNonRef(
            withLag: -0.4, presentFPS: 60,
            sourceFPS: 59.94, currentlySkipping: true))
    }

    /// Two consecutive collapse windows downgrade;
    /// stable tier30降帧 (28/s, 0.5-0.8s lag) and
    /// moderate lag never do — the 4096 cap's
    /// transfer cost decoded slower still
    /// (2026-12-31 log), so downgrade is last
    /// resort only.
    func testDecodeWindowMonitor() {
        var monitor = VRDecodeWindowMonitor()
        // Stable segment from the device log:
        // decoded 28, syncLag 0.53-0.82, present
        // 27-30. No strike, ever.
        for lag in [0.53, 0.58, 0.82, 0.56] {
            XCTAssertFalse(monitor.record(
                decodedFPS: 28, sourceFPS: 59.94,
                tier: 30, syncLag: lag))
        }
        // Moderate shortfall/lag: clock correction
        // territory, not a width downgrade.
        XCTAssertFalse(monitor.record(
            decodedFPS: 20, sourceFPS: 59.94,
            tier: 30, syncLag: 1.2))
        XCTAssertFalse(monitor.record(
            decodedFPS: 20, sourceFPS: 59.94,
            tier: 30, syncLag: 1.2))
        // Below-tier alone never downgrades
        // (width cap cannot cut decode cost).
        XCTAssertFalse(monitor.record(
            decodedFPS: 14, sourceFPS: 59.94,
            tier: 30, syncLag: 2.4))
        XCTAssertFalse(monitor.record(
            decodedFPS: 16, sourceFPS: 59.94,
            tier: 30, syncLag: 1.9))
        // Collapse below 35% twice downgrades.
        XCTAssertFalse(monitor.record(
            decodedFPS: 8, sourceFPS: 59.94,
            tier: 30, syncLag: 2.0))
        XCTAssertTrue(monitor.record(
            decodedFPS: 9, sourceFPS: 59.94,
            tier: 30, syncLag: 0.2))
        XCTAssertFalse(monitor.record(
            decodedFPS: 14, sourceFPS: 59.94,
            tier: 30, syncLag: 2.0))
    }

    /// Local-file width probe hints: dimension
    /// strings and 8K/6K tokens route >=6144
    /// straight to VRBackend;番号/date digits
    /// and 4K names do not.
    func testFilenameWidthHint() {
        typealias C = PlayerController
        XCTAssertEqual(C.filenameWidthHint(
            ["movie_8192x4096.mp4"]), 8192)
        XCTAssertEqual(C.filenameWidthHint(
            ["7680×3840.mkv"]), 7680)
        XCTAssertEqual(C.filenameWidthHint(
            ["VR 8K.mp4"]), 7680)
        XCTAssertEqual(C.filenameWidthHint(
            ["clip-6k.mov"]), 6144)
        XCTAssertEqual(C.filenameWidthHint(
            ["3840x2160.mp4"]), 3840)
        XCTAssertEqual(C.filenameWidthHint(
            ["ABC-8192.mp4"]), 8192)
        XCTAssertEqual(C.filenameWidthHint(
            ["20261231_1080p.mp4"]), 0)
        XCTAssertEqual(C.filenameWidthHint(
            ["plain.mp4"]), 0)
    }

    /// Decoded collapse strikes without lag
    /// (clock frozen with picture reads lag~0).
    /// Footprint alone NEVER downgrades: the
    /// 1.8.293 log's every rebuild first window
    /// sat at 878-950MB with decoded 23-27/s and
    /// syncLag ~0, and the old >850MB rule capped
    /// 4096 each time — footprint then rose to
    /// ~1000MB, syncLag 0.32-0.41, present fell.
    /// Post-decode width cap cannot cut VT cost;
    /// it only breaks zero-copy.
    func testDecodeMonitorCollapseAndFootprint() {
        var collapse = VRDecodeWindowMonitor()
        XCTAssertFalse(collapse.record(
            decodedFPS: 8, sourceFPS: 59.94,
            tier: 30, syncLag: 0))
        XCTAssertTrue(collapse.record(
            decodedFPS: 5, sourceFPS: 59.94,
            tier: 30, syncLag: 0))
        // Healthy first window, heavy footprint:
        // the exact 1.8.293 rebuild shape.
        var heavy = VRDecodeWindowMonitor()
        XCTAssertFalse(heavy.record(
            decodedFPS: 25, sourceFPS: 59.94,
            tier: 30, syncLag: 0.01,
            footprintMB: 891))
        XCTAssertFalse(heavy.record(
            decodedFPS: 23, sourceFPS: 59.94,
            tier: 30, syncLag: 0.01,
            footprintMB: 1008))
        // Starved-network first window (decoded
        // low, lag ~0, pktQueue tiny in log) is
        // not a width problem either: one strike
        // at most, no instant cap.
        var starved = VRDecodeWindowMonitor()
        XCTAssertFalse(starved.record(
            decodedFPS: 9, sourceFPS: 59.94,
            tier: 30, syncLag: 0.22,
            footprintMB: 878))
    }

    /// Drag present cap must sit under one draw
    /// tick at every tier (old fixed 0.05s skipped
    /// alternate tier30 ticks: turning ~15fps).
    func testDragPresentInterval() {
        for tier in [20, 30, 60] {
            let interval =
                panoramaDragPresentInterval(tier: tier)
            XCTAssertLessThan(interval, 1.0 / Double(tier))
            XCTAssertGreaterThan(interval, 0)
        }
        XCTAssertEqual(
            panoramaDragPresentInterval(tier: 0), 0)
    }

    /// Adaptive prebuffer cushion: 0.35 base for
    /// fast seek landing, escalating per underrun
    /// re-hold so https starvation cannot flap
    /// hold/release every ~0.3s (underruns
    /// 29->143 in the 1.8.293 log).
    func testAdaptivePrebufferCushion() {
        typealias P = PBVRFFmpegPlayer
        XCTAssertEqual(
            P.prebufferReleaseSeconds(
                afterUnderruns: 0), 0.35, accuracy: 1e-9)
        XCTAssertEqual(
            P.prebufferReleaseSeconds(
                afterUnderruns: 1), 0.7, accuracy: 1e-9)
        XCTAssertEqual(
            P.prebufferReleaseSeconds(
                afterUnderruns: 2), 1.05, accuracy: 1e-9)
        XCTAssertEqual(
            P.prebufferReleaseSeconds(
                afterUnderruns: 99), 1.4, accuracy: 1e-9)
        // Escalated cushion holds past the old
        // 0.35 release point, releases at 1.05.
        XCTAssertTrue(P.shouldHoldPrebuffer(
            withAhead: 0.5, holding: true, eof: false,
            demuxAhead: 1, heldSeconds: 0, rate: 1,
            releaseSeconds: 1.05))
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 1.05, holding: true, eof: false,
            demuxAhead: 2, heldSeconds: 0, rate: 1,
            releaseSeconds: 1.05))
        // Silent-stretch escape still wins over an
        // escalated cushion (no deadlock).
        XCTAssertFalse(P.shouldHoldPrebuffer(
            withAhead: 0, holding: true, eof: false,
            demuxAhead: 2.5, heldSeconds: 1.5, rate: 1,
            releaseSeconds: 1.4))
    }

    /// Clock-freeze breaker by hold reason: an
    /// intentional pre-output / video-lag freeze
    /// never breaks (restart at 2.5s / wall-clock
    /// at 4s打掉 the deliberate hold — 1.8.247
    /// ahead=7.13s at t=0); prebuffer breaks only
    /// with content demuxed past the clock; an
    /// unheld frozen clock is a dead node.
    func testClockFreezeBreaker() {
        typealias P = PBVRFFmpegPlayer
        // No hold: dead node restart / fallback.
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 1.0, holdReasons: [],
            demuxAhead: 0, hasAudioClock: true,
            playing: true), 0)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 1.5, holdReasons: [],
            demuxAhead: 0, hasAudioClock: true,
            playing: true), 1)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 3.0, holdReasons: [],
            demuxAhead: 0, hasAudioClock: true,
            playing: true), 2)
        // Intentional freezes never break, however
        // long or however far demux has run.
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10,
            holdReasons: [.preOutput],
            demuxAhead: 5, hasAudioClock: true,
            playing: true), 0)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10,
            holdReasons: [.videoLag],
            demuxAhead: 5, hasAudioClock: true,
            playing: true), 0)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10,
            holdReasons: [.prebuffer, .videoLag],
            demuxAhead: 5, hasAudioClock: true,
            playing: true), 0)
        // Prebuffer only: network starvation (demux
        // not ahead) never breaks.
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10,
            holdReasons: [.prebuffer],
            demuxAhead: 0.5, hasAudioClock: true,
            playing: true), 0)
        // Prebuffer with content demuxed past the
        // clock but no cushion: dead audio path.
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 2.5,
            holdReasons: [.prebuffer],
            demuxAhead: 2.0, hasAudioClock: true,
            playing: true), 1)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 4.0,
            holdReasons: [.prebuffer],
            demuxAhead: 2.0, hasAudioClock: true,
            playing: true), 2)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10, holdReasons: [],
            demuxAhead: 2.0, hasAudioClock: false,
            playing: true), 0)
        XCTAssertEqual(P.clockFreezeAction(
            withFrozenSeconds: 10, holdReasons: [],
            demuxAhead: 2.0, hasAudioClock: true,
            playing: false), 0)
    }

    func testPreSeekFrameDiscard() {
        typealias P = PBVRFFmpegPlayer
        XCTAssertTrue(P.shouldDiscardPreSeekFrame(
            withPTS: 55, target: 60))
        XCTAssertFalse(P.shouldDiscardPreSeekFrame(
            withPTS: 59.95, target: 60))
        XCTAssertFalse(P.shouldDiscardPreSeekFrame(
            withPTS: 60.5, target: 60))
        XCTAssertFalse(P.shouldDiscardPreSeekFrame(
            withPTS: 5, target: -1))
    }

    /// 1.8.258 拖进度条卡死: discard decode of a
    /// long GOP remainder froze the pipeline for
    /// seconds; past the 0.8s cap the exact
    /// landing is abandoned.
    func testSeekDiscardWallClockCap() {
        typealias P = PBVRFFmpegPlayer
        XCTAssertFalse(P.shouldAbandonSeekDiscardArmed(at: 100, now: 100.5))
        XCTAssertTrue(P.shouldAbandonSeekDiscardArmed(at: 100, now: 101))
        XCTAssertFalse(P.shouldAbandonSeekDiscardArmed(at: 0, now: 9999))
    }

    /// 周期卡 regression (2026-12-31 log): stable
    /// 27-30fps at frontier lag ~0.83 must never
    /// resync; only sustained unbounded desync
    /// does, with a cooldown between jumps.
    func testResyncPolicyStableLagNeverTriggers() {
        typealias P = PBVRFFmpegPlayer
        // Log values: frontier lag 0.80-0.83 in
        // stable segments, displayed lag 0.5-0.8.
        for lag in [0.53, 0.8, 0.83, 1.2, 1.6] {
            XCTAssertFalse(P.shouldResync(
                withFrontierLag: lag,
                sustainedSeconds: 60,
                secondsSinceLastResync: 1e9),
                "lag \(lag) must not resync")
        }
        // Past the bound but not sustained, or
        // inside the 12s cooldown: hold.
        XCTAssertFalse(P.shouldResync(
            withFrontierLag: 1.7, sustainedSeconds: 0.5,
            secondsSinceLastResync: 1e9))
        XCTAssertFalse(P.shouldResync(
            withFrontierLag: 1.7, sustainedSeconds: 2,
            secondsSinceLastResync: 5))
        // Sustained past cooldown: resync.
        XCTAssertTrue(P.shouldResync(
            withFrontierLag: 1.7, sustainedSeconds: 1,
            secondsSinceLastResync: 12))
        // Emergency desync bypasses cooldown after
        // a brief sustain, never instantly.
        XCTAssertFalse(P.shouldResync(
            withFrontierLag: 4.5, sustainedSeconds: 0,
            secondsSinceLastResync: 1))
        XCTAssertTrue(P.shouldResync(
            withFrontierLag: 4.5, sustainedSeconds: 0.3,
            secondsSinceLastResync: 1))
    }

    /// Clock correction: eases audio tempo down
    /// a few percent at stable-降帧 lag, floors
    /// at 0.94, releases as lag clears, never
    /// speeds audio past the user rate, and
    /// ramps slowly enough to be inaudible.
    func testClockCorrectionController() {
        typealias P = PBVRFFmpegPlayer
        // Engage step at real lag is 0.008/s
        // (settles in ~4s, not ~8s of hunting);
        // release is slower (0.002/s) so the
        // matched tempo holds instead of cycling.
        XCTAssertEqual(
            P.clockCorrection(forLag: 0.55,
                              currentCorrection: 1),
            0.992, accuracy: 1e-9)
        XCTAssertEqual(
            P.clockCorrection(forLag: -0.5,
                              currentCorrection: 0.97),
            0.972, accuracy: 1e-9)
        // Sustained 0.55s lag settles near 0.97.
        var c = 1.0
        for _ in 0..<30 {
            c = P.clockCorrection(
                forLag: 0.55, currentCorrection: c)
        }
        XCTAssertEqual(c, 0.957, accuracy: 0.002)
        // Extreme lag floors at 0.90 (3840 resync fix).
        c = 1.0
        for _ in 0..<60 {
            c = P.clockCorrection(
                forLag: 3, currentCorrection: c)
        }
        XCTAssertEqual(c, 0.90, accuracy: 1e-9)
        // Lag cleared / picture ahead: releases
        // back to exactly 1, never above.
        for _ in 0..<60 {
            c = P.clockCorrection(
                forLag: -0.5, currentCorrection: c)
        }
        XCTAssertEqual(c, 1.0, accuracy: 1e-9)
        XCTAssertEqual(
            P.clockCorrection(forLag: 0,
                              currentCorrection: 1),
            1.0, accuracy: 1e-9)
    }

    /// Vend-ahead: a resync jump landing 1.3s
    /// ahead of the clock shows frames on
    /// arrival instead of freezing until their
    /// PTS; exits once the clock catches up.
    func testVendAheadPolicy() {
        typealias P = PBVRFFmpegPlayer
        // Log jump: keyframe pts 525.47, clock
        // 524.16, current frame stale behind.
        XCTAssertTrue(P.shouldVendAhead(
            withQueuedPTS: 525.47, clock: 524.16,
            currentPTS: 523.6, hasCurrent: true,
            aheadMode: true))
        // Stale picture + only future frame:
        // jump even without a prior resync.
        XCTAssertTrue(P.shouldVendAhead(
            withQueuedPTS: 101.3, clock: 100,
            currentPTS: 99.4, hasCurrent: true,
            aheadMode: false))
        // Fresh picture: future frame waits for
        // its PTS (normal sync).
        XCTAssertFalse(P.shouldVendAhead(
            withQueuedPTS: 101.3, clock: 100,
            currentPTS: 99.8, hasCurrent: true,
            aheadMode: false))
        // Far-future landing with a stale picture
        // vends anyway (2026-12-31 log:
        // syncLag=-10.69s, queued=1, decoded=0 —
        // the old 3s cap deadlocked presentation
        // until the clock crawled to that PTS).
        XCTAssertTrue(P.shouldVendAhead(
            withQueuedPTS: 110.7, clock: 100,
            currentPTS: 89.3, hasCurrent: true,
            aheadMode: false))
        XCTAssertTrue(P.shouldVendAhead(
            withQueuedPTS: 103.5, clock: 100,
            currentPTS: 99, hasCurrent: true,
            aheadMode: true))
        // Far-future with a FRESH picture still
        // waits for its PTS (normal sync).
        XCTAssertFalse(P.shouldVendAhead(
            withQueuedPTS: 110.7, clock: 100,
            currentPTS: 99.8, hasCurrent: true,
            aheadMode: false))
        XCTAssertFalse(P.shouldVendAhead(
            withQueuedPTS: -1, clock: 100,
            currentPTS: 99, hasCurrent: true,
            aheadMode: true))
        // Exit when clock catches the picture;
        // decode may run 3s ahead only in mode.
        XCTAssertTrue(P.shouldExitAheadMode(
            withLag: -0.05))
        XCTAssertFalse(P.shouldExitAheadMode(
            withLag: -0.5))
        XCTAssertEqual(
            P.decodeAheadTolerance(withAheadMode: false),
            0.40, accuracy: 1e-9)
        XCTAssertEqual(
            P.decodeAheadTolerance(withAheadMode: true),
            3.0, accuracy: 1e-9)
    }
}
