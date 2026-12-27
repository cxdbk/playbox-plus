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
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault, nil,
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

/// Cap for panorama tap frames: equirect sources are commonly
/// 3840x1920 or larger; the SW/vmem conversion and the Metal
/// upload both scale with pixels, and 2048 wide is already
/// past what a phone FOV slice can show. Aspect is preserved
/// (the shader treats the whole frame as the panorama, so
/// distorting it would bend the sphere).
func panoramaTapSize(videoWidth: Int,
                     videoHeight: Int) -> (width: Int,
                                            height: Int) {
    // 2048: the mpv SW render / VLC vmem conversion is
    // CPU work per pixel. 2560 (1.8.111, for画质) made
    // mpv VR非常卡 and VLC VR crash on device — the
    // conversion saturated the CPU / memory bandwidth
    // next to a 4K hardware decode. 2048 is 36% fewer
    // pixels; a 90° FOV slice is ~512px across, still
    // past the capped drawable's needs.
    let maxWidth = 2048
    guard videoWidth > 0, videoHeight > 0 else { return (0, 0) }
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

/// Metal drawable size for the panorama layer: bounds ×
/// native scale, capped so the fragment shader (atan2/asin
/// per pixel) never runs at full iPad native resolution
/// (2732×2048 ≈ 5.6Mpx/frame — the iPad black/lag path).
/// 1920 on the long side is visually lossless for a
/// re-projected FOV slice and ~3× fewer fragments.
/// Zero/tiny bounds (view created at .zero, mid-rotation)
/// return .zero so callers skip the draw instead of
/// baking a degenerate drawable.
func panoramaDrawableSize(bounds: CGSize,
                          scale: CGFloat) -> CGSize {
    guard bounds.width > 1, bounds.height > 1,
          scale > 0 else { return .zero }
    let maxSide: CGFloat = 1920
    var width = bounds.width * scale
    var height = bounds.height * scale
    let longest = max(width, height)
    if longest > maxSide {
        width *= maxSide / longest
        height *= maxSide / longest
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
    private let lock = NSLock()
    private let pool = BGRAPixelBufferPool()
    private var negotiatedSize = CGSize.zero
    private var latest: CVPixelBuffer?
    /// Buffers handed to libvlc by lock() and not yet shown
    /// by display(), as retained opaque pointers. A frame
    /// libvlc drops never reaches display(); without pruning
    /// its retain (and pool buffer) would leak per drop.
    private var inFlight: [UnsafeMutableRawPointer] = []

    var hasFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest != nil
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
        let size = panoramaTapSize(
            videoWidth: Int(width.pointee),
            videoHeight: Int(height.pointee))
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
        let pitch = pool.bytesPerRow(width: size.width,
                                     height: size.height)
        lock.unlock()
        guard let pitch, pitch >= size.width * 4 else { return 0 }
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
        return pool.bytesPerRow(width: width, height: height)
    }

    /// libvlc_video_lock_cb: hand libvlc a pool buffer's
    /// base address; the returned pointer identifies the
    /// picture to unlock/display.
    func lockBuffer(
        planes: UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
        -> UnsafeMutableRawPointer? {
        guard let planes else { return nil }
        for index in 0..<4 { planes[index] = nil }
        lock.lock()
        let size = negotiatedSize
        var buffer = size.width > 0
            ? pool.makeBuffer(width: Int(size.width),
                              height: Int(size.height))
            : nil
        if buffer == nil {
            // Pool exhausted under memory pressure (4K
            // decode + two backends alive during the VR
            // recreate): hand libvlc the latest frame's
            // buffer to overwrite instead of a nil plane,
            // which it would write through and crash.
            // Tearing for one frame beats闪退.
            if let latest,
               CVPixelBufferGetWidth(latest) == Int(size.width),
               CVPixelBufferGetHeight(latest)
                   == Int(size.height) {
                buffer = latest
            }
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
        let picture = Unmanaged.passRetained(buffer).toOpaque()
        lock.lock()
        inFlight.append(picture)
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
        // Only unlock pictures lockBuffer actually handed
        // out and display/cleanup have not retired: a
        // stray unlock for a retired picture would deref
        // a released buffer.
        lock.lock()
        let known = inFlight.contains(picture)
        lock.unlock()
        guard known else { return }
        let buffer = Unmanaged<CVPixelBuffer>
            .fromOpaque(picture).takeUnretainedValue()
        CVPixelBufferUnlockBaseAddress(buffer, [])
    }

    /// libvlc_video_display_cb: this frame is on screen now;
    /// publish it as the panorama source.
    func display(picture: UnsafeMutableRawPointer?) {
        guard let picture else { return }
        lock.lock()
        // libvlc can display the same picture again
        // (paused redraw, first-frame repeat on seek).
        // Only the first display owns lockBuffer's
        // retain; a repeat must not release it again —
        // that over-release crashed VLC VR on open.
        guard inFlight.contains(picture) else {
            lock.unlock()
            return
        }
        inFlight.removeAll { $0 == picture }
        let buffer = Unmanaged<CVPixelBuffer>
            .fromOpaque(picture).takeUnretainedValue()
        latest = buffer
        lock.unlock()
        // Balance lockBuffer's passRetained; `latest` now
        // holds the strong reference.
        Unmanaged<CVPixelBuffer>.fromOpaque(picture).release()
    }

    /// libvlc_video_cleanup_cb: vout closed. Drop the pool;
    /// keep `latest` so a paused panorama does not blank.
    func cleanup() {
        lock.lock()
        let stranded = inFlight
        inFlight = []
        pool.reset()
        negotiatedSize = .zero
        lock.unlock()
        for picture in stranded {
            Unmanaged<CVPixelBuffer>.fromOpaque(picture)
                .release()
        }
    }

    /// Player stopped for good: release everything libvlc
    /// might still reference. Only call after stop()
    /// returns — libvlc copies the callback pointers when
    /// the vout opens, so clearing them earlier does not
    /// revoke a live vout's copy.
    func invalidate() {
        lock.lock()
        let stranded = inFlight
        inFlight = []
        latest = nil
        pool.reset()
        negotiatedSize = .zero
        lock.unlock()
        for picture in stranded {
            Unmanaged<CVPixelBuffer>.fromOpaque(picture)
                .release()
        }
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
        setCallbacks(playerPointer,
                     vlcVMemLock,
                     vlcVMemUnlock,
                     vlcVMemDisplay,
                     opaque)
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
