import Foundation
import WebKit

/// LTX / JavDB 磁链源 (v1.8.96).
///
/// Both sites sit behind bot protection (Cloudflare /
/// Turnstile). We do NOT bypass captchas: the user passes
/// verification once inside the app (源管理 → 过验证，
/// WKWebView), the resulting cookies are saved to the
/// Keychain per host and reused by plain URLSession
/// requests with the same browser UA (cf_clearance is
/// bound to UA + IP). Cookies never enter the repo, logs
/// or UI. A 403 / challenge page surfaces as an explicit
/// "go pass verification" error, never as empty results.
///
/// LTX (ltxlib.dpdns.org): SSR pages embed
/// `<script id=__LTX_INIT__>` JSON — homepage
/// firstPage.items[] plus grouped genre categories
/// (ids like "c7=148", collected from wherever the
/// payload nests them), /?genre=c7%3D148,
/// /?actor=名 SSR, /movie/{code} detail SSR. Item
/// cover = list封面， shot = detail预览图. The JSON
/// API (/api/items/query) needs an encrypted session +
/// Turnstile, so we only use SSR. Item link is gated
/// (empty) for anonymous sessions; when present it is a
/// magnet/ed2k episode, otherwise the episode points at
/// the item's JavDB detail page and magnets are fetched
/// from there at detail time.
///
/// JavDB (javdb.com): HTML search /search?q=&f=all,
/// latest list, detail /v/{id} magnet section. Needs
/// over18=1 plus whatever verification/login cookies the
/// user saved via 过验证.
///
/// Region block (device report): from some proxy nodes
/// JavDB serves a copyright page — "Due to copyright
/// restrictions, access to this site is prohibited in
/// the country where your internet is located" (HTTP
/// 200) — even though the official app still works.
/// That page is detected explicitly (never parsed as
/// empty results) and the request rotates through the
/// known numbered mirror domains (javdb36.com pattern);
/// a user-filled custom domain in 源管理 is persisted
/// and tried first. If every domain is region-blocked
/// the error tells the user to switch node region or
/// fill a working custom domain. Cookies stay per-host:
/// a session saved for one domain is never sent to a
/// mirror.
enum SiteCookieStore {
    /// Same UA in WKWebView and URLSession: clearance
    /// cookies are bound to the UA that earned them.
    static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
        + "like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/16.0 "
        + "Mobile/15E148 Safari/604.1"

    static func key(host: String) -> String {
        "pb-site-cookie-\(host.lowercased())"
    }

    static func savedHeader(host: String) -> String? {
        KeychainStore.get(key(host: host))
    }

    static func hasSaved(host: String) -> Bool {
        savedHeader(host: host) != nil
    }

    static func save(header: String, host: String) {
        KeychainStore.set(
            header.isEmpty ? nil : header,
            forKey: key(host: host))
    }

    static func clear(host: String) {
        KeychainStore.set(nil, forKey: key(host: host))
        UserDefaults.standard.removeObject(
            forKey: loginMarkerKey(host: host))
    }

    /// Login-saved marker (JaponX, 2026-12-29):
    /// anonymous session cookies are absorbed into
    /// the saved header by normal page fetches, so
    /// hasSaved alone cannot prove the user ever
    /// logged in. The marker is set only when the
    /// user saves from the in-app login page; the
    /// cookie itself still lives in the Keychain.
    /// Expiry is not detectable locally — status
    /// text says re-login if VIP playback refuses.
    static func loginMarkerKey(host: String) -> String {
        "pb-site-login-saved-\(host.lowercased())"
    }

    static func markLoginSaved(host: String) {
        UserDefaults.standard.set(
            true, forKey: loginMarkerKey(host: host))
    }

    static func hasLoginSaved(host: String) -> Bool {
        hasSaved(host: host)
            && UserDefaults.standard.bool(
                forKey: loginMarkerKey(host: host))
    }

    /// Build a Cookie header from web-view cookies whose
    /// domain covers `host` (exact, parent, or a
    /// subdomain of it — verification cookies are
    /// sometimes set on www.<host> while requests go to
    /// <host>, and dropping those made a saved session
    /// look unsaved). Duplicate names: a non-empty value
    /// always beats an empty one (the store can hold a
    /// stale empty entry for another path), otherwise
    /// later wins; order is first-seen.
    static func header(
        cookies: [(name: String, value: String,
                   domain: String)],
        host: String) -> String {
        let host = host.lowercased()
        var order: [String] = []
        var values: [String: String] = [:]
        for cookie in cookies {
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") {
                domain.removeFirst()
            }
            guard !domain.isEmpty,
                  host == domain
                    || host.hasSuffix("." + domain)
                    || domain.hasSuffix("." + host)
            else { continue }
            if values[cookie.name] == nil {
                order.append(cookie.name)
                values[cookie.name] = cookie.value
            } else if !cookie.value.isEmpty {
                values[cookie.name] = cookie.value
            }
        }
        return order
            .map { "\($0)=\(values[$0] ?? "")" }
            .joined(separator: "; ")
    }

    /// Parse a saved Cookie header into pairs.
    /// Values may contain "="; names may not.
    static func parseHeader(
        _ header: String) -> [(name: String,
                              value: String)] {
        header.split(separator: ";").compactMap { pair in
            let parts = pair.split(
                separator: "=", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let name = parts[0].trimmingCharacters(
                in: .whitespaces)
            let value = parts[1].trimmingCharacters(
                in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty
            else { return nil }
            return (name, value)
        }
    }

    /// Saved header as HTTPCookies for seeding the
    /// shared WKWebsiteDataStore, so a session saved
    /// to the Keychain (源管理 过验证) is the same
    /// session every in-app web view (片单隐藏页 /
    /// LTX 手动页 / 验证页) runs with — even after
    /// WebKit's own store was cleared.
    static func webViewCookies(
        host: String) -> [HTTPCookie] {
        guard let header = savedHeader(host: host)
        else { return [] }
        return webViewCookies(
            header: header, host: host)
    }

    static func webViewCookies(
        header: String, host: String)
        -> [HTTPCookie] {
        parseHeader(header).compactMap { pair in
            HTTPCookie(properties: [
                .name: pair.name,
                .value: pair.value,
                .domain: host.lowercased(),
                .path: "/",
                .secure: "TRUE",
            ])
        }
    }

    /// Cookies to seed: never overwrite a cookie the
    /// live web-view store already holds. LTX's 安全会话
    /// is bound to the session the page itself just
    /// established (ltx_pass/ltx_crypto rotate in the
    /// store); replaying the older Keychain copy over
    /// it made every detail page answer
    /// 请重新建立安全会话 (device log 2026-12-28,
    /// gated=false, copy button present, no link).
    /// Keychain only fills gaps (store cleared).
    nonisolated static func cookiesToSeed(
        saved: [HTTPCookie],
        existingNames: Set<String>) -> [HTTPCookie] {
        saved.filter { !existingNames.contains($0.name) }
    }

    /// Keychain -> shared web-view store (gap-fill only).
    @MainActor
    static func seedWebViewStore(host: String) async {
        let store = WKWebsiteDataStore.default()
            .httpCookieStore
        let existing = await store.allCookies()
        let existingNames = Set(existing
            .filter { $0.domain.lowercased()
                .hasSuffix(host.lowercased()) }
            .map(\.name))
        let cookies = cookiesToSeed(
            saved: webViewCookies(host: host),
            existingNames: existingNames)
        AppLog.log(
            "site cookie seed host=\(host) "
            + "count=\(cookies.count) "
            + "keptLive=\(existingNames.count) "
            + "names=\(cookies.map(\.name).joined(separator: ","))",
            category: "sources")
        for cookie in cookies {
            await store.setCookie(cookie)
        }
    }

    /// Shared web-view store -> Keychain: cookies a
    /// page earned (verification rotation, login)
    /// must reach URLSession requests too, or the
    /// next 片单取链 replays a stale session and
    /// reads as "not verified" (device report
    /// 2026-12-28: 源里过了验证，片单仍提示没取到).
    @MainActor
    static func harvestWebViewStore(host: String) async {
        let cookies = await WKWebsiteDataStore
            .default().httpCookieStore.allCookies()
        let fresh = header(
            cookies: cookies.map {
                (name: $0.name, value: $0.value,
                 domain: $0.domain)
            },
            host: host)
        guard !fresh.isEmpty else { return }
        let merged = mergedHeader(
            defaults: [:],
            saved: [savedHeader(host: host), fresh]
                .compactMap { $0 }
                .joined(separator: "; "))
        if let merged, !merged.isEmpty {
            save(header: merged, host: host)
        }
    }

    /// Fold Set-Cookie values a gated site returns on a
    /// normal response back into the saved header:
    /// verification sessions rotate, and reusing the
    /// pre-rotation value reads as "not verified".
    static func absorbResponseCookies(
        _ cookies: [HTTPCookie], host: String) {
        let fresh = header(
            cookies: cookies.map {
                (name: $0.name, value: $0.value,
                 domain: $0.domain)
            },
            host: host)
        guard !fresh.isEmpty else { return }
        let merged = mergedHeader(
            defaults: [:],
            saved: [savedHeader(host: host), fresh]
                .compactMap { $0 }
                .joined(separator: "; "))
        if let merged, !merged.isEmpty {
            save(header: merged, host: host)
        }
    }

    /// Merge default cookies (e.g. over18=1) under the
    /// saved header: saved values win on name clash.
    static func mergedHeader(defaults: [String: String],
                             saved: String?) -> String? {
        var order: [String] = []
        var values: [String: String] = [:]
        for (name, value) in defaults.sorted(
            by: { $0.key < $1.key }) {
            order.append(name)
            values[name] = value
        }
        if let saved {
            for pair in saved.split(separator: ";") {
                let parts = pair.split(
                    separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let name = parts[0].trimmingCharacters(
                    in: .whitespaces)
                let value = parts[1].trimmingCharacters(
                    in: .whitespaces)
                guard !name.isEmpty else { continue }
                if values[name] == nil {
                    order.append(name)
                    values[name] = value
                } else if !value.isEmpty {
                    // An empty Set-Cookie on a later
                    // response must not wipe the saved
                    // verification/login value.
                    values[name] = value
                }
            }
        }
        guard !order.isEmpty else { return nil }
        return order
            .map { "\($0)=\(values[$0] ?? "")" }
            .joined(separator: "; ")
    }
}

/// Shared fetch for verification-gated sites: browser UA,
/// saved Keychain cookies (+ defaults), challenge pages
/// reported as "go pass verification" instead of empty.
enum GatedSiteFetch {
    static func verificationError(status: Int) -> NSError {
        // 429 is rate limiting, not a verification
        // wall: telling the user to re-verify sends
        // them in circles (2026-12-28 report).
        let text = status == 429
            ? "站点请求太频繁（HTTP 429），"
              + "稍等一会儿再重试，不用重新过验证"
            : "站点验证拦截（HTTP \(status)）：请到源管理"
              + "对该源点「过验证」，在 App 内过一次验证"
              + "（或登录）后重试，cookie 会保存复用"
        return NSError(
            domain: "GatedSite", code: status,
            userInfo: [NSLocalizedDescriptionKey: text])
    }

    /// Strong Cloudflare challenge markers only. A mere
    /// Turnstile widget on a normal page is not a block.
    static func isChallenge(status: Int,
                            body: String) -> Bool {
        if status == 403 || status == 429
            || status == 503 {
            return true
        }
        let lower = body.lowercased()
        if lower.contains("just a moment")
            || lower.contains("cf-chl")
            || lower.contains(
                "challenges.cloudflare.com/cdn-cgi")
            || lower.contains("attention required") {
            return true
        }
        // JS intermediate page (v1.8.183): HTTP 200,
        // small body, no <title>, no content cards,
        // only scripts that bounce the browser
        // (location/cookie/meta-refresh). It used to
        // parse as an empty-but-normal page, so list
        // rotation stopped on it and search returned
        // "no results" instead of "verification
        // wall". Data-payload pages (LTX __LTX_INIT__
        // SSR) are explicitly not intermediates.
        guard status == 200, body.count < 8192,
              !lower.contains("<title"),
              !lower.contains("/v/"),
              lower.contains("<script"),
              !lower.contains("__ltx_init__"),
              !lower.contains("__next_data__")
        else { return false }
        return lower.contains("<script src")
            || lower.contains("window.location")
            || lower.contains("location.href")
            || lower.contains("location.replace")
            || lower.contains("document.cookie")
            || lower.contains("http-equiv=\"refresh\"")
            || lower.contains("http-equiv='refresh'")
    }

    static func fetchText(
        _ url: URL, referer: String? = nil,
        defaultCookies: [String: String] = [:])
        async throws -> String {
        let (status, body) = try await fetchRaw(
            url, referer: referer,
            defaultCookies: defaultCookies)
        if isChallenge(status: status, body: body) {
            throw verificationError(status: status)
        }
        guard status == 200 else {
            throw NSError(
                domain: "GatedSite", code: status,
                userInfo: [NSLocalizedDescriptionKey:
                              "HTTP \(status)"])
        }
        return body
    }

    /// Raw fetch without challenge/status throwing, for
    /// callers that rotate domains on 403 / region-block
    /// pages and need the body to tell them apart.
    static func fetchRaw(
        _ url: URL, referer: String? = nil,
        defaultCookies: [String: String] = [:],
        timeout: TimeInterval = 20)
        async throws -> (status: Int, body: String) {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.httpShouldHandleCookies = false
        req.setValue(SiteCookieStore.browserUA,
                     forHTTPHeaderField: "User-Agent")
        req.setValue(
            "text/html,application/xhtml+xml,"
            + "application/json;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8",
                     forHTTPHeaderField: "Accept-Language")
        // Navigation-shaped headers: clearance cookies
        // earned in the web view can be rejected when
        // the replay looks like a bare API call.
        req.setValue("document",
                     forHTTPHeaderField: "Sec-Fetch-Dest")
        req.setValue("navigate",
                     forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("same-origin",
                     forHTTPHeaderField: "Sec-Fetch-Site")
        req.setValue("?1", forHTTPHeaderField:
                        "Sec-Fetch-User")
        req.setValue("1", forHTTPHeaderField:
                        "Upgrade-Insecure-Requests")
        let origin = referer
            ?? url.scheme.map { scheme in
                "\(scheme)://\(url.host ?? "")/"
            }
        if let origin {
            req.setValue(origin,
                         forHTTPHeaderField: "Referer")
        }
        if let host = url.host,
           let cookie = SiteCookieStore.mergedHeader(
               defaults: defaultCookies,
               saved: SiteCookieStore.savedHeader(
                   host: host)) {
            req.setValue(cookie,
                         forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await URLSession.shared
            .data(for: req)
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        if let http = response as? HTTPURLResponse,
           let host = url.host {
            let fields = http.allHeaderFields.reduce(
                into: [String: String]()) { out, pair in
                if let key = pair.key as? String,
                   let value = pair.value as? String {
                    out[key] = value
                }
            }
            SiteCookieStore.absorbResponseCookies(
                HTTPCookie.cookies(
                    withResponseHeaderFields: fields,
                    for: url),
                host: host)
        }
        let body = String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
        return (status, body)
    }
}

enum MagnetLinkEpisodes {
    /// Episode URL schemes the detail page routes to the
    /// cloud/local download choice instead of the player.
    static func isDownloadLink(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("magnet:")
            || lower.hasPrefix("ed2k://")
            || lower.hasPrefix("cloudlink://")
    }

    static func rawLink(_ url: String) -> String {
        url.hasPrefix("cloudlink://")
            ? String(url.dropFirst("cloudlink://".count))
            : url
    }

    /// A download link that is actually usable, not a
    /// site-masked placeholder. LTX gated sessions
    /// serve the literal text "ed2k://|file|..." in
    /// the item link (device report v1.8.137: 复制ed2k
    /// copied exactly that, and 首页解析 rejected
    /// it). Prefix checks alone accepted it as a real
    /// link, so copying "succeeded" with garbage and
    /// the JavDB fallback never ran. Completeness:
    /// ed2k must parse as a file link (name/size/
    /// 32-hex hash); magnet must carry a full btih
    /// (40 hex or 32 base32); cloudlink wraps http.
    static func isCompleteDownloadLink(
        _ url: String) -> Bool {
        let link = rawLink(url)
            .trimmingCharacters(
                in: .whitespacesAndNewlines)
        let lower = link.lowercased()
        if lower.hasPrefix("ed2k://") {
            guard let parsed = try? Ed2kLinkParser
                .parse(link) else { return false }
            return parsed.kind == .file
                && !(parsed.fileName ?? "").isEmpty
                && (parsed.fileSize ?? 0) > 0
                && parsed.fileHash?.count == 32
        }
        if lower.hasPrefix("magnet:") {
            guard let range = lower.range(
                of: "urn:btih:") else { return false }
            let hash = lower[range.upperBound...]
                .prefix { $0.isLetter || $0.isNumber }
            if hash.count == 40 {
                return hash.allSatisfy { $0.isHexDigit }
            }
            if hash.count == 32 {
                return hash.allSatisfy {
                    ("a"..."z").contains($0)
                        || ("2"..."7").contains($0)
                }
            }
            return false
        }
        return lower.hasPrefix("http://")
            || lower.hasPrefix("https://")
    }

    /// Wrap a raw magnet/ed2k/http download link as an
    /// episode; http links get the cloudlink:// marker so
    /// they are never handed to the player as a stream.
    static func episode(name: String,
                        link: String) -> Episode {
        let lower = link.lowercased()
        if lower.hasPrefix("magnet:")
            || lower.hasPrefix("ed2k://") {
            return Episode(name: name, url: link)
        }
        return Episode(name: name,
                       url: "cloudlink://" + link)
    }
}

// MARK: - LTX

enum LTXClient {
    struct InitData {
        var items: [[String: Any]] = []
        var genreNames: [String: String] = [:]
        /// SSR says the session is not verified: item
        /// links are withheld (empty) even though the
        /// page itself loads.
        var gated = false
    }

    static func categories(source: VideoSource) async
        -> [SourceCategory] {
        guard let base = SourceClients.baseURL(
            source.apiBase),
              let html = try? await GatedSiteFetch
                  .fetchText(base),
              let data = parseInit(html: html)
        else { return [] }
        AppLog.log(
            "ltx categories count="
                + "\(data.genreNames.count) items="
                + "\(data.items.count)",
            category: "sources")
        return data.genreNames
            .sorted { $0.value < $1.value }
            .map { SourceCategory(id: $0.key,
                                  name: $0.value) }
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        guard let base = SourceClients.baseURL(
            source.apiBase) else {
            throw invalidBase()
        }
        if categoryID.isEmpty {
            let url = page > 1
                ? base.appendingPathComponent("")
                    .appending(query: "page=\(page)")
                : base
            let data = try await fetchInit(url)
            let videos = data.items.map {
                video(from: $0, source: source,
                      genreNames: data.genreNames)
            }
            return (videos,
                    videos.isEmpty ? page : page + 1)
        }
        // Genre: try SSR /?genre= first; if that page
        // carries no matching items, filter the homepage
        // SSR items by genre code. Category ids are
        // grouped ("c7=148" for 主观视角）: the "=" must
        // be percent-encoded or the server reads the
        // genre as just "c7" (the site's own links use
        // ?genre=c7%3D148).
        let genre = categoryID.addingPercentEncoding(
            withAllowedCharacters:
                CharacterSet.alphanumerics
                    .union(CharacterSet(
                        charactersIn: "-._~")))
            ?? categoryID
        if let url = URL(string: base.absoluteString
                            + "/?genre=\(genre)"),
           let data = try? await fetchInit(url) {
            let matched = data.items.filter {
                genreMatches(genreCodes(of: $0),
                             categoryID: categoryID)
            }
            if !matched.isEmpty {
                return (matched.map {
                    video(from: $0, source: source,
                          genreNames: data.genreNames)
                }, page)
            }
        }
        let home = try await fetchInit(base)
        let filtered = home.items.filter {
            genreMatches(genreCodes(of: $0),
                         categoryID: categoryID)
        }
        return (filtered.map {
            video(from: $0, source: source,
                  genreNames: home.genreNames)
        }, page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        guard let base = SourceClients.baseURL(
            source.apiBase) else {
            throw invalidBase()
        }
        let kw = keyword.trimmingCharacters(
            in: .whitespacesAndNewlines)
        var out: [SourceVideo] = []
        var seen = Set<String>()
        func append(_ videos: [SourceVideo]) {
            for video in videos
            where seen.insert(video.vodID).inserted {
                out.append(video)
            }
        }
        // 1) 番号直达详情 SSR.
        if let code = normalizedCode(kw),
           let url = URL(string: base.absoluteString
                            + "/movie/\(code)"),
           let data = try? await fetchInit(url),
           let item = findItem(in: data, code: code) {
            append([video(from: item, source: source,
                          genreNames: data.genreNames)])
        }
        // 2) 演员 SSR.
        let actor = kw.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? kw
        if let url = URL(string: base.absoluteString
                            + "/?actor=\(actor)"),
           let data = try? await fetchInit(url) {
            append(data.items.map {
                video(from: $0, source: source,
                      genreNames: data.genreNames)
            })
        }
        // 3) 首页标题/番号/演员过滤.
        if out.isEmpty {
            let home = try await fetchInit(base)
            let needle = kw.lowercased()
            append(home.items.filter {
                searchableText(of: $0)
                    .lowercased().contains(needle)
            }.map {
                video(from: $0, source: source,
                      genreNames: home.genreNames)
            })
        }
        return out
    }

    /// Detail: /movie/{code} SSR; link present → magnet
    /// episode; gated (link empty) → fetch magnets from
    /// the item's JavDB detail page. JavDB verification
    /// errors propagate so the UI can prompt 过验证.
    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        guard let base = SourceClients.baseURL(
            source.apiBase) else {
            throw invalidBase()
        }
        let code = normalizedCode(video.vodID)
            ?? video.vodID
        var result = video
        var gated = false
        if let url = URL(string: base.absoluteString
                            + "/movie/\(code)"),
           let data = try? await fetchInit(url),
           let item = findItem(in: data, code: code) {
            gated = data.gated
            result = self.video(
                from: item, source: source,
                genreNames: data.genreNames)
            // Keep list poster/title if detail is sparse.
            if result.poster.isEmpty {
                result.poster = video.poster
            }
            if result.posterFallback.isEmpty {
                result.posterFallback =
                    video.posterFallback
            }
        }
        // Already carrying a real magnet: done.
        // Complete links only: a gated LTX item can
        // carry the masked placeholder
        // "ed2k://|file|..." as its link — treating
        // that as a real link copied garbage and
        // skipped the JavDB fallback (v1.8.137).
        let hasMagnet = result.lines
            .flatMap({ $0.episodes })
            .contains {
                MagnetLinkEpisodes
                    .isCompleteDownloadLink($0.url)
            }
        if hasMagnet { return result }
        // LTX gated sessions do not replay outside the
        // web view: saved cookie still reads gated=true
        // (verified on device + backend, v1.8.119), so
        // do not loop 过验证 — fetch via JavDB backend
        // (item's JavDB page first, then 番号 search).
        var lastError: Error?
        let placeholder = result.lines
            .flatMap({ $0.episodes })
            .first { $0.url.hasPrefix("javdbpage://") }
        if let placeholder,
           let pageURL = URL(string: String(
               placeholder.url
                   .dropFirst("javdbpage://".count))) {
            do {
                let magnets = try await JavDBClient
                    .magnets(fromDetailURL: pageURL)
                if !magnets.isEmpty {
                    JavDBClient.rememberMagnets(
                        code: code, episodes: magnets)
                    result.lines = [PlayLine(
                        name: "磁链（JavDB）",
                        episodes: magnets)]
                    return result
                }
            } catch {
                lastError = error
            }
        }
        do {
            let magnets = try await JavDBClient
                .magnetsByCode(code)
            if !magnets.isEmpty {
                result.lines = [PlayLine(
                    name: "磁链（JavDB）",
                    episodes: magnets)]
                return result
            }
        } catch {
            lastError = error
        }
        let note = gated
            ? "LTX 磁链被扣下（验证会话在网页外不生效，"
              + "反复过验证没用），已改走 JavDB 后台取链"
              + "仍失败："
            : "取磁链失败："
        throw NSError(
            domain: "LTX", code: -2,
            userInfo: [NSLocalizedDescriptionKey:
                note + (lastError?.localizedDescription
                        ?? "没取到磁链")])
    }

    // MARK: Parsing (fixture-tested)

    static func fetchInit(_ url: URL) async throws
        -> InitData {
        let html = try await GatedSiteFetch.fetchText(url)
        guard let data = parseInit(html: html) else {
            throw NSError(
                domain: "LTX", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "LTX 页面没有读到数据（页面结构可能"
                    + "变了），不是验证问题，稍后重试"])
        }
        if !data.genreNames.isEmpty {
            }
        return data
    }

    /// Extract and decode the __LTX_INIT__ JSON blob.
    static func parseInit(html: String) -> InitData? {
        guard let marker = html.range(
            of: "__LTX_INIT__") else { return nil }
        let tail = html[marker.upperBound...]
        guard let start = tail.firstIndex(of: "{"),
              let json = balancedJSON(
                  from: tail[start...]),
              let object = try? JSONSerialization
                  .jsonObject(
                      with: Data(json.utf8)),
              let root = object as? [String: Any]
        else { return nil }
        var data = InitData()
        let firstPage = root["firstPage"]
            as? [String: Any]
        if let items = firstPage?["items"]
            as? [[String: Any]] {
            data.items = items
        } else if let item = findItemDict(
            in: root, code: nil) {
            data.items = [item]
        }
        // Categories (device report: LTX 源没有分类）:
        // the flat firstPage.genres code->name map this
        // used to read is not where the live payload
        // keeps them, so the category row came up
        // empty while the list itself loaded. Collect
        // from every genre/category structure in the
        // payload (grouped or nested included), then
        // fill any gaps from the names items carry on
        // their own genre entries.
        var names = genreNames(
            from: firstPage?["genres"] ?? root["genres"])
        mergeGenreNames(collectGenreNames(in: root),
                        into: &names)
        for item in data.items {
            mergeGenreNames(itemGenreNames(item),
                            into: &names)
        }
        data.genreNames = names
        data.gated = (root["gated"] as? Bool)
            ?? (root["gated"] as? NSNumber)?.boolValue
            ?? false
        return data
    }

    /// Balanced-brace slice respecting JSON strings.
    static func balancedJSON(
        from text: Substring) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
            } else if char == "\"" {
                inString = true
            } else if char == "{" {
                depth += 1
            } else if char == "}" {
                depth -= 1
                if depth == 0 {
                    return String(
                        text[...index])
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// genres may be {code: name}, [{code/id, name}],
    /// [{value, label}], grouped by facet
    /// ({c7: [{code: "c7=148", name: …}, …]} or
    /// {c7: {"148": "…"}}), or nested
    /// ([{name: group, children: […]}]). All shapes
    /// flatten to code->name; a bare numeric code
    /// under a group key keeps the grouped form
    /// ("c7" + "148" -> "c7=148", the form the
    /// site's own ?genre= links use).
    static func genreNames(from raw: Any?)
        -> [String: String] {
        var out: [String: String] = [:]
        collectGenreNames(from: raw, group: nil,
                          into: &out)
        return out
    }

    private static func collectGenreNames(
        from raw: Any?, group: String?,
        into out: inout [String: String]) {
        if let dict = raw as? [String: Any] {
            // A single entry {code/id/value, name/label}
            // possibly carrying nested children.
            let code = stringValue(
                dict["code"] ?? dict["id"]
                    ?? dict["value"] ?? dict["key"])
            let name = stringValue(
                dict["name"] ?? dict["label"]
                    ?? dict["title"])
            // A group header ({key: "c7", label: …,
            // options: […]}) is not itself a category.
            let hasNested = ["children", "items",
                             "genres", "options",
                             "list"]
                .contains { dict[$0] is [Any] }
            if !code.isEmpty, !name.isEmpty,
               !hasNested {
                out[groupedCode(code, group: group)]
                    = name
            }
            for key in ["children", "items", "genres",
                        "options", "list"] {
                if let nested = dict[key] {
                    collectGenreNames(
                        from: nested, group: group,
                        into: &out)
                }
            }
            if !code.isEmpty || dict["children"] != nil
                || dict["items"] != nil {
                return
            }
            // A map: code->name, code->{name}, or
            // group->(list | map) of entries.
            for (key, value) in dict {
                if let name = value as? String,
                   !name.isEmpty {
                    out[groupedCode(key, group: group)]
                        = name
                } else if let names = value as? [String],
                          let name = names.first,
                          !name.isEmpty,
                          key.contains("=") {
                    // Live LTX shape (verified
                    // 2026-12-29): {"c7=148":
                    // ["主觀視角","POV","主観"]} —
                    // first name wins.
                    out[key] = name
                } else if value is [String: Any]
                            || value is [Any] {
                    collectGenreNames(
                        from: value,
                        group: group ?? key,
                        into: &out)
                }
            }
        } else if let array = raw as? [Any] {
            for element in array {
                collectGenreNames(
                    from: element, group: group,
                    into: &out)
            }
        }
    }

    /// "148" under group "c7" is the site's grouped
    /// id "c7=148"; already-grouped or ungrouped
    /// codes pass through.
    static func groupedCode(_ code: String,
                            group: String?) -> String {
        guard let group, !group.isEmpty,
              !code.contains("="),
              code.allSatisfy({ $0.isNumber })
        else { return code }
        return "\(group)=\(code)"
    }

    /// Walk the whole __LTX_INIT__ payload for
    /// genre/category structures, wherever the SSR
    /// puts them (firstPage, root, meta, filters…).
    /// Item lists are not descended into for names —
    /// itemGenreNames covers those.
    static func collectGenreNames(in root: Any)
        -> [String: String] {
        var out: [String: String] = [:]
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    let lower = key.lowercased()
                    if ["genres", "genre", "categories",
                        "category", "genretree",
                        "genreoptions", "filters"]
                        .contains(lower) {
                        for (code, name) in
                            genreNames(from: child)
                        where out[code] == nil {
                            // filters can also carry
                            // sort/etc. options; only
                            // grouped genre ids count.
                            if lower == "filters",
                               !code.contains("=") {
                                continue
                            }
                            out[code] = name
                        }
                    } else if lower != "items" {
                        walk(child)
                    }
                }
            } else if let array = value as? [Any] {
                for element in array { walk(element) }
            }
        }
        walk(root)
        return out
    }

    /// Merge without duplicating a category under
    /// both its bare ("148") and grouped ("c7=148")
    /// ids; the grouped form wins.
    static func mergeGenreNames(
        _ additions: [String: String],
        into names: inout [String: String]) {
        for (code, name) in additions {
            if let existing = names.keys.first(where: {
                genreMatches([code], categoryID: $0)
            }) {
                if existing == code
                    || !code.contains("=") {
                    continue
                }
                names.removeValue(forKey: existing)
            }
            names[code] = name
        }
    }

    /// Names an item carries on its own genre entries
    /// ([{code, name}] or {code: name}).
    static func itemGenreNames(_ item: [String: Any])
        -> [String: String] {
        genreNames(from: item["genres"]
                       ?? item["genre"]
                       ?? item["categories"])
    }

    static func genreCodes(of item: [String: Any])
        -> [String] {
        let raw = item["genres"] ?? item["genre"]
            ?? item["categories"]
        if let text = raw as? String {
            return text
                .split(whereSeparator: {
                    $0 == "," || $0 == "/"
                        || $0 == " "
                })
                .map(String.init)
                .filter { !$0.isEmpty }
        }
        if let dict = raw as? [String: Any] {
            // {code: name} or a single entry dict.
            let code = stringValue(
                dict["code"] ?? dict["id"]
                    ?? dict["value"] ?? dict["key"])
            if !code.isEmpty { return [code] }
            return Array(dict.keys)
        }
        guard let array = raw as? [Any]
        else { return [] }
        return array.compactMap { element in
            if let dict = element as? [String: Any] {
                let code = stringValue(
                    dict["code"] ?? dict["id"]
                        ?? dict["value"] ?? dict["key"]
                        ?? dict["genre"])
                return code.isEmpty ? nil : code
            }
            let code = stringValue(element)
            return code.isEmpty ? nil : code
        }
    }

    /// Category ids are grouped ("c7=148") while an
    /// item may carry the bare number ("148") or the
    /// grouped form; either side may be the grouped
    /// one.
    static func genreMatches(_ codes: [String],
                             categoryID: String) -> Bool {
        codes.contains { code in
            code == categoryID
                || code.split(separator: "=").last
                    .map(String.init) == categoryID
                || categoryID.split(separator: "=")
                    .last.map(String.init) == code
        }
    }

    static func findItem(in data: InitData,
                         code: String)
        -> [String: Any]? {
        data.items.first {
            stringValue($0["code"])
                .caseInsensitiveCompare(code)
                == .orderedSame
        }
    }

    /// Recursive search for a dict that looks like an
    /// LTX item (has code plus link/url/cover).
    static func findItemDict(in value: Any,
                             code: String?)
        -> [String: Any]? {
        if let dict = value as? [String: Any] {
            let itemCode = stringValue(dict["code"])
            if !itemCode.isEmpty,
               dict["link"] != nil || dict["url"] != nil
                || dict["cover"] != nil,
               code == nil
                || itemCode.caseInsensitiveCompare(
                    code ?? "") == .orderedSame {
                return dict
            }
            for child in dict.values {
                if let found = findItemDict(
                    in: child, code: code) {
                    return found
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findItemDict(
                    in: child, code: code) {
                    return found
                }
            }
        }
        return nil
    }

    static func video(from item: [String: Any],
                      source: VideoSource,
                      genreNames: [String: String])
        -> SourceVideo {
        let code = stringValue(item["code"])
        let titleZh = stringValue(item["title_zh"])
        let titleRaw = stringValue(item["title"])
        let name = !titleZh.isEmpty ? titleZh : titleRaw
        let title = name.isEmpty ? code
            : (code.isEmpty ? name : "\(code) \(name)")
        let actors = actorNames(item["actors"])
        let date = stringValue(item["date"])
        let maker = stringValue(item["maker"])
        let score = scoreText(item["score"])
        let subtitle = subtitleText(item["subtitle"])
        let size = sizeText(item["size"])
        let remarks = [score, subtitle, size]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let genres = genreCodes(of: item).compactMap {
            code -> String? in
            genreNames[code] ?? genreNames.first {
                genreMatches([code],
                             categoryID: $0.key)
            }?.value
        }
        let intro = [actors.joined(separator: "、"),
                     maker, date]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let link = stringValue(item["link"])
            .trimmingCharacters(in: .whitespaces)
        let javdbURL = stringValue(item["url"])
            .trimmingCharacters(in: .whitespaces)
        let lines: [PlayLine]
        if MagnetLinkEpisodes.isCompleteDownloadLink(link) {
            let label = ["磁链", size, subtitle]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            lines = [PlayLine(name: "磁链", episodes: [
                MagnetLinkEpisodes.episode(
                    name: label, link: link),
            ])]
        } else if JavDBClient.isDetailURLString(javdbURL) {
            lines = [PlayLine(name: "磁链", episodes: [
                Episode(name: "取磁链（JavDB）",
                        url: "javdbpage://" + javdbURL),
            ])]
        } else {
            lines = [PlayLine(name: "磁链", episodes: [
                Episode(name: "取磁链",
                        url: "ltxdetail://" + code),
            ])]
        }
        // 列表封面 / 详情预览 (device request): poster
        // is the cover, posterFallback carries the
        // preview shot. The list grid shows the cover
        // only; the detail page shows the preview
        // first (SourcesView PosterImage). Cover URLs
        // are normalized here — a relative / http /
        // unencoded cover silently failed to load and
        // every list cell fell back to the preview.
        let base = SourceClients.baseURL(source.apiBase)
        var video = SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: code.isEmpty ? title : code,
            title: title,
            poster: imageURL(
                in: item,
                keys: ["cover", "poster", "thumb",
                       "thumbnail", "pic", "img",
                       "image"],
                base: base),
            remarks: remarks,
            year: String(date.prefix(4)),
            area: maker,
            typeName: genres.isEmpty
                ? "LTX" : genres.joined(separator: "/"),
            intro: intro, lines: lines,
            sourceKind: "ltx")
        video.posterFallback = imageURL(
            in: item,
            keys: ["shot", "preview", "screenshot",
                   "sample", "still"],
            base: base)
        return video
    }

    /// First non-empty image field, normalized to an
    /// absolute https URL the poster loader can fetch.
    static func imageURL(in item: [String: Any],
                         keys: [String],
                         base: URL?) -> String {
        for key in keys {
            let normalized = normalizedImageURL(
                stringValue(item[key]), base: base)
            if !normalized.isEmpty { return normalized }
        }
        return ""
    }

    static func normalizedImageURL(_ raw: String,
                                   base: URL?) -> String {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;",
                                  with: "&")
        guard !text.isEmpty else { return "" }
        if text.hasPrefix("//") {
            text = "https:" + text
        } else if text.hasPrefix("/") {
            if let base {
                text = base.absoluteString
                    .trimmingCharacters(
                        in: CharacterSet(
                            charactersIn: "/"))
                    + text
            }
        } else if !text.lowercased()
            .hasPrefix("http://"),
            !text.lowercased().hasPrefix("https://"),
            let base {
            // Bare relative path ("covers/x.jpg"):
            // URL(string:) accepts it but the load
            // always fails, dropping the cell to the
            // preview shot.
            text = base.absoluteString
                .trimmingCharacters(
                    in: CharacterSet(charactersIn: "/"))
                + "/" + text
        }
        if text.lowercased().hasPrefix("http://") {
            // ATS blocks plain http loads outright;
            // https at least gets a chance.
            text = "https://" + text.dropFirst(7)
        }
        if text.contains(" ")
            || text.contains(where: { !$0.isASCII }) {
            var allowed = CharacterSet.urlQueryAllowed
            allowed.insert(charactersIn: "%")
            text = text.addingPercentEncoding(
                withAllowedCharacters: allowed) ?? text
        }
        return text
    }

    static func normalizedCode(_ raw: String)
        -> String? {
        let text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines).uppercased()
        let pattern = "^([A-Z]{2,})-?(\\d{2,})$"
        guard let regex = try? NSRegularExpression(
            pattern: pattern),
              let match = regex.firstMatch(
                  in: text,
                  range: NSRange(
                      location: 0,
                      length: (text as NSString).length)),
              match.numberOfRanges > 2
        else { return nil }
        let ns = text as NSString
        return ns.substring(with: match.range(at: 1))
            + "-" + ns.substring(with: match.range(at: 2))
    }

    static func stringValue(_ raw: Any?) -> String {
        switch raw {
        case let text as String: return text
        case let number as NSNumber:
            // Avoid "12.0" for integral codes/ids.
            if number.doubleValue
                == Double(number.int64Value) {
                return String(number.int64Value)
            }
            return number.stringValue
        default: return ""
        }
    }

    static func actorNames(_ raw: Any?) -> [String] {
        if let array = raw as? [Any] {
            return array.compactMap { element in
                if let dict = element as? [String: Any] {
                    let name = stringValue(dict["name"])
                    return name.isEmpty ? nil : name
                }
                let name = stringValue(element)
                return name.isEmpty ? nil : name
            }
        }
        let text = stringValue(raw)
        return text.isEmpty ? [] : [text]
    }

    static func scoreText(_ raw: Any?) -> String {
        if let number = raw as? NSNumber,
           number.doubleValue > 0 {
            return String(
                format: "★%.1f", number.doubleValue)
        }
        let text = stringValue(raw)
        return text.isEmpty || text == "0" ? "" : "★" + text
    }

    static func subtitleText(_ raw: Any?) -> String {
        if let flag = raw as? Bool {
            return flag ? "字幕" : ""
        }
        if let number = raw as? NSNumber {
            return number.boolValue ? "字幕" : ""
        }
        let text = stringValue(raw)
        return text.isEmpty || text == "false"
            ? "" : text
    }

    static func sizeText(_ raw: Any?) -> String {
        if let number = raw as? NSNumber,
           number.doubleValue > 0 {
            // Bare numbers are bytes when large.
            if number.doubleValue >= 1024 * 1024 {
                return ByteCountFormatter.string(
                    fromByteCount: number.int64Value,
                    countStyle: .file)
            }
            return number.stringValue
        }
        return stringValue(raw)
    }

    private static func searchableText(
        of item: [String: Any]) -> String {
        [stringValue(item["code"]),
         stringValue(item["title"]),
         stringValue(item["title_zh"]),
         actorNames(item["actors"])
            .joined(separator: " ")]
            .joined(separator: " ")
    }

    private static func invalidBase() -> NSError {
        NSError(domain: "LTX", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                              "LTX 站点地址无效"])
    }
}

private extension URL {
    func appending(query: String) -> URL {
        URL(string: absoluteString + "?" + query) ?? self
    }
}

// MARK: - 番号磁链备用源 (JavBus / Sukebei)

/// JavDB 取不到磁链时的内置备用取链路径
/// (2026-12-30): JavDB 详情页磁链区对匿名/地区
/// 受限节点常只给登录墙，后台匿名代理也拿不到，
/// 于是按番号走公开索引兜底，顺序：
/// 1. 现有后台代理 /api/magnet/search（服务器并行
///    查 JavBus + Sukebei，绕开手机节点拦截）；
/// 2. App 直连 JavBus（详情页 gid/uc/img →
///    /ajax/uncledatoolsbyajax.php 磁链表，公开
///    页面参数，非付费墙）；
/// 3. App 直连 Sukebei RSS（nyaa:infoHash +
///    seeders/size，公开 RSS）。
/// 只按用户点开的单个番号查询，不批量爬取，
/// 不绕任何付费/登录墙；取不到就如实报错。
enum CodeMagnetClient {
    /// "abc123 标题" / "ABC-123" / "FC2-PPV-1234567"
    /// -> normalized 番号，取不到返回 nil。
    static func normalizedCode(
        from text: String) -> String? {
        let upper = text.uppercased()
        let patterns = [
            #"\b(FC2(?:-PPV)?)-?(\d{5,8})\b"#,
            #"\b([A-Z]{2,10})-(\d{2,5})\b"#,
            #"\b([A-Z]{3,10})(\d{3,5})\b"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(
                pattern: pattern),
                let match = regex.firstMatch(
                    in: upper,
                    range: NSRange(
                        location: 0,
                        length: (upper as NSString)
                            .length)),
                match.numberOfRanges > 2
            else { continue }
            let ns = upper as NSString
            let head = ns.substring(
                with: match.range(at: 1))
            let digits = ns.substring(
                with: match.range(at: 2))
            // 纯年份/分辨率之类的误报挡掉。
            if head == "FC2" || head == "FC2-PPV" {
                return "FC2-PPV-\(digits)"
            }
            return "\(head)-\(digits)"
        }
        return nil
    }

    static func codeKey(_ code: String) -> String {
        code.uppercased().filter {
            $0.isLetter || $0.isNumber
        }
    }

    /// Dedupe by btih hash, first (best-ranked)
    /// copy wins. Fixture-tested.
    static func dedupe(
        _ episodes: [Episode]) -> [Episode] {
        var seen = Set<String>()
        return episodes.filter { episode in
            let link = MagnetLinkEpisodes
                .rawLink(episode.url).lowercased()
            let key: String
            if let range = link.range(
                of: "urn:btih:") {
                key = "btih:" + String(
                    link[range.upperBound...].prefix {
                        $0.isLetter || $0.isNumber
                    })
            } else {
                key = link
            }
            return seen.insert(key).inserted
        }
    }

    // MARK: Sukebei RSS

    /// RSS item -> magnet episode. Title must carry
    /// the 番号 (letters+digits, dash-insensitive)
    /// so a fuzzy search hit never masquerades as
    /// this title. Sorted 做种 desc. Fixture-tested.
    static func parseSukebeiRSS(
        xml: String, code: String) -> [Episode] {
        let wanted = codeKey(code)
        var rows: [(seeders: Int, episode: Episode)] = []
        for chunk in xml.components(
            separatedBy: "<item>").dropFirst() {
            let item = chunk.components(
                separatedBy: "</item>").first ?? chunk
            let title = rssField("title", in: item)
            guard codeKey(title).contains(wanted)
            else { continue }
            let hash = rssField(
                "nyaa:infoHash", in: item)
                .lowercased()
            guard hash.count == 40,
                  hash.allSatisfy({ $0.isHexDigit })
            else { continue }
            let size = rssField("nyaa:size", in: item)
            let seeders = Int(rssField(
                "nyaa:seeders", in: item)) ?? 0
            let subtitle = title.contains("字幕")
                || title.contains("中字")
                || title.uppercased().contains("-C")
            let label = ["磁链", size,
                         seeders > 0
                             ? "做种\(seeders)" : "",
                         subtitle ? "字幕" : "",
                         "Sukebei"]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            let dn = code.addingPercentEncoding(
                withAllowedCharacters:
                    .urlQueryAllowed) ?? code
            let link = "magnet:?xt=urn:btih:\(hash)"
                + "&dn=\(dn)"
                + "&tr=udp%3A%2F%2Ftracker.opentrackr"
                + ".org%3A1337%2Fannounce"
                + "&tr=udp%3A%2F%2Fopen.stealth.si"
                + "%3A80%2Fannounce"
            rows.append((seeders, Episode(
                name: label, url: link)))
        }
        return dedupe(rows.sorted {
            $0.seeders > $1.seeders
        }.map(\.episode)).enumerated().map {
            Episode(name: "\($0.offset + 1). "
                        + $0.element.name,
                    url: $0.element.url)
        }
    }

    static func rssField(
        _ tag: String, in item: String) -> String {
        guard let start = item.range(
            of: "<\(tag)>"),
              let end = item.range(
                of: "</\(tag)>",
                range: start.upperBound
                    ..< item.endIndex)
        else { return "" }
        var value = String(
            item[start.upperBound..<end.lowerBound])
        value = value
            .replacingOccurrences(
                of: "<![CDATA[", with: "")
            .replacingOccurrences(
                of: "]]>", with: "")
            .replacingOccurrences(
                of: "&amp;", with: "&")
            .replacingOccurrences(
                of: "&lt;", with: "<")
            .replacingOccurrences(
                of: "&gt;", with: ">")
            .replacingOccurrences(
                of: "&quot;", with: "\"")
        return value.trimmingCharacters(
            in: .whitespacesAndNewlines)
    }

    // MARK: JavBus

    /// Detail-page script params for the magnet
    /// table ajax. Fixture-tested.
    static func javbusParams(html: String)
        -> (gid: String, uc: String, img: String)? {
        guard let gid = JavDBClient.firstMatch(
                #"var gid\s*=\s*(\d+)"#, in: html),
              let uc = JavDBClient.firstMatch(
                #"var uc\s*=\s*(\d+)"#, in: html)
        else { return nil }
        let img = JavDBClient.firstMatch(
            #"var img\s*=\s*'([^']*)'"#, in: html) ?? ""
        return (gid, uc, img)
    }

    static func javbusMagnets(
        code: String) async throws -> [Episode] {
        var lastError: Error?
        for host in ["www.javbus.com",
                     "www.javbus.org"] {
            do {
                let detail = "https://\(host)/\(code)"
                guard let detailURL = URL(
                    string: detail) else { continue }
                let html = try await SourceClients
                    .fetchText(
                        detailURL,
                        referer: "https://\(host)/",
                        attempts: 1, timeout: 10)
                guard let params = javbusParams(
                    html: html) else {
                    throw error(
                        "JavBus 详情页没解析到磁链参数")
                }
                var comps = URLComponents(
                    string: "https://\(host)/ajax/"
                        + "uncledatoolsbyajax.php")
                comps?.queryItems = [
                    URLQueryItem(
                        name: "gid", value: params.gid),
                    URLQueryItem(
                        name: "lang", value: "zh"),
                    URLQueryItem(
                        name: "img", value: params.img),
                    URLQueryItem(
                        name: "uc", value: params.uc),
                    URLQueryItem(
                        name: "floor", value: "800"),
                ]
                guard let ajaxURL = comps?.url
                else { continue }
                let table = try await SourceClients
                    .fetchText(
                        ajaxURL, referer: detail,
                        attempts: 1, timeout: 10)
                let episodes = JavDBClient
                    .parseMagnets(html: table).map {
                        Episode(
                            name: $0.name + " · JavBus",
                            url: $0.url)
                    }
                if !episodes.isEmpty {
                    return episodes
                }
                lastError = error("JavBus 没返回磁链")
            } catch {
                lastError = error
            }
        }
        throw lastError ?? error("JavBus 取链失败")
    }

    static func sukebeiMagnets(
        code: String) async throws -> [Episode] {
        var comps = URLComponents(
            string: "https://sukebei.nyaa.si/")
        comps?.queryItems = [
            URLQueryItem(name: "page", value: "rss"),
            URLQueryItem(name: "q", value: code),
            URLQueryItem(name: "s", value: "seeders"),
            URLQueryItem(name: "o", value: "desc"),
        ]
        guard let url = comps?.url else {
            throw error("Sukebei 地址无效")
        }
        let xml = try await SourceClients.fetchText(
            url, attempts: 1, timeout: 12)
        let episodes = parseSukebeiRSS(
            xml: xml, code: code)
        guard !episodes.isEmpty else {
            throw error("Sukebei 没搜到 \(code) 的磁链")
        }
        return episodes
    }

    // MARK: Backend proxy

    /// /api/magnet/search JSON -> episodes.
    /// Fixture-tested; incomplete links dropped.
    static func parseBackendMagnets(
        data: Data) -> [Episode] {
        guard let root = (try? JSONSerialization
                .jsonObject(with: data))
                as? [String: Any],
              let rows = root["magnets"]
                as? [[String: Any]]
        else { return [] }
        let episodes = rows.compactMap {
            row -> Episode? in
            guard let link = row["link"] as? String,
                  MagnetLinkEpisodes
                      .isCompleteDownloadLink(link)
            else { return nil }
            let name = (row["name"] as? String)
                ?? "磁链"
            return Episode(name: name, url: link)
        }
        return dedupe(episodes)
    }

    static func backendMagnets(
        code: String) async throws -> [Episode] {
        var comps = URLComponents(
            string: AdminBackend.baseURLString
                + "/api/magnet/search")
        comps?.queryItems = [
            URLQueryItem(name: "code", value: code)]
        guard let url = comps?.url else {
            throw error("后台取链地址无效")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue(SiteCookieStore.browserUA,
                     forHTTPHeaderField: "User-Agent")
        req.setValue("application/json",
                     forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession
            .shared.data(for: req)
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        let episodes = parseBackendMagnets(data: data)
        AppLog.log(
            "backend magnet search code=\(code) "
            + "status=\(status) "
            + "count=\(episodes.count)",
            category: "sources",
            level: episodes.isEmpty
                ? .warning : .info)
        guard status == 200, !episodes.isEmpty
        else {
            throw error(
                "后台备用取链没结果（HTTP \(status)）")
        }
        return episodes
    }

    /// Backend first (server-side parallel JavBus +
    /// Sukebei), then direct JavBus/Sukebei in
    /// parallel. First non-empty wins per stage.
    static func magnets(
        byCode rawCode: String) async throws
        -> [Episode] {
        guard let code = normalizedCode(from: rawCode)
        else {
            throw error("没解析到番号，备用取链用不了")
        }
        var failures: [String] = []
        do {
            return try await backendMagnets(code: code)
        } catch {
            failures.append(
                "后台：\(error.localizedDescription)")
        }
        let direct = await withTaskGroup(
            of: (Int, [Episode], String?).self
        ) { group in
            group.addTask {
                do {
                    return (0, try await javbusMagnets(
                        code: code), nil)
                } catch {
                    return (0, [], "JavBus："
                        + error.localizedDescription)
                }
            }
            group.addTask {
                do {
                    return (1, try await sukebeiMagnets(
                        code: code), nil)
                } catch {
                    return (1, [], "Sukebei："
                        + error.localizedDescription)
                }
            }
            var byIndex: [Int: [Episode]] = [:]
            var errors: [String] = []
            for await (index, episodes, failure)
                in group {
                byIndex[index] = episodes
                if let failure { errors.append(failure) }
            }
            return (dedupe(
                        (byIndex[0] ?? [])
                            + (byIndex[1] ?? [])),
                    errors)
        }
        if !direct.0.isEmpty { return direct.0 }
        failures += direct.1
        AppLog.log(
            "code magnet fallback failed code=\(code) "
            + failures.joined(separator: " | "),
            category: "sources", level: .warning)
        throw error(
            "备用源也没取到 \(code) 的磁链（"
            + failures.joined(separator: "；") + "）")
    }

    private static func error(
        _ message: String) -> NSError {
        NSError(domain: "CodeMagnet", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                               message])
    }
}

// MARK: - JavDB

enum JavDBClient {
    /// 类型选择 (v1.8.119): site sections verified on
    /// the backend (western/rankings serve cards
    /// anonymously; uncensored redirects to login, so
    /// it needs the saved 过验证 cookie).
    static let categories = [
        SourceCategory(id: "latest", name: "最新"),
        SourceCategory(id: "censored", name: "有码"),
        SourceCategory(id: "uncensored", name: "无码"),
        SourceCategory(id: "western", name: "欧美"),
        SourceCategory(id: "rankings", name: "排行"),
    ]

    static func listPath(categoryID: String,
                         page: Int) -> String {
        let basePath: String
        switch categoryID {
        case "censored": basePath = "/censored"
        case "uncensored": basePath = "/uncensored"
        case "western": basePath = "/western"
        case "rankings": basePath = "/rankings/movies"
        default: basePath = "/"
        }
        return page > 1
            ? basePath + "?page=\(page)" : basePath
    }

    private static let defaultCookies = ["over18": "1"]

    /// Known mirror domains: javdb.com is the permanent
    /// domain; the numbered javdbNN.com hosts are the
    /// documented backup pattern (javdb36.com is the
    /// published example). Numbers rotate over time, so
    /// dead ones simply fail over to the next and the
    /// user-filled custom domain (源管理) outranks all.
    static let mirrorHosts = [
        "javdb.com", "javdb36.com", "javdb37.com",
        "javdb38.com", "javdb39.com", "javdb40.com",
    ]

    private static let customDomainKey =
        "pb-javdb-custom-domain"
    private static let workingHostKey =
        "pb-javdb-working-host"
    private static let remoteHostsKey =
        "pb-javdb-remote-hosts"

    /// 后台热推的备用域名（admin /api/config 的
    /// mirrors），优先于内置列表，免发包换域名。
    static var remoteHosts: [String] {
        get {
            (UserDefaults.standard.stringArray(
                forKey: remoteHostsKey) ?? [])
                .compactMap(normalizedHost)
        }
        set {
            let hosts = newValue.compactMap(normalizedHost)
            if hosts.isEmpty {
                UserDefaults.standard.removeObject(
                    forKey: remoteHostsKey)
            } else {
                UserDefaults.standard.set(
                    hosts, forKey: remoteHostsKey)
            }
        }
    }

    /// User-filled custom domain (源管理 → JavDB 自定义
    /// 域名), persisted in UserDefaults as a bare host
    /// and tried before every built-in domain, including
    /// on the LTX → JavDB magnet path. Not a secret.
    static var customDomain: String? {
        get {
            UserDefaults.standard
                .string(forKey: customDomainKey)
                .flatMap(normalizedHost)
        }
        set {
            if let host = newValue.flatMap(normalizedHost) {
                UserDefaults.standard.set(
                    host, forKey: customDomainKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: customDomainKey)
            }
        }
    }

    /// Last domain that actually served a page, so a
    /// blocked first domain is not retried on every
    /// list/search/detail request.
    static var workingHost: String? {
        get {
            UserDefaults.standard
                .string(forKey: workingHostKey)
                .flatMap(normalizedHost)
        }
        set {
            if let host = newValue.flatMap(normalizedHost) {
                UserDefaults.standard.set(
                    host, forKey: workingHostKey)
            } else {
                UserDefaults.standard.removeObject(
                    forKey: workingHostKey)
            }
        }
    }

    /// Accept "javdb36.com", "https://javdb36.com/",
    /// "https://javdb36.com/v/abc" etc. → bare host.
    static func normalizedHost(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if let range = text.range(of: "://") {
            text = String(text[range.upperBound...])
        }
        text = text.split(
            whereSeparator: { "/?#".contains($0) })
            .first.map(String.init) ?? ""
        if let at = text.lastIndex(of: "@") {
            text = String(text[text.index(after: at)...])
        }
        if let colon = text.firstIndex(of: ":") {
            text = String(text[..<colon])
        }
        while text.hasSuffix(".") { text.removeLast() }
        guard text.contains("."),
              !text.contains(" "),
              text.allSatisfy({
                  $0.isLetter || $0.isNumber
                      || $0 == "." || $0 == "-"
              }),
              !text.hasPrefix("."),
              !text.hasPrefix("-")
        else { return nil }
        return text
    }

    /// Rotation order: custom domain first, then the
    /// last working host, then the source's configured
    /// address (a hand-edited apiBase counts too), then
    /// the built-in mirrors. Deduped by host.
    static func candidateHosts(
        custom: String?, apiBase: String?,
        working: String?,
        remote: [String] = []) -> [String] {
        var out: [String] = []
        for raw in [custom, working, apiBase]
            + remote.map({ Optional($0) })
            + mirrorHosts.map({ Optional($0) }) {
            guard let raw,
                  let host = normalizedHost(raw),
                  !out.contains(host)
            else { continue }
            out.append(host)
        }
        return out
    }

    static func candidateHosts(
        source: VideoSource?) -> [String] {
        candidateHosts(
            custom: customDomain,
            apiBase: source?.apiBase,
            working: workingHost,
            remote: remoteHosts)
    }

    /// Hosts holding a saved verification cookie go
    /// first (custom domain still outranks): rotating
    /// to a mirror without the login cookie returns a
    /// 200 login page with no magnets, which used to
    /// end the rotation as "verified but no magnets".
    static func prioritizedHosts(
        _ hosts: [String],
        hasCookie: (String) -> Bool) -> [String] {
        guard hosts.count > 1 else { return hosts }
        let head = Array(hosts.prefix(1))
        let rest = Array(hosts.dropFirst())
        return head
            + rest.filter(hasCookie)
            + rest.filter { !hasCookie($0) }
    }

    /// The domain 过验证 opens and whose cookie status
    /// 源管理 shows: custom domain when set, else the
    /// source address.
    static func effectiveBaseURL(
        source: VideoSource) -> URL? {
        if let customDomain {
            return URL(string: "https://\(customDomain)")
        }
        return SourceClients.baseURL(source.apiBase)
    }

    /// Copyright region-block page. JavDB serves it
    /// with HTTP 200, so without this check it parses
    /// as "no results" / "go pass verification", which
    /// sends the user in circles: the fix is switching
    /// node region or domain, not verification.
    static func isRegionBlocked(html: String) -> Bool {
        // Strip tags so a sentence split across markup
        // still matches; collapse whitespace/entities.
        var text = html.lowercased()
            .replacingOccurrences(of: "&nbsp;", with: " ")
        if let regex = try? NSRegularExpression(
            pattern: "<[^>]+>") {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(
                    location: 0,
                    length: (text as NSString).length),
                withTemplate: " ")
        }
        text = text.components(
            separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if text.contains("copyright restrictions")
            && (text.contains("prohibited in the country")
                || text.contains("prohibited in your country")
                || text.contains("not available in your country")
                || text.contains("not available in the country")) {
            return true
        }
        // Chinese variants: 版权 + 国家/地区 + 禁止/限制.
        // Requiring all three keeps a normal page footer
        // （版权所有） from matching.
        if text.contains("版权"),
           text.contains("地区") || text.contains("国家"),
           text.contains("禁止") || text.contains("限制访问")
            || text.contains("不提供服务")
            || text.contains("无法访问") {
            return true
        }
        return text.contains("所在地区禁止")
            || text.contains("所在国家禁止")
            || text.contains("地区禁止访问")
    }

    static func regionBlockedError(
        triedHosts: [String]) -> NSError {
        NSError(
            domain: "JavDB", code: -2,
            userInfo: [NSLocalizedDescriptionKey:
                "JavDB 地区封锁：当前代理节点所在地区被"
                + "版权限制禁止访问（已自动轮换试过 "
                + "\(triedHosts.count) 个域名仍被封）。"
                + "请换一个地区的节点后重试，或到源管理"
                + "给 JavDB 填一个能打开的自定义域名"
                + "（保存后优先使用）。这不是验证问题，"
                + "反复过验证没用；官方 App 能进也不代表"
                + "网页域名对该节点开放。"])
    }

    /// Page classification (v1.8.183). The backend
    /// proxy returns these category strings on
    /// 502/503; direct fetches classify locally with
    /// the same vocabulary, so logs/errors say which
    /// wall was hit instead of a generic failure.
    enum PageClass: String {
        case normal
        case regionBlocked = "region_blocked"
        case challenge
        case loginWall = "login_wall"
        case noContent = "no_content"
        case parkedDomain = "parked_domain"
        case unreachable
        case upstream
    }

    /// Parked / for-sale domain page. Live check
    /// 2026-12-30: javdb36.com (and by the same
    /// 200/no-cards shape 37-40 in the device log)
    /// now serves "This domain is for sale" — the
    /// numbered mirrors have lapsed. Classifying
    /// that as no_content kept rotating through
    /// five dead domains on every request and the
    /// final error blamed region block alone.
    /// Fixture-tested.
    static func isParkedDomain(html: String) -> Bool {
        let lower = html.lowercased()
        return lower.contains("this domain is for sale")
            || lower.contains("domain is for sale")
            || lower.contains("buy this domain")
            || lower.contains("domain for sale")
            || lower.contains("该域名出售")
            || lower.contains("域名出售")
    }

    /// Strong login-wall markers only: a password
    /// field / login form / explicit "need to log
    /// in" text. A mere 登录 nav link on a normal
    /// page must not match. Callers check content
    /// acceptance first — a normal page carrying a
    /// hidden login modal still counts as normal
    /// when the expected content is present.
    static func isLoginWall(html: String) -> Bool {
        let lower = html.lowercased()
        if lower.contains("type=\"password\"")
            || lower.contains("type='password'")
            || lower.contains("action=\"/login\"")
            || lower.contains("action='/login'")
            || lower.contains("action=\"/users/sign_in\"")
        {
            return true
        }
        return lower.contains("需要登录")
            || lower.contains("请先登录")
            || lower.contains("请登录后")
            || lower.contains("登录后查看")
            || lower.contains("you must log in")
            || lower.contains("please log in")
            || lower.contains("login required")
    }

    /// Classify a fetched page body. `acceptPassed`
    /// is the caller's content check (cards /
    /// magnets present): when it passes the page is
    /// normal even if it also carries login markup.
    static func classify(
        status: Int, body: String,
        acceptPassed: Bool? = nil) -> PageClass {
        if isRegionBlocked(html: body) {
            return .regionBlocked
        }
        if GatedSiteFetch.isChallenge(
            status: status, body: body) {
            return .challenge
        }
        if acceptPassed == true { return .normal }
        if isParkedDomain(html: body) {
            return .parkedDomain
        }
        if status != 200 && status != 401 {
            return .upstream
        }
        // Every normal JavDB page carries a login
        // modal (password field + captcha); that
        // alone is not a login wall. But when the
        // caller checked for specific content
        // (acceptPassed == false: no magnets on a
        // detail page, no cards on a list), stray
        // /v/ links must not override that verdict:
        // a login-walled detail page still links
        // other /v/ pages, and calling it normal
        // returned a magnet-less page as success —
        // no direct-rotation retry, no login
        // guidance, just 取不到磁链 (2026-12-31
        // device log: /v/kKB9Bz via backend proxy
        // ok, repeatedly, zero magnets). Mirrors
        // the backend's classify_javdb_page, which
        // already requires actual magnets on /v/.
        if acceptPassed == false {
            return isLoginWall(html: body)
                ? .loginWall : .noContent
        }
        let lowerBody = body.lowercased()
        if lowerBody.contains("/v/")
            || lowerBody.contains("magnet:") {
            return status == 200 ? .normal : .upstream
        }
        if isLoginWall(html: body) { return .loginWall }
        return status == 200 ? .normal : .upstream
    }

    static func loginWallError() -> NSError {
        NSError(
            domain: "JavDB", code: -4,
            userInfo: [NSLocalizedDescriptionKey:
                "JavDB 需要登录：该内容匿名看不到"
                + "（无码/磁链常如此）。请到源管理对 "
                + "JavDB 点「过验证」，在 App 内登录"
                + "完成后再重试。"])
    }

    /// Backend proxy outcome, kept distinct so
    /// fetchPage can tell "proxy unreachable, fall
    /// back to direct" from "proxy reached JavDB
    /// and hit a login wall, report that instead of
    /// falling back and misreporting the direct
    /// failure".
    enum BackendPageError: Error {
        case unreachable(String)
        case loginWall
        case regionBlocked
        case challenge
        case noContent
        case parkedDomain
        case upstream(status: Int, category: String)

        var pageClass: PageClass {
            switch self {
            case .unreachable: return .unreachable
            case .loginWall: return .loginWall
            case .regionBlocked: return .regionBlocked
            case .challenge: return .challenge
            case .noContent: return .noContent
            case .parkedDomain: return .parkedDomain
            case .upstream(_, let category):
                return PageClass(rawValue: category)
                    ?? .upstream
            }
        }
    }

    /// Fetch via the admin backend proxy
    /// (/api/javdb/page): the server is not
    /// region-blocked where user proxy nodes are.
    /// Anonymous only — no captcha bypass, no
    /// stored login cookie server-side.
    static func fetchViaBackend(
        path: String,
        accept: ((String) -> Bool)? = nil)
        async throws -> String {
        var comps = URLComponents(
            string: AdminBackend.baseURLString
                + "/api/javdb/page")
        comps?.queryItems = [
            URLQueryItem(name: "path", value: path)]
        guard let url = comps?.url else {
            throw BackendPageError.unreachable(
                "backend url invalid")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        // Explicit browser UA + Accept: the backend
        // (and any CDN in front of it) must not see
        // a bare URLSession request, and the log
        // line below needs a real status/category
        // instead of the old silent invalidBase.
        req.setValue(SiteCookieStore.browserUA,
                     forHTTPHeaderField: "User-Agent")
        req.setValue(
            "text/html,application/xhtml+xml,"
            + "application/json;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8",
                     forHTTPHeaderField: "Accept-Language")
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared
                .data(for: req)
        } catch {
            AppLog.log(
                "javdb backend unreachable path=\(path) "
                + "error=\(error.localizedDescription)",
                category: "sources", level: .warning)
            throw BackendPageError.unreachable(
                error.localizedDescription)
        }
        let status = (resp as? HTTPURLResponse)?
            .statusCode ?? 0
        let body = String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
        if status == 200 {
            let pageClass = classify(
                status: status, body: body,
                acceptPassed: accept?(body))
            switch pageClass {
            case .normal:
                return body
            case .loginWall:
                AppLog.log(
                    "javdb backend login_wall "
                    + "path=\(path) status=\(status)",
                    category: "sources",
                    level: .warning)
                throw BackendPageError.loginWall
            case .regionBlocked:
                AppLog.log(
                    "javdb backend region_blocked "
                    + "path=\(path) status=\(status)",
                    category: "sources",
                    level: .warning)
                throw BackendPageError.regionBlocked
            case .challenge:
                AppLog.log(
                    "javdb backend challenge "
                    + "path=\(path) status=\(status)",
                    category: "sources",
                    level: .warning)
                throw BackendPageError.challenge
            default:
                AppLog.log(
                    "javdb backend no_content "
                    + "path=\(path) status=\(status) "
                    + "bytes=\(data.count)",
                    category: "sources",
                    level: .warning)
                throw BackendPageError.noContent
            }
        }
        // Bad upstream page: backend answers 502/503
        // with a category code (region_blocked /
        // challenge / login_wall / no_content /
        // upstream). Parse it instead of treating
        // every failure as "proxy down".
        var category = ""
        if let obj = try? JSONSerialization
            .jsonObject(with: data) as? [String: Any] {
            category = (obj["category"] as? String)
                ?? (obj["error"] as? String) ?? ""
        }
        AppLog.log(
            "javdb backend failed path=\(path) "
            + "status=\(status) "
            + "category=\(category.isEmpty ? "?" : category)",
            category: "sources", level: .warning)
        switch PageClass(rawValue: category) {
        case .loginWall:
            throw BackendPageError.loginWall
        case .regionBlocked:
            throw BackendPageError.regionBlocked
        case .challenge:
            throw BackendPageError.challenge
        case .noContent:
            throw BackendPageError.noContent
        case .parkedDomain:
            throw BackendPageError.parkedDomain
        default:
            throw BackendPageError.upstream(
                status: status, category: category)
        }
    }

    // MARK: Fetch coalescing + failure backoff
    //
    // 2026-12-30 device log: with the backend
    // tunnel down (530) every list reload fired
    // its own backend+6-domain rotation, several
    // concurrently (one even cancelled another),
    // repeating every few seconds. Same-path
    // fetches now share one in-flight task, and a
    // failed path is negative-cached for
    // `failureBackoff` seconds: repeat callers get
    // the same explicit error immediately instead
    // of re-running the whole rotation. Success
    // clears the entry; a manual refresh after
    // the window retries for real.
    static let failureBackoff: TimeInterval = 45
    private static let fetchStateLock = NSLock()
    private static var inFlightFetches:
        [String: Task<String, Error>] = [:]
    private static var failedFetches:
        [String: (at: Date, message: String)] = [:]

    /// Seconds of backoff left for a failure at
    /// `failedAt`, 0 when the window has passed.
    /// Fixture-tested.
    static func backoffRemaining(
        failedAt: Date, now: Date,
        window: TimeInterval = failureBackoff)
        -> TimeInterval {
        max(0, window - now.timeIntervalSince(failedAt))
    }

    static func fetchPage(
        path: String, source: VideoSource?,
        preferredHost: String? = nil,
        accept: ((String) -> Bool)? = nil)
        async throws -> String {
        let key = path + "|" + (preferredHost ?? "")
        fetchStateLock.lock()
        if let failed = failedFetches[key] {
            let remaining = backoffRemaining(
                failedAt: failed.at, now: Date())
            if remaining > 0 {
                fetchStateLock.unlock()
                AppLog.log(
                    "javdb fetch suppressed (backoff "
                    + "\(Int(remaining.rounded()))s) "
                    + "path=\(path)",
                    category: "sources",
                    level: .warning)
                throw NSError(
                    domain: "JavDB", code: -6,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            failed.message
                            + "（已自动退避，约"
                            + "\(Int(remaining.rounded()))"
                            + "秒后下拉刷新重试，不用反复刷）"])
            }
            failedFetches[key] = nil
        }
        if let existing = inFlightFetches[key] {
            fetchStateLock.unlock()
            AppLog.log(
                "javdb fetch coalesced path=\(path)",
                category: "sources")
            return try await existing.value
        }
        let task = Task<String, Error> {
            try await fetchPageUncached(
                path: path, source: source,
                preferredHost: preferredHost,
                accept: accept)
        }
        inFlightFetches[key] = task
        fetchStateLock.unlock()
        do {
            let body = try await task.value
            fetchStateLock.lock()
            inFlightFetches[key] = nil
            failedFetches[key] = nil
            fetchStateLock.unlock()
            return body
        } catch {
            fetchStateLock.lock()
            inFlightFetches[key] = nil
            // Cancellation is a superseded caller,
            // not a source failure: never back off
            // on it.
            let ns = error as NSError
            if !(error is CancellationError),
               !(ns.domain == NSURLErrorDomain
                 && ns.code == NSURLErrorCancelled) {
                failedFetches[key] = (
                    Date(), error.localizedDescription)
            }
            fetchStateLock.unlock()
            throw error
        }
    }

    /// Fetch `path` ("/", "/search?q=…&f=all", "/v/{id}")
    /// rotating domains on region-block, 403/challenge,
    /// parked domains, other HTTP errors and network
    /// failures. The first domain serving a normal 200
    /// page wins and is remembered; parked domains are
    /// remembered and skipped for a week. Final error
    /// names every wall actually hit (backend down /
    /// region block / parked mirrors / login), because
    /// each has a different fix.
    private static func fetchPageUncached(
        path: String, source: VideoSource?,
        preferredHost: String? = nil,
        accept: ((String) -> Bool)? = nil)
        async throws -> String {
        var hosts = prioritizedHosts(
            candidateHosts(source: source)) {
            SiteCookieStore.hasSaved(host: $0)
        }
        if let preferredHost,
           let host = normalizedHost(preferredHost),
           !hosts.contains(host) {
            // e.g. an LTX item linking a non-mirror host:
            // first, but never ahead of the user's
            // custom domain.
            hosts.insert(
                host,
                at: customDomain == nil ? 0 : 1)
        }
        // Backend proxy first: user proxies are
        // region-blocked on every JavDB domain, the
        // admin server is not (anonymous fetch, no
        // captcha bypass). Outcomes stay distinct:
        // - login wall from the backend is terminal:
        //   report 需要登录 instead of falling back
        //   to direct domains and misreporting their
        //   region/challenge failure as the cause.
        // - unreachable / region / challenge /
        //   content-mismatch from the backend falls
        //   back to direct rotation (saved cookies
        //   may still work there).
        var backendFailure: String?
        do {
            do {
                let body = try await fetchViaBackend(
                    path: path, accept: accept)
                AppLog.log(
                    "javdb via backend proxy ok "
                    + "path=\(path) bytes=\(body.utf8.count)",
                    category: "sources")
                return body
            } catch BackendPageError.unreachable {
                // Tunnel hiccup: retry backend once
                // before direct rotation hits the
                // verification/region wall.
                try await Task.sleep(
                    nanoseconds: 800_000_000)
                return try await fetchViaBackend(
                    path: path, accept: accept)
            }
        } catch BackendPageError.loginWall {
            // Backend fetches anonymously, so its
            // login wall only proves anonymous
            // access is walled. When the user saved
            // a login/verification cookie for a
            // mirror, direct rotation with that
            // cookie is the legitimate path and
            // must still run; terminal only when
            // no saved cookie exists anywhere.
            if hosts.contains(where: {
                SiteCookieStore.hasSaved(host: $0)
            }) {
                backendFailure = "login_wall"
                AppLog.log(
                    "javdb backend login_wall "
                    + "path=\(path), saved cookie "
                    + "exists, falling back to "
                    + "direct rotation",
                    category: "sources",
                    level: .warning)
            } else {
                throw loginWallError()
            }
        } catch let error as BackendPageError {
            backendFailure = error.pageClass.rawValue
            AppLog.log(
                "javdb backend \(error.pageClass.rawValue) "
                + "path=\(path), falling back to "
                + "direct rotation",
                category: "sources", level: .warning)
        }
        // Skip mirrors remembered as parked/for-sale
        // (javdb36-40 lapsed, 2026-12-30) — except
        // the head host, which may be the user's
        // custom domain and must always be tried.
        let parked = parkedHosts()
        if hosts.count > 1, !parked.isEmpty {
            let kept = hosts.enumerated().filter {
                $0.offset == 0
                    || !parked.contains($0.element)
            }.map(\.element)
            if kept.count < hosts.count {
                AppLog.log(
                    "javdb skipping parked host(s): "
                    + hosts.filter {
                        parked.contains($0)
                    }.joined(separator: ","),
                    category: "sources")
                hosts = kept
            }
        }
        guard !hosts.isEmpty else { throw invalidBase() }
        var regionTried: [String] = []
        var parkedTried: [String] = []
        var challengeStatus: Int?
        var loginTried: [String] = []
        var lastError: Error?
        for host in hosts {
            guard let url = URL(
                string: "https://\(host)\(path)")
            else { continue }
            do {
                let (status, body) = try await GatedSiteFetch
                    .fetchRaw(
                        url,
                        defaultCookies: defaultCookies,
                        timeout: 15)
                let pageClass = classify(
                    status: status, body: body,
                    acceptPassed: accept?(body))
                AppLog.log(
                    "javdb direct host=\(host) "
                    + "status=\(status) "
                    + "class=\(pageClass.rawValue) "
                    + "bytes=\(body.utf8.count) "
                    + "path=\(path)",
                    category: "sources")
                switch pageClass {
                case .regionBlocked:
                    regionTried.append(host)
                    continue
                case .challenge:
                    challengeStatus = status
                    continue
                case .loginWall:
                    // Another mirror may hold the
                    // saved login cookie; keep rotating
                    // and only report 需要登录 when no
                    // domain served the content.
                    loginTried.append(host)
                    continue
                case .parkedDomain:
                    // Lapsed mirror serving a
                    // for-sale page: remember it so
                    // later rotations skip it, and
                    // keep rotating.
                    parkedTried.append(host)
                    rememberParked(host: host)
                    continue
                case .noContent:
                    // 200 but not the content we need
                    // (no magnets on this mirror):
                    // keep rotating instead of
                    // reporting empty as final.
                    lastError = NSError(
                        domain: "JavDB", code: -1,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "JavDB 该域名没解析到内容"
                                + "（\(host)），已换域名重试"])
                    continue
                case .upstream, .unreachable:
                    lastError = NSError(
                        domain: "JavDB", code: status,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "JavDB HTTP \(status)"
                                + "（\(host)）"])
                    continue
                case .normal:
                    break
                }
                guard status == 200 else {
                    lastError = NSError(
                        domain: "JavDB", code: status,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "JavDB HTTP \(status)"
                                + "（\(host)）"])
                    continue
                }
                workingHost = host
                return body
            } catch {
                lastError = error
            }
        }
        if let combined = combinedFailureError(
            backendFailure: backendFailure,
            regionTried: regionTried,
            parkedTried: parkedTried,
            hasOtherFailure: lastError != nil
                || !loginTried.isEmpty
                || challengeStatus != nil) {
            throw combined
        }
        if !loginTried.isEmpty {
            throw loginWallError()
        }
        if let challengeStatus {
            var message: String = "JavDB 验证拦截（HTTP "
            message += String(challengeStatus)
            message += "，已自动轮换备用域名仍被拦）："
            message += "请到源管理对 JavDB 点「过验证」，"
            message += "在 App 内过一次验证（或登录）后重试；"
            message += "过验证打开的是当前优先域名，"
            message += "cookie 按域名保存。"
            let info: [String: Any] = [
                NSLocalizedDescriptionKey: message]
            throw NSError(domain: "JavDB",
                          code: challengeStatus,
                          userInfo: info)
        }
        throw lastError ?? invalidBase()
    }

    /// Final rotation error naming every wall hit
    /// (backend down / region block / parked
    /// mirrors have different fixes; blaming
    /// region alone sent the user node-hopping
    /// while the tunnel was down, 2026-12-30).
    /// Separate function: inline string building
    /// in fetchPageUncached tripped the compiler
    /// type-check timeout twice (CI 258/259).
    static func combinedFailureError(
        backendFailure: String?,
        regionTried: [String],
        parkedTried: [String],
        hasOtherFailure: Bool) -> NSError? {
        if !regionTried.isEmpty {
            var parts: [String] = []
            if let backendFailure {
                var part: String = "后台代理不可用（"
                part += backendFailure
                part += "，如隧道 530）"
                parts.append(part)
            }
            var regionPart: String = "直连 "
            regionPart += regionTried.joined(separator: "、")
            regionPart += " 被版权地区封锁"
            parts.append(regionPart)
            if !parkedTried.isEmpty {
                var parkedPart: String = "备用域名 "
                parkedPart += parkedTried.joined(separator: "、")
                parkedPart += " 已失效（域名出售停放页）"
                parts.append(parkedPart)
            }
            var message: String = "JavDB 刷不出来："
            message += parts.joined(separator: "；")
            message += "。后台恢复后下拉刷新即可；或换"
            message += "一个地区的代理节点直连；也可在"
            message += "源管理给 JavDB 填能打开的自定义"
            message += "域名。反复过验证解决不了地区封锁"
            message += "和后台故障。"
            let info: [String: Any] = [
                NSLocalizedDescriptionKey: message]
            return NSError(domain: "JavDB", code: -2,
                           userInfo: info)
        }
        if !parkedTried.isEmpty, !hasOtherFailure {
            var message: String = "JavDB 备用域名已失效（"
            message += parkedTried.joined(separator: "、")
            message += " 是域名出售停放页）"
            if let backendFailure {
                message += "，后台代理也不可用（"
                message += backendFailure
                message += "）"
            }
            message += "。后台恢复后下拉刷新，或在源管理"
            message += "填能打开的自定义域名。"
            let info: [String: Any] = [
                NSLocalizedDescriptionKey: message]
            return NSError(domain: "JavDB", code: -7,
                           userInfo: info)
        }
        return nil
    }

    private static let parkedHostsKey =
        "pb-javdb-parked-hosts"

    /// Mirrors seen serving a for-sale page in
    /// the last 7 days (host -> epoch seconds).
    static func parkedHosts(
        now: Date = Date()) -> Set<String> {
        let raw = UserDefaults.standard.dictionary(
            forKey: parkedHostsKey) as? [String: Double]
            ?? [:]
        let cutoff = now.timeIntervalSince1970
            - 7 * 24 * 3600
        return Set(raw.filter { $0.value > cutoff }
            .keys)
    }

    static func rememberParked(
        host: String, now: Date = Date()) {
        var raw = UserDefaults.standard.dictionary(
            forKey: parkedHostsKey) as? [String: Double]
            ?? [:]
        raw[host] = now.timeIntervalSince1970
        UserDefaults.standard.set(
            raw, forKey: parkedHostsKey)
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        let path = listPath(categoryID: categoryID,
                            page: page)
        let html = try await fetchPage(
            path: path, source: source,
            accept: {
                !parseCards(html: $0, source: source)
                    .isEmpty
            })
        let videos = parseCards(html: html, source: source)
        if videos.isEmpty {
            throw emptyError()
        }
        return (videos, page + 1)
    }

    /// Search-page acceptance: cards present, or an
    /// explicit no-result page. Without this a
    /// login/challenge/intermediate page returned
    /// from search parsed as "no results" and the
    /// rotation never moved on.
    static func acceptsSearchPage(
        html: String, source: VideoSource) -> Bool {
        if !parseCards(html: html, source: source)
            .isEmpty {
            return true
        }
        let lower = html.lowercased()
        return lower.contains("没有找到")
            || lower.contains("找不到")
            || lower.contains("no results")
            || lower.contains("not found")
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let query = keyword.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed)
            ?? keyword
        let html = try await fetchPage(
            path: "/search?q=\(query)&f=all",
            source: source,
            accept: {
                acceptsSearchPage(
                    html: $0, source: source)
            })
        return parseCards(html: html, source: source)
    }

    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        let path: String
        var preferredHost: String?
        if video.vodID.hasPrefix("http"),
           let url = URL(string: video.vodID) {
            path = url.path.isEmpty ? "/" : url.path
            preferredHost = url.host
        } else {
            path = "/v/\(video.vodID)"
        }
        var result = video
        do {
            let magnets = try await magnets(
                path: path, source: source,
                preferredHost: preferredHost)
            if !magnets.isEmpty {
                if let code = CodeMagnetClient
                    .normalizedCode(from: video.intro)
                    ?? CodeMagnetClient
                        .normalizedCode(
                            from: video.title) {
                    rememberMagnets(
                        code: code, episodes: magnets)
                }
                result.lines = [PlayLine(
                    name: "磁链", episodes: magnets)]
                return result
            }
            throw NSError(
                domain: "JavDB", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                               "JavDB 详情页没解析到磁链"])
        } catch {
            // JavDB 磁链区登录墙/地区封锁时按番号走
            // 内置备用源（后台 JavBus/Sukebei →
            // 直连），不再让用户反复过验证碰运气。
            let code = CodeMagnetClient
                .normalizedCode(from: video.intro)
                ?? CodeMagnetClient
                    .normalizedCode(from: video.title)
            guard let code else { throw error }
            do {
                let fallback = try await magnetsByCode(code)
                result.lines = [PlayLine(
                    name: "磁链（备用源）",
                    episodes: fallback)]
                return result
            } catch let fallbackError {
                throw NSError(
                    domain: "JavDB", code: -5,
                    userInfo: [NSLocalizedDescriptionKey:
                        "JavDB 没取到磁链："
                        + error.localizedDescription
                        + "；"
                        + fallbackError
                            .localizedDescription])
            }
        }
    }

    /// Fetch a JavDB detail page (over18 + saved
    /// verification cookies for that host) and parse
    /// its magnet list, rotating domains like list.
    /// The linked host is tried after the custom domain
    /// (candidateHosts order) unless it is not a known
    /// mirror, in which case it goes first.
    static func isDetailURLString(_ raw: String) -> Bool {
        guard let url = URL(string: raw) else { return false }
        return url.path.range(
            of: "^/v/[A-Za-z0-9_-]+$",
            options: .regularExpression) != nil
    }

    static func magnets(fromDetailURL url: URL)
        async throws -> [Episode] {
        guard isDetailURLString(url.absoluteString) else {
            throw NSError(domain: "JavDB", code: -4,
                userInfo: [NSLocalizedDescriptionKey:
                    "JavDB 详情地址无效，已跳过坏路径"])
        }
        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            path += "?" + query
        }
        return try await magnets(
            path: path, source: nil,
            preferredHost: url.host)
    }

    /// Same-code merge + success cache for
    /// magnetsByCode: detail auto-load, 播放 and
    /// 复制磁链 used to each re-run the whole
    /// JavDB/backend race for one 番号. Concurrent
    /// callers share one task; a success is reused
    /// for the session (links do not rotate).
    /// Failures are not cached, so a retry really
    /// retries. Cancelling the shared task (the
    /// latest-wins caller superseded it) removes
    /// the in-flight entry via finish().
    private actor MagnetsByCodeCoordinator {
        static let shared = MagnetsByCodeCoordinator()
        private var cache: [String: [Episode]] = [:]
        private var inFlight:
            [String: (UUID, Task<[Episode], Error>)] = [:]

        func task(
            for key: String,
            operation: @escaping @Sendable ()
                async throws -> [Episode]
        ) -> (UUID, Task<[Episode], Error>) {
            if let cached = cache[key] {
                return (UUID(), Task { cached })
            }
            if let existing = inFlight[key] {
                return existing
            }
            let entry = (UUID(), Task {
                try await operation()
            })
            inFlight[key] = entry
            return entry
        }

        func remember(key: String,
                      episodes: [Episode]) {
            if !episodes.isEmpty {
                cache[key] = episodes
            }
        }

        func finish(key: String, token: UUID,
                    episodes: [Episode]?) {
            if inFlight[key]?.0 == token {
                inFlight[key] = nil
            }
            if let episodes, !episodes.isEmpty {
                cache[key] = episodes
            }
        }
    }

    /// Magnets by 番号：JavDB 搜索→详情 与内置
    /// 备用源（后台 JavBus/Sukebei→直连）并行
    /// 竞速，先拿到完整磁链的一路胜出。The race
    /// resumes on the winner and cancels the loser
    /// WITHOUT awaiting it: the old withTaskGroup
    /// version called cancelAll() but the group
    /// scope still waited for the loser to unwind
    /// (domain rotation ignoring cancellation for
    /// tens of seconds), so the winner was dragged
    /// to the loser's pace. JavDB 磁链区登录墙时
    /// 不用等它整轮域名轮换失败才兜底
    /// (2026-12-30 取不到磁链报告）。LTX ed2k
    /// 优先在 UI 层 (POVMagnet.fetchLink) 与本
    /// 函数并行，这里是其他路。
    /// Detail auto-load already fetched magnets:
    /// share them so 播放/复制命中缓存零重跑
    /// (2026-12-31 count=3 却报取链失败).
    static func rememberMagnets(
        code: String, episodes: [Episode]) {
        let key = code.uppercased().filter {
            $0.isLetter || $0.isNumber
        }
        guard !key.isEmpty, !episodes.isEmpty
        else { return }
        Task {
            await MagnetsByCodeCoordinator.shared
                .remember(key: key, episodes: episodes)
        }
        if let best = episodes.first(where: {
            MagnetLinkEpisodes
                .isCompleteDownloadLink($0.url)
        }) {
            Task { @MainActor in
                POVMagnet.remember(
                    code: code,
                    link: MagnetLinkEpisodes
                        .rawLink(best.url))
            }
        }
    }

    static func magnetsByCode(
        _ code: String) async throws -> [Episode] {
        let key = code.uppercased().filter {
            $0.isLetter || $0.isNumber
        }
        let coordinator = MagnetsByCodeCoordinator.shared
        let (token, task) = await coordinator.task(
            for: key.isEmpty ? code : key
        ) {
            try await raceMagnetsByCode(code)
        }
        do {
            // Cancellation of this caller cancels
            // the shared race (latest-wins: a newer
            // 番号 superseded this one). Merged
            // same-code callers share the outcome.
            let episodes = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            await coordinator.finish(
                key: key.isEmpty ? code : key,
                token: token, episodes: episodes)
            return episodes
        } catch {
            await coordinator.finish(
                key: key.isEmpty ? code : key,
                token: token, episodes: nil)
            throw error
        }
    }

    /// First-success race state: resumes exactly
    /// once, on the first non-empty route, on both
    /// routes failing, or on caller cancellation —
    /// never waits for a cancelled loser.
    private final class MagnetsRaceState:
        @unchecked Sendable {
        private let lock = NSLock()
        private var continuation:
            CheckedContinuation<[Episode], Error>?
        private var tasks: [String: Task<Void, Never>] = [:]
        private var failures: [String] = []
        private var remaining = 2
        private var resumed = false

        func install(
            _ continuation:
                CheckedContinuation<[Episode], Error>) {
            lock.lock()
            self.continuation = continuation
            let alreadyResumed = resumed
            lock.unlock()
            if alreadyResumed {
                continuation.resume(
                    throwing: CancellationError())
            }
        }

        func register(_ route: String,
                      _ task: Task<Void, Never>) {
            lock.lock()
            tasks[route] = task
            let cancel = resumed
            lock.unlock()
            if cancel { task.cancel() }
        }

        func complete(route: String,
                      episodes: [Episode],
                      failure: String?,
                      code: String) {
            lock.lock()
            guard !resumed else {
                lock.unlock()
                return
            }
            if !episodes.isEmpty {
                resumed = true
                let cont = continuation
                continuation = nil
                let losers = tasks.values
                lock.unlock()
                losers.forEach { $0.cancel() }
                AppLog.log(
                    "magnetsByCode code=\(code) "
                    + "winner=\(route) "
                    + "count=\(episodes.count)",
                    category: "sources")
                cont?.resume(returning: episodes)
                return
            }
            if let failure {
                failures.append(failure)
            }
            remaining -= 1
            guard remaining <= 0 else {
                lock.unlock()
                return
            }
            resumed = true
            let cont = continuation
            continuation = nil
            let allFailures = failures
            lock.unlock()
            AppLog.log(
                "magnetsByCode code=\(code) failed: "
                + allFailures.joined(separator: " | "),
                category: "sources", level: .warning)
            cont?.resume(throwing: NSError(
                domain: "JavDB", code: -5,
                userInfo: [NSLocalizedDescriptionKey:
                    "没取到 \(code) 的磁链（"
                    + allFailures.joined(separator: "；")
                    + "）"]))
        }

        func cancel() {
            lock.lock()
            guard !resumed else {
                lock.unlock()
                return
            }
            resumed = true
            let cont = continuation
            continuation = nil
            let all = tasks.values
            lock.unlock()
            all.forEach { $0.cancel() }
            cont?.resume(throwing: CancellationError())
        }
    }

    private static func raceMagnetsByCode(
        _ code: String) async throws -> [Episode] {
        let state = MagnetsRaceState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation:
                    CheckedContinuation<[Episode], Error>) in
                state.install(continuation)
                state.register("javdb", Task {
                    do {
                        let episodes = try await
                            magnetsByCodeViaJavDB(code)
                        state.complete(
                            route: "javdb",
                            episodes: episodes,
                            failure: nil, code: code)
                    } catch {
                        state.complete(
                            route: "javdb", episodes: [],
                            failure: "JavDB："
                                + error.localizedDescription,
                            code: code)
                    }
                })
                state.register("code-fallback", Task {
                    do {
                        let episodes = try await
                            CodeMagnetClient
                                .magnets(byCode: code)
                        state.complete(
                            route: "code-fallback",
                            episodes: episodes,
                            failure: nil, code: code)
                    } catch {
                        state.complete(
                            route: "code-fallback",
                            episodes: [],
                            failure: error
                                .localizedDescription,
                            code: code)
                    }
                })
            }
        } onCancel: {
            state.cancel()
        }
    }

    private static func magnetsByCodeViaJavDB(
        _ code: String) async throws -> [Episode] {
        let query = code.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed)
            ?? code
        let dummy = VideoSource(
            name: "JavDB", apiBase: "https://javdb.com",
            preset: true, kind: "javdb")
        let html = try await fetchPage(
            path: "/search?q=\(query)&f=all",
            source: nil,
            accept: {
                acceptsSearchPage(
                    html: $0, source: dummy)
            })
        let cards = parseCards(html: html, source: dummy)
        let wanted = code.uppercased()
            .filter { $0.isLetter || $0.isNumber }
        guard let card = cards.first(where: {
            $0.intro.uppercased()
                .filter { $0.isLetter || $0.isNumber }
                == wanted
        }) else {
            throw NSError(
                domain: "JavDB", code: -3,
                userInfo: [NSLocalizedDescriptionKey:
                    "JavDB 没搜到番号 \(code)"])
        }
        return try await magnets(
            path: "/v/\(card.vodID)", source: nil,
            preferredHost: nil)
    }

    private static func magnets(
        path: String, source: VideoSource?,
        preferredHost: String?)
        async throws -> [Episode] {
        let html = try await fetchPage(
            path: path, source: source,
            preferredHost: preferredHost,
            accept: { !parseMagnets(html: $0).isEmpty })
        let episodes = parseMagnets(html: html)
        AppLog.log(
            "javdb magnets path=\(path) "
            + "count=\(episodes.count) "
            + "bytes=\(html.utf8.count)",
            category: "sources",
            level: episodes.isEmpty
                ? .warning : .info)
        if episodes.isEmpty {
            throw NSError(
                domain: "JavDB", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "JavDB 详情页没解析到磁链，可能需要登录"
                    + "或过验证：到源管理对 JavDB 点「过验证」"
                    + "登录后再试"])
        }
        return episodes
    }

    // MARK: Parsing (fixture-tested)

    /// Cards link to /v/{id}; the segment from one card
    /// link to the next holds cover, code and title.
    static func parseCards(html: String,
                           source: VideoSource)
        -> [SourceVideo] {
        let pattern =
            "href=[\"'](?:https?://[^\"'/]+)?/v/"
            + "([A-Za-z0-9_-]+)[\"']"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive])
        else { return [] }
        let ns = html as NSString
        let matches = regex.matches(
            in: html,
            range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [SourceVideo] = []
        for (index, match) in matches.enumerated() {
            guard match.numberOfRanges > 1 else { continue }
            let vodID = ns.substring(
                with: match.range(at: 1))
            guard seen.insert(vodID).inserted else {
                continue
            }
            let start = match.range.location
            let next = index + 1 < matches.count
                ? matches[index + 1].range.location
                : ns.length
            let length = min(next - start, 3000)
            guard length > 0 else { continue }
            let segment = ns.substring(with: NSRange(
                location: start, length: length))
            let poster = firstMatch(
                "(?:data-src|src)=[\"']([^\"']+\\.(?:jpg|jpeg|png|webp)[^\"']*)[\"']",
                in: segment) ?? ""
            let code = firstMatch(
                "<strong[^>]*>([^<]+)</strong>",
                in: segment)?
                .trimmingCharacters(
                    in: .whitespacesAndNewlines) ?? ""
            let date = firstMatch(
                "(\\d{4}-\\d{2}-\\d{2})", in: segment)
                ?? ""
            // Prefer the .video-title block, then img
            // alt, then bare code (segment starts mid-tag,
            // so stripping the whole segment leaks attrs).
            var title = ""
            if let block = firstMatch(
                "<div[^>]*class=[\"'][^\"']*video-title"
                    + "[^\"']*[\"'][^>]*>(.*?)</div>",
                in: segment) {
                title = MacCMSClient.stripHTML(block)
            }
            if title.isEmpty,
               let alt = firstMatch(
                   "alt=[\"']([^\"']+)[\"']",
                   in: segment) {
                title = alt
            }
            if title.isEmpty { title = code }
            title = title
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if title.count > 90 {
                title = String(title.prefix(90))
            }
            if title.isEmpty { title = code }
            guard !title.isEmpty else { continue }
            out.append(SourceVideo(
                sourceID: source.id,
                sourceName: source.name,
                vodID: vodID, title: title,
                poster: poster,
                remarks: date,
                year: String(date.prefix(4)),
                area: "", typeName: "JavDB",
                intro: code,
                lines: [PlayLine(name: "磁链", episodes: [
                    Episode(
                        name: "取磁链",
                        url: "javdbdetail://" + vodID),
                ])],
                sourceKind: "javdb"))
            if out.count >= 60 { break }
        }
        return out
    }

    /// Magnet/ed2k links on a detail page, labelled with
    /// size and subtitle markers from nearby markup.
    static func parseMagnets(html: String) -> [Episode] {
        var decoded = html
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
        // Some detail markup percent-encodes the whole
        // magnet (data-clipboard-text / share links).
        if !decoded.lowercased().contains("magnet:?"),
           decoded.lowercased().contains("magnet%3a") {
            decoded = decoded.removingPercentEncoding
                ?? decoded
        }
        let ns = decoded as NSString
        var seen = Set<String>()
        var out: [Episode] = []

        func collect(pattern: String, kind: String) {
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive])
            else { return }
            for match in regex.matches(
                in: decoded,
                range: NSRange(location: 0,
                               length: ns.length)) {
                let link = ns.substring(with: match.range)
                    .trimmingCharacters(
                        in: CharacterSet(
                            charactersIn: "\"'<>"))
                // Masked/truncated links on the page
                // (ed2k://|file|...) are not copyable.
                guard MagnetLinkEpisodes
                    .isCompleteDownloadLink(link)
                else { continue }
                // Dedupe magnets by btih hash: the same
                // torrent may repeat with a different dn.
                let lower = link.lowercased()
                let hashKey: String
                if lower.hasPrefix("magnet:"),
                   let range = lower.range(
                       of: "urn:btih:") {
                    let rest = lower[range.upperBound...]
                    let hash = rest.prefix {
                        $0.isLetter || $0.isNumber
                    }
                    hashKey = "btih:" + String(hash)
                } else {
                    hashKey = lower
                }
                guard seen.insert(hashKey).inserted
                else { continue }
                // Size/subtitle tags follow the link in
                // JavDB markup; searching backwards would
                // leak the previous item's labels.
                let afterStart = match.range.location
                    + match.range.length
                let afterEnd = min(
                    ns.length, afterStart + 600)
                var after = ns.substring(with: NSRange(
                    location: afterStart,
                    length: afterEnd - afterStart))
                // Cut at the next link so its labels do
                // not leak into this item.
                for marker in ["magnet:", "ed2k://"] {
                    if let cut = after.range(of: marker) {
                        after = String(
                            after[..<cut.lowerBound])
                    }
                }
                let size = firstMatch(
                    "(\\d+(?:\\.\\d+)?\\s*(?:GB|MB|GiB|MiB))",
                    in: after) ?? ""
                let subtitle = after.contains("字幕")
                    || after.lowercased()
                        .contains("subtitle")
                    || after.contains("中字")
                let label = [kind, size,
                             subtitle ? "字幕" : ""]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                out.append(MagnetLinkEpisodes.episode(
                    name: "\(out.count + 1). \(label)",
                    link: link))
            }
        }
        collect(
            pattern: "magnet:\\?xt=urn:btih:[^\"'<>\\s]+",
            kind: "磁链")
        collect(
            pattern: "ed2k://\\|file\\|[^\"'<>]+",
            kind: "ed2k")
        // Fast-play order: 1080p / moderate size
        // first (user: 1080p就行, speed first),
        // huge 4K/8K magnets last.
        func score(_ ep: Episode) -> Int {
            let n = ep.name.lowercased()
            var v = 0
            if n.contains("1080") { v -= 100 }
            if n.contains("720") { v -= 50 }
            if n.contains("4k") || n.contains("2160")
                || n.contains("8k") { v += 100 }
            if let m = firstMatch(
                "(\\d+(?:\\.\\d+)?)\\s*gb", in: n),
               let gb = Double(m) {
                if gb > 8 { v += 60 }
                else if gb >= 1 { v -= 20 }
            }
            if n.contains("字幕") { v -= 10 }
            return v
        }
        return out.enumerated().sorted {
            let a = score($0.element)
            let b = score($1.element)
            return a != b ? a < b
                : $0.offset < $1.offset
        }.map(\.element)
    }

    static func firstMatch(_ pattern: String,
                           in text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive,
                      .dotMatchesLineSeparators])
        else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(
            in: text,
            range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1
        else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    private static func invalidBase() -> NSError {
        NSError(domain: "JavDB", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                              "JavDB 站点地址无效"])
    }

    private static func emptyError() -> NSError {
        NSError(
            domain: "JavDB", code: -1,
            userInfo: [NSLocalizedDescriptionKey:
                "JavDB 列表没解析到内容，可能被验证拦截："
                + "到源管理对 JavDB 点「过验证」后重试"])
    }
}
