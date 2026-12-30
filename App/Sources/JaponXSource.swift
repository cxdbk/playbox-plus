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
/// faked. Login (2026-12-29, user request): 源管理
/// → JaponX → 登录 opens the site in-app, the user
/// logs in with their own account (no built-in
/// account, no paywall bypass), cookies save to
/// the Keychain via SiteCookieStore and ride page
/// fetches (SourceClients.fetchText) plus the play
/// POST below; VIP playback then follows whatever
/// the account is entitled to. 主观视角 is tag 285
/// (主観, 208 items at check time, mostly VIP).
/// Free-only (user request 2026-12-30): lists and
/// search drop every VIP item, the VIP-heavy
/// sections （最新上架/精选/排行/全部） are gone,
/// and 主观视角·免费 is its own first/default
/// category, aggregated across the tag's pages so
/// the free subset is not scattered one-per-page.
enum JaponXClient {
    static let povTagID = "285"
    /// 主观视角·免费 category id (tag 285, free
    /// items only, aggregated).
    static let freePOVCategoryID = "free-pov"
    /// Pages scanned when aggregating a tag
    /// category's free subset (bounded, parallel;
    /// listing pages only, no paid content). The
    /// POV tag had 18 pages at check time, so the
    /// cap covers it whole.
    static let aggregatePages = 20

    /// Fixed head categories: 主观视角·免费 first
    /// so it is the default landing category (the
    /// list view truncates to categories.first),
    /// then 免费观看. Site tag categories are
    /// appended by categories(source:) when
    /// reachable; their lists are free-filtered too.
    static let headCategories: [SourceCategory] = [
        SourceCategory(id: freePOVCategoryID,
                       name: "主观视角·免费"),
        SourceCategory(id: "section:free",
                       name: "免费观看"),
    ]

    /// Free unless a VIP marker says otherwise
    /// (vip / is_vip / isVip / vip_only as bool,
    /// number or string). Fixture-tested.
    static func isFree(item: [String: Any]) -> Bool {
        for key in ["vip", "is_vip", "isVip",
                    "vip_only", "vipOnly"] {
            switch item[key] {
            case let flag as Bool:
                if flag { return false }
            case let number as NSNumber:
                if number.intValue != 0 { return false }
            case let text as String:
                let lower = text.lowercased()
                if lower == "true" || lower == "1"
                    || lower == "vip" {
                    return false
                }
            default:
                continue
            }
        }
        return true
    }

    /// Free items only, mapped + deduped by id.
    /// Fixture-tested.
    static func freeVideos(
        items: [[String: Any]],
        source: VideoSource) -> [SourceVideo] {
        var seen = Set<String>()
        return items.filter(isFree).compactMap {
            video(from: $0, source: source)
        }.filter { seen.insert($0.vodID).inserted }
    }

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

    /// Free-only list. 免费观看 paginates normally
    /// (still filtered, in case a VIP item leaks
    /// in). Tag categories — 主观视角·免费 first —
    /// aggregate the free subset across up to
    /// `aggregatePages` listing pages in parallel
    /// and return it as one page, because per-page
    /// filtering left most pages empty (POV tag is
    /// mostly VIP) and the grid has no dedupe for
    /// overlapping scan-ahead pages.
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        if categoryID == "section:free" {
            let (videos, last) = try await fetchListPage(
                source: source,
                categoryID: categoryID, page: page)
            return (videos, max(last, page))
        }
        // Old stored categories (tag:285 / section:
        // vip / all …) land on 主观视角·免费.
        let effective = categoryID.hasPrefix("tag:")
            ? categoryID : freePOVCategoryID
        guard page <= 1 else { return ([], 1) }
        let (first, last) = try await fetchListPage(
            source: source,
            categoryID: effective, page: 1)
        let scanLast = min(max(last, 1), aggregatePages)
        guard scanLast > 1 else { return (first, 1) }
        let rest = await withTaskGroup(
            of: (Int, [SourceVideo]).self
        ) { group in
            for scanPage in 2...scanLast {
                group.addTask {
                    let videos = (try? await
                        fetchListPage(
                            source: source,
                            categoryID: effective,
                            page: scanPage).videos) ?? []
                    return (scanPage, videos)
                }
            }
            var byPage: [Int: [SourceVideo]] = [:]
            for await (scanPage, videos) in group {
                byPage[scanPage] = videos
            }
            return (2...scanLast).flatMap {
                byPage[$0] ?? []
            }
        }
        var seen = Set<String>()
        let videos = (first + rest).filter {
            seen.insert($0.vodID).inserted
        }
        return (videos, 1)
    }

    private static func fetchListPage(
        source: VideoSource, categoryID: String,
        page: Int) async throws
        -> (videos: [SourceVideo], lastPage: Int) {
        let query = listQuery(categoryID: categoryID,
                              page: page)
        let root = try await fetchPage(
            source: source, path: "/browse?\(query)")
        let catalog = root["catalog"]
            as? [String: Any] ?? [:]
        let items = catalog["items"]
            as? [[String: Any]] ?? []
        return (freeVideos(items: items, source: source),
                int(catalog["lastPage"]) ?? page)
    }

    static func listQuery(categoryID: String,
                          page: Int) -> String {
        var parts: [String] = []
        if categoryID == freePOVCategoryID {
            parts.append("tag=\(povTagID)")
        } else if categoryID.hasPrefix("tag:") {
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
        return freeVideos(items: items, source: source)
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
        // Login cookie rides the play POST too: the
        // watch-page fetch above absorbed any rotated
        // session into the Keychain header, and
        // fetchText disabled shared cookie handling
        // when a saved header exists, so without this
        // the POST went out anonymous and VIP items
        // refused even after in-app login.
        let cookie = base.host.flatMap {
            SiteCookieStore.savedHeader(host: $0)
        }
        let req = try makePlayRequest(
            playURL: playURL, watchURL: watchURL,
            csrf: csrf, type: type, cookie: cookie)
        let (data, response) = try await URLSession
            .shared.data(for: req)
        if let http = response as? HTTPURLResponse,
           let host = base.host {
            let fields = http.allHeaderFields
                .reduce(into: [String: String]()) {
                    out, pair in
                    if let key = pair.key as? String,
                       let value = pair.value
                           as? String {
                        out[key] = value
                    }
                }
            SiteCookieStore.absorbResponseCookies(
                HTTPCookie.cookies(
                    withResponseHeaderFields: fields,
                    for: playURL),
                host: host)
        }
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        return try parsePlayResponse(data: data,
                                     status: status)
    }

    /// Play POST exactly like the site player, with
    /// the saved login cookie when present.
    /// Fixture-tested (header wiring only; no cookie
    /// value is ever logged).
    static func makePlayRequest(
        playURL: URL, watchURL: URL, csrf: String,
        type: Int, cookie: String?) throws
        -> URLRequest {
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
        // Same UA the login page earned the cookie
        // with (SiteVerificationView uses browserUA).
        req.setValue(SiteCookieStore.browserUA,
                     forHTTPHeaderField: "User-Agent")
        if let cookie, !cookie.isEmpty {
            req.httpShouldHandleCookies = false
            req.setValue(cookie,
                         forHTTPHeaderField: "Cookie")
        }
        req.httpBody = try JSONSerialization.data(
            withJSONObject: ["type": type])
        return req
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
            return "JaponX 这部是 VIP 片：到源管理点"
                + " JaponX「登录」，用自己的账号登录"
                + "后重试；已登录还提示，说明账号没"
                + "有 VIP 权限或登录已过期，重新登录"
                + "试试（免费观看分类里的可直接播）"
        }
        if lower.contains("upgrade")
            || lower.contains("vip")
            || lower.contains("membership") {
            return "JaponX 这部需要 VIP 会员才能播放"
                + "（已登录的账号权限不足）"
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
