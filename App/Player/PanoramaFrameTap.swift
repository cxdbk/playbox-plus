import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import ObjectiveC
import VLCKit

/// Real decoded-frame taps for the VR 360 panorama layer.
///
/// Why this exists: the previous VLC/mpv path snapshotted the
/// backend *view* with drawHierarchy. GPU surfaces (mpv's
/// CAMetalLayer via MoltenVK, VLC's sample-buffer/GL drawable)
/// do not composite into a view snapshot, so the capture was
/// uniformly black and VR reported 取帧失败 on every kernel
/// except the system one. Frames must come from the decoder:
///
/// - 系统 (AVPlayer): AVPlayerItemVideoOutput, zero-copy
///   (PlayerEngine.AVBackend, unchanged).
/// - mpv: libmpv render API, MPV_RENDER_API_TYPE_SW into a
///   BGRA CVPixelBuffer (MPVBackend panorama mode,
///   vo=libmpv — the render API owns the VO, so it cannot
///   coexist with the gpu-next wid surface; the controller
///   recreates the backend in tap mode while VR is on).
/// - VLC: libvlc vmem callbacks
///   (libvlc_video_set_format_callbacks +
///   libvlc_video_set_callbacks) into a BGRA
///   CVPixelBufferPool, below. VLCKit does not expose the
///   libvlc_media_player_t or the C symbols in its public
///   headers, so the player pointer is read from the
///   wrapper's ivar and the functions are resolved with
///   dlsym; if either is unavailable in the pinned VLCKit
///   build, installation fails cleanly and VLCBackend falls
///   back to the public snapshot API
///   (saveVideoSnapshotAt + lastSnapshot), which is also a
///   real decoded frame, just slower.

/// BGRA, Metal-compatible CVPixelBuffer pool, recreated when
/// the frame size changes. Not thread-safe by itself: callers
/// serialise (mpv render lock, VLC tap lock, main thread for
/// snapshots).
final class BGRAPixelBufferPool {
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero

    func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        let size = CGSize(width: width, height: height)
        if pool == nil || poolSize != size {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String:
                    kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                // IOSurface backing is what
                // CVMetalTextureCacheCreateTextureFromImage
                // needs for a zero-copy texture.
                kCVPixelBufferIOSurfacePropertiesKey as String:
                    [String: Any](),
            ]
            var created: CVPixelBufferPool?
            // Cap the pool (v1.8.143): uncapped, a
            // GPU/compositor backlog retained frame
            // after frame through completed handlers
            // and latest/in-flight holds — memory and
            // heat climbed until the app died seconds
            // into VLC/mpv VR on device. Exhaustion
            // now returns nil: VLC falls to scratch,
            // mpv skips the frame.
            let poolAttributes: [String: Any] = [
                // Literal key: the C constant is not
                // imported into Swift (CI #184).
                "CVPixelBufferPoolMaximumBufferCount": 6,
            ]
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                attributes as CFDictionary,
                &created) == kCVReturnSuccess,
                let created else {
                pool = nil
                poolSize = .zero
                return nil
            }
            pool = created
            poolSize = size
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault, pool,
            &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    /// Bytes-per-row a buffer from this pool will have at the
    /// given size (VLC's format callback must publish the
    /// pitch before any frame is locked).
    func bytesPerRow(width: Int, height: Int) -> Int? {
        guard let probe = makeBuffer(width: width,
                                     height: height)
        else { return nil }
        return CVPixelBufferGetBytesPerRow(probe)
    }

    func reset() {
        pool = nil
        poolSize = .zero
    }

    /// CGImage (VLC snapshot fallback) -> BGRA pixel buffer.
    /// Memory row 0 is the image top, matching the panorama
    /// shader's v=0 at the equirect north pole.
    func makeBuffer(from cgImage: CGImage) -> CVPixelBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        guard let buffer = makeBuffer(width: width,
                                      height: height)
        else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base, width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst
                    .rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.draw(cgImage, in: CGRect(
            x: 0, y: 0, width: width, height: height))
        return buffer
    }
}

/// Biplanar YCbCr plane layout + colour conversion for the
/// panorama shader, negotiated from the pixel buffer's
/// actual format — the rPlayer pipeline does exactly this
/// (offscreenNV12/YUV/RGB shader variants with a
/// yuvToBGRMatrix + colorOffset + leftShift uniform set).
/// The old code assumed every biplanar frame was 8-bit
/// full-range BT.709 NV12 and sampled it as r8/rg8: an
/// 8K60 10-bit HEVC source decodes to P010 (16-bit
/// planes, limited range, BT.2020), so the shader read
/// every second byte as a sample — the green/purple
/// mosaic花屏 in the 1.8.169 device screenshot, at a
/// perfectly healthy-looking 29fps.
/// User-selectable VR quality (rPlayer 流畅度档位):
/// 原画 = native drawable + full source width;
/// 均衡 = full source width, drawable pixel budget;
/// 流畅 = explicit user-chosen 4096 source cap +
/// 30fps tier. Default 均衡 never downscales source.
enum VRQuality: String, CaseIterable {
    case original, balanced, smooth
    var label: String {
        switch self {
        case .original: return "原画"
        case .balanced: return "均衡"
        case .smooth: return "流畅"
        }
    }
    var next: VRQuality {
        switch self {
        case .original: return .balanced
        case .balanced: return .smooth
        case .smooth: return .original
        }
    }
    /// Source width cap sent to FF pipeline:
    /// 0 = full source (budget estimate bypassed,
    /// memory/thermal safety still applies).
    var sourceCapWidth: Int {
        self == .smooth ? 4096 : 0
    }
    var presentCap: Int { self == .smooth ? 30 : 60 }
    var drawableMaxPixels: CGFloat {
        switch self {
        case .original: return 6_000_000
        case .balanced: return 3_400_000
        case .smooth: return 1_400_000
        }
    }
    var drawableMaxSide: CGFloat {
        self == .original ? 4096 : 2560
    }
    /// Shader sampler anisotropy (oblique equirect
    /// minification sharpness); smooth trades it.
    var anisotropy: Bool { self != .smooth }
}

struct PanoramaColorConversion: Equatable {
    /// 8 or 10; 10-bit planes are sampled as r16/rg16.
    var bitDepth: Int
    var fullRange: Bool
    /// Rows of rgb = M · (y, u, v) + offset, with the
    /// range expansion folded in. Sampled values are
    /// normalised: 8-bit by /255, P010 by its 16-bit
    /// container (10-bit code << 6, so /65535 ≈ /1023).
    var rowR: SIMD4<Float>
    var rowG: SIMD4<Float>
    var rowB: SIMD4<Float>
    /// 0 SDR, 1 PQ, 2 HLG (shader EOTF + tonemap;
    /// ignoring PQ washed HDR sources out).
    var transfer: Int = 0
    var label: String {
        "\(bitDepth == 10 ? "P010" : "NV12")-"
            + "\(bitDepth)\(fullRange ? "F" : "V")"
    }
}

/// Nil for formats the shader cannot sample correctly
/// (422, RGB biplanar, …): showing nothing and falling
/// back beats sampling planes with the wrong layout.
func panoramaColorConversion(
    pixelFormat: OSType,
    matrixName: String?,
    primariesName: String? = nil,
    transferName: String? = nil)
    -> PanoramaColorConversion? {
    let bitDepth: Int
    let fullRange: Bool
    switch pixelFormat {
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        bitDepth = 8; fullRange = false
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        bitDepth = 8; fullRange = true
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        bitDepth = 10; fullRange = false
    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
        bitDepth = 10; fullRange = true
    default:
        return nil
    }
    let kr: Double, kb: Double
    switch matrixName {
    case "ITU_R_601_4", "SMPTE_240M_1995":
        kr = 0.299; kb = 0.114
    case "ITU_R_2020":
        kr = 0.2627; kb = 0.0593
    default: // ITU_R_709_2 and untagged
        kr = 0.2126; kb = 0.0722
    }
    let kg = 1 - kr - kb
    // Normalised code ranges.
    let maxCode = bitDepth == 10 ? 1023.0 : 255.0
    let yLo = fullRange ? 0.0
        : (bitDepth == 10 ? 64.0 : 16.0) / maxCode
    let yHi = fullRange ? 1.0
        : (bitDepth == 10 ? 940.0 : 235.0) / maxCode
    let uvLo = fullRange ? 0.0
        : (bitDepth == 10 ? 64.0 : 16.0) / maxCode
    let uvHi = fullRange ? 1.0
        : (bitDepth == 10 ? 960.0 : 240.0) / maxCode
    let uvMid = (bitDepth == 10 ? 512.0 : 128.0) / maxCode
    let yS = 1 / (yHi - yLo)
    let uvS = 1 / (uvHi - uvLo)
    // R = Y' + (1-kr)/0.5 · V', B = Y' + (1-kb)/0.5 · U',
    // G = Y' - kr(1-kr)/(0.5kg) · V' - kb(1-kb)/(0.5kg) · U'
    // with Y' = (y-yLo)·yS, U'/V' = (u-uvMid)·uvS.
    let rV = (1 - kr) / 0.5 * uvS
    let bU = (1 - kb) / 0.5 * uvS
    let gV = -kr * (1 - kr) / (0.5 * kg) * uvS
    let gU = -kb * (1 - kb) / (0.5 * kg) * uvS
    func row(_ u: Double, _ v: Double) -> SIMD4<Float> {
        SIMD4<Float>(Float(yS), Float(u), Float(v),
                     Float(-yS * yLo - u * uvMid - v * uvMid))
    }
    // Gamut: matrix above yields source-primaries
    // RGB; the drawable is sRGB/BT.709. Showing
    // BT.2020 RGB as 709 desaturates/washes colour
    // (画质不行 partly this). Fold 2020->709 (and
    // 601->709 approx) into the rows.
    let gamut: [[Double]]
    switch primariesName {
    case "ITU_R_2020":
        gamut = [[1.6605, -0.5876, -0.0728],
                 [-0.1246, 1.1329, -0.0083],
                 [-0.0182, -0.1006, 1.1187]]
    case "SMPTE_C", "ITU_R_601_4":
        gamut = [[0.9395, 0.0503, 0.0102],
                 [0.0177, 0.9658, 0.0165],
                 [-0.0016, -0.0044, 1.0060]]
    default:
        gamut = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
    }
    let src = [row(0, rV), row(gU, gV), row(bU, 0)]
    func fold(_ g: [Double]) -> SIMD4<Float> {
        var out = SIMD4<Float>(0, 0, 0, 0)
        for i in 0..<3 {
            out += Float(g[i]) * src[i]
        }
        return out
    }
    let transfer: Int
    switch transferName {
    case "SMPTE_ST_2084_PQ": transfer = 1
    case "ITU_R_2100_HLG": transfer = 2
    default: transfer = 0
    }
    return PanoramaColorConversion(
        bitDepth: bitDepth, fullRange: fullRange,
        rowR: fold(gamut[0]), rowG: fold(gamut[1]),
        rowB: fold(gamut[2]), transfer: transfer)
}

/// Printable fourcc for a CVPixelBuffer OSType
/// ('x420' = P010 video-range, '420v' = NV12
/// video-range, '420f' = NV12 full-range, 'BGRA').
/// First-frame diagnostics must name the buffer's
/// actual format, not the format the pipeline
/// assumed it asked VideoToolbox for.
func panoramaOSTypeFourCC(_ pixelFormat: OSType) -> String {
    let bytes: [UInt8] = [
        UInt8((pixelFormat >> 24) & 0xff),
        UInt8((pixelFormat >> 16) & 0xff),
        UInt8((pixelFormat >> 8) & 0xff),
        UInt8(pixelFormat & 0xff),
    ]
    let printable = bytes.allSatisfy {
        $0 >= 0x20 && $0 < 0x7f
    }
    guard printable else {
        return String(format: "0x%08x", pixelFormat)
    }
    return String(bytes: bytes, encoding: .ascii)
        ?? String(format: "0x%08x", pixelFormat)
}

/// Presentation tier (MTKView fps + FF decode
/// thinning target) for a source rate. 60 only when
/// the source actually runs faster than 40fps and
/// the device is not hot. Serious thermal (state 2,
/// routine under sustained iPhone decode) sheds
/// 60 -> 30 only; 20 is reserved for critical. The
/// old serious -> 20, stacked on drawable x0.66 and
/// a width cap, triple-shed one signal (1.8.186
/// log: thermal2 tier20 cap2048 present2fps).
/// A misread source rate (0/29.97 metadata on a
/// 59.94 stream) therefore pins the tier at 30 —
/// the tier-change log prints the source rate it
/// used so that case is visible in a device log.
///
/// 均衡 (balanced) with an 8K-class source
/// (width >= 6144) faster than 40fps defaults to
/// tier30 (1.8.240): device log 8192x4096 P010
/// 59.94 at tier60 decoded only ~28/s, syncLag
/// grew to 2.76s, resync discarded 243 packets in
/// one window and present fell to 2fps — the
/// periodic 播几秒卡几秒. Tier30 + skip_nonref from
/// the first frame decodes the ~30 reference
/// pictures/s the hardware sustains, PTS advancing
/// in realtime. 原画 keeps tier60 (explicit user
/// choice), 流畅 is already 30. Smaller sources
/// keep 60 in 均衡. Thermal serious/critical
/// still shed 60 -> 30/20.
func panoramaPresentTier(
    sourceFPS: Double,
    thermalState: ProcessInfo.ThermalState,
    quality: VRQuality = .balanced,
    sourceWidth: Int = 0) -> Int {
    // 1.8.295: no artificial 30 cap for 8K in
    // 均衡 and no serious-thermal shed. The old
    // caps pinned render+decode at 30 before the
    // hardware was ever asked for full rate
    // (VR Player on the same iPad runs visibly
    // faster); lag-based skip_nonref below is
    // the only fallback, engaged by measured
    // lag, not by width. Render redraws the
    // latest frame at display rate (pose
    // reprojection), so turning stays smooth
    // even when decode lands below source rate.
    // Only critical thermal sheds, to 30.
    _ = sourceWidth
    let base = min(quality.presentCap,
                   sourceFPS > 40 ? 60 : 30)
    switch thermalState {
    case .critical: return min(base, 30)
    default: return base
    }
}

/// Cap for panorama tap frames: equirect sources are commonly
/// 3840x1920 or larger; the SW/vmem conversion and the Metal
/// upload both scale with pixels, and 2048 wide is already
/// past what a phone FOV slice can show. Aspect is preserved
/// (the shader treats the whole frame as the panorama, so
/// distorting it would bend the sphere).
func panoramaTapSize(videoWidth: Int,
                     videoHeight: Int,
                     maxWidth: Int = 2048) -> (width: Int,
                                                 height: Int) {
    // 2048 default: the mpv SW render / VLC vmem
    // conversion is CPU work per pixel. Fixed 2560
    // (1.8.111, for画质) made mpv VR非常卡 and VLC VR
    // crash on device — the conversion saturated the
    // CPU / memory bandwidth next to a 4K hardware
    // decode, at a fixed 60fps schedule. VLC keeps the
    // fixed 2048 (its format is negotiated once at vout
    // open); mpv passes an adaptive maxWidth instead
    // (panoramaTapLevel below): it only earns 2560 when
    // the measured SW-render cost leaves real headroom,
    // and drops to 1600 when the render cannot keep up.
    guard videoWidth > 0, videoHeight > 0,
          maxWidth >= 2 else { return (0, 0) }
    var width = videoWidth
    var height = videoHeight
    if width > maxWidth {
        height = height * maxWidth / width
        width = maxWidth
    }
    // Even dimensions: chroma subsampling in the decoders
    // and the BGRA converters both prefer them.
    width = max(2, width & ~1)
    height = max(2, height & ~1)
    return (width, height)
}

/// Adaptive mpv tap width: pick the next level from the
/// measured SW-render cost. Step down when one render
/// eats most of the frame budget (the decoder and the
/// Metal draw still need CPU/GPU time beside it); step
/// up only with clear headroom and a source wider than
/// the current level, so画质 rises on content the phone
/// actually sustains instead of a fixed guess. Pure, so
/// the thresholds are unit-testable off device.
func panoramaTapLevel(current: Int,
                      levels: [Int],
                      renderCost: TimeInterval,
                      sourceFPS: Double,
                      sourceWidth: Int) -> Int {
    guard levels.indices.contains(current),
          renderCost > 0 else { return current }
    // 60fps sources halve the per-frame budget.
    let budget: TimeInterval = sourceFPS > 40 ? 0.014 : 0.026
    if renderCost > budget, current > 0 {
        return current - 1
    }
    if renderCost < budget * 0.35,
       current < levels.count - 1,
       sourceWidth > levels[current] {
        return current + 1
    }
    return current
}

/// Minimum seconds between mpv tap render *starts*.
/// The old gate capped the tap at 20fps (12 under any
/// serious thermal) while the panorama draw runs at
/// 30fps and VR sources at 30/60fps: 20 unique frames
/// spread over 30 draws is an uneven 2-1-2-1 cadence —
/// the 一卡一卡 judder the user reported on mpv while
/// VLC (vmem, unthrottled, pushes at source rate) was
/// smooth on the same file. The tap width has since
/// dropped to 960-1600 (the 20 cap dates from the
/// 2048-wide heat/crash era), so pace at the draw
/// rate instead: 30fps normally, shedding only under
/// real heat (serious 20, critical 12, mirroring
/// panoramaPresentTier). A slow SW render still
/// cannot saturate the queue: the interval stretches
/// to 1.5x the measured render cost (<=~67% duty on
/// the render queue, leaving the decoder CPU), and
/// the adaptive width steps down when cost stays
/// over budget. Pure, so the pacing is unit-testable.
func panoramaTapInterval(
    renderCost: TimeInterval,
    thermalState: ProcessInfo.ThermalState)
    -> TimeInterval {
    let fpsCap: Double
    switch thermalState {
    case .critical: fpsCap = 12
    case .serious: fpsCap = 20
    default: fpsCap = 30
    }
    let frameInterval = 1.0 / fpsCap
    guard renderCost > 0 else { return frameInterval }
    return max(frameInterval,
               min(renderCost * 1.5, 0.1))
}

/// Minimum seconds between presents while the
/// viewpoint is being dragged. The old fixed
/// 0.05s swipe guard sat ABOVE the tier30 draw
/// tick (33ms): presents landed on alternate
/// ticks, so turning the head ran at an uneven
/// ~15fps while the picture itself presented
/// 23-26 — 转头抽, distinct from decode judder.
/// Cap only above the tier rate (a 120Hz display
/// link must not present faster than the tier):
/// 0.9/tier is just under one tick at every
/// tier, so no tick is ever skipped by this
/// guard; drawable timeout remains the GPU
/// backpressure. Pure, unit-tested.
func panoramaDragPresentInterval(tier: Int)
    -> TimeInterval {
    tier > 0 ? 0.9 / Double(tier) : 0
}

/// Metal drawable size for the panorama layer: bounds ×
/// native scale, capped by total pixels so the fragment
/// shader (atan2/asin per pixel) never runs at full iPad
/// native resolution (2732×2048 ≈ 5.6Mpx/frame — the
/// iPad black/lag path). The old flat 1920 long-side cap
/// also cut phones to 1920×887 (1.7Mpx) and the
/// compositor upscaled that to the 2778-wide panel —
/// visibly soft VR. A 2.4Mpx budget gives a phone
/// ~2280×1050 while an iPad stays ~1850×1300, both well
/// under native; unchanged-frame draws are skipped in
/// the coordinator, so the extra fragments only run
/// when the picture or the viewpoint actually changes.
/// Zero/tiny bounds (view created at .zero, mid-rotation)
/// return .zero so callers skip the draw instead of
/// baking a degenerate drawable.
func panoramaDrawableSize(
    bounds: CGSize, scale: CGFloat,
    quality: VRQuality = .balanced) -> CGSize {
    guard bounds.width > 1, bounds.height > 1,
          scale > 0 else { return .zero }
    // 原画: native drawable (iPad 2388x1668) — the
    // old flat 2.4Mpx cap upscaled ~1.3x on iPad
    // and read as soft/画质不行. 均衡 raises budget
    // to 3.4Mpx (near-native iPad, native phone);
    // only user-chosen 流畅 drops to 1.4Mpx.
    let maxSide = quality.drawableMaxSide
    let maxPixels = quality.drawableMaxPixels
    var width = bounds.width * scale
    var height = bounds.height * scale
    let longest = max(width, height)
    if longest > maxSide {
        width *= maxSide / longest
        height *= maxSide / longest
    }
    let pixels = width * height
    if pixels > maxPixels {
        let factor = (maxPixels / pixels).squareRoot()
        width *= factor
        height *= factor
    }
    return CGSize(width: max(2, width.rounded()),
                  height: max(2, height.rounded()))
}

// MARK: - VLC vmem tap

/// Owns the vmem frame pool and the latest displayed frame.
/// libvlc calls lock/unlock/display on its vout thread;
/// panoramaPixelBuffer() reads on the main thread. All state
/// is behind one lock; the lock is never held across a libvlc
/// call back into the player.
final class VLCVMemTap {
    /// One picture handed to libvlc by lockBuffer and not
    /// yet retired by display/cleanup/invalidate.
    private struct InFlight {
        let buffer: CVPixelBuffer
        /// Base address currently locked by us (lockBuffer
        /// locks, unlockBuffer unlocks; a stranded picture
        /// must be unlocked before its retain is released
        /// or the pool buffer returns still-locked).
        var baseLocked: Bool
        /// False for scratch pictures: real memory libvlc
        /// may write, but never published as `latest`.
        let publish: Bool
        /// Balances the passRetained that made the picture
        /// identity (the buffer itself, or a token object
        /// for scratch so repeated scratch handouts never
        /// share one identity).
        let releaseIdentity: () -> Void
    }

    private let lock = NSLock()
    private let pool = BGRAPixelBufferPool()
    private var negotiatedSize = CGSize.zero
    private var latest: CVPixelBuffer?
    private var inFlight: [UnsafeMutableRawPointer: InFlight] = [:]
    /// Discard surface for lockBuffer when no publishable
    /// buffer can be handed out (pool exhausted, vout
    /// already cleaned up, tap invalidated but a late
    /// vout thread still calls in). libvlc writes through
    /// planes[0] unconditionally, so lock must always
    /// return a real plane of the negotiated size; the
    /// old fallback handed it `latest` itself, i.e. it
    /// overwrote the frame the panorama shader was
    /// sampling — tearing/闪屏, and the coordinator's
    /// buffer-identity texture cache never saw a "new"
    /// frame. Scratch is never vended, so overwriting it
    /// is invisible.
    private var scratch: CVPixelBuffer?
    /// True between setupFormat/prepareFixedSize and
    /// cleanup/invalidate: only then may lockBuffer hand
    /// out publishable pool buffers.
    private var acceptingFrames = false
    /// Vout lifecycle for teardown: the opaque retain may
    /// only be released once no vout can call back, which
    /// is exactly "never opened, or cleanup observed".
    /// VLCKit's stop() returning does not by itself prove
    /// the vout thread exited.
    private var voutOpened = false
    private var voutActive = false
    /// Set by the installer: false when the build has no
    /// format callbacks, so no cleanup signal exists and
    /// teardown must fall back to a grace delay.
    var cleanupSignalAvailable = false

    var hasFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest != nil
    }

    /// No vout can call into the tap any more.
    var voutClosedOrNeverOpened: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !voutOpened || !voutActive
    }

    func latestFrame() -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// libvlc_video_format_cb: negotiate BGRA at (capped)
    /// source size. Returns the number of picture buffers
    /// libvlc may queue.
    func setupFormat(
        chroma: UnsafeMutablePointer<CChar>?,
        width: UnsafeMutablePointer<UInt32>?,
        height: UnsafeMutablePointer<UInt32>?,
        pitches: UnsafeMutablePointer<UInt32>?,
        lines: UnsafeMutablePointer<UInt32>?) -> UInt32 {
        guard let chroma, let width, let height,
              let pitches, let lines else { return 0 }
        let incoming = String(
            bytes: (0..<4).map {
                UInt8(bitPattern: chroma[$0])
            }, encoding: .ascii) ?? "?"
        AppLog.log(
            "VLC vmem setup incoming chroma=\(incoming) "
            + "\(width.pointee)x\(height.pointee)",
            category: "player")
        // 1280 cap for VLC vmem: the RV32 conversion
        // is CPU per pixel; 2048 + software decode
        // crashed on iPhone (v1.8.139). Hardware
        // decode is back on and the Metal shader
        // upscales the FOV slice.
        let size = panoramaTapSize(
            videoWidth: Int(width.pointee),
            videoHeight: Int(height.pointee),
            maxWidth: 960)
        guard size.width > 0, size.height > 0 else { return 0 }
        // FourCC, not NUL-terminated. "RV32" is libvlc's
        // documented vmem chroma (BGRX in memory on
        // little-endian, matching our BGRA pool; alpha is
        // undefined and the shader forces it to 1).
        // "BGRA" is not a vmem chroma libvlc negotiates —
        // opening VR on VLC crashed immediately.
        let fourCC: [CChar] = [82, 86, 51, 50]
        for index in 0..<4 { chroma[index] = fourCC[index] }
        lock.lock()
        negotiatedSize = CGSize(width: size.width,
                                height: size.height)
        if scratch != nil,
           CVPixelBufferGetWidth(scratch!) != size.width
            || CVPixelBufferGetHeight(scratch!)
                != size.height {
            scratch = nil
        }
        let pitch = pool.bytesPerRow(width: size.width,
                                     height: size.height)
        if pitch != nil {
            acceptingFrames = true
            voutOpened = true
            voutActive = true
        }
        lock.unlock()
        guard let pitch, pitch >= size.width * 4 else { return 0 }
        AppLog.log(
            "VLC vmem format: RV32 \(size.width)x"
            + "\(size.height) pitch=\(pitch)",
            category: "player")
        width.pointee = UInt32(size.width)
        height.pointee = UInt32(size.height)
        pitches[0] = UInt32(pitch)
        lines[0] = UInt32(size.height)
        // Single-plane format: clear the rest of the
        // tables so libvlc never reads uninitialised
        // pitch/line values for planes 1-3.
        for index in 1..<4 {
            pitches[index] = 0
            lines[index] = 0
        }
        return 3
    }

    /// Fixed-format variant (libvlc_video_set_format) for
    /// builds without format callbacks: the size is chosen
    /// up front and libvlc scales/converts into it.
    func prepareFixedSize(width: Int, height: Int) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        negotiatedSize = CGSize(width: width, height: height)
        let pitch = pool.bytesPerRow(width: width,
                                     height: height)
        if pitch != nil {
            acceptingFrames = true
            voutOpened = true
            // No cleanup callback on this path; teardown
            // uses cleanupSignalAvailable == false.
            voutActive = true
        }
        return pitch
    }

    /// libvlc_video_lock_cb: hand libvlc a pool buffer's
    /// base address; the returned pointer identifies the
    /// picture to unlock/display. Always returns a real
    /// plane (scratch if nothing publishable is available)
    /// — a nil plane is written through and crashes.
    func lockBuffer(
        planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
        -> UnsafeMutableRawPointer? {
        guard let planes else { return nil }
        for index in 0..<4 { planes[index] = nil }
        lock.lock()
        let size = negotiatedSize
        var buffer: CVPixelBuffer?
        var publish = false
        if acceptingFrames, size.width > 0 {
            buffer = pool.makeBuffer(width: Int(size.width),
                                     height: Int(size.height))
            publish = buffer != nil
        }
        if buffer == nil {
            // Scratch, sized to the negotiated format so
            // libvlc's pitch/line writes stay in bounds.
            // Before any format was negotiated there is no
            // size to honour; a 2x2 surface at least keeps
            // the pointer valid (libvlc cannot be decoding
            // into a format it never negotiated).
            let scratchWidth = max(2, Int(size.width))
            let scratchHeight = max(2, Int(size.height))
            if let existing = scratch,
               CVPixelBufferGetWidth(existing) == scratchWidth,
               CVPixelBufferGetHeight(existing)
                   == scratchHeight {
                buffer = existing
            } else {
                buffer = pool.makeBuffer(width: scratchWidth,
                                         height: scratchHeight)
                scratch = buffer
            }
            publish = false
        }
        lock.unlock()
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        guard let base = CVPixelBufferGetBaseAddress(buffer)
        else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return nil
        }
        planes[0] = base
        // Picture identity: publishable buffers identify
        // themselves (retained); scratch gets a fresh
        // token per handout so two concurrent scratch
        // pictures never alias in inFlight.
        let picture: UnsafeMutableRawPointer
        let releaseIdentity: () -> Void
        if publish {
            picture = Unmanaged.passRetained(buffer).toOpaque()
            releaseIdentity = {
                Unmanaged<CVPixelBuffer>.fromOpaque(picture)
                    .release()
            }
        } else {
            let token = NSObject()
            picture = Unmanaged.passRetained(token).toOpaque()
            releaseIdentity = {
                Unmanaged<NSObject>.fromOpaque(picture).release()
            }
        }
        lock.lock()
        inFlight[picture] = InFlight(
            buffer: buffer, baseLocked: true,
            publish: publish, releaseIdentity: releaseIdentity)
        // Never prune-release here: a frame libvlc has not
        // displayed yet may still be queued in its vout and
        // displayed later — releasing its retain recycled
        // the pool buffer under libvlc (device: VLC VR
        // crashed after a while). The negotiated queue is
        // 3 pictures, so inFlight stays bounded; stranded
        // entries are released in cleanup()/invalidate().
        lock.unlock()
        return picture
    }

    /// libvlc_video_unlock_cb: decode copy is done; the
    /// buffer stays retained (inFlight) until display, so
    /// its contents cannot be recycled under the renderer.
    func unlockBuffer(picture: UnsafeMutableRawPointer?) {
        guard let picture else { return }
        lock.lock()
        guard var entry = inFlight[picture],
              entry.baseLocked else {
            // Unknown or already-unlocked picture (repeat
            // unlock, retired by cleanup): dereferencing
            // or double-unlocking it is the crash path.
            lock.unlock()
            return
        }
        entry.baseLocked = false
        inFlight[picture] = entry
        lock.unlock()
        CVPixelBufferUnlockBaseAddress(entry.buffer, [])
    }

    /// libvlc_video_display_cb: this frame is on screen now;
    /// publish it as the panorama source.
    func display(picture: UnsafeMutableRawPointer?) {
        guard let picture else { return }
        lock.lock()
        // libvlc can display the same picture again
        // (paused redraw, first-frame repeat on seek).
        // Only the first display owns the inFlight entry;
        // a repeat must not release it again — that
        // over-release crashed VLC VR on open.
        guard let entry = inFlight.removeValue(
            forKey: picture) else {
            lock.unlock()
            return
        }
        if entry.publish {
            latest = entry.buffer
        }
        lock.unlock()
        if entry.baseLocked {
            // Display without a preceding unlock: balance
            // lockBuffer's base-address lock before the
            // buffer can recycle through the pool.
            CVPixelBufferUnlockBaseAddress(entry.buffer, [])
        }
        entry.releaseIdentity()
    }

    /// Release every stranded inFlight entry (frames
    /// libvlc dropped or a vout that closed mid-frame),
    /// unlocking base addresses first.
    private func retireStranded() {
        lock.lock()
        let stranded = Array(inFlight.values)
        inFlight = [:]
        lock.unlock()
        for entry in stranded {
            if entry.baseLocked {
                CVPixelBufferUnlockBaseAddress(entry.buffer, [])
            }
            entry.releaseIdentity()
        }
    }

    /// libvlc_video_cleanup_cb: vout closed. Drop the pool;
    /// keep `latest` so a paused panorama does not blank.
    /// negotiatedSize is kept so a late lockBuffer can
    /// still size its scratch surface correctly.
    func cleanup() {
        lock.lock()
        acceptingFrames = false
        voutActive = false
        pool.reset()
        lock.unlock()
        retireStranded()
    }

    /// Player stopped for good: release everything libvlc
    /// might still reference. Only call after stop()
    /// returns and the vout is known closed (see
    /// voutClosedOrNeverOpened) — libvlc copies the
    /// callback pointers when the vout opens, so clearing
    /// them earlier does not revoke a live vout's copy,
    /// and a late lock/display after invalidate must land
    /// on scratch / unknown-picture no-ops, never on
    /// freed state.
    func invalidate() {
        lock.lock()
        acceptingFrames = false
        voutActive = false
        latest = nil
        scratch = nil
        pool.reset()
        lock.unlock()
        retireStranded()
    }
}

/// C callbacks: non-capturing, the tap arrives via opaque.
/// Top-level functions, not static methods: a C function
/// pointer can only be formed from a reference to a 'func'
/// or a literal closure (CI #138).
private func vlcVMemLock(
        _ opaque: UnsafeMutableRawPointer?,
        _ planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
        -> UnsafeMutableRawPointer? {
        guard let opaque else { return nil }
        return Unmanaged<VLCVMemTap>.fromOpaque(opaque)
            .takeUnretainedValue().lockBuffer(planes: planes)
    }
private func vlcVMemUnlock(
        _ opaque: UnsafeMutableRawPointer?,
        _ picture: UnsafeMutableRawPointer?,
        _ planes: UnsafePointer<UnsafeMutableRawPointer?>?) {
        guard let opaque else { return }
        Unmanaged<VLCVMemTap>.fromOpaque(opaque)
            .takeUnretainedValue()
            .unlockBuffer(picture: picture)
    }
private func vlcVMemDisplay(
        _ opaque: UnsafeMutableRawPointer?,
        _ picture: UnsafeMutableRawPointer?) {
        guard let opaque else { return }
        Unmanaged<VLCVMemTap>.fromOpaque(opaque)
            .takeUnretainedValue().display(picture: picture)
    }
private func vlcVMemFormat(
        _ opaque: UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
        _ chroma: UnsafeMutablePointer<CChar>?,
        _ width: UnsafeMutablePointer<UInt32>?,
        _ height: UnsafeMutablePointer<UInt32>?,
        _ pitches: UnsafeMutablePointer<UInt32>?,
        _ lines: UnsafeMutablePointer<UInt32>?) -> UInt32 {
        guard let opaque, let tapPointer = opaque.pointee
        else { return 0 }
        return Unmanaged<VLCVMemTap>.fromOpaque(tapPointer)
            .takeUnretainedValue()
            .setupFormat(chroma: chroma, width: width,
                         height: height, pitches: pitches,
                         lines: lines)
    }
private func vlcVMemCleanup(_ opaque: UnsafeMutableRawPointer?) {
        guard let opaque else { return }
        Unmanaged<VLCVMemTap>.fromOpaque(opaque)
            .takeUnretainedValue().cleanup()
}

private typealias VLCLockCallback = @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
    -> UnsafeMutableRawPointer?
private typealias VLCUnlockCallback = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?,
    UnsafePointer<UnsafeMutableRawPointer?>?) -> Void
private typealias VLCDisplayCallback = @convention(c) (
    UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
private typealias VLCFormatCallback = @convention(c) (
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
    UnsafeMutablePointer<CChar>?,
    UnsafeMutablePointer<UInt32>?,
    UnsafeMutablePointer<UInt32>?,
    UnsafeMutablePointer<UInt32>?,
    UnsafeMutablePointer<UInt32>?) -> UInt32
private typealias VLCCleanupCallback = @convention(c) (
    UnsafeMutableRawPointer?) -> Void
private typealias VLCSetCallbacks = @convention(c) (
    UnsafeMutableRawPointer?, VLCLockCallback?,
    VLCUnlockCallback?, VLCDisplayCallback?,
    UnsafeMutableRawPointer?) -> Void
private typealias VLCSetFormatCallbacks = @convention(c) (
    UnsafeMutableRawPointer?, VLCFormatCallback?,
    VLCCleanupCallback?) -> Void
private typealias VLCSetFormat = @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<CChar>?,
    UInt32, UInt32, UInt32) -> Void

/// A live vmem installation. The opaque retain keeps the tap
/// alive for libvlc; release it only after the player has
/// fully stopped (see VLCVMemTap.invalidate).
struct VLCVMemInstallation {
    let tap: VLCVMemTap
    private let opaque: UnsafeMutableRawPointer
    private let playerPointer: UnsafeMutableRawPointer
    private let setCallbacks: VLCSetCallbacks
    private let setFormatCallbacks: VLCSetFormatCallbacks?

    fileprivate init(tap: VLCVMemTap,
                     opaque: UnsafeMutableRawPointer,
                     playerPointer: UnsafeMutableRawPointer,
                     setCallbacks: VLCSetCallbacks,
                     setFormatCallbacks: VLCSetFormatCallbacks?) {
        self.tap = tap
        self.opaque = opaque
        self.playerPointer = playerPointer
        self.setCallbacks = setCallbacks
        self.setFormatCallbacks = setFormatCallbacks
    }

    /// Detach before stop(): prevents a *new* vout from
    /// picking the callbacks up. A vout that already copied
    /// them keeps calling until it closes, which is why the
    /// opaque retain is released separately, after stop.
    func uninstall() {
        setCallbacks(playerPointer, nil, nil, nil, nil)
        setFormatCallbacks?(playerPointer, nil, nil)
    }

    func releaseOpaque() {
        Unmanaged<VLCVMemTap>.fromOpaque(opaque).release()
    }
}

enum VLCVMemInstaller {
    /// Install vmem callbacks on VLCKit's player. Must run
    /// before playback starts (the vout copies the callbacks
    /// when it opens) and the drawable must not be set, or
    /// libvlc renders to the drawable instead. Returns nil
    /// when the pinned VLCKit build does not expose the
    /// player pointer or the libvlc symbols — the caller
    /// then uses the snapshot fallback.
    static func install(player: VLCMediaPlayer)
        -> VLCVMemInstallation? {
        guard let playerPointer = libVLCPlayerPointer(player),
              let setCallbacks = resolve(
                "libvlc_video_set_callbacks",
                as: VLCSetCallbacks.self)
        else { return nil }
        let tap = VLCVMemTap()
        let opaque = Unmanaged.passRetained(tap).toOpaque()
        let setFormatCallbacks = resolve(
            "libvlc_video_set_format_callbacks",
            as: VLCSetFormatCallbacks.self)
        tap.cleanupSignalAvailable = setFormatCallbacks != nil
        // Callbacks first, format second (libvlc docs
        // order): registering format callbacks before
        // the lock/unlock/display callbacks left the
        // vout negotiating against a half-installed
        // tap on device — frames arrived in the
        // decoder's native chroma instead of RV32 and
        // the panorama sampled YUV planes as BGRA
        // (uniform purple, v1.8.137 device report).
        setCallbacks(playerPointer,
                     vlcVMemLock,
                     vlcVMemUnlock,
                     vlcVMemDisplay,
                     opaque)
        if let setFormatCallbacks {
            setFormatCallbacks(playerPointer,
                               vlcVMemFormat,
                               vlcVMemCleanup)
        } else if let setFormat = resolve(
            "libvlc_video_set_format", as: VLCSetFormat.self) {
            // No format negotiation: fixed 2:1 BGRA surface,
            // libvlc scales into it. Slight distortion for
            // non-2:1 sources, still a real frame.
            let width = 1920
            let height = 960
            guard let pitch = tap.prepareFixedSize(
                width: width, height: height) else {
                Unmanaged<VLCVMemTap>.fromOpaque(opaque)
                    .release()
                return nil
            }
            "RV32".withCString { chroma in
                setFormat(playerPointer, chroma,
                          UInt32(width), UInt32(height),
                          UInt32(pitch))
            }
        } else {
            Unmanaged<VLCVMemTap>.fromOpaque(opaque).release()
            return nil
        }
        return VLCVMemInstallation(
            tap: tap, opaque: opaque,
            playerPointer: playerPointer,
            setCallbacks: setCallbacks,
            setFormatCallbacks: setFormatCallbacks)
    }

    private static func resolve<T>(_ symbol: String,
                                   as type: T.Type) -> T? {
        // RTLD_DEFAULT: search every loaded image, VLCKit's
        // dynamic framework included.
        guard let address = dlsym(
            UnsafeMutableRawPointer(bitPattern: -2), symbol)
        else { return nil }
        return unsafeBitCast(address, to: T.self)
    }

    /// VLCKit's internal bridging header declares a
    /// libVLCMediaPlayer property and the wrapper stores the
    /// libvlc_media_player_t in an ivar (_playerInstance in
    /// the open-source VLCKit). Neither is public API, so
    /// probe defensively and validate non-nil; a rename in
    /// a future VLCKit degrades to the snapshot fallback
    /// instead of crashing.
    private static func libVLCPlayerPointer(
        _ player: VLCMediaPlayer) -> UnsafeMutableRawPointer? {
        for name in ["_playerInstance", "playerInstance",
                     "_mp", "_mediaPlayer",
                     "_libVLCMediaPlayer"] {
            guard let ivar = class_getInstanceVariable(
                type(of: player), name) else { continue }
            let base = Unmanaged.passUnretained(player)
                .toOpaque()
            let value = base.advanced(by: ivar_getOffset(ivar))
                .load(as: UnsafeMutableRawPointer?.self)
            if let value { return value }
        }
        if player.responds(to: Selector("libVLCMediaPlayer")),
           let wrapped = player.value(
               forKey: "libVLCMediaPlayer") as? NSValue {
            return wrapped.pointerValue
        }
        return nil
    }
}
