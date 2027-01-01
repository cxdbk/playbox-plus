import AVFoundation
import Foundation
import UIKit

/// 快进/快退秒数，默认 15，设置里可调。
enum SeekStepSettings {
    static let key = "pb-seek-step-seconds"
    static let options: [Double] = [5, 10, 15, 30, 60]
    static var seconds: Double {
        get {
            let v = UserDefaults.standard.double(forKey: key)
            return options.contains(v) ? v : 15
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// 磁盘预缓存：拖动预览帧落 Caches/precache，
/// 在线播放预取文件头一段；总量封顶 500MB，
/// 超了按修改时间删最旧，不撑爆存储。
///
/// 1.8.279 seek-freeze fix: every disk touch
/// (cache read, jpeg encode, write, trim scan)
/// runs on `queue`, never the main thread. The
/// 1.8.277 version read/wrote/trimmed on main
/// inside the drag gesture and spawned one
/// AVAssetImageGenerator per 5s bucket with no
/// cancellation, so dragging any video piled
/// generators onto the decoder and froze the
/// app. Now: one in-flight preview, a new
/// request cancels the old, cancelPreview()
/// on scrub end, stable cache names (the old
/// hashValue names changed every launch, so
/// the cache never hit and files piled up).
enum DiskPrecache {
    static let capBytes: Int64 = 500 * 1024 * 1024
    private static let queue = DispatchQueue(
        label: "pb.disk-precache", qos: .utility)
    // Guarded by queue.
    private static var previewGeneration = 0
    private static var activeGenerator:
        AVAssetImageGenerator?

    /// Stable FNV-1a name; String.hashValue is
    /// randomized per process and must not name
    /// on-disk cache files.
    static func stableKey(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }

    private static var directory: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(
            "precache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// On queue only.
    private static func trimLocked() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .fileSizeKey, .contentModificationDateKey])
        else { return }
        var items: [(URL, Int64, Date)] = files.map {
            let v = try? $0.resourceValues(forKeys: [
                .fileSizeKey, .contentModificationDateKey])
            return ($0, Int64(v?.fileSize ?? 0),
                    v?.contentModificationDate ?? .distantPast)
        }
        var total = items.reduce(Int64(0)) { $0 + $1.1 }
        items.sort { $0.2 < $1.2 }
        for item in items where total > capBytes {
            try? fm.removeItem(at: item.0)
            total -= item.1
        }
    }

    static func trim() { queue.async { trimLocked() } }

    /// 预取在线文件前 8MB 落盘。Low priority and
    /// delayed so it never competes with first
    /// frame / seek landing for bandwidth.
    static func prefetchHead(_ url: URL) {
        guard url.scheme == "http" || url.scheme == "https"
        else { return }
        queue.asyncAfter(deadline: .now() + 6) {
            let name = "head-\(stableKey(url.absoluteString)).bin"
            let dest = directory.appendingPathComponent(name)
            guard !FileManager.default.fileExists(
                atPath: dest.path) else { return }
            var req = URLRequest(url: url)
            req.setValue("bytes=0-8388607",
                         forHTTPHeaderField: "Range")
            let task = URLSession.shared.dataTask(
                with: req) { data, _, _ in
                guard let data, !data.isEmpty else { return }
                queue.async {
                    try? data.write(to: dest, options: .atomic)
                    trimLocked()
                }
            }
            task.priority = URLSessionTask.lowPriority
            task.resume()
        }
    }

    /// Cancel any in-flight preview extraction.
    /// Called on scrub end / player disappear so
    /// a stale generator never fights the seek.
    static func cancelPreview() {
        queue.async {
            previewGeneration += 1
            activeGenerator?.cancelAllCGImageGeneration()
            activeGenerator = nil
        }
    }

    /// 拖动预览帧：先查磁盘缓存，没有再抽帧并落盘。
    /// Completion always on main, only if this
    /// request is still the latest.
    static func previewImage(
        url: URL, at seconds: Double,
        completion: @escaping (UIImage?) -> Void
    ) {
        queue.async {
            previewGeneration += 1
            let generation = previewGeneration
            activeGenerator?.cancelAllCGImageGeneration()
            activeGenerator = nil
            let bucket = Int(seconds / 5) * 5
            let name = "prev-\(stableKey(url.absoluteString))-\(bucket).jpg"
            let file = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: file),
               let img = UIImage(data: data) {
                DispatchQueue.main.async {
                    if generation == previewGeneration {
                        completion(img)
                    }
                }
                return
            }
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 180)
            gen.requestedTimeToleranceBefore = CMTime(
                seconds: 2, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(
                seconds: 2, preferredTimescale: 600)
            activeGenerator = gen
            let time = CMTime(seconds: seconds,
                              preferredTimescale: 600)
            gen.generateCGImagesAsynchronously(
                forTimes: [NSValue(time: time)]
            ) { _, cg, _, _, _ in
                queue.async {
                    guard generation == previewGeneration
                    else { return }
                    activeGenerator = nil
                    guard let cg else {
                        DispatchQueue.main.async {
                            completion(nil)
                        }
                        return
                    }
                    let img = UIImage(cgImage: cg)
                    if let jpg = img.jpegData(
                        compressionQuality: 0.7) {
                        try? jpg.write(to: file,
                                       options: .atomic)
                        trimLocked()
                    }
                    DispatchQueue.main.async {
                        if generation == previewGeneration {
                            completion(img)
                        }
                    }
                }
            }
        }
    }
}
