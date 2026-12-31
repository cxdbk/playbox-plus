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
enum DiskPrecache {
    static let capBytes: Int64 = 500 * 1024 * 1024
    static var directory: URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(
            "precache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func trim() {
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

    /// 预取在线文件前 8MB 落盘（快进/拖动回头
    /// 命中本地），已缓存跳过。
    static func prefetchHead(_ url: URL) {
        guard url.scheme == "http" || url.scheme == "https"
        else { return }
        let name = "head-\(abs(url.absoluteString.hashValue)).bin"
        let dest = directory.appendingPathComponent(name)
        guard !FileManager.default.fileExists(
            atPath: dest.path) else { return }
        var req = URLRequest(url: url)
        req.setValue("bytes=0-8388607",
                     forHTTPHeaderField: "Range")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data, !data.isEmpty else { return }
            try? data.write(to: dest, options: .atomic)
            trim()
        }.resume()
    }

    /// 拖动预览帧：先查磁盘缓存，没有再抽帧并落盘。
    static func previewImage(
        url: URL, at seconds: Double,
        completion: @escaping (UIImage?) -> Void
    ) {
        let bucket = Int(seconds / 5) * 5
        let name = "prev-\(abs(url.absoluteString.hashValue))-\(bucket).jpg"
        let file = directory.appendingPathComponent(name)
        if let data = try? Data(contentsOf: file),
           let img = UIImage(data: data) {
            completion(img); return
        }
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        gen.requestedTimeToleranceBefore = CMTime(
            seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(
            seconds: 2, preferredTimescale: 600)
        let time = CMTime(seconds: seconds,
                          preferredTimescale: 600)
        gen.generateCGImagesAsynchronously(
            forTimes: [NSValue(time: time)]
        ) { _, cg, _, _, _ in
            DispatchQueue.main.async {
                guard let cg else { completion(nil); return }
                let img = UIImage(cgImage: cg)
                if let jpg = img.jpegData(
                    compressionQuality: 0.7) {
                    try? jpg.write(to: file, options: .atomic)
                    trim()
                }
                completion(img)
            }
        }
    }
}
