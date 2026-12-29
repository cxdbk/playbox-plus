import Foundation

/// JaponX (japonx.net, user-requested 2026-12-29):
/// server-rendered SPA shell — every page embeds its
/// data as `window.__MOVIE_APP__ = JSON.parse('…')`
/// (catalog/movie/categories/query), verified live
/// 2026-12-29. Playback: POST /frontend/play/{id}
/// {"type": <quality id>} with the page's CSRF token
/// + session cookies returns {code,msg,data:{src,
/// type,poster,subtitle,…}}; free items return an
/// HLS src anonymously, VIP items answer
/// "Please log in first" — surfaced honestly, never
/// faked. 主观视角 is tag 285 (主観, 208 items at
/// check time, mostly VIP) and is the first/default
/// category at the user's request.
enum JaponXClient {
    static let povTagID = "285"

    /// Fixed head categories: 主观视角 first so it is
    /// the default landing category (the list view
    /// truncates to categories.first), then the
    /// site's own sections. Site tag categories are
    /// appended by categories(source:) when reachable.
    static let headCategories: [SourceCategory] = [
        SourceCategory(id: "tag:\(povTagID)",
                       name: "主观视角"),
        SourceCategory(id: "section:free",
                       name: "免费观看"),
        SourceCategory(id: "section:vip",
                       name: "最新上架"),
        SourceCategory(id: "section:recommended",
                       name: "精选推荐"),
        SourceCategory(id: "section:top",
                       name: "本周排行"),
        SourceCategory(id: "all", name: "全部"),
    ]

    static func base(source: VideoSource) -> URL {
        SourceClients.baseURL(source.apiBase)
            ?? URL(string: "https://japonx.net")!
    }

    static func categories(source: VideoSource) async
        -> [SourceCategory] {
        var out = headCategories
        // Site tag categories ride the /browse shell;
        // failure keeps the fixed head (POV default
        // must never depend on this fetch).
        if let page = try? await fetchPage(
            source: source, path: "/browse"),
           let cats = page["categories"]
               as? [[String: Any]] {
            for cat in cats {
                guard let id = string(cat["id"]),
                      let label = string(cat["label"]),
                      id != povTagID
                else { continue }
                out.append(SourceCategory(
                    id: "tag:\(id)", name: label))
            }
        }
        return out
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        let query = listQuery(categoryID: categoryID,
                              page: page)
        let root = try await fetchPage(
            source: source, path: "/browse?\(query)")
        let catalog = root["catalog"]
            as? [String: Any] ?? [:]
        let items = catalog["items"]
            as? [[String: Any]] ?? []
        let videos = items.compactMap {
            video(from: $0, source: source)
        }
        let last = int(catalog["lastPage"]) ?? page
        return (videos, max(last, page))
    }

    static func listQuery(categoryID: String,
                          page: Int) -> String {
        var parts: [String] = []
        if categoryID.hasPrefix("tag:") {
            parts.append(
                "tag=\(categoryID.dropFirst(4))")
        } else if categoryID.hasPrefix("section:") {
            parts.append(
                "section=\(categoryID.dropFirst(8))")
        }
        if page > 1 { parts.append("page=\(page)") }
        return parts.joined(separator: "&")
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let query = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed)
            ?? keyword
        let root = try await fetchPage(
            source: source,
            path: "/browse?search=\(query)")
        let catalog = root["catalog"]
            as? [String: Any] ?? [:]
        let items = catalog["items"]
            as? [[String: Any]] ?? []
        return items.compactMap {
            video(from: $0, source: source)
        }
    }

    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        let root = try await fetchPage(
            source: source,
            path: "/watch/\(video.vodID)")
        guard let movie = root["movie"]
                as? [String: Any],
              let fresh = self.video(
                from: movie, source: source)
        else { return video }
        return fresh
    }

    /// Resolve a japonx://{id}?type={quality}
    /// placeholder: load the watch page for the CSRF
    /// token + session cookies, then POST the site's
    /// own play endpoint exactly like its player.
    static func resolve(source: VideoSource,
                        placeholder: String) async throws
        -> URL {
        let raw = String(
            placeholder.dropFirst("japonx://".count))
        let parts = raw.split(
            separator: "?", maxSplits: 1)
        let id = String(parts.first ?? "")
        var type = 1
        if parts.count > 1,
           let value = parts[1]
               .split(separator: "=").last,
           let parsed = Int(value) {
            type = parsed
        }
        guard !id.isEmpty else {
            throw error("JaponX 条目地址无效")
        }
        let base = base(source: source)
        let watchURL = base.appendingPathComponent(
            "watch/\(id)")
        let html = try await SourceClients.fetchText(
            watchURL,
            referer: base.absoluteString + "/")
        guard let root = embeddedJSON(html: html),
              let csrf = string(root["csrfToken"]),
              !csrf.isEmpty
        else {
            throw error("JaponX 详情页没解析到会话，"
                        + "稍后重试")
        }
        let playURL = base.appendingPathComponent(
            "frontend/play/\(id)")
        var req = URLRequest(url: playURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json",
                     forHTTPHeaderField: "Content-Type")
        req.setValue("application/json",
                     forHTTPHeaderField: "Accept")
        req.setValue(csrf,
                     forHTTPHeaderField: "X-CSRF-TOKEN")
        req.setValue(watchURL.absoluteString,
                     forHTTPHeaderField: "Referer")
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
            + "like Mac OS X) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/16.0 "
            + "Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["type": type])
        let (data, response) = try await URLSession
            .shared.data(for: req)
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        return try parsePlayResponse(data: data,
                                     status: status)
    }

    /// {code,msg,data:{src,…}} -> stream URL, with
    /// the site's login/VIP refusals mapped to plain
    /// Chinese. Fixture-tested.
    static func parsePlayResponse(data: Data,
                                  status: Int) throws
        -> URL {
        let root = (try? JSONSerialization
            .jsonObject(with: data))
            as? [String: Any] ?? [:]
        let code = int(root["code"]) ?? status
        let message = string(root["msg"]) ?? ""
        if code == 200,
           let payload = root["data"]
               as? [String: Any],
           let src = string(payload["src"]),
           let url = URL(string: src),
           url.scheme == "http"
               || url.scheme == "https" {
            return url
        }
        throw error(playErrorMessage(code: code,
                                     message: message))
    }

    static func playErrorMessage(code: Int,
                                 message: String)
        -> String {
        let lower = message.lowercased()
        if lower.contains("log in")
            || lower.contains("login")
            || code == -1 || code == 401 {
            return "JaponX 这部是 VIP 片，未登录取不到"
                + "播放地址（免费观看分类里的可直接播）"
        }
        if lower.contains("upgrade")
            || lower.contains("vip")
            || lower.contains("membership") {
            return "JaponX 这部需要 VIP 会员才能播放"
        }
        if code == 419 {
            return "JaponX 会话过期，重新点播放重试"
        }
        if !message.isEmpty {
            return "JaponX 取流失败：\(message)"
        }
        return "JaponX 取流失败（code \(code)）"
    }

    // MARK: Page fetch + embedded JSON

    static func fetchPage(source: VideoSource,
                          path: String) async throws
        -> [String: Any] {
        let base = base(source: source)
        guard let url = URL(
            string: base.absoluteString + path)
        else { throw error("JaponX 地址无效") }
        let html = try await SourceClients.fetchText(
            url, referer: base.absoluteString + "/")
        guard let root = embeddedJSON(html: html)
        else {
            throw error("JaponX 页面没解析到数据"
                        + "（可能被拦截，换节点重试）")
        }
        return root
    }

    /// Extract `JSON.parse('…')` (the __MOVIE_APP__
    /// payload) and decode the JS single-quoted
    /// string escapes. Fixture-tested.
    static func embeddedJSON(html: String)
        -> [String: Any]? {
        guard let start = html.range(
            of: "JSON.parse('")
        else { return nil }
        var json = ""
        json.reserveCapacity(65536)
        var index = start.upperBound
        while index < html.endIndex {
            let char = html[index]
            if char == "'" {
                break
            }
            if char == "\\" {
                let next = html.index(after: index)
                guard next < html.endIndex else {
                    return nil
                }
                let escaped = html[next]
                switch escaped {
                case "'": json.append("'")
                case "/": json.append("/")
                case "\\": json.append("\\")
                case "n": json.append("\n")
                case "t": json.append("\t")
                case "r": json.append("\r")
                case "u":
                    let hexStart = html.index(
                        after: next)
                    guard let hexEnd = html.index(
                        hexStart, offsetBy: 4,
                        limitedBy: html.endIndex),
                        let value = UInt32(
                            html[hexStart..<hexEnd],
                            radix: 16),
                        let scalar = Unicode.Scalar(
                            value)
                    else { return nil }
                    json.append(Character(scalar))
                    index = hexEnd
                    continue
                default:
                    json.append(escaped)
                }
                index = html.index(after: next)
                continue
            }
            json.append(char)
            index = html.index(after: index)
        }
        guard let data = json.data(using: .utf8),
              let root = (try? JSONSerialization
                .jsonObject(with: data))
                as? [String: Any]
        else { return nil }
        return root
    }

    // MARK: Item mapping

    static func video(from item: [String: Any],
                      source: VideoSource)
        -> SourceVideo? {
        guard let id = string(item["id"]),
              !id.isEmpty
        else { return nil }
        let base = base(source: source)
        let number = string(item["number"]) ?? ""
        var title = string(item["title"]) ?? ""
        if !number.isEmpty,
           !title.uppercased().hasPrefix(
               number.uppercased()) {
            title = "\(number) \(title)"
        }
        let poster = absolute(
            string(item["poster"]) ?? "", base: base)
        let backdrop = absolute(
            string(item["backdrop"]) ?? "", base: base)
        let actors = (item["actors"]
            as? [[String: Any]] ?? [])
            .compactMap { string($0["name"]) }
            .joined(separator: "、")
        let genres = (item["genres"] as? [String]
            ?? []).joined(separator: "、")
        let vip = item["vip"] as? Bool ?? false
        let duration = string(item["durationLabel"])
            ?? ""
        let remarks = [vip ? "VIP" : "免费", duration]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let qualities = (item["qualities"]
            as? [[String: Any]] ?? [])
            .compactMap { quality -> Episode? in
                guard let qid = int(quality["id"])
                else { return nil }
                return Episode(
                    name: string(quality["label"])
                        ?? "线路\(qid)",
                    url: "japonx://\(id)?type=\(qid)")
            }
        let episodes = qualities.isEmpty
            ? [Episode(name: "播放",
                       url: "japonx://\(id)?type=1")]
            : qualities
        var video = SourceVideo(
            sourceID: source.id,
            sourceName: source.name,
            vodID: id,
            title: title,
            poster: poster,
            remarks: remarks,
            year: int(item["year"])
                .map(String.init) ?? "",
            area: actors,
            typeName: genres,
            intro: string(item["description"]) ?? "",
            lines: [PlayLine(name: "在线播放",
                             episodes: episodes)],
            sourceKind: "japonx")
        video.posterFallback = backdrop
        return video
    }

    /// 番号 at the head of the mapped title
    /// ("DLDSS-597 …"), for the detail page's
    /// 复制磁链 (by-code magnet lookup, same as the
    /// other sources; failure is reported, never
    /// faked). Fixture-tested.
    static func code(fromTitle title: String)
        -> String? {
        let pattern = "^([A-Za-z]{2,10}-?\\d{2,5})\\b"
        guard let regex = try? NSRegularExpression(
            pattern: pattern),
            let match = regex.firstMatch(
                in: title,
                range: NSRange(
                    location: 0,
                    length: (title as NSString).length)),
            match.numberOfRanges > 1
        else { return nil }
        return (title as NSString).substring(
            with: match.range(at: 1)).uppercased()
    }

    private static func absolute(_ raw: String,
                                 base: URL) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("http") { return raw }
        return URL(string: raw, relativeTo: base)?
            .absoluteString ?? raw
    }

    private static func string(_ value: Any?)
        -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let text = value as? String {
            return Int(text)
        }
        return nil
    }

    private static func error(_ message: String)
        -> NSError {
        NSError(domain: "JaponX", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                               message])
    }
}
