import Foundation
import SwiftUI
import CommonCrypto

/// Danmaku (v1.8.67): built-in public sources + custom
/// sources, all editable/deletable; auto-detects the
/// playing title/episode and mounts matching danmaku.
///
/// Built-ins:
///  - B站直连: WBI-signed search (media_ft/media_bangumi/
///    video) -> cid -> comment XML. No key needed.
///  - FongMi 弹幕搜索: template URL with {name}/{episode}
///    (also read from imported TVBox config `danmaku`).
///  - 弹弹play兼容: danmu_api / dandanplay-style base URL
///    (search/episodes -> comment). User fills own
///    instance address; no third-party token is baked in.
struct DanmakuSource: Identifiable, Codable, Equatable,
    Sendable {
    var id = UUID()
    var name: String
    /// bilibili / fongmi / dandan
    var kind: String
    var url: String = ""
    var enabled: Bool = true
    var builtin: Bool = false
}

struct DanmakuComment: Equatable {
    var time: Double
    var mode: Int          // 1 scroll, 4 bottom, 5 top
    var color: UInt32
    var text: String
}

/// Where a candidate's comments live; resolved to actual
/// comments only when the user (or autoMount) mounts it.
enum DanmakuCandidateLocator: Equatable, Sendable {
    case bilibiliSeason(Int)          // season_id
    case bilibiliVideo(String)        // bvid
    case remoteFile(String)           // danmaku file URL
    case dandanEpisode(base: String, episodeID: Int)
}

/// One manual-search result across the enabled sources.
struct DanmakuCandidate: Identifiable, Equatable, Sendable {
    var id: String
    var sourceName: String
    /// bilibili / fongmi / dandan
    var kind: String
    var title: String
    /// Episode this candidate would mount.
    var episode: Int
    /// Total episodes when the source reports it.
    var episodeCount: Int? = nil
    /// Extra context: type/area/author/episode title...
    var detail: String? = nil
    var locator: DanmakuCandidateLocator
}

/// Manual search result: candidates in source order plus
/// human-readable notices (unconfigured/skipped/failed
/// sources) so the UI can say exactly what happened.
struct DanmakuSearchOutcome: Equatable {
    var candidates: [DanmakuCandidate] = []
    var notices: [String] = []
}

enum DanmakuError: LocalizedError, Equatable {
    case emptyComments
    case invalidURL
    case message(String)

    var errorDescription: String? {
        switch self {
        case .emptyComments:
            return "该候选没有弹幕内容"
        case .invalidURL:
            return "弹幕地址无效"
        case .message(let text):
            return text
        }
    }
}

@MainActor
final class DanmakuStore: ObservableObject {
    static let shared = DanmakuStore()
    private static let key = "pb-danmaku-sources-v1"

    @Published var sources: [DanmakuSource] {
        didSet { persist() }
    }
    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(
                enabled, forKey: "pb-danmaku-enabled")
        }
    }
    @Published var fontSize: Double {
        didSet {
            UserDefaults.standard.set(
                fontSize, forKey: "pb-danmaku-size")
        }
    }
    @Published var opacity: Double {
        didSet {
            UserDefaults.standard.set(
                opacity, forKey: "pb-danmaku-opacity")
        }
    }
    @Published var speed: Double {
        didSet {
            UserDefaults.standard.set(
                speed, forKey: "pb-danmaku-speed")
        }
    }
    @Published private(set) var comments: [DanmakuComment] = []
    @Published private(set) var loadedName: String?
    private var owner: String?

    static let builtins: [DanmakuSource] = [
        DanmakuSource(name: "B站直连", kind: "bilibili",
                      enabled: true, builtin: true),
        DanmakuSource(name: "FongMi弹幕搜索", kind: "fongmi",
                      enabled: true, builtin: true),
        DanmakuSource(name: "弹弹play兼容", kind: "dandan",
                      enabled: true, builtin: true),
    ]

    private init() {
        let defaults = UserDefaults.standard
        enabled = defaults.object(
            forKey: "pb-danmaku-enabled") as? Bool ?? true
        fontSize = defaults.object(
            forKey: "pb-danmaku-size") as? Double ?? 17
        opacity = defaults.object(
            forKey: "pb-danmaku-opacity") as? Double ?? 0.9
        speed = defaults.object(
            forKey: "pb-danmaku-speed") as? Double ?? 1
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder()
               .decode([DanmakuSource].self, from: data) {
            sources = decoded
        } else {
            sources = Self.builtins
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func add(name: String, kind: String, url: String) {
        sources.append(DanmakuSource(
            name: name.isEmpty ? "自定义弹幕源" : name,
            kind: kind, url: url))
    }

    /// Imported TVBox config top-level `danmaku` template
    /// becomes a custom FongMi source (deduped by URL).
    func registerConfigTemplate(_ template: String) {
        guard !template.isEmpty,
              !sources.contains(where: {
                  $0.url == template
              }) else { return }
        sources.insert(DanmakuSource(
            name: "配置弹幕源", kind: "fongmi",
            url: template), at: 0)
    }

    func clear(owner: String? = nil) {
        if let owner, self.owner != owner { return }
        comments = []
        loadedName = nil
        self.owner = nil
    }

    /// Auto-detect + mount for the playing video. Tries
    /// enabled sources in order; first hit wins. Silent
    /// on failure (playback never blocks on danmaku).
    func autoMount(videoTitle: String) async -> String? {
        guard enabled else { return nil }
        let (name, episode) = Self.splitTitle(videoTitle)
        guard name.count >= 2 else { return nil }
        for source in sources where source.enabled {
            if Task.isCancelled { return nil }
            do {
                let found = try await DanmakuClient.fetch(
                    source: source, name: name,
                    episode: episode)
                if !found.isEmpty {
                    comments = found.sorted {
                        $0.time < $1.time
                    }
                    loadedName = source.name
                    owner = videoTitle
                    return source.name
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// Manual search across every enabled source
    /// (concurrently, results kept in source order).
    /// Unconfigured and failing sources land in `notices`
    /// instead of failing the whole search.
    func searchCandidates(name: String, episode: Int) async
        -> DanmakuSearchOutcome {
        let query = name.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return DanmakuSearchOutcome(
                notices: ["先输入片名再搜索"])
        }
        let enabledSources = sources.filter { $0.enabled }
        guard !enabledSources.isEmpty else {
            return DanmakuSearchOutcome(notices: [
                "没有启用的弹幕源，请先在下方开启或添加",
            ])
        }
        var notices: [String] = []
        var configured: [DanmakuSource] = []
        for source in enabledSources {
            if source.kind != "bilibili",
               source.url.trimmingCharacters(
                   in: .whitespaces).isEmpty {
                notices.append(
                    "\(source.name)未配置地址，已跳过")
            } else {
                configured.append(source)
            }
        }
        let targetEpisode = max(episode, 1)
        let results = await withTaskGroup(
            of: (Int, [DanmakuCandidate], String?).self
        ) { group in
            for (index, source) in configured.enumerated() {
                group.addTask {
                    do {
                        let found = try await DanmakuClient
                            .search(source: source,
                                    name: query,
                                    episode: targetEpisode)
                        return (index, found, nil)
                    } catch {
                        return (index, [],
                                "\(source.name)搜索失败："
                                    + error
                                        .localizedDescription)
                    }
                }
            }
            var collected:
                [(Int, [DanmakuCandidate], String?)] = []
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.0 < $1.0 }
        }
        var candidates: [DanmakuCandidate] = []
        for (_, found, notice) in results {
            candidates += found
            if let notice { notices.append(notice) }
        }
        return DanmakuSearchOutcome(
            candidates: DanmakuClient.deduped(candidates),
            notices: notices)
    }

    /// Mount one manually picked candidate. Only replaces
    /// the current comments on success; throws
    /// `DanmakuError.emptyComments` when it has none.
    /// Returns the mounted comment count.
    @discardableResult
    func mount(_ candidate: DanmakuCandidate,
               owner: String? = nil) async throws -> Int {
        let found = try await DanmakuClient.mount(candidate)
        guard !found.isEmpty else {
            throw DanmakuError.emptyComments
        }
        comments = found.sorted { $0.time < $1.time }
        loadedName = "\(candidate.sourceName) · "
            + candidate.title
        self.owner = owner
        // Picking a candidate by hand implies showing it.
        enabled = true
        return comments.count
    }

    /// "庆余年 第3集" -> ("庆余年", 3); "片名 S01E03" too.
    nonisolated static func splitTitle(
        _ title: String) -> (String, Int) {
        var name = title
        var episode = 1
        let patterns = [
            "第\\s*(\\d+)\\s*[集话期]",
            "[Ss]\\d+[Ee](\\d+)",
            "\\b[Ee][Pp]?(\\d+)\\b",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(
                pattern: pattern),
               let match = regex.firstMatch(
                   in: title,
                   range: NSRange(title.startIndex...,
                                  in: title)),
               let range = Range(match.range(at: 1),
                                 in: title),
               let number = Int(title[range]) {
                episode = number
                if let full = Range(match.range, in: title) {
                    name = String(title[..<full.lowerBound])
                }
                break
            }
        }
        name = name.trimmingCharacters(
            in: CharacterSet(charactersIn: " -_·:："))
        return (name.isEmpty ? title : name, episode)
    }
}

enum DanmakuClient {
    static let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
        + "like Mac OS X) AppleWebKit/605.1.15"

    /// Auto-mount path: first candidate (in the same
    /// order the old per-kind fetch tried them) that
    /// actually has comments wins.
    static func fetch(source: DanmakuSource, name: String,
                      episode: Int) async throws
        -> [DanmakuComment] {
        let candidates = try await search(
            source: source, name: name, episode: episode)
        var lastError: Error?
        var sawEmpty = false
        for candidate in candidates {
            do {
                let comments = try await mount(candidate)
                if !comments.isEmpty { return comments }
                sawEmpty = true
            } catch {
                lastError = error
            }
        }
        // Only surface an error when nothing at all came
        // back; an empty-but-reachable candidate means
        // "no danmaku", same as before the refactor.
        if !sawEmpty, let lastError { throw lastError }
        return []
    }

    /// Candidates for one source; empty when the source
    /// is unconfigured or simply has no match. Throws
    /// when the source itself failed (network/HTTP/API),
    /// so manual search can report it per source.
    static func search(source: DanmakuSource, name: String,
                       episode: Int) async throws
        -> [DanmakuCandidate] {
        switch source.kind {
        case "bilibili":
            return try await searchBilibili(
                source: source, name: name, episode: episode)
        case "fongmi":
            return try await searchFongmi(
                source: source, name: name, episode: episode)
        case "dandan":
            return try await searchDandan(
                source: source, name: name, episode: episode)
        default:
            return []
        }
    }

    /// Fetch the comments behind one candidate.
    static func mount(_ candidate: DanmakuCandidate)
        async throws -> [DanmakuComment] {
        switch candidate.locator {
        case .bilibiliSeason(let seasonID):
            guard let cid = try await bilibiliCID(
                seasonID: seasonID,
                episode: candidate.episode)
            else { return [] }
            return try await bilibiliComments(cid: cid)
        case .bilibiliVideo(let bvid):
            guard let cid = try await bilibiliCID(
                bvid: bvid, episode: candidate.episode)
            else { return [] }
            return try await bilibiliComments(cid: cid)
        case .remoteFile(let urlText):
            guard let url = URL(string: urlText) else {
                throw DanmakuError.invalidURL
            }
            return parse(try await get(url))
        case .dandanEpisode(let base, let episodeID):
            guard let url = URL(
                string: "\(base)/api/v2/comment/"
                    + "\(episodeID)?format=json")
            else { throw DanmakuError.invalidURL }
            return parse(try await get(url))
        }
    }

    /// Drop later duplicates (same season surfacing in
    /// two B站 search types, etc.), keeping first order.
    static func deduped(_ candidates: [DanmakuCandidate])
        -> [DanmakuCandidate] {
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.id).inserted }
    }

    /// B站 search titles embed <em class="keyword"> tags
    /// and HTML entities; strip both for display/matching.
    static func cleanTitle(_ raw: String) -> String {
        var text = raw
        if let regex = try? NSRegularExpression(
            pattern: "<[^>]+>") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "")
        }
        for (entity, replacement) in [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"),
            ("&apos;", "'"), ("&nbsp;", " "),
        ] {
            text = text.replacingOccurrences(
                of: entity, with: replacement)
        }
        return text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Episode number spelled out in a label like
    /// "第3话"/"S01E03", else the fallback.
    static func episodeNumber(in label: String,
                              fallback: Int) -> Int {
        let patterns = [
            "第\\s*(\\d+)\\s*[集话期]",
            "[Ss]\\d+[Ee](\\d+)",
            "\\b[Ee][Pp]?(\\d+)\\b",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(
                pattern: pattern),
               let match = regex.firstMatch(
                   in: label,
                   range: NSRange(label.startIndex...,
                                  in: label)),
               let range = Range(match.range(at: 1),
                                 in: label),
               let number = Int(label[range]) {
                return number
            }
        }
        return fallback
    }

    /// JSON numbers arrive as Int or String depending on
    /// the source; accept both.
    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func get(_ url: URL,
                            referer: String? = nil) async throws
        -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer,
                             forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared
            .data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw NSError(
                domain: "Danmaku", code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                           "HTTP \(http.statusCode)"])
        }
        return data
    }

    private static func json(_ data: Data) -> Any? {
        try? JSONSerialization.jsonObject(with: data)
    }

    // MARK: FongMi template

    static func fongmiSearchURL(template: String,
                                name: String,
                                episode: Int) -> URL? {
        let trimmed = template.trimmingCharacters(
            in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let encodedName = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        let urlText: String
        if trimmed.contains("{name}") {
            urlText = trimmed
                .replacingOccurrences(of: "{name}",
                                      with: encodedName)
                .replacingOccurrences(
                    of: "{episode}",
                    with: "\(episode)")
        } else {
            let separator = trimmed.contains("?") ? "&" : "?"
            urlText = trimmed + separator
                + "name=\(encodedName)&episode=\(episode)"
        }
        return URL(string: urlText)
    }

    private static func searchFongmi(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
        guard let url = fongmiSearchURL(
            template: source.url, name: name,
            episode: episode) else { return [] }
        let data = try await get(url)
        return parseFongmiCandidates(
            data: data, source: source, name: name,
            episode: episode, searchURL: url)
    }

    /// [{name,url}] (optionally wrapped in data/list/
    /// results) -> one candidate per danmaku file; a
    /// response that already is a danmaku file becomes a
    /// single candidate pointing back at the search URL.
    static func parseFongmiCandidates(
        data: Data, source: DanmakuSource, name: String,
        episode: Int, searchURL: URL) -> [DanmakuCandidate] {
        let payload = json(data)
        var list = payload as? [[String: Any]]
        if list == nil, let dict = payload as? [String: Any] {
            for key in ["data", "list", "results"] {
                if let wrapped = dict[key]
                    as? [[String: Any]] {
                    list = wrapped
                    break
                }
            }
        }
        if let list {
            let candidates: [DanmakuCandidate] =
                list.prefix(20).compactMap { item in
                    guard let fileURL = (item["url"]
                        as? String) ?? (item["link"]
                        as? String),
                          URL(string: fileURL) != nil
                    else { return nil }
                    let rawTitle = (item["name"] as? String)
                        ?? (item["title"] as? String) ?? name
                    let title = cleanTitle(rawTitle)
                    return DanmakuCandidate(
                        id: "fongmi-\(source.id)-\(fileURL)",
                        sourceName: source.name,
                        kind: source.kind,
                        title: title.isEmpty ? name : title,
                        episode: episode,
                        locator: .remoteFile(fileURL))
                }
            if !candidates.isEmpty { return deduped(candidates) }
        }
        if !parse(data).isEmpty {
            return [DanmakuCandidate(
                id: "fongmi-\(source.id)-\(searchURL)",
                sourceName: source.name, kind: source.kind,
                title: name, episode: episode,
                detail: "直接弹幕文件",
                locator: .remoteFile(searchURL.absoluteString))]
        }
        return []
    }

    // MARK: dandanplay-compatible

    static func normalizedBase(_ base: String) -> String {
        var root = base.trimmingCharacters(in: .whitespaces)
        while root.hasSuffix("/") { root.removeLast() }
        return root
    }

    static func dandanSearchURL(base: String, name: String,
                                episode: Int) -> URL? {
        let root = normalizedBase(base)
        guard !root.isEmpty else { return nil }
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? name
        return URL(
            string: "\(root)/api/v2/search/episodes"
                + "?anime=\(encoded)&episode=\(episode)")
    }

    private static func searchDandan(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
        guard let searchURL = dandanSearchURL(
            base: source.url, name: name, episode: episode)
        else { return [] }
        let data = try await get(searchURL)
        return parseDandanCandidates(
            data: data, source: source, base: source.url,
            episode: episode)
    }

    /// {animes:[{animeTitle,typeDescription,startDate,
    /// episodeCount,episodes:[{episodeId,episodeTitle}]}]}
    /// -> one candidate per episode entry.
    static func parseDandanCandidates(
        data: Data, source: DanmakuSource, base: String,
        episode: Int) -> [DanmakuCandidate] {
        let root = normalizedBase(base)
        guard !root.isEmpty,
              let dict = json(data) as? [String: Any],
              let animes = dict["animes"]
                  as? [[String: Any]] else { return [] }
        var candidates: [DanmakuCandidate] = []
        for anime in animes.prefix(10) {
            let rawTitle = (anime["animeTitle"] as? String)
                ?? (anime["title"] as? String) ?? ""
            let title = cleanTitle(rawTitle)
            guard !title.isEmpty,
                  let episodes = anime["episodes"]
                      as? [[String: Any]] else { continue }
            let total = intValue(anime["episodeCount"])
            var detailParts: [String] = []
            if let type = anime["typeDescription"] as? String,
               !type.isEmpty {
                detailParts.append(type)
            }
            if let start = anime["startDate"] as? String,
               start.count >= 4 {
                detailParts.append(String(start.prefix(4)))
            }
            for entry in episodes {
                guard let episodeID = intValue(
                    entry["episodeId"]) else { continue }
                let episodeTitle = cleanTitle(
                    entry["episodeTitle"] as? String ?? "")
                var parts = detailParts
                if !episodeTitle.isEmpty {
                    parts.append(episodeTitle)
                }
                candidates.append(DanmakuCandidate(
                    id: "dandan-\(source.id)-\(episodeID)",
                    sourceName: source.name,
                    kind: source.kind, title: title,
                    episode: episodeNumber(
                        in: episodeTitle, fallback: episode),
                    episodeCount: total,
                    detail: parts.isEmpty
                        ? nil : parts.joined(separator: " · "),
                    locator: .dandanEpisode(
                        base: root, episodeID: episodeID)))
                if candidates.count >= 20 {
                    return deduped(candidates)
                }
            }
        }
        return deduped(candidates)
    }

    // MARK: Bilibili direct

    private static func searchBilibili(
        source: DanmakuSource, name: String,
        episode: Int) async throws -> [DanmakuCandidate] {
        // Seed buvid cookie, then WBI keys.
        _ = try? await get(URL(string:
            "https://www.bilibili.com/")!)
        let navData = try await get(URL(string:
            "https://api.bilibili.com/x/web-interface/nav")!,
            referer: "https://www.bilibili.com/")
        guard let nav = json(navData) as? [String: Any],
              let data = nav["data"] as? [String: Any],
              let wbi = data["wbi_img"] as? [String: Any],
              let img = wbi["img_url"] as? String,
              let sub = wbi["sub_url"] as? String
        else {
            throw DanmakuError.message("B站接口返回异常")
        }
        let mixin = mixinKey(
            img: fileStem(img), sub: fileStem(sub))

        var candidates: [DanmakuCandidate] = []
        var lastError: Error?
        for type in ["media_ft", "media_bangumi", "video"] {
            let params: [String: String] = [
                "search_type": type,
                "keyword": name,
                "page": "1",
            ]
            let signed = wbiSign(params, mixin: mixin)
            guard let url = URL(string:
                "https://api.bilibili.com/x/web-interface/"
                    + "wbi/search/type?" + signed)
            else { continue }
            do {
                let resultData = try await get(
                    url,
                    referer: "https://search.bilibili.com/")
                guard let root = json(resultData)
                        as? [String: Any] else {
                    lastError = DanmakuError.message(
                        "B站搜索返回异常")
                    continue
                }
                let code = intValue(root["code"]) ?? -1
                guard code == 0 else {
                    lastError = DanmakuError.message(
                        "B站搜索失败（code \(code)）")
                    continue
                }
                guard let payload = root["data"]
                        as? [String: Any],
                      let items = payload["result"]
                          as? [[String: Any]]
                else { continue }
                // Same top-3-per-type the old fetch tried.
                candidates += parseBilibiliCandidates(
                    items: Array(items.prefix(3)), type: type,
                    source: source, episode: episode)
            } catch {
                lastError = error
            }
        }
        let unique = deduped(candidates)
        // No candidates + a real failure = report the
        // failure, not a misleading "no results".
        if unique.isEmpty, let lastError { throw lastError }
        return unique
    }

    /// One B站 search type's items -> candidates. Media
    /// items carry season_id; video items carry bvid.
    static func parseBilibiliCandidates(
        items: [[String: Any]], type: String,
        source: DanmakuSource, episode: Int)
        -> [DanmakuCandidate] {
        items.compactMap { item in
            var title = cleanTitle(
                item["title"] as? String ?? "")
            if title.isEmpty {
                title = cleanTitle(
                    item["org_title"] as? String ?? "")
            }
            guard !title.isEmpty else { return nil }
            if type == "video" {
                guard let bvid = item["bvid"] as? String,
                      !bvid.isEmpty else { return nil }
                var parts: [String] = []
                if let author = item["author"] as? String,
                   !author.isEmpty {
                    parts.append(cleanTitle(author))
                }
                if let duration = item["duration"] as? String,
                   !duration.isEmpty {
                    parts.append(duration)
                }
                return DanmakuCandidate(
                    id: "bilibili-\(source.id)-video-"
                        + "\(bvid)-\(episode)",
                    sourceName: source.name,
                    kind: source.kind, title: title,
                    episode: episode,
                    detail: parts.isEmpty
                        ? nil : parts.joined(separator: " · "),
                    locator: .bilibiliVideo(bvid))
            }
            guard let seasonID = intValue(item["season_id"])
            else { return nil }
            var parts: [String] = []
            for key in ["season_type_name", "areas",
                        "styles", "index_show"] {
                if let value = item[key] as? String,
                   !value.isEmpty {
                    parts.append(cleanTitle(value))
                }
            }
            return DanmakuCandidate(
                id: "bilibili-\(source.id)-season-"
                    + "\(seasonID)-\(episode)",
                sourceName: source.name, kind: source.kind,
                title: title, episode: episode,
                detail: parts.isEmpty
                    ? nil : parts.joined(separator: " · "),
                locator: .bilibiliSeason(seasonID))
        }
    }

    private static func bilibiliCID(seasonID: Int,
                                    episode: Int) async throws
        -> Int? {
        guard let url = URL(string:
            "https://api.bilibili.com/pgc/view/web/"
                + "season?season_id=\(seasonID)"),
              let data = try? await get(
                  url, referer: "https://www.bilibili.com/"),
              let root = json(data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let episodes = result["episodes"]
                  as? [[String: Any]], !episodes.isEmpty
        else { return nil }
        let index = min(max(episode - 1, 0),
                        episodes.count - 1)
        return intValue(episodes[index]["cid"])
    }

    private static func bilibiliCID(bvid: String,
                                    episode: Int) async throws
        -> Int? {
        guard let url = URL(string:
            "https://api.bilibili.com/x/player/"
                + "pagelist?bvid=\(bvid)"),
              let data = try? await get(
                  url, referer: "https://www.bilibili.com/"),
              let root = json(data) as? [String: Any],
              let pages = root["data"] as? [[String: Any]],
              !pages.isEmpty
        else { return nil }
        // Multi-part videos: episode picks the part
        // (episode 1 = first page, as before).
        let index = min(max(episode - 1, 0), pages.count - 1)
        return intValue(pages[index]["cid"])
    }

    private static func bilibiliComments(cid: Int) async throws
        -> [DanmakuComment] {
        let url = URL(string:
            "https://comment.bilibili.com/\(cid).xml")!
        return parse(try await get(
            url, referer: "https://www.bilibili.com/"))
    }

    private static func fileStem(_ url: String) -> String {
        let name = (url as NSString).lastPathComponent
        return (name as NSString).deletingPathExtension
    }

    private static func mixinKey(img: String,
                                 sub: String) -> String {
        let table = [
            46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31,
            58, 3, 45, 35, 27, 43, 5, 49, 33, 9, 42, 19,
            29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16,
            24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
            22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36,
            20, 34, 44, 52,
        ]
        let raw = Array(img + sub)
        return String(table.compactMap {
            $0 < raw.count ? raw[$0] : nil
        }.prefix(32))
    }

    private static func wbiSign(_ params: [String: String],
                                mixin: String) -> String {
        var all = params
        all["wts"] = "\(Int(Date().timeIntervalSince1970))"
        let query = all.keys.sorted().map { key in
            let value = (all[key] ?? "")
                .filter { !"!'()*".contains($0) }
            let encoded = value.addingPercentEncoding(
                withAllowedCharacters:
                    .alphanumerics.union(
                        CharacterSet(charactersIn: "-_.~")))
                ?? value
            return "\(key)=\(encoded)"
        }.joined(separator: "&")
        return query + "&w_rid=" + md5Hex(query + mixin)
    }

    static func md5Hex(_ text: String) -> String {
        var digest = [UInt8](
            repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        let bytes = Array(text.utf8)
        CC_MD5(bytes, CC_LONG(bytes.count), &digest)
        return digest.map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: Parsing (B站 XML / dandan JSON)

    static func parse(_ data: Data) -> [DanmakuComment] {
        if let dict = json(data) as? [String: Any],
           let list = dict["comments"] as? [[String: Any]] {
            return list.compactMap { item in
                guard let p = item["p"] as? String,
                      let text = item["m"] as? String
                else { return nil }
                return comment(p: p, text: text)
            }
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        var comments: [DanmakuComment] = []
        let pattern = "<d p=\"([^\"]+)\">([^<]*)</d>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern) else { return [] }
        let ns = text as NSString
        for match in regex.matches(
            in: text, range: NSRange(location: 0,
                                     length: ns.length)) {
            let p = ns.substring(with: match.range(at: 1))
            let body = ns.substring(with: match.range(at: 2))
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
            if let parsed = comment(p: p, text: body) {
                comments.append(parsed)
            }
        }
        return comments
    }

    private static func comment(p: String, text: String)
        -> DanmakuComment? {
        let fields = p.split(separator: ",")
        guard fields.count >= 3,
              let time = Double(fields[0]),
              let mode = Int(fields[1]) else { return nil }
        // 4 fields: time,mode,color,uid (dandan);
        // 8 fields: time,mode,size,color,... (B站).
        let colorField = fields.count >= 8
            ? fields[3] : fields[2]
        let color = UInt32(colorField) ?? 0xFFFFFF
        let clean = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return DanmakuComment(
            time: time,
            mode: [1, 4, 5].contains(mode) ? mode : 1,
            color: color, text: clean)
    }
}

/// Scrolling danmaku overlay for every kernel.
struct DanmakuOverlay: View {
    var currentTime: Double
    @ObservedObject private var store = DanmakuStore.shared

    var body: some View {
        GeometryReader { geo in
            if store.enabled, !store.comments.isEmpty {
                let lanes = 8
                let laneHeight = store.fontSize + 8
                ForEach(active.indices, id: \.self) { index in
                    let item = active[index]
                    Text(item.text)
                        .font(.system(
                            size: store.fontSize,
                            weight: .semibold))
                        .foregroundStyle(Color(
                            red: Double((item.color >> 16)
                                        & 0xFF) / 255,
                            green: Double((item.color >> 8)
                                          & 0xFF) / 255,
                            blue: Double(item.color & 0xFF)
                                / 255))
                        .shadow(color: .black.opacity(0.8),
                                radius: 1, x: 1, y: 1)
                        .lineLimit(1)
                        .fixedSize()
                        .opacity(store.opacity)
                        .position(
                            x: xPosition(item,
                                         width: geo.size.width),
                            y: yPosition(item, lanes: lanes,
                                         laneHeight: laneHeight,
                                         height: geo.size.height))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var active: [DanmakuComment] {
        store.comments.filter {
            $0.time <= currentTime
                && currentTime - $0.time < 14
        }.suffix(120).map { $0 }
    }

    private func xPosition(_ item: DanmakuComment,
                           width: CGFloat) -> CGFloat {
        if item.mode != 1 { return width / 2 }
        let travel = width + 320
        let duration = 11 / max(store.speed, 0.2)
        let progress = (currentTime - item.time) / duration
        return width + 160 - travel * CGFloat(progress)
    }

    private func yPosition(_ item: DanmakuComment,
                           lanes: Int, laneHeight: Double,
                           height: CGFloat) -> CGFloat {
        let lane = abs(item.text.hashValue) % lanes
        if item.mode == 4 {
            return height - laneHeight * Double(lane + 1) - 90
        }
        return laneHeight * Double(lane) + 56
    }
}

/// Danmaku settings + source management (built-ins are
/// editable/deletable like custom sources).
struct DanmakuSheetView: View {
    var videoTitle: String
    @ObservedObject private var store = DanmakuStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var newKind = "fongmi"
    @State private var newURL = ""
    @State private var message: String?
    @State private var searching = false
    @State private var searchName: String
    @State private var searchEpisode: Int
    @State private var candidates: [DanmakuCandidate] = []
    @State private var searchMessage: String?
    @State private var searchingCandidates = false
    @State private var mountingID: String?

    init(videoTitle: String) {
        self.videoTitle = videoTitle
        // Prefill manual search with the playing title,
        // episode suffix split off into the stepper.
        let split = DanmakuStore.splitTitle(videoTitle)
        _searchName = State(initialValue: split.0)
        _searchEpisode = State(initialValue: split.1)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("弹幕") {
                    Toggle("显示弹幕", isOn: $store.enabled)
                        .accessibilityIdentifier(
                            "danmaku-enabled")
                    if let name = store.loadedName {
                        Label("已挂载：\(name)（\(store.comments.count) 条）",
                              systemImage: "text.bubble.fill")
                            .accessibilityIdentifier(
                                "danmaku-loaded")
                        Button(role: .destructive) {
                            store.clear()
                        } label: {
                            Label("移除弹幕", systemImage: "trash")
                        }
                    } else {
                        Text("未挂载（播放时自动检测片源挂载）")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        rematch()
                    } label: {
                        if searching {
                            HStack {
                                ProgressView()
                                Text("匹配中…")
                            }
                        } else {
                            Label("重新匹配当前视频",
                                  systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(searching)
                    .accessibilityIdentifier("danmaku-rematch")
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    TextField("片名", text: $searchName)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { runSearch() }
                        .accessibilityIdentifier(
                            "danmaku-search-field")
                    Stepper(
                        "集数：第 \(searchEpisode) 集",
                        value: $searchEpisode, in: 1...9999)
                        .accessibilityIdentifier(
                            "danmaku-search-episode")
                    Button {
                        runSearch()
                    } label: {
                        if searchingCandidates {
                            HStack {
                                ProgressView()
                                Text("搜索中…")
                            }
                        } else {
                            Label("搜索弹幕",
                                  systemImage: "magnifyingglass")
                        }
                    }
                    .disabled(searchingCandidates
                              || mountingID != nil
                              || searchName
                                  .trimmingCharacters(
                                      in: .whitespaces)
                                  .isEmpty)
                    .accessibilityIdentifier(
                        "danmaku-search-button")
                    if let searchMessage {
                        Text(searchMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier(
                                "danmaku-search-message")
                    }
                    ForEach(candidates) { candidate in
                        Button {
                            mountCandidate(candidate)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading,
                                       spacing: 3) {
                                    Text(candidate.title)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Text(candidateSubtitle(
                                        candidate))
                                        .font(.caption)
                                        .foregroundStyle(
                                            .secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                if mountingID == candidate.id {
                                    ProgressView()
                                } else {
                                    Image(systemName:
                                        "text.bubble")
                                        .foregroundStyle(
                                            .secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(mountingID != nil
                                  || searchingCandidates)
                        .accessibilityIdentifier(
                            "danmaku-search-result")
                        .accessibilityLabel(
                            "\(candidate.title)，"
                                + candidateSubtitle(candidate))
                    }
                } header: {
                    Text("手动搜索弹幕")
                } footer: {
                    Text("跨所有已启用的弹幕源搜索，点候选即可挂载到当前视频；自动匹配不准时用这里手动选。")
                }
                Section("显示") {
                    HStack {
                        Text("字号 \(Int(store.fontSize))")
                        Slider(value: $store.fontSize,
                               in: 12...28, step: 1)
                    }
                    HStack {
                        Text("不透明度 \(Int(store.opacity * 100))%")
                        Slider(value: $store.opacity,
                               in: 0.2...1, step: 0.05)
                    }
                    HStack {
                        Text(String(format: "速度 %.1fx",
                                    store.speed))
                        Slider(value: $store.speed,
                               in: 0.5...2, step: 0.1)
                    }
                }
                Section {
                    ForEach($store.sources) { $source in
                        VStack(alignment: .leading,
                               spacing: 6) {
                            HStack {
                                TextField("源名称",
                                          text: $source.name)
                                    .font(.headline)
                                if source.builtin {
                                    Text("内置")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Color.accentColor
                                                .opacity(0.18),
                                            in: Capsule())
                                }
                                Spacer()
                                Toggle("", isOn: $source.enabled)
                                    .labelsHidden()
                            }
                            Picker("类型", selection: $source.kind) {
                                Text("B站直连").tag("bilibili")
                                Text("FongMi搜索").tag("fongmi")
                                Text("弹弹play兼容").tag("dandan")
                            }
                            .pickerStyle(.segmented)
                            if source.kind != "bilibili" {
                                TextField(
                                    source.kind == "fongmi"
                                        ? "搜索模板，如 https://example.com/search?name={name}&episode={episode}"
                                        : "接口地址，如 https://example.com",
                                    text: $source.url)
                                    .font(.caption)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(
                                        .never)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onMove { store.sources.move(
                        fromOffsets: $0, toOffset: $1) }
                    .onDelete { store.sources.remove(
                        atOffsets: $0) }
                } header: {
                    Text("弹幕源（共 \(store.sources.count) 个，内置也可编辑/删除）")
                } footer: {
                    Text("自动挂载按顺序尝试启用的源。FongMi 模板支持 {name}/{episode} 占位符；导入 TVBox 配置带 danmaku 字段时会自动加入。")
                }
                Section("自定义添加") {
                    TextField("源名称", text: $newName)
                    Picker("类型", selection: $newKind) {
                        Text("B站直连").tag("bilibili")
                        Text("FongMi搜索").tag("fongmi")
                        Text("弹弹play兼容").tag("dandan")
                    }
                    .pickerStyle(.segmented)
                    if newKind != "bilibili" {
                        TextField("接口地址/模板", text: $newURL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Button {
                        store.add(name: newName,
                                  kind: newKind, url: newURL)
                        newName = ""
                        newURL = ""
                        message = "已添加弹幕源"
                    } label: {
                        Label("添加弹幕源",
                              systemImage: "plus.circle")
                    }
                    .accessibilityIdentifier("danmaku-add")
                }
            }
            .navigationTitle("弹幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("danmaku-done")
                }
            }
        }
    }

    private func candidateSubtitle(
        _ candidate: DanmakuCandidate) -> String {
        var parts = [candidate.sourceName,
                     "第\(candidate.episode)集"]
        if let total = candidate.episodeCount, total > 0 {
            parts.append("共\(total)集")
        }
        if let detail = candidate.detail, !detail.isEmpty {
            parts.append(detail)
        }
        return parts.joined(separator: " · ")
    }

    private func runSearch() {
        let query = searchName.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            candidates = []
            searchMessage = "先输入片名再搜索"
            return
        }
        searchingCandidates = true
        searchMessage = nil
        let episode = searchEpisode
        Task {
            let outcome = await store.searchCandidates(
                name: query, episode: episode)
            candidates = outcome.candidates
            var lines = outcome.notices
            if outcome.candidates.isEmpty {
                lines.insert(
                    "没有找到候选弹幕，换个片名或集数再试",
                    at: 0)
            } else {
                lines.insert(
                    "找到 \(outcome.candidates.count) 个候选，点一个挂载",
                    at: 0)
            }
            searchMessage = lines.joined(separator: "\n")
            searchingCandidates = false
        }
    }

    private func mountCandidate(_ candidate: DanmakuCandidate) {
        mountingID = candidate.id
        searchMessage = nil
        Task {
            do {
                let count = try await store.mount(
                    candidate, owner: videoTitle)
                searchMessage = "已挂载：\(candidate.title)"
                    + "（\(candidate.sourceName)）"
                    + "共 \(count) 条弹幕"
            } catch {
                searchMessage = "挂载失败："
                    + error.localizedDescription
                    + "，换一个候选试试"
            }
            mountingID = nil
        }
    }

    private func rematch() {
        searching = true
        message = nil
        Task {
            store.clear()
            if let name = await store.autoMount(
                videoTitle: videoTitle) {
                message = "已挂载：\(name)"
            } else {
                message = "没匹配到弹幕（源未配置或无结果）"
            }
            searching = false
        }
    }
}
