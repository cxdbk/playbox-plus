import CryptoKit
import Foundation

/// 片单远程更新：数据文件放用户服务器后台
/// （admin.cxdbks.cc.cd），打开片单时检查版本，
/// 有新版下载到本地缓存；没网或检查失败用缓存，
/// 缓存也没有用内置 pov-index.html 兜底。
/// 以后每周只更新服务器上的 pov-index.html，
/// 不用重编译 IPA。版本号 = 文件 SHA-256 前 16 位，
/// 服务器端自动计算，换文件即换版本。
enum POVRemoteUpdate {
    static let versionURL = URL(
        string: "https://admin.cxdbks.cc.cd/api/pov/version")!
    static let dataURL = URL(
        string: "https://admin.cxdbks.cc.cd/api/pov/index.html")!
    private static let versionKey = "pov.remote.version"

    struct VersionInfo: Decodable {
        let ok: Bool
        let version: String
        let size: Int
        let sha256: String
    }

    /// Cached page downloaded from the server, if any.
    static var cachedURL: URL? {
        guard let dir = cacheDirectory() else { return nil }
        let file = dir.appendingPathComponent("pov-index.html")
        return FileManager.default.fileExists(
            atPath: file.path) ? file : nil
    }

    static var cachedVersion: String? {
        UserDefaults.standard.string(forKey: versionKey)
    }

    private static func cacheDirectory() -> URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent(
            "POV", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Downloaded page must look like the POV page and
    /// match the advertised size + hash before it may
    /// replace the cache (never cache a gated/error page).
    static func isValid(data: Data,
                        info: VersionInfo) -> Bool {
        guard data.count == info.size,
              data.count > 100_000,
              sha256Hex(data) == info.sha256.lowercased()
        else { return false }
        let head = String(
            decoding: data.prefix(4096), as: UTF8.self)
        return head.contains("主观视角片单")
    }

    /// Check the server and download a newer page.
    /// Returns true when a new page was cached and the
    /// caller should reload. Any failure (offline,
    /// timeout, bad payload) returns false and leaves
    /// cache/bundled untouched.
    static func checkAndUpdate() async -> Bool {
        var request = URLRequest(url: versionURL)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (vData, vResp) = try? await URLSession
            .shared.data(for: request),
            (vResp as? HTTPURLResponse)?.statusCode == 200,
            let info = try? JSONDecoder().decode(
                VersionInfo.self, from: vData),
            info.ok,
            info.version != cachedVersion
                || cachedURL == nil
        else {
            AppLog.log(
                "POV remote: no update or check failed",
                category: "sources")
            return false
        }
        var dataRequest = URLRequest(url: dataURL)
        dataRequest.timeoutInterval = 30
        dataRequest.cachePolicy =
            .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession
            .shared.data(for: dataRequest),
            (resp as? HTTPURLResponse)?.statusCode == 200,
            isValid(data: data, info: info),
            let dir = cacheDirectory()
        else {
            AppLog.log(
                "POV remote: download invalid, keep cache",
                category: "sources")
            return false
        }
        let file = dir.appendingPathComponent(
            "pov-index.html")
        let tmp = dir.appendingPathComponent(
            "pov-index.html.tmp")
        do {
            try data.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(
                atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            try FileManager.default.moveItem(
                at: tmp, to: file)
        } catch {
            AppLog.log(
                "POV remote: cache write failed",
                category: "sources")
            return false
        }
        UserDefaults.standard.set(
            info.version, forKey: versionKey)
        AppLog.log(
            "POV remote: updated to \(info.version) "
            + "(\(info.size) bytes)",
            category: "sources")
        return true
    }
}
