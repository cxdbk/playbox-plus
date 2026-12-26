import Foundation
import Openhongguo

/// 红果短剧 source via the open-source openhongguo SDK
/// (Apache-2.0, https://github.com/beilunyang/openhongguo,
/// pinned 0.4.2 in project.yml; license text in
/// LICENSE-openhongguo.txt). The SDK registers an
/// anonymous device on first request (profile in
/// Application Support/openhongguo, excluded from backup)
/// and signs requests with its built-in signer — no login,
/// no user configuration. Failures surface as explicit
/// Chinese errors, never fake results.
///
/// Episodes are usually CENC (cenc-aes-ctr) protected
/// HEVC MP4. resolvePlayback returns the content key;
/// protected streams are downloaded and decrypted locally
/// (CENCDecryptor) before playback/download, unprotected
/// streams play straight from the CDN URL.
enum HongguoSource {
    static let kind = "hongguo"
    /// Sentinel apiBase: the SDK needs no address, but the
    /// store treats empty apiBase as "待配置".
    static let apiBase = "openhongguo://sdk"
    static let episodeScheme = "hongguo-episode://"

    static var builtin: VideoSource {
        VideoSource(
            name: "红果短剧", apiBase: apiBase, enabled: true,
            preset: true, kind: kind,
            note: "内置 openhongguo 开源 SDK，匿名设备免登录，聚合搜索/选集/播放/下载")
    }

    // MARK: - Client

    private static let clientLock = NSLock()
    private static var cachedClient: OpenhongguoClient?

    private static func client() throws -> OpenhongguoClient {
        clientLock.lock()
        defer { clientLock.unlock() }
        if let cachedClient { return cachedClient }
        do {
            let created = try OpenhongguoClient.create()
            cachedClient = created
            return created
        } catch {
            throw failure("红果 SDK 初始化失败", error)
        }
    }

    private static func failure(
        _ prefix: String, _ error: Error
    ) -> NSError {
        let detail: String
        if let sdk = error as? OpenhongguoError {
            detail = "\(sdk.message)（\(sdk.code.rawValue)）"
        } else {
            detail = error.localizedDescription
        }
        return NSError(
            domain: "Hongguo", code: -1,
            userInfo: [NSLocalizedDescriptionKey:
                           "\(prefix)：\(detail)"])
    }

    // MARK: - Search / detail

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        if VideoSourceStore.isMock {
            return [mockVideo(source: source)]
        }
        let sdk = try client()
        do {
            let page = try await sdk.search(
                keyword, options: SearchOptions(pageSize: 30))
            return page.items.map {
                video(from: $0, source: source)
            }
        } catch {
            throw failure("红果搜索失败", error)
        }
    }

    static func video(from summary: SeriesSummary,
                      source: VideoSource) -> SourceVideo {
        SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: summary.id, title: summary.title,
            poster: summary.coverUrl,
            remarks: summary.episodeCount > 0
                ? "共\(summary.episodeCount)集" : "",
            year: "", area: "", typeName: "红果短剧",
            intro: summary.description,
            lines: [], sourceKind: kind)
    }

    /// Detail: series info + every episode page. Episodes
    /// carry hongguo-episode://<id> placeholders; the real
    /// stream is resolved on tap (URLs expire).
    static func loadDetail(_ video: SourceVideo) async throws
        -> SourceVideo {
        if VideoSourceStore.isMock {
            return mockDetail(video)
        }
        let sdk = try client()
        do {
            async let seriesTask = sdk.getSeries(video.vodID)
            var episodes: [Openhongguo.Episode] = []
            var cursor: String?
            for _ in 0..<30 {
                let page = try await sdk.listEpisodes(
                    video.vodID,
                    options: EpisodeOptions(cursor: cursor,
                                            pageSize: 100))
                episodes += page.items
                guard page.hasMore, !page.cursor.isEmpty
                else { break }
                cursor = page.cursor
            }
            let series = try await seriesTask
            var detail = video
            detail.title = series.title.isEmpty
                ? video.title : series.title
            detail.poster = series.coverUrl.isEmpty
                ? video.poster : series.coverUrl
            detail.intro = series.description.isEmpty
                ? video.intro : series.description
            detail.remarks = series.rightText.isEmpty
                ? (series.episodeCount > 0
                    ? "共\(series.episodeCount)集"
                    : video.remarks)
                : series.rightText
            let playable = episodes
                .sorted { $0.number < $1.number }
                .map { episode in
                    PlayBoxPlus.Episode(
                        name: episode.number > 0
                            ? "第\(episode.number)集"
                            : (episode.title.isEmpty
                                ? "播放" : episode.title),
                        url: episodeScheme + episode.id)
                }
            detail.lines = playable.isEmpty ? [] : [
                PlayLine(name: "红果短剧", episodes: playable),
            ]
            return detail
        } catch {
            throw failure("红果选集加载失败", error)
        }
    }

    // MARK: - Playback / download

    /// Resolve an episode to a playable URL: CDN URL when
    /// unprotected, decrypted local file when CENC
    /// protected (cached, so replays and kernel switches
    /// are instant and work in all three kernels).
    static func resolvePlayableURL(
        episodeID: String, title: String,
        episodeName: String
    ) async throws -> URL {
        if VideoSourceStore.isMock {
            guard let sample = Bundle.main.url(
                forResource: "uitest-sample",
                withExtension: "mp4") else {
                throw failure(
                    "演示文件缺失",
                    NSError(domain: "Hongguo", code: -2))
            }
            return sample
        }
        let resolved = try await resolveStream(
            episodeID: episodeID)
        guard resolved.protected else {
            return resolved.url
        }
        let cache = try cacheDirectory()
            .appendingPathComponent(
                "\(sanitize(title))-\(sanitize(episodeName))"
                + "-\(episodeID).mp4")
        if FileManager.default.fileExists(atPath: cache.path) {
            return cache
        }
        let data = try await downloadData(resolved.url)
        let plain = try CENCDecryptor.decrypt(
            data: data, keyHex: resolved.keyHex)
        try plain.write(to: cache, options: .atomic)
        return cache
    }

    /// Download an episode into Downloads (decrypted when
    /// protected, so the local file plays anywhere).
    static func downloadEpisode(
        episodeID: String, title: String,
        episodeName: String
    ) async throws -> URL {
        let playable = try await resolvePlayableURL(
            episodeID: episodeID, title: title,
            episodeName: episodeName)
        let downloads = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: downloads, withIntermediateDirectories: true)
        let dest = downloads.appendingPathComponent(
            "\(sanitize(title))-\(sanitize(episodeName)).mp4")
        try? FileManager.default.removeItem(at: dest)
        if playable.isFileURL {
            try FileManager.default.copyItem(
                at: playable, to: dest)
        } else {
            let data = try await downloadData(playable)
            try data.write(to: dest, options: .atomic)
        }
        return dest
    }

    struct ResolvedStream {
        var url: URL
        var protected: Bool
        var keyHex: String
        var definition: String
    }

    static func resolveStream(
        episodeID: String
    ) async throws -> ResolvedStream {
        let sdk = try client()
        let result: PlaybackResult
        do {
            result = try await sdk.resolvePlayback(episodeID)
        } catch {
            throw failure("红果播放地址获取失败", error)
        }
        guard let stream = pickStream(result.playback.streams)
        else {
            throw NSError(
                domain: "Hongguo", code: -3,
                userInfo: [NSLocalizedDescriptionKey:
                    "这一集暂时无法匿名播放（服务端没给播放地址），换一集或稍后再试"])
        }
        guard let url = URL(string: stream.url)
                ?? URL(string: stream.backupUrl) else {
            throw NSError(
                domain: "Hongguo", code: -4,
                userInfo: [NSLocalizedDescriptionKey:
                               "红果播放地址无效"])
        }
        if stream.protected || result.playback.protected {
            guard let key = result.contentKey,
                  !key.key.isEmpty else {
                let reason = result.contentKeyError
                    .map { "\($0.message)（\($0.code.rawValue)）" }
                    ?? "SDK 没给出内容密钥"
                throw NSError(
                    domain: "Hongguo", code: -5,
                    userInfo: [NSLocalizedDescriptionKey:
                        "这一集是加密的，解密密钥获取失败：\(reason)"])
            }
            return ResolvedStream(
                url: url, protected: true, keyHex: key.key,
                definition: stream.definition)
        }
        return ResolvedStream(
            url: url, protected: false, keyHex: "",
            definition: stream.definition)
    }

    /// Prefer a single-file MP4 the decryptor/kernels can
    /// handle (not DASH segments), highest definition up
    /// to 1080p; unprotected wins ties.
    static func pickStream(
        _ streams: [Openhongguo.Stream]
    ) -> Openhongguo.Stream? {
        let usable = streams.filter {
            !$0.dash && (!$0.url.isEmpty
                         || !$0.backupUrl.isEmpty)
        }
        return usable.max { lhs, rhs in
            score(lhs) < score(rhs)
        }
    }

    private static func score(
        _ stream: Openhongguo.Stream
    ) -> Int {
        let height = stream.height > 0
            ? stream.height
            : Int(stream.definition
                .filter { $0.isNumber }) ?? 0
        let capped = min(height, 1080)
        return capped * 2 + (stream.protected ? 0 : 1)
    }

    // MARK: - Helpers

    private static func downloadData(
        _ url: URL
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(
                domain: "Hongguo", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "红果视频下载失败（HTTP \(http.statusCode)），地址可能已过期，重新点集数再试"])
        }
        return data
    }

    private static func cacheDirectory() throws -> URL {
        let dir = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hongguo",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sanitize(_ name: String) -> String {
        let cleaned = name.components(
            separatedBy: CharacterSet(
                charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "红果短剧" : cleaned
    }

    // MARK: - Mock (UI tests, no network / SDK calls)

    static func mockVideo(source: VideoSource) -> SourceVideo {
        SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: "hg-mock-1", title: "红果演示短剧",
            poster: "", remarks: "共2集", year: "", area: "",
            typeName: "红果短剧", intro: "UI 测试红果条目",
            lines: [], sourceKind: kind)
    }

    static func mockDetail(_ video: SourceVideo) -> SourceVideo {
        var detail = video
        detail.lines = [PlayLine(
            name: "红果短剧",
            episodes: [
                PlayBoxPlus.Episode(name: "第1集",
                        url: episodeScheme + "mock-1"),
                PlayBoxPlus.Episode(name: "第2集",
                        url: episodeScheme + "mock-2"),
            ])]
        return detail
    }
}
