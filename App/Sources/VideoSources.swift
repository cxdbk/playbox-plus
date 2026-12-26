import Foundation

/// v1.8.31 视频源聚合.
///
/// Reverse-engineering notes (~/workspace/playbox-reverse):
/// the original PlayBox ships ~9 source adapters (hongguo,
/// one, mrds, txvlog, insav, supjav, getav, perverzija, hddj),
/// each with its own crypto/signing/host-pool layer — their
/// endpoints are NOT confirmable from strings alone and most
/// rotate. Faking those endpoints would ship dead buttons, so
/// this build instead provides:
///  - preset source slots for those families, disabled until
///    the user fills in a working collection API address;
///  - full MacCMS （苹果CMS) collection-API compatibility
///    (`api.php/provide/vod/?ac=detail&wd=…`), the format the
///    vast majority of Chinese video-source APIs speak;
///  - aggregate search across enabled sources, detail with
///    episode lists, playback through the existing kernels,
///    and download-to-local for direct MP4/HLS links.
struct VideoSource: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    /// MacCMS collection API base, e.g.
    /// https://example.com/api.php/provide/vod/
    var apiBase: String
    var enabled: Bool = true
    /// True for the preset family slots (needs user config).
    var preset: Bool = false
    /// maccms | html | txapi | private
    /// Reverse (same 1.5.2/12 IPA): html families expose
    /// search paths (/?s=, /search?keyword=, /zh/search?q=,
    /// /index.php?search=) + detail pages with m3u8/mp4;
    /// txvlog exposes /txapi/* JSON paths; hongguo/one/
    /// insav need SignV5/AES signing whose keys are not in
    /// strings, so they stay "private" (honest dead-end
    /// until a working collection API is filled in).
    var kind: String = "maccms"
    var note: String = ""

    enum CodingKeys: String, CodingKey {
        case id, name, apiBase, enabled, preset, kind, note
    }
    init(id: UUID = UUID(), name: String, apiBase: String,
         enabled: Bool = true, preset: Bool = false,
         kind: String = "maccms", note: String = "") {
        self.id = id; self.name = name; self.apiBase = apiBase
        self.enabled = enabled; self.preset = preset
        self.kind = kind; self.note = note
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        apiBase = try c.decodeIfPresent(String.self, forKey: .apiBase) ?? ""
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preset = try c.decodeIfPresent(Bool.self, forKey: .preset) ?? false
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "maccms"
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

struct SourceVideo: Identifiable, Equatable {
    var id: String { "\(sourceID)-\(vodID)" }
    var sourceID: UUID
    var sourceName: String
    var vodID: String
    var title: String
    var poster: String
    var remarks: String
    var year: String
    var area: String
    var typeName: String
    var intro: String
    /// Play lines: line name -> episodes.
    var lines: [PlayLine]
    /// Source kind that produced this row (hongguo rows
    /// load episodes lazily on the detail page).
    var sourceKind: String = ""
}

struct PlayLine: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var episodes: [Episode]
}

struct Episode: Identifiable, Equatable {
    var id: String { url }
    var name: String
    var url: String
}

@MainActor
final class VideoSourceStore: ObservableObject {
    static let shared = VideoSourceStore()
    private static let key = "pb-video-sources-v1"

    @Published var sources: [VideoSource] {
        didSet { persist() }
    }

    nonisolated static var isMock: Bool {
        ProcessInfo.processInfo.arguments
            .contains("--uitest-sources")
    }

    private init() {
        if Self.isMock {
            _sources = Published(initialValue: [
                HongguoSource.builtin,
                VideoSource(name: "演示源",
                            apiBase: "mock://demo",
                            enabled: true),
            ])
            return
        }
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([VideoSource].self, from: data),
           !decoded.isEmpty {
            // Merge in newly verified built-in sources for
            // existing installs (match by API address so a
            // user-disabled/deleted-by-address source that is
            // still present is never duplicated or re-enabled).
            var merged = decoded
            // v1.8.34: the old hongguo slot was a disabled
            // private-signing placeholder; replace it with
            // the working openhongguo SDK source (enabled)
            // instead of leaving a duplicate dead slot.
            if let index = merged.firstIndex(where: {
                $0.name == "红果短剧" && $0.kind == "private"
                    && $0.apiBase.isEmpty
            }) {
                var upgraded = HongguoSource.builtin
                upgraded.id = merged[index].id
                merged[index] = upgraded
            }
            let known = Set(decoded.map { $0.apiBase })
            for builtin in Self.verifiedBuiltins
            where !known.contains(builtin.apiBase) {
                merged.insert(builtin, at: 0)
            }
            if !merged.contains(where: {
                $0.kind == HongguoSource.kind
            }) {
                merged.insert(HongguoSource.builtin, at: 0)
            }
            _sources = Published(initialValue: merged)
        } else {
            _sources = Published(initialValue: Self.presets)
        }
    }

    /// Preset slots mirroring the original app's source
    /// families. Disabled with empty API until configured —
    /// an enabled-but-dead source is worse than an honest
    /// "待配置" slot.
    /// Public MacCMS collection APIs verified live on
    /// 2026-12-26 (search returned real titles with m3u8
    /// play URLs). Only verified endpoints are preset;
    /// two candidates that failed verification that day
    /// (non-JSON response / search ignored) were dropped.
    /// First four enabled by default, rest one tap away —
    /// aggregate search hits every enabled source, so
    /// enabling all eight by default would slow search.
    static let verifiedBuiltins: [VideoSource] = [
        VideoSource(name: "量子资源",
                    apiBase: "http://cj.lziapi.com/api.php/provide/vod/from/lzm3u8/",
                    enabled: true, preset: true,
                    note: "综合影视·短剧较多，已验证可搜"),
        VideoSource(name: "非凡资源",
                    apiBase: "http://cj.ffzyapi.com/api.php/provide/vod/from/ffm3u8/",
                    enabled: true, preset: true,
                    note: "综合影视，已验证可搜"),
        VideoSource(name: "暴风资源",
                    apiBase: "https://bfzyapi.com/api.php/provide/vod/from/bfzym3u8/",
                    enabled: true, preset: true,
                    note: "综合影视，已验证可搜"),
        VideoSource(name: "极速资源",
                    apiBase: "https://jszyapi.com/api.php/provide/vod/from/jsm3u8/",
                    enabled: true, preset: true,
                    note: "动漫·短剧较多，已验证可搜"),
        VideoSource(name: "光速资源",
                    apiBase: "https://api.guangsuapi.com/api.php/provide/vod/from/gsm3u8/",
                    enabled: false, preset: true,
                    note: "综合影视，已验证可搜，启用后参与聚合"),
        VideoSource(name: "红牛资源",
                    apiBase: "https://www.hongniuzy2.com/api.php/provide/vod/from/hnm3u8/",
                    enabled: false, preset: true,
                    note: "综合影视，已验证可搜，启用后参与聚合"),
        VideoSource(name: "百度资源",
                    apiBase: "https://api.apibdzy.com/api.php/provide/vod/from/dbm3u8/",
                    enabled: false, preset: true,
                    note: "综艺较多，已验证可搜，启用后参与聚合"),
        VideoSource(name: "魔都资源",
                    apiBase: "https://caiji.moduapi.cc/api.php/provide/vod/",
                    enabled: false, preset: true,
                    note: "综合影视，已验证可搜，启用后参与聚合"),
    ]

    static let presets: [VideoSource] =
        [HongguoSource.builtin] + verifiedBuiltins + [
        VideoSource(name: "ONE", apiBase: "", enabled: false,
                    preset: true, kind: "private",
                    note: "AES 加密+令牌门，填采集接口可用"),
        VideoSource(name: "MRDS", apiBase: "", enabled: false,
                    preset: true, kind: "html",
                    note: "填站点地址，HTML 搜索解析"),
        VideoSource(name: "TXVlog", apiBase: "", enabled: false,
                    preset: true, kind: "txapi",
                    note: "填接口域名，走 /txapi 搜索"),
        VideoSource(name: "INSAV", apiBase: "", enabled: false,
                    preset: true, kind: "private",
                    note: "签名+加密体，填采集接口可用"),
        VideoSource(name: "SupJav", apiBase: "", enabled: false,
                    preset: true, kind: "html",
                    note: "填站点地址，HTML 搜索解析"),
        VideoSource(name: "GetAV", apiBase: "", enabled: false,
                    preset: true, kind: "html",
                    note: "填站点地址，HTML 搜索解析"),
        VideoSource(name: "Perverzija", apiBase: "", enabled: false,
                    preset: true, kind: "html",
                    note: "填站点地址，HTML 搜索解析"),
        VideoSource(name: "HDDJ", apiBase: "", enabled: false,
                    preset: true, kind: "html",
                    note: "填站点地址，HTML 搜索解析"),
    ]

    private func persist() {
        guard !Self.isMock,
              let data = try? JSONEncoder().encode(sources)
        else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    var activeSources: [VideoSource] {
        sources.filter { $0.enabled && !$0.apiBase.isEmpty }
    }

    func add(name: String, apiBase: String) {
        sources.append(VideoSource(
            name: name.isEmpty ? "自定义源" : name,
            apiBase: apiBase.trimmingCharacters(
                in: .whitespacesAndNewlines),
            enabled: true))
    }

    func move(from: IndexSet, to: Int) {
        sources.move(fromOffsets: from, toOffset: to)
    }

    func delete(at offsets: IndexSet) {
        sources.remove(atOffsets: offsets)
    }

    /// Aggregate search: every enabled source in parallel,
    /// failures reported per-source instead of failing all.
    func search(_ keyword: String) async
        -> (results: [SourceVideo], errors: [String]) {
        if Self.isMock {
            let hongguo = sources.first {
                $0.kind == HongguoSource.kind
            } ?? HongguoSource.builtin
            return ([HongguoSource.mockVideo(source: hongguo),
                     Self.mockVideo], [])
        }
        let active = activeSources
        guard !active.isEmpty else {
            return ([], ["没有已启用的视频源，先在源管理里填接口地址并启用"])
        }
        return await withTaskGroup(
            of: (Int, [SourceVideo], String?).self
        ) { group in
            for (index, source) in active.enumerated() {
                group.addTask {
                    do {
                        let videos = try await SourceClients
                            .search(source: source,
                                    keyword: keyword)
                        return (index, videos, nil)
                    } catch {
                        return (index, [],
                                "\(source.name)：\(error.localizedDescription)")
                    }
                }
            }
            var byIndex: [Int: [SourceVideo]] = [:]
            var errors: [String] = []
            for await (index, videos, error) in group {
                byIndex[index] = videos
                if let error { errors.append(error) }
            }
            let results = active.indices
                .flatMap { byIndex[$0] ?? [] }
            return (results, errors)
        }
    }

    static var mockVideo: SourceVideo {
        let sample = Bundle.main.url(
            forResource: "uitest-sample", withExtension: "mp4")
        return SourceVideo(
            sourceID: UUID(), sourceName: "演示源",
            vodID: "1", title: "演示影片",
            poster: "", remarks: "HD", year: "2026",
            area: "大陆", typeName: "电影",
            intro: "UI 测试演示条目",
            lines: [PlayLine(name: "演示线路", episodes: [
                Episode(name: "第1集",
                        url: sample?.absoluteString ?? ""),
            ])])
    }
}

enum MacCMSClient {
    struct Response: Decodable {
        var code: Int?
        var list: [Item]?
    }
    struct Item: Decodable {
        var vod_id: FlexibleID?
        var vod_name: String?
        var vod_pic: String?
        var vod_remarks: String?
        var vod_year: String?
        var vod_area: String?
        var type_name: String?
        var vod_content: String?
        var vod_play_from: String?
        var vod_play_url: String?
    }
    /// vod_id arrives as Int on some sites, String on others.
    struct FlexibleID: Decodable {
        var value: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let i = try? c.decode(Int.self) {
                value = String(i)
            } else {
                value = (try? c.decode(String.self)) ?? ""
            }
        }
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        var base = source.apiBase
        if !base.hasSuffix("/") && !base.contains("?") {
            base += "/"
        }
        let separator = base.contains("?") ? "&" : "?"
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(
            string: "\(base)\(separator)ac=detail&wd=\(encoded)")
        else {
            throw NSError(domain: "MacCMS", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口地址无效"])
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(domain: "MacCMS", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        let decoded = try JSONDecoder().decode(
            Response.self, from: data)
        return (decoded.list ?? []).map {
            video(from: $0, source: source)
        }
    }

    static func video(from item: Item,
                      source: VideoSource) -> SourceVideo {
        SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: item.vod_id?.value ?? "",
            title: item.vod_name ?? "未命名",
            poster: item.vod_pic ?? "",
            remarks: item.vod_remarks ?? "",
            year: item.vod_year ?? "",
            area: item.vod_area ?? "",
            typeName: item.type_name ?? "",
            intro: stripHTML(item.vod_content ?? ""),
            lines: parseLines(from: item.vod_play_from ?? "",
                              urls: item.vod_play_url ?? ""))
    }

    /// MacCMS play format: lines split by $$$, episodes by #,
    /// each episode "name$url".
    static func parseLines(from: String,
                           urls: String) -> [PlayLine] {
        let names = from.components(separatedBy: "$$$")
        let groups = urls.components(separatedBy: "$$$")
        return groups.enumerated().compactMap { index, group in
            let episodes = group.components(separatedBy: "#")
                .compactMap { part -> Episode? in
                    let pieces = part.components(separatedBy: "$")
                    guard pieces.count >= 2,
                          pieces[1].hasPrefix("http")
                    else { return nil }
                    return Episode(name: pieces[0],
                                   url: pieces[1])
                }
            guard !episodes.isEmpty else { return nil }
            let name = index < names.count
                && !names[index].isEmpty
                ? names[index] : "线路\(index + 1)"
            return PlayLine(name: name, episodes: episodes)
        }
    }

    static func stripHTML(_ text: String) -> String {
        text.replacingOccurrences(
            of: "<[^>]+>", with: "",
            options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}


enum SourceClients {
    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        switch source.kind {
        case HongguoSource.kind:
            return try await HongguoSource
                .search(source: source, keyword: keyword)
        case "html":
            return try await HTMLSourceClient
                .search(source: source, keyword: keyword)
        case "txapi":
            return try await TXSourceClient
                .search(source: source, keyword: keyword)
        default:
            return try await MacCMSClient
                .search(source: source, keyword: keyword)
        }
    }

    static func fetchText(_ url: URL) async throws -> String {
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared
            .data(for: req)
        if let http = response as? HTTPURLResponse,
           http.statusCode != 200 {
            throw NSError(domain: "Source", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "HTTP \(http.statusCode)"])
        }
        return String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    static func baseURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !text.hasPrefix("http") { text = "https://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text)
    }
}

/// Generic HTML-site source: search-path patterns and
/// detail-page stream extraction confirmed from the
/// original app's strings. User supplies the site base.
enum HTMLSourceClient {
    static let searchPaths = [
        "/zh/search?q=", "/?s=", "/search?keyword=",
        "/index.php?search=", "/search/",
    ]

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        guard let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "站点地址无效"])
        }
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        var lastError: Error?
        for path in searchPaths {
            guard let url = URL(
                string: base.absoluteString + path + encoded)
            else { continue }
            do {
                let html = try await SourceClients.fetchText(url)
                let videos = parseSearch(html: html, base: base,
                                         source: source)
                if !videos.isEmpty { return videos }
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return []
    }

    /// Anchors wrapping a poster/title -> result rows.
    static func parseSearch(html: String, base: URL,
                            source: VideoSource)
        -> [SourceVideo] {
        var seen = Set<String>()
        var out: [SourceVideo] = []
        let pattern =
            "<a[^>]+href=\"([^\"]+)\"[^>]*>(.*?)</a>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        else { return [] }
        let ns = html as NSString
        for match in regex.matches(
            in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 2 else { continue }
            let href = ns.substring(with: match.range(at: 1))
            let inner = ns.substring(with: match.range(at: 2))
            guard href.contains("/video") || href.contains("/videos")
                    || href.contains("/detail")
                    || href.contains("/archives")
                    || href.contains("/play")
                    || inner.contains("<img")
            else { continue }
            guard let detail = URL(string: href, relativeTo: base)?
                .absoluteURL, !seen.contains(detail.absoluteString)
            else { continue }
            let title = firstMatch(
                "title=\"([^\"]+)\"", in: inner)
                ?? firstMatch("alt=\"([^\"]+)\"", in: inner)
                ?? MacCMSClient.stripHTML(inner)
            let clean = title.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            seen.insert(detail.absoluteString)
            let poster = firstMatch(
                "(?:data-src|src)=\"([^\"]+\\.(?:jpg|jpeg|png|webp)[^\"]*)\"",
                in: inner) ?? ""
            out.append(SourceVideo(
                sourceID: source.id, sourceName: source.name,
                vodID: detail.absoluteString, title: clean,
                poster: poster, remarks: "", year: "",
                area: "", typeName: "", intro: "",
                lines: [PlayLine(name: "在线播放", episodes: [
                    Episode(name: "播放",
                            url: "htmlpage://" + detail.absoluteString),
                ])]))
            if out.count >= 40 { break }
        }
        return out
    }

    /// Detail page -> direct stream (m3u8 preferred).
    static func resolveStream(page: String) async throws -> URL {
        guard let url = URL(string: page) else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "详情地址无效"])
        }
        let html = try await SourceClients.fetchText(url)
        if let found = extractStream(html: html, base: url) {
            return found
        }
        throw NSError(domain: "Source", code: -2,
                      userInfo: [NSLocalizedDescriptionKey:
                                    "详情页没找到播放地址（可能需登录/加密）"])
    }

    static func extractStream(html: String, base: URL) -> URL? {
        let unescaped = html
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        for ext in ["m3u8", "mp4"] {
            if let raw = firstMatch(
                "(https?://[^\"' <>]+\\.\(ext)(?:\\?[^\"' <>]*)?)",
                in: unescaped),
               let url = URL(string: raw) {
                return url
            }
            if let raw = firstMatch(
                "(/[^\"]+\\.\(ext)(?:\\?[^\"' <>]*)?)",
                in: unescaped),
               let url = URL(string: raw, relativeTo: base) {
                return url.absoluteURL
            }
        }
        return nil
    }

    static func firstMatch(_ pattern: String,
                           in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive])
        else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(
            in: text, range: NSRange(location: 0, length: ns.length)),
            match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}

/// TX-style JSON API: paths confirmed from strings
/// (/txapi/search/movie, /txapi/movie/detail …).
/// Responses may be AES-encrypted on some hosts; that
/// surfaces as an explicit error, never fake results.
enum TXSourceClient {
    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        guard let base = SourceClients.baseURL(source.apiBase)
        else {
            throw NSError(domain: "Source", code: -1,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口地址无效"])
        }
        let encoded = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? keyword
        let url = URL(string: base.absoluteString
            + "/txapi/search/movie?keyword=" + encoded)!
        let text = try await SourceClients.fetchText(url)
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization
                .jsonObject(with: data) else {
            throw NSError(domain: "Source", code: -3,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口返回非 JSON（可能加密/需令牌）"])
        }
        let videos = parse(json: json, source: source)
        if videos.isEmpty {
            throw NSError(domain: "Source", code: -4,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "接口无可解析结果（可能加密/需令牌）"])
        }
        return videos
    }

    static func parse(json: Any, source: VideoSource)
        -> [SourceVideo] {
        var dicts: [[String: Any]] = []
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                dicts.append(dict)
                dict.values.forEach(walk)
            } else if let array = value as? [Any] {
                array.forEach(walk)
            }
        }
        walk(json)
        var out: [SourceVideo] = []
        for dict in dicts {
            let title = (dict["title"] as? String)
                ?? (dict["name"] as? String)
                ?? (dict["vod_name"] as? String) ?? ""
            let play = (dict["m3u8"] as? String)
                ?? (dict["play_url"] as? String)
                ?? (dict["url"] as? String) ?? ""
            guard title.count >= 2,
                  play.hasPrefix("http"),
                  play.contains(".m3u8") || play.contains(".mp4")
            else { continue }
            out.append(SourceVideo(
                sourceID: source.id, sourceName: source.name,
                vodID: "\(dict["id"] ?? title)", title: title,
                poster: (dict["pic"] as? String)
                    ?? (dict["cover"] as? String) ?? "",
                remarks: "", year: "", area: "",
                typeName: "", intro: "",
                lines: [PlayLine(name: "在线播放", episodes: [
                    Episode(name: "播放", url: play),
                ])]))
            if out.count >= 40 { break }
        }
        return out
    }
}

/// Source-config JSON import (original app supports
/// adding sources from a config URL, e.g. source.json):
/// accepts [{name, api|apiBase|url, kind}] or
/// {sources: [...]}.
enum SourceConfigImport {
    static func parse(data: Data) throws -> [VideoSource] {
        let json = try JSONSerialization.jsonObject(with: data)
        let list: [[String: Any]]
        if let array = json as? [[String: Any]] {
            list = array
        } else if let dict = json as? [String: Any],
                  let array = dict["sources"] as? [[String: Any]] {
            list = array
        } else if let dict = json as? [String: Any],
                  let sites = dict["sites"] as? [[String: Any]] {
            // TVBox / 影视仓 config: keep collection sites
            // (type 0 XML / 1 JSON / 4 JSON+filter) whose api
            // is a real http(s) endpoint; spider sites
            // (type 3, api = class name) cannot run here.
            list = sites.filter { site in
                let type = (site["type"] as? Int) ?? 1
                let api = (site["api"] as? String) ?? ""
                return [0, 1, 4].contains(type)
                    && api.hasPrefix("http")
            }
        } else {
            throw NSError(domain: "Source", code: -5,
                          userInfo: [NSLocalizedDescriptionKey:
                                        "配置格式不对（需源数组）"])
        }
        return list.compactMap { item in
            let api = (item["api"] as? String)
                ?? (item["apiBase"] as? String)
                ?? (item["url"] as? String) ?? ""
            guard !api.isEmpty else { return nil }
            return VideoSource(
                name: (item["name"] as? String) ?? "导入源",
                apiBase: api, enabled: true,
                kind: (item["kind"] as? String) ?? "maccms")
        }
    }
}
