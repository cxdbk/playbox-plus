import Foundation
import JavaScriptCore
import CryptoKit
import CommonCrypto
import Security

/// Spider sources (CatPaw JS + TVBox .py).
///
/// Two kinds, both stored in the existing VideoSource
/// shape (kind string + apiBase), no model change:
///   kind "js": apiBase is an index.js / spider .js URL
///     (a ".md5" URL is normalised to the sibling
///     index.js, original kept in the fragment for update
///     checks). The script is downloaded at runtime and
///     cached on disk (<= 24 MB, never embedded), then run
///     in JavaScriptCore with a Node/CatPaw host shim
///     (see JSSpiderRuntime below).
///   kind "py": iOS has no Python, so the .py URL is
///     submitted to the admin server which executes it
///     and returns TVBox-shaped JSON (see PySpiderClient
///     for the wire protocol; server side is separate).
///
/// apiBase fragment carries spider parameters without a
/// schema change:
///   https://host/index.js#site=/spider/douban/3
///   https://host/drpy2.min.js#ext=https%3A%2F%2F...%2Frule.js
///   https://host/index.js#md5=https%3A%2F%2F...%2Findex.js.md5
/// `site` selects one site inside a CatPaw bundle (the
/// bundle's /config lists them; a bare bundle source is
/// expanded into one child source per site on first
/// browse), `ext` is the TVBox site ext (rule file URL
/// or inline JSON/text), `md5` is the update-check URL.
///
/// Episode URLs that still need spider play() resolution
/// are encoded as
///   htmlpage://pb-spider://<base64url JSON>
/// reusing the existing htmlpage placeholder path in
/// SourcesView/Favorites (Views are not touched):
/// HTMLSourceClient.resolveStream dispatches the
/// pb-spider payload back here at play time. The payload
/// carries the full apiBase, so favorites keep resolving
/// even if the source row is renamed or deleted.
enum SpiderSources {
    static let maxScriptBytes = 24 * 1024 * 1024
    static let placeholderPrefix = "pb-spider://"

    static func isSpiderKind(_ kind: String) -> Bool {
        kind == "js" || kind == "py"
    }

    // MARK: - apiBase normalisation / fragment params

    /// Percent-encode a fragment parameter value.
    static func encodeParam(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? value
    }

    static func fragmentParams(
        _ apiBase: String) -> (base: String,
                               params: [String: String]) {
        guard let hash = apiBase.firstIndex(of: "#")
        else { return (apiBase, [:]) }
        let fragment = String(apiBase[apiBase.index(after: hash)...])
        var params: [String: String] = [:]
        for pair in fragment.split(separator: "&") {
            let kv = pair.split(separator: "=",
                                maxSplits: 1)
            guard kv.count == 2,
                  ["site", "ext", "md5"].contains(String(kv[0]))
            else { return (apiBase, [:]) }
            params[String(kv[0])] = String(kv[1])
                .removingPercentEncoding ?? String(kv[1])
        }
        guard !params.isEmpty else { return (apiBase, [:]) }
        return (String(apiBase[..<hash]), params)
    }

    static func makeAPIBase(
        scriptURL: String, site: String? = nil,
        ext: String? = nil, md5URL: String? = nil) -> String {
        var pairs: [String] = []
        if let site, !site.isEmpty {
            pairs.append("site=" + encodeParam(site))
        }
        if let ext, !ext.isEmpty {
            pairs.append("ext=" + encodeParam(ext))
        }
        if let md5URL, !md5URL.isEmpty {
            pairs.append("md5=" + encodeParam(md5URL))
        }
        return pairs.isEmpty ? scriptURL
            : scriptURL + "#" + pairs.joined(separator: "&")
    }

    /// Strip TVBox ";md5;<hash>" / ";pk;<key>" suffixes.
    static func stripSpiderSuffix(_ raw: String) -> String {
        let text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if let semi = text.firstIndex(of: ";") {
            return String(text[..<semi])
        }
        return text
    }

    /// Path extension ignoring query/fragment, lowercased.
    static func pathExtension(_ raw: String) -> String {
        let base = fragmentParams(
            stripSpiderSuffix(raw)).base
        let path = base.split(separator: "?").first
            .map(String.init) ?? base
        guard let dot = path.lastIndex(of: "."),
              let slash = path.lastIndex(of: "/"),
              dot > slash
        else { return "" }
        return String(path[path.index(after: dot)...])
            .lowercased()
    }

    /// Infer spider kind from a script URL, nil if the
    /// URL is not a .js/.md5/.py script.
    static func inferredKind(for raw: String) -> String? {
        switch pathExtension(raw) {
        case "js", "md5": return "js"
        case "py": return "py"
        default: return nil
        }
    }

    /// Normalise a user/import supplied script URL into
    /// (kind, apiBase). A ".md5" URL points at the
    /// sibling index.js in the same directory (CatPaw
    /// convention: .../index.js.md5 -> .../index.js);
    /// the md5 URL itself is kept for update checks.
    /// Returns nil for non-script URLs.
    static func normalize(
        _ raw: String, ext: String? = nil,
        site: String? = nil)
        -> (kind: String, apiBase: String)? {
        let cleaned = stripSpiderSuffix(raw)
        guard let kind = inferredKind(for: cleaned)
        else { return nil }
        let (base, existing) = fragmentParams(cleaned)
        var script = base
        var md5URL = existing["md5"]
        if pathExtension(base) == "md5" {
            md5URL = base
            // Same directory, file name index.js; drop
            // any query the md5 URL carried.
            let noQuery = base.split(separator: "?").first
                .map(String.init) ?? base
            if let slash = noQuery.lastIndex(of: "/") {
                script = String(noQuery[...slash]) + "index.js"
            } else {
                script = "index.js"
            }
        }
        return (kind, makeAPIBase(
            scriptURL: script,
            site: site ?? existing["site"],
            ext: ext ?? existing["ext"],
            md5URL: md5URL))
    }

    /// Resolve a possibly-relative script/ext URL
    /// against the config URL it came from.
    static func resolveRelative(
        _ raw: String, base: String) -> String {
        let text = stripSpiderSuffix(raw)
        if text.hasPrefix("http://")
            || text.hasPrefix("https://") {
            return text
        }
        guard !base.isEmpty,
              let baseURL = URL(string: stripSpiderSuffix(base)),
              let resolved = URL(string: text,
                                 relativeTo: baseURL)
        else { return text }
        return resolved.absoluteURL.absoluteString
    }

    struct Ref: Equatable, Sendable {
        var kind: String
        var scriptURL: URL
        var site: String?
        var ext: String?
        var md5URL: URL?
        var apiBase: String
    }

    static func ref(kind: String, apiBase: String) -> Ref? {
        let (base, params) = fragmentParams(apiBase)
        guard let url = URL(string: base),
              url.scheme == "http" || url.scheme == "https"
        else { return nil }
        return Ref(kind: kind, scriptURL: url,
                   site: params["site"], ext: params["ext"],
                   md5URL: params["md5"].flatMap(URL.init(string:)),
                   apiBase: apiBase)
    }

    static func ref(for source: VideoSource) -> Ref? {
        ref(kind: source.kind, apiBase: source.apiBase)
    }

    static func error(_ message: String,
                      code: Int = -1) -> NSError {
        NSError(domain: "Spider", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - Action dispatch (js runtime / py server)

    /// One spider action, normalised to a JSON object
    /// (TVBox/CatPaw shape). Actions: home, category,
    /// detail, search, play. Args follow the CatPaw
    /// protocol: category {id,page,filter,filters},
    /// detail {id}, search {wd,page}, play {flag,id}.
    static func call(source: VideoSource, action: String,
                     args: [String: Any]) async throws
        -> [String: Any] {
        guard let ref = ref(for: source) else {
            throw error("\(source.name) 脚本地址无效：\(source.apiBase)")
        }
        return try await call(ref: ref, action: action,
                              args: args)
    }

    static func call(ref: Ref, action: String,
                     args: [String: Any]) async throws
        -> [String: Any] {
        let raw: Any
        if ref.kind == "py" {
            raw = try await PySpiderClient.call(
                ref: ref, action: action, args: args)
        } else {
            raw = try await JSSpiderRuntime.shared.call(
                ref: ref, action: action, args: args)
        }
        return SpiderResultParser.object(from: raw)
    }

    /// Sites inside a CatPaw JS bundle (GET /config).
    /// Empty for single-file spiders and .py sources.
    struct Site: Equatable, Sendable {
        var key: String
        var name: String
        /// Route prefix, e.g. /spider/douban/3
        var api: String
        var ext: String?
    }

    static func sites(source: VideoSource) async throws
        -> [Site] {
        guard source.kind == "js",
              let ref = ref(for: source), ref.site == nil
        else { return [] }
        let config = try await JSSpiderRuntime.shared.call(
            ref: ref, action: "config", args: [:])
        return SpiderResultParser.sites(
            from: SpiderResultParser.object(from: config))
    }

    /// Raw HTTP into a CatPaw bundle handler, for the
    /// 配置中心 local server. Returns status/headers/
    /// body bytes exactly as the bundle produced them.
    struct HTTPResult: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
    }

    static func http(source: VideoSource, method: String,
                     path: String,
                     headers: [String: String],
                     body: Data) async throws
        -> HTTPResult {
        guard source.kind == "js",
              let ref = ref(for: source) else {
            throw error("配置中心只支持 CatPaw JS 源")
        }
        let raw = try await JSSpiderRuntime.shared.call(
            ref: ref, action: "http",
            args: ["method": method, "path": path,
                   "headers": headers,
                   "bodyBase64": body.base64EncodedString()])
        let object = SpiderResultParser.object(from: raw)
        var outHeaders: [String: String] = [:]
        if let dict = object["headers"] as? [String: Any] {
            for (key, value) in dict {
                if let text = value as? String {
                    outHeaders[key] = text
                } else if let list = value as? [Any] {
                    outHeaders[key] = list
                        .map { "\($0)" }
                        .joined(separator: ", ")
                } else {
                    outHeaders[key] = "\(value)"
                }
            }
        }
        return HTTPResult(
            status: (object["status"] as? NSNumber)?
                .intValue ?? 200,
            headers: outHeaders,
            body: Data(base64Encoded:
                object["bodyBase64"] as? String ?? "")
                ?? Data())
    }

    // MARK: - Source operations (store-facing)

    /// Home result is reused for categories + the
    /// "全部" list so a bundle home() runs once.
    private final class HomeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (Date, [String: Any])] = [:]
        func get(_ key: String) -> [String: Any]? {
            lock.lock(); defer { lock.unlock() }
            guard let (date, value) = entries[key],
                  Date().timeIntervalSince(date) < 300
            else { return nil }
            return value
        }
        func set(_ key: String, _ value: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = (Date(), value)
        }
    }
    private static let homeCache = HomeCache()

    static func home(source: VideoSource) async throws
        -> [String: Any] {
        if let cached = homeCache.get(source.apiBase) {
            return cached
        }
        let result = try await call(
            source: source, action: "home", args: [:])
        homeCache.set(source.apiBase, result)
        return result
    }

    static func categories(source: VideoSource) async
        -> [SourceCategory] {
        // Errors surface on list(); categories stay
        // non-throwing like the other clients.
        guard let result = try? await home(source: source)
        else { return [] }
        return SpiderResultParser.categories(from: result)
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        if categoryID.isEmpty {
            // "全部": home list if the spider provides
            // one, else its first category.
            let home = try await home(source: source)
            let videos = SpiderResultParser.videos(
                from: home, source: source)
            if !videos.isEmpty {
                return (videos,
                        SpiderResultParser.pageCount(
                            from: home, fallback: page))
            }
            let cats = SpiderResultParser.categories(
                from: home)
            guard let first = cats.first else {
                throw error("\(source.name) 没有分类也没有首页列表")
            }
            return try await list(source: source,
                                  categoryID: first.id,
                                  page: page)
        }
        let result = try await call(
            source: source, action: "category",
            args: ["id": categoryID, "page": page,
                   "filter": false, "filters": [String: Any]()])
        return (SpiderResultParser.videos(
                    from: result, source: source),
                SpiderResultParser.pageCount(
                    from: result, fallback: page))
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        // A bare CatPaw bundle (not yet expanded into
        // child sources) searches every site it carries.
        if source.kind == "js",
           let ref = ref(for: source), ref.site == nil,
           let sites = try? await sites(source: source),
           !sites.isEmpty {
            var out: [SourceVideo] = []
            var lastError: Error?
            for site in sites {
                var child = source
                child.id = UUID()
                child.name = site.name
                child.apiBase = makeAPIBase(
                    scriptURL: ref.scriptURL.absoluteString,
                    site: site.api, ext: site.ext,
                    md5URL: ref.md5URL?.absoluteString)
                do {
                    out += try await search(
                        source: child, keyword: keyword)
                } catch { lastError = error }
                if out.count >= 120 { break }
            }
            if out.isEmpty, let lastError { throw lastError }
            return out
        }
        let result = try await call(
            source: source, action: "search",
            args: ["wd": keyword, "page": 1])
        return SpiderResultParser.videos(
            from: result, source: source)
    }

    /// Detail: spider detail() -> play lines. Episode
    /// ids that are not direct streams become
    /// pb-spider placeholders resolved at play time.
    /// The first placeholder episode is resolved eagerly
    /// so the existing tokendetail:// tap-to-play path
    /// (which plays the first http episode) works and
    /// the detail page ends up populated with episodes.
    static func detail(source: VideoSource,
                       video: SourceVideo) async throws
        -> SourceVideo {
        let result = try await call(
            source: source, action: "detail",
            args: ["id": video.vodID])
        var detailed = try SpiderResultParser.detail(
            from: result, source: source, fallback: video)
        if let lineIndex = detailed.lines.firstIndex(where: {
            $0.episodes.contains {
                $0.url.hasPrefix("htmlpage://"
                                 + placeholderPrefix)
            }
        }), let epIndex = detailed.lines[lineIndex]
            .episodes.firstIndex(where: {
                $0.url.hasPrefix("htmlpage://"
                                 + placeholderPrefix)
            }) {
            let placeholder = String(
                detailed.lines[lineIndex]
                    .episodes[epIndex].url
                    .dropFirst("htmlpage://".count))
            if let stream = try? await resolvePlaceholder(
                placeholder) {
                detailed.lines[lineIndex]
                    .episodes[epIndex].url =
                    stream.absoluteString
            }
        }
        return detailed
    }

    /// spider play(flag,id) -> stream URL. parse=1 /
    /// webpage results are sniffed for an embedded
    /// stream; play headers cannot be forwarded to the
    /// player through the existing resolve path (the
    /// player only receives a URL), which is a known
    /// limitation for header-gated CDNs.
    static func resolvePlay(source: VideoSource,
                            flag: String, id: String)
        async throws -> URL {
        let result = try await call(
            source: source, action: "play",
            args: ["flag": flag, "id": id])
        guard let raw = SpiderResultParser.playURL(
            from: result) else {
            throw error("\(source.name) 播放解析没返回地址")
        }
        return try await streamURL(fromPlayResult: raw,
                                   sourceName: source.name)
    }

    static func streamURL(fromPlayResult raw: String,
                          sourceName: String) async throws
        -> URL {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if text.hasPrefix("push://") {
            text = String(text.dropFirst("push://".count))
        }
        guard text.hasPrefix("http"),
              let url = URL(string: text)
        else {
            throw error("\(sourceName) 播放地址无效：\(text.prefix(80))")
        }
        let lower = url.path.lowercased()
        if lower.contains(".m3u8") || lower.contains(".mp4")
            || lower.contains(".mkv") || lower.contains(".flv")
            || lower.contains(".ts") {
            return url
        }
        // parse=1 style webpage: sniff embedded stream.
        if let html = try? await SourceClients.fetchText(url),
           let found = HTMLSourceClient.extractStream(
               html: html, base: url) {
            return found
        }
        // No sniffable stream; hand the URL to the
        // player anyway (some CDNs serve media from
        // extension-less paths) rather than failing.
        return url
    }

    // MARK: - Episode placeholder payload

    struct Placeholder: Codable, Equatable {
        var v: Int = 1
        var kind: String
        var apiBase: String
        var sourceName: String
        var flag: String
        var id: String
    }

    static func placeholderURL(
        source: VideoSource, flag: String,
        id: String) -> String {
        let payload = Placeholder(
            kind: source.kind, apiBase: source.apiBase,
            sourceName: source.name, flag: flag, id: id)
        let data = (try? JSONEncoder().encode(payload))
            ?? Data()
        let encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "htmlpage://" + placeholderPrefix + encoded
    }

    static func decodePlaceholder(
        _ page: String) -> Placeholder? {
        guard page.hasPrefix(placeholderPrefix)
        else { return nil }
        var text = String(
            page.dropFirst(placeholderPrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text)
        else { return nil }
        return try? JSONDecoder().decode(
            Placeholder.self, from: data)
    }

    /// Called from HTMLSourceClient.resolveStream when
    /// the page is a pb-spider placeholder.
    static func resolvePlaceholder(
        _ page: String) async throws -> URL {
        guard let payload = decodePlaceholder(page) else {
            throw error("spider 选集标识无效")
        }
        let source = VideoSource(
            name: payload.sourceName,
            apiBase: payload.apiBase, kind: payload.kind)
        return try await resolvePlay(
            source: source, flag: payload.flag,
            id: payload.id)
    }
}

/// TVBox/CatPaw result shapes -> app models. Pure
/// functions (unit-tested): spiders return objects or
/// JSON strings; vod fields follow MacCMS naming
/// (vod_id/vod_name/vod_pic/vod_remarks/vod_play_from/
/// vod_play_url with $$$/#/$ separators), categories
/// are class[{type_id,type_name}], play is
/// {parse,url,header} with url a string or CatPaw's
/// [name,url,name,url] array.
enum SpiderResultParser {
    static func object(from raw: Any) -> [String: Any] {
        if let dict = raw as? [String: Any] { return dict }
        if let text = raw as? String,
           let data = text.data(using: .utf8),
           let parsed = try? JSONSerialization
               .jsonObject(with: data) {
            return object(from: parsed)
        }
        if let list = raw as? [Any] {
            return ["list": list]
        }
        return [:]
    }

    static func string(_ value: Any?) -> String {
        guard let value else { return "" }
        if let text = value as? String { return text }
        if let number = value as? NSNumber,
           CFGetTypeID(number as CFTypeRef)
               == CFBooleanGetTypeID() {
            return number.boolValue ? "1" : "0"
        }
        if let number = value as? NSNumber {
            // 12.0 -> "12", keep real fractions.
            let double = number.doubleValue
            if double == double.rounded()
                && abs(double) < 9.0e15 {
                return String(Int64(double))
            }
            return number.stringValue
        }
        return ""
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let text = value as? String {
            return Int(text)
        }
        return nil
    }

    static func categories(
        from result: [String: Any]) -> [SourceCategory] {
        let raw = (result["class"] as? [Any])
            ?? (result["classes"] as? [Any])
            ?? (result["categories"] as? [Any]) ?? []
        var seen = Set<String>()
        return raw.compactMap { item in
            guard let dict = item as? [String: Any]
            else { return nil }
            let id = string(dict["type_id"] ?? dict["id"]
                            ?? dict["tid"])
            let name = string(dict["type_name"]
                              ?? dict["name"])
            guard !id.isEmpty, !name.isEmpty,
                  !seen.contains(id)
            else { return nil }
            seen.insert(id)
            return SourceCategory(id: id, name: name)
        }
    }

    static func pageCount(from result: [String: Any],
                          fallback: Int) -> Int {
        if let count = int(result["pagecount"]
                           ?? result["pageCount"]
                           ?? result["totalPage"]) {
            return max(count, fallback)
        }
        let list = (result["list"] as? [Any]) ?? []
        return list.count >= 20 ? fallback + 1 : fallback
    }

    static func sites(
        from config: [String: Any]) -> [SpiderSources.Site] {
        // CatPaw /config: {video:{sites:[...]}}; some
        // bundles return {sites:[...]} directly.
        let video = config["video"] as? [String: Any]
        let raw = (video?["sites"] as? [Any])
            ?? (config["sites"] as? [Any]) ?? []
        return raw.compactMap { item in
            guard let dict = item as? [String: Any]
            else { return nil }
            let api = string(dict["api"])
            let name = string(dict["name"])
            // Only in-bundle spider routes; type 4 is
            // push-only in CatPaw and has no browsing.
            guard api.hasPrefix("/"), !name.isEmpty,
                  int(dict["type"]) != 4
            else { return nil }
            var ext: String?
            if let text = dict["ext"] as? String,
               !text.isEmpty {
                ext = text
            } else if let extValue = dict["ext"],
                      !(extValue is NSNull),
                      let data = try? JSONSerialization.data(
                          withJSONObject: extValue) {
                ext = String(data: data, encoding: .utf8)
            }
            return SpiderSources.Site(
                key: string(dict["key"]), name: name,
                api: api, ext: ext)
        }
    }

    static func videos(from result: [String: Any],
                       source: VideoSource)
        -> [SourceVideo] {
        let raw = (result["list"] as? [Any]) ?? []
        var seen = Set<String>()
        return raw.compactMap { item in
            guard let dict = item as? [String: Any]
            else { return nil }
            let video = video(from: dict, source: source,
                              detail: false)
            guard let video, !seen.contains(video.vodID)
            else { return nil }
            seen.insert(video.vodID)
            return video
        }
    }

    static func video(from dict: [String: Any],
                      source: VideoSource,
                      detail: Bool) -> SourceVideo? {
        let id = string(dict["vod_id"] ?? dict["id"])
        let title = string(dict["vod_name"]
                           ?? dict["name"]
                           ?? dict["title"])
        guard !title.isEmpty,
              detail || !id.isEmpty
        else { return nil }
        var lines = lines(from: dict, source: source)
        if lines.isEmpty && !detail {
            // No episodes yet: tokendetail placeholder
            // triggers detail() on tap (existing path).
            lines = [PlayLine(name: "在线播放", episodes: [
                Episode(
                    name: "播放",
                    url: "tokendetail://\(source.kind)/\(id)"),
            ])]
        }
        let year = string(dict["vod_year"]
                          ?? dict["year"])
        let actor = string(dict["vod_actor"])
        let director = string(dict["vod_director"])
        var intro = MacCMSClient.stripHTML(
            string(dict["vod_content"]
                   ?? dict["vod_blurb"]
                   ?? dict["intro"]))
        let credits = [director.isEmpty ? ""
                       : "导演：\(director)",
                       actor.isEmpty ? ""
                       : "演员：\(actor)"]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if !credits.isEmpty {
            intro = intro.isEmpty ? credits
                : credits + "\n" + intro
        }
        return SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: id, title: title,
            poster: string(dict["vod_pic"]
                           ?? dict["pic"]
                           ?? dict["cover"]),
            remarks: string(dict["vod_remarks"]
                            ?? dict["remarks"]
                            ?? dict["vod_sub"]),
            year: year,
            area: string(dict["vod_area"]
                         ?? dict["area"]),
            typeName: string(dict["type_name"]
                             ?? dict["vod_class"]),
            intro: intro, lines: lines,
            sourceKind: source.kind)
    }

    /// vod_play_from/vod_play_url -> lines. Episode ids
    /// that are direct streams stay http; anything else
    /// (opaque id, webpage, push://) becomes a
    /// pb-spider placeholder resolved via play().
    static func lines(from dict: [String: Any],
                      source: VideoSource) -> [PlayLine] {
        let from = string(dict["vod_play_from"])
        let urls = string(dict["vod_play_url"])
        guard !urls.isEmpty else { return [] }
        let names = from.components(separatedBy: "$$$")
        let groups = urls.components(separatedBy: "$$$")
        return groups.enumerated().compactMap {
            index, group in
            let flag = index < names.count
                && !names[index].isEmpty
                ? names[index] : "线路\(index + 1)"
            let episodes = group
                .components(separatedBy: "#")
                .compactMap { part -> Episode? in
                    let pieces = part.components(
                        separatedBy: "$")
                    let name: String
                    let id: String
                    if pieces.count >= 2 {
                        name = pieces[0]
                        // Ids may contain "$" themselves
                        // (signed tokens); keep the rest.
                        id = pieces.dropFirst()
                            .joined(separator: "$")
                    } else {
                        name = "播放"
                        id = part
                    }
                    let trimmed = id.trimmingCharacters(
                        in: .whitespaces)
                    guard !trimmed.isEmpty else { return nil }
                    if isDirectStream(trimmed) {
                        return Episode(
                            name: name.isEmpty
                                ? "播放" : name,
                            url: trimmed)
                    }
                    return Episode(
                        name: name.isEmpty ? "播放" : name,
                        url: SpiderSources.placeholderURL(
                            source: source, flag: flag,
                            id: trimmed))
                }
            guard !episodes.isEmpty else { return nil }
            return PlayLine(name: flag, episodes: episodes)
        }
    }

    static func isDirectStream(_ text: String) -> Bool {
        guard text.hasPrefix("http://")
            || text.hasPrefix("https://"),
              let url = URL(string: text)
        else { return false }
        let path = url.path.lowercased()
        return path.contains(".m3u8")
            || path.contains(".mp4")
            || path.contains(".mkv")
            || path.contains(".flv")
    }

    static func detail(from result: [String: Any],
                       source: VideoSource,
                       fallback: SourceVideo) throws
        -> SourceVideo {
        let raw = (result["list"] as? [Any]) ?? []
        // Prefer the entry matching the requested id,
        // else the first entry carrying play lines.
        var candidate: [String: Any]?
        for item in raw {
            guard let dict = item as? [String: Any]
            else { continue }
            if string(dict["vod_id"] ?? dict["id"])
                == fallback.vodID {
                candidate = dict
                break
            }
            if candidate == nil,
               !string(dict["vod_play_url"]).isEmpty {
                candidate = dict
            }
        }
        if candidate == nil, !raw.isEmpty {
            candidate = raw.first as? [String: Any]
        }
        // Some spiders return the vod dict directly.
        if candidate == nil,
           !string(result["vod_play_url"]).isEmpty {
            candidate = result
        }
        guard let dict = candidate,
              var merged = video(from: dict,
                                 source: source,
                                 detail: true)
        else {
            throw SpiderSources.error(
                "\(source.name) 详情没返回选集")
        }
        // Keep list identity/poster when detail omits it.
        merged.sourceID = fallback.sourceID
        if merged.vodID.isEmpty {
            merged.vodID = fallback.vodID
        }
        if merged.poster.isEmpty {
            merged.poster = fallback.poster
        }
        if merged.intro.isEmpty {
            merged.intro = fallback.intro
        }
        if merged.lines.isEmpty {
            throw SpiderSources.error(
                "\(source.name) 详情没返回播放线路")
        }
        return merged
    }

    /// play result -> first stream URL string.
    /// CatPaw: url is [name,url,name,url]; TVBox:
    /// {parse:0/1,url:"..."}; some return
    /// url:[{name,url}] or a bare string result.
    static func playURL(
        from result: [String: Any]) -> String? {
        func fromValue(_ value: Any?) -> String? {
            if let text = value as? String,
               !text.isEmpty {
                return text
            }
            if let list = value as? [Any] {
                // [name, url, ...] pairs: urls sit at
                // odd indices; also accept plain lists.
                for (index, item) in list.enumerated() {
                    if let text = item as? String,
                       text.hasPrefix("http")
                        || text.hasPrefix("push://") {
                        _ = index
                        return text
                    }
                    if let dict = item as? [String: Any],
                       let found = fromValue(dict["url"]) {
                        return found
                    }
                }
            }
            if let dict = value as? [String: Any] {
                return fromValue(dict["url"])
            }
            return nil
        }
        return fromValue(result["url"])
            ?? fromValue(result["urls"])
            ?? fromValue(result["playUrl"])
    }
}

/// .py spider client: iOS cannot run Python, so the
/// script URL is submitted to the admin server, which
/// downloads + executes it (sandboxed, server side)
/// and returns the spider result.
///
/// Wire protocol (v1), implemented server-side
/// separately at https://admin.cxdbks.cc.cd :
///   POST /api/spider/py
///   {"v":1,
///    "scriptURL":"https://.../xxx.py",
///    "ext":"<site ext string or null>",
///    "action":"home|category|detail|search|play",
///    "args":{...CatPaw args...}}
///   -> 200 {"ok":true,"result":{...TVBox shape...}}
///      result may also be a JSON string (TVBox py
///      spiders return JSON strings) or the bare
///      result object without the ok wrapper.
///   -> {"ok":false,"error":"..."} on failure.
/// The server is expected to cache the script by URL,
/// enforce a timeout/size cap, and map actions to the
/// spider class methods (homeContent/categoryContent/
/// detailContent/searchContent/playerContent).
enum PySpiderClient {
    static let endpoint = URL(
        string: "https://admin.cxdbks.cc.cd/api/py-spider")!

    static func requestBody(ref: SpiderSources.Ref,
                            action: String,
                            args: [String: Any]) -> [String: Any] {
        // Server protocol: {url, action, extend, args}
        // with TVBox arg names (tid/pg/ids/key/flag/id).
        var mapped: [String: Any] = [:]
        switch action {
        case "category":
            mapped["tid"] = args["id"] ?? ""
            mapped["pg"] = String(
                (args["page"] as? Int) ?? 1)
            mapped["filter"] = args["filter"] ?? false
            mapped["extend"] = args["filters"]
                ?? [String: Any]()
        case "detail":
            mapped["ids"] = [args["id"] ?? ""]
        case "search":
            mapped["key"] = args["wd"] ?? ""
            mapped["quick"] = false
            mapped["pg"] = String(
                (args["page"] as? Int) ?? 1)
        case "play":
            mapped["flag"] = args["flag"] ?? ""
            mapped["id"] = args["id"] ?? ""
            mapped["vipFlags"] = [String]()
        default:
            mapped["filter"] = false
        }
        var body: [String: Any] = [
            "url": ref.scriptURL.absoluteString,
            "action": action,
            "args": mapped,
        ]
        if let ext = ref.ext { body["extend"] = ext }
        return body
    }

    static func parseResponse(data: Data,
                              statusCode: Int) throws -> Any {
        guard let json = try? JSONSerialization
            .jsonObject(with: data) else {
            throw SpiderSources.error(
                "py 源服务器返回非 JSON（HTTP \(statusCode)）")
        }
        if let dict = json as? [String: Any] {
            if let ok = dict["ok"] as? Bool {
                if ok {
                    return dict["data"] ?? dict["result"] ?? [:]
                }
                let message = SpiderResultParser.string(
                    dict["error"] ?? dict["message"])
                throw SpiderSources.error(
                    message.isEmpty
                        ? "py 源执行失败（HTTP \(statusCode)）"
                        : "py 源执行失败：\(message)")
            }
            if statusCode != 200 {
                let message = SpiderResultParser.string(
                    dict["error"] ?? dict["message"])
                throw SpiderSources.error(
                    message.isEmpty
                        ? "py 源服务器 HTTP \(statusCode)"
                        : "py 源服务器：\(message)")
            }
        }
        guard statusCode == 200 else {
            throw SpiderSources.error(
                "py 源服务器 HTTP \(statusCode)")
        }
        return json
    }

    static func call(ref: SpiderSources.Ref,
                     action: String,
                     args: [String: Any]) async throws -> Any {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        // Server downloads + runs the script; first run
        // of a source is slower than later cached runs.
        request.timeoutInterval = 60
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("PlayBoxPlus-iOS",
                         forHTTPHeaderField: "X-PlayBox-Client")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: requestBody(
                ref: ref, action: action, args: args))
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared
                .data(for: request)
        } catch {
            throw SpiderSources.error(
                "py 源服务器连不上（admin.cxdbks.cc.cd）：\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 0
        return try parseResponse(data: data,
                                 statusCode: status)
    }
}

/// Runtime download + disk cache for JS spider scripts.
/// Nothing is embedded in the app: scripts (up to
/// 24 MB CatPaw bundles) are fetched on first use,
/// verified against the sibling .md5 when available,
/// and revalidated once per launch (md5 compare or
/// conditional GET); a cached copy is used offline.
enum SpiderScriptCache {
    private final class Checked: @unchecked Sendable {
        private let lock = NSLock()
        private var keys = Set<String>()
        func contains(_ key: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return keys.contains(key)
        }
        func insert(_ key: String) {
            lock.lock(); defer { lock.unlock() }
            keys.insert(key)
        }
    }
    private static let checked = Checked()

    static func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func directory() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base
            .appendingPathComponent("PlayBoxPlus",
                                    isDirectory: true)
            .appendingPathComponent("SpiderCache",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct Meta: Codable {
        var url: String
        var etag: String?
        var lastModified: String?
        var md5: String?
    }

    static func load(ref: SpiderSources.Ref) async throws
        -> String {
        let key = cacheKey(for: ref.scriptURL)
        let dir = directory()
        let scriptFile = dir.appendingPathComponent(
            key + ".js")
        let metaFile = dir.appendingPathComponent(
            key + ".json")
        let cached = try? Data(contentsOf: scriptFile)
        if checked.contains(key), let cached,
           let text = decode(cached) {
            return text
        }

        // 1. md5 revalidation when we know (or can
        //    guess) the md5 URL: explicit fragment wins,
        //    else sibling "<script>.md5" for index.js.
        let md5URL = ref.md5URL
            ?? URL(string: ref.scriptURL.absoluteString
                   + ".md5")
        var expectedMD5: String?
        if let md5URL,
           let remote = await fetchMD5(md5URL) {
            expectedMD5 = remote
            if let cached, md5Hex(cached) == remote,
               let text = decode(cached) {
                checked.insert(key)
                return text
            }
        } else if let cached, ref.md5URL != nil {
            // md5 endpoint unreachable: offline cache.
            if let text = decode(cached) {
                checked.insert(key)
                return text
            }
        }

        // 2. Conditional download.
        let meta = (try? Data(contentsOf: metaFile))
            .flatMap { try? JSONDecoder().decode(
                Meta.self, from: $0) }
        var request = URLRequest(url: ref.scriptURL)
        applyBasicAuth(&request, url: ref.scriptURL)
        request.timeoutInterval = 60
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        if expectedMD5 == nil, cached != nil {
            if let etag = meta?.etag {
                request.setValue(
                    etag, forHTTPHeaderField: "If-None-Match")
            }
            if let modified = meta?.lastModified {
                request.setValue(
                    modified,
                    forHTTPHeaderField: "If-Modified-Since")
            }
        }
        do {
            let (data, response) = try await URLSession
                .shared.data(for: request)
            let http = response as? HTTPURLResponse
            if http?.statusCode == 304, let cached,
               let text = decode(cached) {
                checked.insert(key)
                return text
            }
            guard http?.statusCode == 200 else {
                throw SpiderSources.error(
                    "JS 源下载失败 HTTP \(http?.statusCode ?? 0)：\(ref.scriptURL.absoluteString)")
            }
            guard data.count <= SpiderSources.maxScriptBytes
            else {
                throw SpiderSources.error(
                    "JS 源超过 24MB 上限（\(data.count / 1024 / 1024)MB），未加载")
            }
            if let expectedMD5,
               md5Hex(data) != expectedMD5 {
                throw SpiderSources.error(
                    "JS 源 md5 校验不通过，已拒绝加载（期望 \(expectedMD5)）")
            }
            guard let text = decode(data) else {
                throw SpiderSources.error(
                    "JS 源不是 UTF-8 文本，未加载")
            }
            try? data.write(to: scriptFile,
                            options: .atomic)
            let newMeta = Meta(
                url: ref.scriptURL.absoluteString,
                etag: http?.value(
                    forHTTPHeaderField: "ETag"),
                lastModified: http?.value(
                    forHTTPHeaderField: "Last-Modified"),
                md5: expectedMD5 ?? md5Hex(data))
            if let encoded = try? JSONEncoder()
                .encode(newMeta) {
                try? encoded.write(to: metaFile,
                                   options: .atomic)
            }
            checked.insert(key)
            return text
        } catch {
            // Offline with a cached copy beats failing.
            if let cached, let text = decode(cached),
               (error as NSError).domain != "Spider" {
                checked.insert(key)
                return text
            }
            throw error
        }
    }

    private static func decode(_ data: Data) -> String? {
        var text = String(data: data, encoding: .utf8)
        if text == nil {
            // Some bundles ship with a UTF-8 BOM only;
            // anything else non-UTF8 is rejected above
            // by returning nil here.
            return nil
        }
        if text?.hasPrefix("\u{FEFF}") == true {
            text = String(text!.dropFirst())
        }
        if text?.hasPrefix("#!") == true,
           let newline = text?.firstIndex(of: "\n") {
            text = String(text![newline...])
        }
        return text
    }

    /// Script URLs may carry user:pass@ (private
    /// CatPaw mirrors); URLSession does not reliably
    /// turn that into an Authorization header.
    private static func applyBasicAuth(
        _ request: inout URLRequest, url: URL) {
        guard let user = url.user, !user.isEmpty
        else { return }
        let password = url.password ?? ""
        let decodedUser = user.removingPercentEncoding
            ?? user
        let decodedPassword =
            password.removingPercentEncoding ?? password
        let token = Data(
            "\(decodedUser):\(decodedPassword)".utf8)
            .base64EncodedString()
        request.setValue("Basic \(token)",
                         forHTTPHeaderField: "Authorization")
    }

    private static func fetchMD5(_ url: URL) async
        -> String? {
        var request = URLRequest(url: url)
        applyBasicAuth(&request, url: url)
        request.timeoutInterval = 10
        guard let (data, response) = try? await URLSession
            .shared.data(for: request),
              (response as? HTTPURLResponse)?
                .statusCode == 200,
              data.count <= 4096,
              let text = String(data: data,
                                encoding: .utf8)
        else { return nil }
        // File may be "<md5>", "<md5>  index.js", etc.
        let hex = text.lowercased().filter { $0.isHexDigit }
        guard hex.count >= 32 else { return nil }
        return String(hex.prefix(32))
    }
}

/// JavaScriptCore host for CatPaw/TVBox JS spiders.
///
/// Two script shapes are supported:
/// 1. CatPawOpen bundle (index.js, up to 24 MB): a
///    CommonJS-style bundle exporting `start(config)`
///    and setting `globalThis.websiteBundle`. The host
///    passes a `catServerFactory` that captures the
///    bundle's HTTP handler instead of opening a real
///    socket; actions are then dispatched as synthetic
///    requests (POST /config, POST /spider/<key>/3/home
///    |category|detail|search|play, GET fallback).
/// 2. Single-file spider: defines `__JS_SPIDER__` /
///    `spider` / module.exports with init/home/
///    category/detail/search/play (or the TVBox
///    *Content names), using host `req`/`http`/`fetch`.
///
/// Host surface injected before the script runs (JS
/// prelude below): console, process, Buffer, timers,
/// fetch, sync `req`, http/https clients, require()
/// shims for node builtins (fs backed by a per-script
/// sandbox directory, crypto incl. AES, path, url,
/// events, stream, util, os, querystring, assert,
/// zlib/net/child_process stubs that throw clearly),
/// localStorage, atob/btoa, URL/TextEncoder polyfills
/// when JavaScriptCore lacks them.
///
/// Limits (honest): this is not Node. Bundles needing
/// real sockets (net/tls listen beyond catServerFactory),
/// worker_threads, child_process, native addons or
/// zlib will fail with a clear error. A script stuck
/// in a synchronous infinite loop cannot be interrupted
/// (JavaScriptCore has no public watchdog); async calls
/// time out and the runtime is discarded. Contexts are
/// cached per script (max 2) because re-parsing a
/// 24 MB bundle per action is not viable; all JS for
/// one script runs serially on its own queue, so
/// aggregate search across many bundle sites is
/// sequential inside the bundle.
final class JSSpiderRuntime: @unchecked Sendable {
    static let shared = JSSpiderRuntime()

    private let lock = NSLock()
    private var runtimes: [String: Runtime] = [:]
    private var order: [String] = []

    private init() {}

    func call(ref: SpiderSources.Ref, action: String,
              args: [String: Any]) async throws -> Any {
        let script = try await SpiderScriptCache.load(
            ref: ref)
        let runtime = runtime(for: ref, script: script)
        // First call may download + parse a 24 MB
        // bundle and boot it; later calls are fast.
        let timeout: TimeInterval =
            action == "search" ? 30 : 75
        do {
            return try await runtime.invoke(
                action: action, args: args,
                site: ref.site, ext: ref.ext,
                timeout: timeout)
        } catch {
            // A timed-out / crashed context may be in a
            // bad state; drop it so the next call starts
            // from a fresh context.
            if (error as NSError).code == -408 {
                discard(runtime)
            }
            throw error
        }
    }

    /// Test hook: run an inline script without network
    /// or disk cache.
    static func evaluateForTesting(
        script: String, action: String,
        args: [String: Any] = [:],
        site: String? = nil,
        ext: String? = nil) async throws -> Any {
        let runtime = Runtime(
            key: "test-\(UUID().uuidString)",
            script: script,
            sandboxName: "test")
        return try await runtime.invoke(
            action: action, args: args, site: site,
            ext: ext, timeout: 15)
    }

    private func runtime(for ref: SpiderSources.Ref,
                         script: String) -> Runtime {
        // Bundle sites share one context; single spiders
        // are keyed with their ext (drpy engine + rule).
        let key = (ref.site != nil || ref.ext == nil)
            ? ref.scriptURL.absoluteString
            : ref.scriptURL.absoluteString + "|"
                + (ref.ext ?? "")
        lock.lock(); defer { lock.unlock() }
        if let existing = runtimes[key],
           existing.scriptHash == SpiderScriptCache
               .md5Hex(Data(script.utf8)) {
            order.removeAll { $0 == key }
            order.append(key)
            return existing
        }
        let runtime = Runtime(
            key: key, script: script,
            sandboxName: SpiderScriptCache.cacheKey(
                for: ref.scriptURL))
        runtimes[key] = runtime
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > 2 {
            let evicted = order.removeFirst()
            runtimes[evicted] = nil
        }
        return runtime
    }

    private func discard(_ runtime: Runtime) {
        lock.lock(); defer { lock.unlock() }
        runtimes[runtime.key] = nil
        order.removeAll { $0 == runtime.key }
    }

    // MARK: - One script context

    final class Runtime: @unchecked Sendable {
        let key: String
        let scriptHash: String
        private let script: String
        private let sandboxName: String
        private let queue = DispatchQueue(
            label: "pb.spider.js", qos: .userInitiated)
        private var context: JSContext?
        // Load state, only touched on the JS queue:
        // idle -> loading (callbacks queued) -> ready.
        private var loadState = 0
        private var loadCallbacks: [(String?) -> Void] = []
        private var loadError: String?
        private var lastException: String?

        private let pendingLock = NSLock()
        private var pending:
            [String: (Result<Any, Error>) -> Void] = [:]
        private var timers: [Int: DispatchWorkItem] = [:]
        private var nextTimerID = 1

        init(key: String, script: String,
             sandboxName: String) {
            self.key = key
            self.script = script
            self.sandboxName = sandboxName
            self.scriptHash = SpiderScriptCache.md5Hex(
                Data(script.utf8))
        }

        func invoke(action: String, args: [String: Any],
                    site: String?, ext: String?,
                    timeout: TimeInterval) async throws
            -> Any {
            let token = UUID().uuidString
            let argsJSON = Self.jsonString(args)
            return try await withCheckedThrowingContinuation {
                continuation in
                var resumed = false
                let resumeLock = NSLock()
                let finish: (Result<Any, Error>) -> Void = {
                    result in
                    resumeLock.lock()
                    let already = resumed
                    resumed = true
                    resumeLock.unlock()
                    guard !already else { return }
                    switch result {
                    case .success(let value):
                        continuation.resume(returning: value)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
                pendingLock.lock()
                pending[token] = finish
                pendingLock.unlock()
                queue.async { [weak self] in
                    guard let self else {
                        finish(.failure(SpiderSources.error(
                            "JS 源运行时已释放")))
                        return
                    }
                    self.ensureLoaded(ext: ext) { loadError in
                        // Runs on the JS queue.
                        if let loadError {
                            self.complete(
                                token: token,
                                result: .failure(SpiderSources
                                    .error(loadError)))
                            return
                        }
                        // __pbCall is async; completion
                        // comes back via __pbDone/__pbFail.
                        let call = "__pbCall(\(Self.jsString(token)),"
                            + "\(Self.jsString(action)),"
                            + "\(argsJSON),"
                            + "\(site.map(Self.jsString) ?? "null"),"
                            + "\(ext.map(Self.jsString) ?? "null"))"
                        self.context?.evaluateScript(call)
                        if let exception = self.takeException() {
                            self.complete(
                                token: token,
                                result: .failure(SpiderSources
                                    .error("JS 源出错：\(exception)")))
                        }
                    }
                }
                DispatchQueue.global().asyncAfter(
                    deadline: .now() + timeout) {
                    [weak self] in
                    self?.complete(
                        token: token,
                        result: .failure(SpiderSources.error(
                            "JS 源 \(action) 超时（\(Int(timeout))s）",
                            code: -408)))
                }
            }
        }

        private func complete(
            token: String,
            result: Result<Any, Error>) {
            pendingLock.lock()
            let finish = pending.removeValue(forKey: token)
            pendingLock.unlock()
            finish?(result)
        }

        private func takeException() -> String? {
            defer { lastException = nil }
            if let exception = context?.exception {
                context?.exception = nil
                return exception.toString()
            }
            return lastException
        }

        // MARK: Loading (on JS queue)

        /// Async because boot (spider init / bundle
        /// start) may await fetch/timers, whose
        /// completions re-enter this queue; blocking the
        /// queue on a semaphore would deadlock them.
        /// Completion runs on the JS queue with an error
        /// message or nil.
        private func ensureLoaded(
            ext: String?,
            completion: @escaping (String?) -> Void) {
            if loadState == 2 {
                completion(loadError)
                return
            }
            loadCallbacks.append(completion)
            guard loadState == 0 else { return }
            loadState = 1
            var bootToken: String?
            func finishLoad(_ error: String?) {
                if let bootToken {
                    pendingLock.lock()
                    pending[bootToken] = nil
                    pendingLock.unlock()
                }
                queue.async { [weak self] in
                    guard let self, self.loadState == 1
                    else { return }
                    self.loadState = 2
                    self.loadError = error
                    let callbacks = self.loadCallbacks
                    self.loadCallbacks = []
                    callbacks.forEach { $0(error) }
                }
            }
            guard let context = JSContext() else {
                finishLoad("JavaScriptCore 上下文创建失败")
                return
            }
            self.context = context
            context.name = "PlayBoxSpider"
            context.exceptionHandler = { [weak self] _, value in
                self?.lastException =
                    value?.toString() ?? "unknown JS error"
            }
            installHostFunctions(context)
            context.evaluateScript(Self.prelude)
            if let exception = takeException() {
                finishLoad("JS 宿主初始化失败：\(exception)")
                return
            }
            context.evaluateScript(script)
            if let exception = takeException() {
                finishLoad("JS 源加载失败：\(exception)")
                return
            }
            // Detect shape + init/start (async, awaited
            // through the same token bridge by __pbBoot).
            let token = UUID().uuidString
            bootToken = token
            pendingLock.lock()
            pending[token] = { result in
                switch result {
                case .success:
                    finishLoad(nil)
                case .failure(let error):
                    finishLoad(
                        "JS 源初始化失败：\(error.localizedDescription)")
                }
            }
            pendingLock.unlock()
            context.evaluateScript(
                "__pbBoot(\(Self.jsString(token)),"
                + "\(ext.map(Self.jsString) ?? "null"))")
            if let exception = takeException() {
                pendingLock.lock()
                pending[token] = nil
                pendingLock.unlock()
                finishLoad("JS 源初始化失败：\(exception)")
                return
            }
            DispatchQueue.global().asyncAfter(
                deadline: .now() + 60) {
                finishLoad("JS 源初始化超时（60s）")
            }
        }

        // MARK: Host functions

        private func installHostFunctions(
            _ context: JSContext) {
            let done: @convention(block) (String, String)
                -> Void = { [weak self] token, json in
                let value = (try? JSONSerialization
                    .jsonObject(
                        with: Data(json.utf8))) ?? [:]
                self?.complete(token: token,
                               result: .success(value))
            }
            let fail: @convention(block) (String, String)
                -> Void = { [weak self] token, message in
                self?.complete(
                    token: token,
                    result: .failure(SpiderSources.error(
                        "JS 源出错：\(message)")))
            }
            let log: @convention(block) (String) -> Void = {
                message in
                #if DEBUG
                print("[spider-js] \(message)")
                #endif
            }
            // Synchronous HTTP for req(): blocks the JS
            // queue thread until the response arrives.
            let syncReq: @convention(block) (String)
                -> String = { json in
                Self.performSyncRequest(json: json)
            }
            // Async HTTP for fetch(): completion re-enters
            // the JS queue and resolves the JS promise.
            let asyncReq: @convention(block) (String, String)
                -> Void = { [weak self] id, json in
                DispatchQueue.global(qos: .userInitiated)
                    .async {
                        let result = Self
                            .performSyncRequest(json: json)
                        self?.queue.async { [weak self] in
                            self?.context?.evaluateScript(
                                "__pbFetchDone(\(Self.jsString(id)),"
                                + "\(Self.jsString(result)))")
                        }
                    }
            }
            let timer: @convention(block) (Int, Int) -> Void = {
                [weak self] id, ms in
                guard let self else { return }
                let item = DispatchWorkItem { [weak self] in
                    self?.queue.async { [weak self] in
                        self?.context?.evaluateScript(
                            "__pbTimerFire(\(id))")
                    }
                }
                self.pendingLock.lock()
                self.timers[id] = item
                self.pendingLock.unlock()
                DispatchQueue.global().asyncAfter(
                    deadline: .now()
                        + .milliseconds(max(ms, 0)),
                    execute: item)
            }
            let clearTimer: @convention(block) (Int) -> Void = {
                [weak self] id in
                guard let self else { return }
                self.pendingLock.lock()
                let item = self.timers.removeValue(
                    forKey: id)
                self.pendingLock.unlock()
                item?.cancel()
            }
            let crypto: @convention(block) (String) -> String = {
                json in Self.performCrypto(json: json)
            }
            let fs: @convention(block) (String) -> String = {
                [weak self] json in
                Self.performFS(json: json,
                               sandbox: self?.sandboxName
                                   ?? "default")
            }
            // Set each block individually: nested blocks
            // inside a bridged NSDictionary are not
            // reliably exposed as JS functions.
            context.evaluateScript(
                "globalThis.__pbHost = {};")
            let hostObject = context
                .objectForKeyedSubscript("__pbHost")
            hostObject?.setObject(
                done, forKeyedSubscript: "done" as NSString)
            hostObject?.setObject(
                fail, forKeyedSubscript: "fail" as NSString)
            hostObject?.setObject(
                log, forKeyedSubscript: "log" as NSString)
            hostObject?.setObject(
                syncReq,
                forKeyedSubscript: "syncReq" as NSString)
            hostObject?.setObject(
                asyncReq,
                forKeyedSubscript: "asyncReq" as NSString)
            hostObject?.setObject(
                timer, forKeyedSubscript: "timer" as NSString)
            hostObject?.setObject(
                clearTimer,
                forKeyedSubscript: "clearTimer" as NSString)
            hostObject?.setObject(
                crypto,
                forKeyedSubscript: "crypto" as NSString)
            hostObject?.setObject(
                fs, forKeyedSubscript: "fs" as NSString)
        }

        // MARK: Sync HTTP (req/fetch backend)

        /// Input JSON: {url, method, headers, body,
        /// bodyBase64, timeoutMs}. Output JSON:
        /// {status, headers, content, contentBase64,
        /// url, error}. Redirects follow URLSession
        /// defaults; cookies persist in the shared
        /// URLSession cookie storage per domain.
        static func performSyncRequest(json: String)
            -> String {
            func output(_ dict: [String: Any]) -> String {
                jsonString(dict)
            }
            guard let data = json.data(using: .utf8),
                  let spec = (try? JSONSerialization
                      .jsonObject(with: data))
                      as? [String: Any],
                  let urlText = spec["url"] as? String,
                  let url = URL(string: urlText)
            else {
                return output(["status": 0, "headers": [:],
                               "content": "",
                               "error": "请求地址无效"])
            }
            var request = URLRequest(url: url)
            request.httpMethod =
                (spec["method"] as? String) ?? "GET"
            let timeoutMs = (spec["timeoutMs"] as? NSNumber)?
                .doubleValue ?? 20000
            request.timeoutInterval = min(
                max(timeoutMs / 1000, 1), 60)
            var hasUA = false
            if let headers = spec["headers"]
                as? [String: Any] {
                for (key, value) in headers {
                    let text = SpiderResultParser
                        .string(value)
                    if key.lowercased() == "user-agent" {
                        hasUA = true
                    }
                    request.setValue(text,
                                     forHTTPHeaderField: key)
                }
            }
            if !hasUA {
                request.setValue(
                    "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1",
                    forHTTPHeaderField: "User-Agent")
            }
            if let body = spec["body"] as? String,
               !body.isEmpty {
                request.httpBody = Data(body.utf8)
            } else if let body64 = spec["bodyBase64"]
                as? String,
                      let body = Data(base64Encoded: body64) {
                request.httpBody = body
            }
            let semaphore = DispatchSemaphore(value: 0)
            var result: [String: Any] = [
                "status": 0, "headers": [:],
                "content": "", "error": "请求无响应",
            ]
            let task = URLSession.shared.dataTask(
                with: request) { data, response, error in
                if let error {
                    result = ["status": 0, "headers": [:],
                              "content": "",
                              "error": error
                                  .localizedDescription]
                } else {
                    let http = response as? HTTPURLResponse
                    var headers: [String: String] = [:]
                    for (key, value) in http?
                        .allHeaderFields ?? [:] {
                        headers[String(describing: key)
                            .lowercased()] =
                            String(describing: value)
                    }
                    let body = data ?? Data()
                    result = [
                        "status": http?.statusCode ?? 0,
                        "headers": headers,
                        "content": String(
                            data: body, encoding: .utf8)
                            ?? String(decoding: body,
                                      as: UTF8.self),
                        "contentBase64": body
                            .base64EncodedString(),
                        "url": http?.url?.absoluteString
                            ?? urlText,
                    ]
                }
                semaphore.signal()
            }
            task.resume()
            if semaphore.wait(
                timeout: .now()
                    + request.timeoutInterval + 5)
                == .timedOut {
                task.cancel()
                return output(["status": 0, "headers": [:],
                               "content": "",
                               "error": "请求超时"])
            }
            return output(result)
        }

        // MARK: Crypto backend

        /// {op:hash|hmac|random|aes, ...} -> JSON
        /// {value: hex/base64} or {error}.
        static func performCrypto(json: String) -> String {
            guard let data = json.data(using: .utf8),
                  let spec = (try? JSONSerialization
                      .jsonObject(with: data))
                      as? [String: Any],
                  let op = spec["op"] as? String
            else { return jsonString(["error": "bad spec"]) }
            func bytes(_ key: String) -> Data {
                if let text = spec[key] as? String {
                    return Data(base64Encoded: text) ?? Data()
                }
                return Data()
            }
            switch op {
            case "hash":
                let alg = (spec["alg"] as? String) ?? "md5"
                let input = bytes("dataBase64")
                let digest: Data
                switch alg.lowercased() {
                case "md5":
                    digest = Data(Insecure.MD5.hash(
                        data: input))
                case "sha1":
                    digest = Data(Insecure.SHA1.hash(
                        data: input))
                case "sha256":
                    digest = Data(SHA256.hash(data: input))
                case "sha512":
                    digest = Data(SHA512.hash(data: input))
                default:
                    return jsonString(
                        ["error": "不支持的 hash \(alg)"])
                }
                return jsonString(["value": digest
                    .base64EncodedString()])
            case "hmac":
                let alg = (spec["alg"] as? String) ?? "sha256"
                let key = SymmetricKey(data: bytes("keyBase64"))
                let input = bytes("dataBase64")
                let mac: Data
                switch alg.lowercased() {
                case "sha1":
                    mac = Data(HMAC<Insecure.SHA1>
                        .authenticationCode(
                            for: input, using: key))
                case "sha512":
                    mac = Data(HMAC<SHA512>
                        .authenticationCode(
                            for: input, using: key))
                default:
                    mac = Data(HMAC<SHA256>
                        .authenticationCode(
                            for: input, using: key))
                }
                return jsonString(["value": mac
                    .base64EncodedString()])
            case "random":
                let count = min(max(
                    (spec["count"] as? NSNumber)?.intValue
                        ?? 16, 0), 4096)
                var bytes = Data(count: count)
                if count > 0 {
                    _ = bytes.withUnsafeMutableBytes {
                        SecRandomCopyBytes(
                            kSecRandomDefault, count,
                            $0.baseAddress!)
                    }
                }
                return jsonString(["value": bytes
                    .base64EncodedString()])
            case "aes":
                return performAES(spec: spec, bytes: bytes)
            case "rsa", "sign", "verify", "ecdh",
                 "ecKeyPair", "ecPublicFromPrivate",
                 "rsaPublicFromPrivate", "x509PublicKey":
                return performAsymmetric(
                    op: op, spec: spec, bytes: bytes)
            default:
                return jsonString(
                    ["error": "不支持的 crypto op \(op)"])
            }
        }

        private static func performAES(
            spec: [String: Any],
            bytes: (String) -> Data) -> String {
            let encrypt = (spec["encrypt"] as? Bool) ?? true
            let mode = (spec["mode"] as? String) ?? "cbc"
            let padding = (spec["padding"] as? Bool) ?? true
            let key = bytes("keyBase64")
            let iv = bytes("ivBase64")
            let input = bytes("dataBase64")
            guard [16, 24, 32].contains(key.count) else {
                return jsonString(
                    ["error": "AES key 长度无效"])
            }
            var out = Data(
                count: input.count + kCCBlockSizeAES128)
            var moved = 0
            var options = CCOptions(0)
            if padding {
                options |= CCOptions(kCCOptionPKCS7Padding)
            }
            if mode == "ecb" {
                options |= CCOptions(kCCOptionECBMode)
            }
            let status = out.withUnsafeMutableBytes { outBuf in
                input.withUnsafeBytes { inBuf in
                    key.withUnsafeBytes { keyBuf in
                        iv.withUnsafeBytes { ivBuf in
                            CCCrypt(
                                CCOperation(encrypt
                                    ? kCCEncrypt : kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                options,
                                keyBuf.baseAddress, key.count,
                                mode == "ecb" ? nil
                                    : ivBuf.baseAddress,
                                inBuf.baseAddress, input.count,
                                outBuf.baseAddress, outBuf.count,
                                &moved)
                        }
                    }
                }
            }
            guard status == kCCSuccess else {
                return jsonString(
                    ["error": "AES 失败 \(status)"])
            }
            return jsonString(["value": out.prefix(moved)
                .base64EncodedString()])
        }

        // MARK: Asymmetric crypto backend
        //
        // Key bytes are normalized by the JS prelude:
        // RSA PKCS#1 DER, EC P-256 X9.63. Operations
        // run through the Security framework.

        private static func secKey(
            _ data: Data, keyType: String,
            isPrivate: Bool) -> SecKey? {
            let type: CFString = keyType == "ec"
                ? kSecAttrKeyTypeECSECPrimeRandom
                : kSecAttrKeyTypeRSA
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: type,
                kSecAttrKeyClass as String: isPrivate
                    ? kSecAttrKeyClassPrivate
                    : kSecAttrKeyClassPublic,
            ]
            var error: Unmanaged<CFError>?
            return SecKeyCreateWithData(
                data as CFData, attributes as CFDictionary,
                &error)
        }

        private static func performAsymmetric(
            op: String, spec: [String: Any],
            bytes: (String) -> Data) -> String {
            func fail(_ message: String) -> String {
                jsonString(["error": message])
            }
            func ok(_ data: Data,
                    extra: [String: Any] = [:]) -> String {
                var dict: [String: Any] = [
                    "value": data.base64EncodedString()]
                for (key, value) in extra {
                    dict[key] = value
                }
                return jsonString(dict)
            }
            switch op {
            case "ecKeyPair":
                let attributes: [String: Any] = [
                    kSecAttrKeyType as String:
                        kSecAttrKeyTypeECSECPrimeRandom,
                    kSecAttrKeySizeInBits as String: 256,
                ]
                var error: Unmanaged<CFError>?
                guard let key = SecKeyCreateRandomKey(
                    attributes as CFDictionary, &error),
                      let external = SecKeyCopyExternalRepresentation(
                        key, &error) as Data?
                else { return fail("EC 密钥生成失败") }
                return ok(external)
            case "ecPublicFromPrivate":
                // dataBase64 = 32-byte private scalar.
                // Rebuild X9.63 by importing a synthetic
                // key is not possible without the point,
                // so derive with CryptoKit P256.
                let scalar = bytes("dataBase64")
                guard let priv = try? P256.KeyAgreement
                        .PrivateKey(rawRepresentation: scalar)
                else { return fail("EC 私钥无效") }
                return ok(priv.publicKey.x963Representation)
            case "ecdh":
                guard let priv = secKey(
                        bytes("keyBase64"), keyType: "ec",
                        isPrivate: true),
                      let pub = secKey(
                        bytes("dataBase64"), keyType: "ec",
                        isPrivate: false)
                else { return fail("ECDH 密钥无效") }
                var error: Unmanaged<CFError>?
                guard let secret = SecKeyCopyKeyExchangeResult(
                    priv, .ecdhKeyExchangeStandard, pub,
                    [:] as CFDictionary, &error) as Data?
                else { return fail("ECDH 协商失败") }
                return ok(secret)
            case "rsaPublicFromPrivate":
                guard let priv = secKey(
                        bytes("keyBase64"), keyType: "rsa",
                        isPrivate: true),
                      let pub = SecKeyCopyPublicKey(priv)
                else { return fail("RSA 私钥无效") }
                var error: Unmanaged<CFError>?
                guard let external = SecKeyCopyExternalRepresentation(
                    pub, &error) as Data?
                else { return fail("RSA 公钥导出失败") }
                return ok(external)
            case "x509PublicKey":
                guard let cert = SecCertificateCreateWithData(
                        nil, bytes("dataBase64") as CFData),
                      let pub = SecCertificateCopyKey(cert)
                else { return fail("证书解析失败") }
                var error: Unmanaged<CFError>?
                guard let external = SecKeyCopyExternalRepresentation(
                    pub, &error) as Data?
                else { return fail("证书公钥导出失败") }
                let attrs = SecKeyCopyAttributes(pub)
                    as? [String: Any]
                let type = attrs?[kSecAttrKeyType as String]
                    as? String
                let isEC = type == (kSecAttrKeyTypeECSECPrimeRandom as String)
                return ok(external,
                          extra: ["keyType": isEC ? "ec" : "rsa"])
            case "rsa":
                let mode = (spec["mode"] as? String) ?? ""
                let isPrivate = mode == "privateDecrypt"
                    || mode == "privateEncrypt"
                guard let key = secKey(
                        bytes("keyBase64"), keyType: "rsa",
                        isPrivate: isPrivate)
                else { return fail("RSA 密钥无效") }
                let padding = (spec["padding"] as? NSNumber)?
                    .intValue ?? 1
                let oaepHash = (spec["oaepHash"] as? String)
                    ?? "sha1"
                let algorithm: SecKeyAlgorithm
                switch padding {
                case 3:
                    algorithm = .rsaEncryptionRaw
                case 4:
                    algorithm = oaepHash == "sha256"
                        ? .rsaEncryptionOAEPSHA256
                        : .rsaEncryptionOAEPSHA1
                default:
                    algorithm = .rsaEncryptionPKCS1
                }
                let data = bytes("dataBase64")
                var error: Unmanaged<CFError>?
                let encrypting = mode == "publicEncrypt"
                    || mode == "privateEncrypt"
                let result = encrypting
                    ? SecKeyCreateEncryptedData(
                        key, algorithm, data as CFData,
                        &error)
                    : SecKeyCreateDecryptedData(
                        key, algorithm, data as CFData,
                        &error)
                guard let out = result as Data? else {
                    return fail("RSA \(mode) 失败")
                }
                return ok(out)
            case "sign", "verify":
                let keyType = (spec["keyType"] as? String)
                    ?? "rsa"
                let alg = ((spec["alg"] as? String) ?? "")
                    .lowercased()
                let isPrivate = op == "sign"
                guard let key = secKey(
                        bytes("keyBase64"), keyType: keyType,
                        isPrivate: isPrivate)
                else { return fail("签名密钥无效") }
                let algorithm: SecKeyAlgorithm
                if keyType == "ec" {
                    algorithm = alg.contains("384")
                        ? .ecdsaSignatureMessageX962SHA384
                        : alg.contains("512")
                            ? .ecdsaSignatureMessageX962SHA512
                            : .ecdsaSignatureMessageX962SHA256
                } else {
                    algorithm = alg.contains("384")
                        ? .rsaSignatureMessagePKCS1v15SHA384
                        : alg.contains("512")
                            ? .rsaSignatureMessagePKCS1v15SHA512
                            : alg.contains("sha1")
                                ? .rsaSignatureMessagePKCS1v15SHA1
                                : .rsaSignatureMessagePKCS1v15SHA256
                }
                var error: Unmanaged<CFError>?
                if op == "sign" {
                    guard let signature =
                            SecKeyCreateSignature(
                                key, algorithm,
                                bytes("dataBase64") as CFData,
                                &error) as Data?
                    else { return fail("签名失败") }
                    return ok(signature)
                }
                let valid = SecKeyVerifySignature(
                    key, algorithm,
                    bytes("dataBase64") as CFData,
                    bytes("signatureBase64") as CFData,
                    &error)
                return jsonString(["value": valid])
            default:
                return fail("不支持的 crypto op \(op)")
            }
        }

        // MARK: FS sandbox backend

        /// Per-script sandbox directory; paths are
        /// confined to it (CatPaw JsonDB persistence).
        static func performFS(json: String,
                              sandbox: String) -> String {
            guard let data = json.data(using: .utf8),
                  let spec = (try? JSONSerialization
                      .jsonObject(with: data))
                      as? [String: Any],
                  let op = spec["op"] as? String
            else { return jsonString(["error": "bad spec"]) }
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let root = base
                .appendingPathComponent("PlayBoxPlus",
                                        isDirectory: true)
                .appendingPathComponent("SpiderFS",
                                        isDirectory: true)
                .appendingPathComponent(sandbox,
                                        isDirectory: true)
            try? FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true)
            func resolve(_ raw: String) -> URL? {
                var path = raw
                for prefix in ["/spider/", "spider/"] {
                    if path.hasPrefix(prefix) {
                        path = String(path.dropFirst(
                            prefix.count))
                    }
                }
                if path.hasPrefix("/") {
                    path = String(path.dropFirst())
                }
                let url = root.appendingPathComponent(path)
                    .standardizedFileURL
                guard url.path.hasPrefix(root.path)
                else { return nil }
                return url
            }
            let fm = FileManager.default
            let path = (spec["path"] as? String) ?? ""
            switch op {
            case "exists":
                guard let url = resolve(path)
                else { return jsonString(["value": false]) }
                return jsonString(["value": fm.fileExists(
                    atPath: url.path)])
            case "read":
                guard let url = resolve(path),
                      let data = try? Data(contentsOf: url)
                else {
                    return jsonString(
                        ["error": "ENOENT: \(path)",
                         "code": "ENOENT"])
                }
                return jsonString(["value": data
                    .base64EncodedString()])
            case "write":
                guard let url = resolve(path) else {
                    return jsonString(
                        ["error": "路径越界", "code": "EACCES"])
                }
                let content = (spec["dataBase64"]
                    as? String)
                    .flatMap { Data(base64Encoded: $0) }
                    ?? Data()
                try? fm.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                do {
                    try content.write(to: url,
                                      options: .atomic)
                    return jsonString(["value": true])
                } catch {
                    return jsonString(
                        ["error": error.localizedDescription])
                }
            case "mkdir":
                guard let url = resolve(path) else {
                    return jsonString(["error": "路径越界"])
                }
                try? fm.createDirectory(
                    at: url, withIntermediateDirectories: true)
                return jsonString(["value": true])
            case "readdir":
                guard let url = resolve(path),
                      let names = try? fm.contentsOfDirectory(
                          atPath: url.path)
                else {
                    return jsonString(
                        ["error": "ENOENT: \(path)",
                         "code": "ENOENT"])
                }
                return jsonString(["value": names])
            case "stat":
                guard let url = resolve(path) else {
                    return jsonString(["error": "路径越界"])
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path,
                                    isDirectory: &isDir)
                else {
                    return jsonString(
                        ["error": "ENOENT: \(path)",
                         "code": "ENOENT"])
                }
                let attrs = try? fm.attributesOfItem(
                    atPath: url.path)
                return jsonString(["value": [
                    "isDirectory": isDir.boolValue,
                    "size": (attrs?[.size] as? NSNumber)?
                        .intValue ?? 0,
                    "mtimeMs": ((attrs?[.modificationDate]
                        as? Date)?
                        .timeIntervalSince1970 ?? 0) * 1000,
                ]])
            case "unlink", "rmdir":
                guard let url = resolve(path) else {
                    return jsonString(["error": "路径越界"])
                }
                try? fm.removeItem(at: url)
                return jsonString(["value": true])
            case "rename":
                guard let from = resolve(path),
                      let to = resolve(
                          (spec["to"] as? String) ?? "")
                else { return jsonString(["error": "路径越界"]) }
                try? fm.removeItem(at: to)
                do {
                    try fm.moveItem(at: from, to: to)
                    return jsonString(["value": true])
                } catch {
                    return jsonString(
                        ["error": error.localizedDescription])
                }
            default:
                return jsonString(
                    ["error": "不支持的 fs op \(op)"])
            }
        }

        // MARK: JSON helpers

        static func jsonString(_ value: Any) -> String {
            guard JSONSerialization.isValidJSONObject(value),
                  let data = try? JSONSerialization.data(
                      withJSONObject: value),
                  let text = String(data: data,
                                    encoding: .utf8)
            else { return "{}" }
            return text
        }

        /// Quote a string as a JS string literal.
        static func jsString(_ text: String) -> String {
            jsonString([text])
                .dropFirst().dropLast().description
        }
    }
}

// MARK: - JS host prelude

extension JSSpiderRuntime.Runtime {
    /// Host shim evaluated before every spider /
    /// bundle script. See JSSpiderRuntime docs.
    static let prelude = #"""
// PlayBox+ JS spider host prelude (injected before the
// spider/bundle script). __pbHost is provided by Swift.
(function () {
  var G = globalThis;
  G.global = G; G.self = G; G.window = G;
  var host = G.__pbHost;
  function hostJSON(fn, obj) {
    return JSON.parse(fn(JSON.stringify(obj)));
  }

  // ---- console / process ----
  function fmtArg(a) {
    if (typeof a === 'string') return a;
    try { return JSON.stringify(a); } catch (e) { return String(a); }
  }
  G.console = {
    log: function () { host.log([].map.call(arguments, fmtArg).join(' ')); },
    info: function () { host.log([].map.call(arguments, fmtArg).join(' ')); },
    warn: function () { host.log('WARN ' + [].map.call(arguments, fmtArg).join(' ')); },
    error: function () { host.log('ERROR ' + [].map.call(arguments, fmtArg).join(' ')); },
    debug: function () {},
    trace: function () {},
    dir: function (o) { host.log(fmtArg(o)); },
    time: function () {}, timeEnd: function () {},
    count: function () {}, assert: function () {},
    group: function () {}, groupEnd: function () {},
    table: function () {},
  };
  var processHandlers = {};
  G.process = {
    env: {}, argv: ['node', '/spider/index.js'],
    platform: 'ios', arch: 'arm64', pid: 1,
    version: 'v18.20.0', versions: { node: '18.20.0' },
    cwd: function () { return '/spider'; },
    chdir: function () {},
    nextTick: function (fn) {
      var args = [].slice.call(arguments, 1);
      queueMicrotask(function () { fn.apply(null, args); });
    },
    on: function (ev, fn) {
      (processHandlers[ev] = processHandlers[ev] || []).push(fn);
      return G.process;
    },
    once: function (ev, fn) { return G.process.on(ev, fn); },
    off: function () { return G.process; },
    removeListener: function () { return G.process; },
    emit: function () { return false; },
    exit: function () { throw new Error('process.exit 不支持'); },
    hrtime: (function () {
      function hrtime(prev) {
        var now = Date.now();
        var sec = Math.floor(now / 1000);
        var nano = (now % 1000) * 1e6;
        if (prev) { sec -= prev[0]; nano -= prev[1]; }
        if (nano < 0) { sec -= 1; nano += 1e9; }
        return [sec, nano];
      }
      // Node >=10.7: process.hrtime.bigint() (CatPaw
      // bundle calls it at load; missing = whole JS
      // source fails with "is not a function").
      hrtime.bigint = function () {
        return BigInt(Date.now()) * 1000000n;
      };
      return hrtime;
    })(),
    uptime: function () { return 0; },
    memoryUsage: function () {
      return { rss: 0, heapTotal: 0, heapUsed: 0, external: 0 };
    },
    stdout: { write: function (s) { host.log(String(s)); return true; }, isTTY: false },
    stderr: { write: function (s) { host.log(String(s)); return true; }, isTTY: false },
    stdin: { on: function () {}, resume: function () {}, pause: function () {} },
    title: 'playbox-spider',
    execPath: '/spider/node',
    config: {}, features: {},
    binding: function (name) { throw new Error('process.binding 不支持: ' + name); },
  };
  G.__dirname = '/spider';
  G.__filename = '/spider/index.js';
  G.navigator = {
    userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15',
    platform: 'iPhone', language: 'zh-CN',
  };
  G.location = {
    href: 'http://127.0.0.1:9988/', protocol: 'http:',
    host: '127.0.0.1:9988', hostname: '127.0.0.1', port: '9988',
    pathname: '/', search: '', hash: '', origin: 'http://127.0.0.1:9988',
  };
  function makeStorage() {
    var map = {};
    return {
      getItem: function (k) { return k in map ? map[k] : null; },
      setItem: function (k, v) { map[k] = String(v); },
      removeItem: function (k) { delete map[k]; },
      clear: function () { map = {}; },
      key: function (i) { return Object.keys(map)[i] || null; },
      get length() { return Object.keys(map).length; },
    };
  }
  G.localStorage = makeStorage();
  G.sessionStorage = makeStorage();
  G.document = {
    cookie: '', title: '',
    documentElement: { style: {} }, body: { style: {} }, head: {},
    createElement: function () {
      return { style: {}, children: [], setAttribute: function () {},
        appendChild: function () {}, addEventListener: function () {} };
    },
    querySelector: function () { return null; },
    querySelectorAll: function () { return []; },
    getElementById: function () { return null; },
    addEventListener: function () {}, removeEventListener: function () {},
  };
  if (typeof G.performance === 'undefined') {
    G.performance = { now: function () { return Date.now(); }, timeOrigin: Date.now(), eventLoopUtilization: function () { return { idle: 0, active: 0, utilization: 0 }; } };
  }
  if (typeof G.queueMicrotask === 'undefined') {
    G.queueMicrotask = function (fn) { Promise.resolve().then(fn); };
  }

  // ---- timers ----
  var nextTimer = 1;
  var timers = {};
  G.__pbTimerFire = function (id) {
    var t = timers[id];
    if (!t) return;
    if (!t.repeat) delete timers[id];
    try { t.fn.apply(null, t.args); }
    catch (e) { host.log('timer error: ' + (e && e.stack || e)); }
    if (t.repeat && timers[id]) host.timer(id, t.ms);
  };
  function setTimer(fn, ms, repeat, args) {
    if (typeof fn !== 'function') return 0;
    var id = nextTimer++;
    var delay = Math.max(0, Math.min(Number(ms) || 0, 2147483647));
    timers[id] = { fn: fn, ms: delay, repeat: repeat, args: args };
    host.timer(id, delay);
    var handle = {
      id: id,
      ref: function () { return handle; },
      unref: function () { return handle; },
      hasRef: function () { return true; },
      refresh: function () { return handle; },
      [Symbol.toPrimitive]: function () { return id; },
    };
    return handle;
  }
  G.setTimeout = function (fn, ms) {
    return setTimer(fn, ms, false, [].slice.call(arguments, 2));
  };
  G.setInterval = function (fn, ms) {
    return setTimer(fn, ms, true, [].slice.call(arguments, 2));
  };
  G.setImmediate = function (fn) {
    return setTimer(fn, 0, false, [].slice.call(arguments, 1));
  };
  function clearTimer(handle) {
    var id = handle && typeof handle === 'object' ? handle.id : handle;
    if (timers[id]) { delete timers[id]; host.clearTimer(id); }
  }
  G.clearTimeout = clearTimer;
  G.clearInterval = clearTimer;
  G.clearImmediate = clearTimer;

  // ---- encoding helpers ----
  var B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  function bytesToBase64(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i += 3) {
      var a = bytes[i], b = bytes[i + 1], c = bytes[i + 2];
      out += B64[a >> 2];
      out += B64[((a & 3) << 4) | ((b || 0) >> 4)];
      out += b === undefined ? '=' : B64[((b & 15) << 2) | ((c || 0) >> 6)];
      out += c === undefined ? '=' : B64[c & 63];
    }
    return out;
  }
  function base64ToBytes(text) {
    var clean = String(text).replace(/[^A-Za-z0-9+/=]/g, '');
    var out = [];
    for (var i = 0; i < clean.length; i += 4) {
      var a = B64.indexOf(clean[i]), b = B64.indexOf(clean[i + 1]);
      var c = clean[i + 2] === '=' ? -1 : B64.indexOf(clean[i + 2]);
      var d = clean[i + 3] === '=' ? -1 : B64.indexOf(clean[i + 3]);
      if (a < 0 || b < 0) break;
      out.push((a << 2) | (b >> 4));
      if (c >= 0) out.push(((b & 15) << 4) | (c >> 2));
      if (d >= 0) out.push(((c & 3) << 6) | d);
    }
    return new Uint8Array(out);
  }
  function utf8Encode(text) {
    var str = unescape(encodeURIComponent(String(text)));
    var out = new Uint8Array(str.length);
    for (var i = 0; i < str.length; i++) out[i] = str.charCodeAt(i) & 0xff;
    return out;
  }
  function utf8Decode(bytes) {
    var str = '';
    for (var i = 0; i < bytes.length; i++) str += String.fromCharCode(bytes[i]);
    try { return decodeURIComponent(escape(str)); }
    catch (e) { return str; }
  }
  function hexEncode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      out += ('0' + bytes[i].toString(16)).slice(-2);
    }
    return out;
  }
  function hexDecode(text) {
    var clean = String(text).replace(/[^0-9a-fA-F]/g, '');
    var out = new Uint8Array(Math.floor(clean.length / 2));
    for (var i = 0; i < out.length; i++) {
      out[i] = parseInt(clean.substr(i * 2, 2), 16);
    }
    return out;
  }
  function latin1Decode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }
  function latin1Encode(text) {
    var out = new Uint8Array(String(text).length);
    for (var i = 0; i < out.length; i++) out[i] = String(text).charCodeAt(i) & 0xff;
    return out;
  }
  function bytesFromString(text, enc) {
    switch (String(enc || 'utf8').toLowerCase()) {
      case 'base64': return base64ToBytes(text);
      case 'hex': return hexDecode(text);
      case 'latin1': case 'binary': case 'ascii': return latin1Encode(text);
      case 'utf16le': case 'ucs2': {
        var out = new Uint8Array(String(text).length * 2);
        for (var i = 0; i < String(text).length; i++) {
          var code = String(text).charCodeAt(i);
          out[i * 2] = code & 0xff; out[i * 2 + 1] = code >> 8;
        }
        return out;
      }
      default: return utf8Encode(text);
    }
  }
  function stringFromBytes(bytes, enc) {
    switch (String(enc || 'utf8').toLowerCase()) {
      case 'base64': return bytesToBase64(bytes);
      case 'hex': return hexEncode(bytes);
      case 'latin1': case 'binary': case 'ascii': return latin1Decode(bytes);
      case 'utf16le': case 'ucs2': {
        var out = '';
        for (var i = 0; i + 1 < bytes.length; i += 2) {
          out += String.fromCharCode(bytes[i] | (bytes[i + 1] << 8));
        }
        return out;
      }
      default: return utf8Decode(bytes);
    }
  }
  if (typeof G.structuredClone === 'undefined') {
    G.structuredClone = function clone(value, seen) {
      if (value === null || typeof value !== 'object') {
        return value;
      }
      seen = seen || new Map();
      if (seen.has(value)) return seen.get(value);
      if (value instanceof Date) return new Date(value);
      if (value instanceof RegExp) {
        return new RegExp(value.source, value.flags);
      }
      if (value instanceof Uint8Array) {
        return new Uint8Array(value);
      }
      if (value instanceof ArrayBuffer) {
        return value.slice(0);
      }
      if (value instanceof Map) {
        var map = new Map();
        seen.set(value, map);
        value.forEach(function (v, k) {
          map.set(clone(k, seen), clone(v, seen));
        });
        return map;
      }
      if (value instanceof Set) {
        var set = new Set();
        seen.set(value, set);
        value.forEach(function (v) {
          set.add(clone(v, seen));
        });
        return set;
      }
      var out = Array.isArray(value) ? [] : {};
      seen.set(value, out);
      Object.keys(value).forEach(function (key) {
        out[key] = clone(value[key], seen);
      });
      return out;
    };
  }
  if (typeof G.atob === 'undefined') {
    G.atob = function (s) { return latin1Decode(base64ToBytes(s)); };
  }
  if (typeof G.btoa === 'undefined') {
    G.btoa = function (s) { return bytesToBase64(latin1Encode(s)); };
  }
  if (typeof G.TextEncoder === 'undefined') {
    G.TextEncoder = function () {};
    G.TextEncoder.prototype.encode = function (s) { return utf8Encode(s || ''); };
    G.TextEncoder.prototype.encoding = 'utf-8';
  }
  if (typeof G.TextDecoder === 'undefined') {
    G.TextDecoder = function () {};
    G.TextDecoder.prototype.decode = function (input) {
      if (!input) return '';
      var bytes = input instanceof Uint8Array ? input : new Uint8Array(input);
      return utf8Decode(bytes);
    };
    G.TextDecoder.prototype.encoding = 'utf-8';
  }

  // ---- Buffer ----
  function PbBuffer() {
    var args = arguments;
    var bytes;
    if (args.length === 1 && typeof args[0] === 'number') {
      bytes = new Uint8Array(args[0]);
    } else if (args.length >= 1 && typeof args[0] === 'string') {
      bytes = bytesFromString(args[0], args[1]);
    } else if (args.length >= 1 && args[0] instanceof ArrayBuffer) {
      bytes = new Uint8Array(args[0], args[1] || 0,
        args[2] === undefined ? undefined : args[2]);
    } else if (args.length >= 1 && (Array.isArray(args[0]) ||
        args[0] instanceof Uint8Array)) {
      bytes = new Uint8Array(args[0]);
    } else if (args.length >= 1 && args[0] && args[0].type === 'Buffer' &&
        Array.isArray(args[0].data)) {
      bytes = new Uint8Array(args[0].data);
    } else {
      bytes = new Uint8Array(0);
    }
    var self = Reflect.construct(Uint8Array, [bytes], PbBuffer);
    return self;
  }
  PbBuffer.prototype = Object.create(Uint8Array.prototype);
  PbBuffer.prototype.constructor = PbBuffer;
  Object.setPrototypeOf(PbBuffer, Uint8Array);
  PbBuffer.from = function (value, enc) {
    if (typeof value === 'string') return new PbBuffer(value, enc);
    if (value instanceof ArrayBuffer) return new PbBuffer(value);
    return new PbBuffer(value);
  };
  PbBuffer.alloc = function (size, fill) {
    var buf = new PbBuffer(size);
    if (fill !== undefined) buf.fill(fill);
    return buf;
  };
  PbBuffer.allocUnsafe = function (size) { return new PbBuffer(size); };
  PbBuffer.allocUnsafeSlow = PbBuffer.allocUnsafe;
  PbBuffer.concat = function (list, total) {
    var length = total === undefined
      ? list.reduce(function (n, b) { return n + b.length; }, 0) : total;
    var out = new PbBuffer(length);
    var offset = 0;
    list.forEach(function (b) {
      out.set(b.subarray(0, Math.max(0, length - offset)), offset);
      offset += b.length;
    });
    return out;
  };
  PbBuffer.isBuffer = function (v) { return v instanceof PbBuffer; };
  PbBuffer.isEncoding = function (enc) {
    return ['utf8', 'utf-8', 'base64', 'hex', 'latin1', 'binary',
      'ascii', 'utf16le', 'ucs2'].indexOf(String(enc).toLowerCase()) >= 0;
  };
  PbBuffer.byteLength = function (value, enc) {
    if (typeof value === 'string') return bytesFromString(value, enc).length;
    return value && value.length || 0;
  };
  PbBuffer.compare = function (a, b) {
    var n = Math.min(a.length, b.length);
    for (var i = 0; i < n; i++) if (a[i] !== b[i]) return a[i] < b[i] ? -1 : 1;
    return a.length === b.length ? 0 : (a.length < b.length ? -1 : 1);
  };
  PbBuffer.poolSize = 8192;
  PbBuffer.prototype.toString = function (enc, start, end) {
    var bytes = this.subarray(start || 0,
      end === undefined ? this.length : end);
    return stringFromBytes(bytes, enc || 'utf8');
  };
  PbBuffer.prototype.toJSON = function () {
    return { type: 'Buffer', data: Array.from(this) };
  };
  PbBuffer.prototype.slice = function (start, end) {
    return PbBuffer.from(Uint8Array.prototype.slice.call(this, start, end));
  };
  PbBuffer.prototype.subarray = function (start, end) {
    return PbBuffer.from(Uint8Array.prototype.subarray.call(this, start, end));
  };
  PbBuffer.prototype.write = function (text, offset, enc) {
    if (typeof offset === 'string') { enc = offset; offset = 0; }
    var bytes = bytesFromString(text, enc);
    var n = Math.min(bytes.length, this.length - (offset || 0));
    this.set(bytes.subarray(0, n), offset || 0);
    return n;
  };
  PbBuffer.prototype.copy = function (target, targetStart, sourceStart, sourceEnd) {
    var bytes = this.subarray(sourceStart || 0,
      sourceEnd === undefined ? this.length : sourceEnd);
    var n = Math.min(bytes.length, target.length - (targetStart || 0));
    target.set(bytes.subarray(0, n), targetStart || 0);
    return n;
  };
  PbBuffer.prototype.equals = function (other) {
    return PbBuffer.compare(this, other) === 0;
  };
  PbBuffer.prototype.indexOf = function (value) {
    if (typeof value === 'number') {
      return Uint8Array.prototype.indexOf.call(this, value);
    }
    var needle = typeof value === 'string'
      ? bytesFromString(value) : value;
    outer: for (var i = 0; i + needle.length <= this.length; i++) {
      for (var j = 0; j < needle.length; j++) {
        if (this[i + j] !== needle[j]) continue outer;
      }
      return i;
    }
    return -1;
  };
  PbBuffer.prototype.includes = function (value) {
    return this.indexOf(value) >= 0;
  };
  function readInt(buf, offset, bytes, little, signed) {
    var value = 0;
    for (var i = 0; i < bytes; i++) {
      var idx = little ? offset + i : offset + bytes - 1 - i;
      value += buf[idx] * Math.pow(256, i);
    }
    if (signed && value >= Math.pow(256, bytes) / 2) {
      value -= Math.pow(256, bytes);
    }
    return value;
  }
  function writeInt(buf, value, offset, bytes, little) {
    var v = value < 0 ? value + Math.pow(256, bytes) : value;
    for (var i = 0; i < bytes; i++) {
      var idx = little ? offset + i : offset + bytes - 1 - i;
      buf[idx] = Math.floor(v / Math.pow(256, i)) & 0xff;
    }
    return offset + bytes;
  }
  [[1, 'UInt8', false], [2, 'UInt16BE', false], [2, 'UInt16LE', true],
   [4, 'UInt32BE', false], [4, 'UInt32LE', true],
   [1, 'Int8', false], [2, 'Int16BE', false], [2, 'Int16LE', true],
   [4, 'Int32BE', false], [4, 'Int32LE', true]].forEach(function (spec) {
    var signed = spec[1].indexOf('Int') === 0 && spec[1].indexOf('UInt') !== 0;
    PbBuffer.prototype['read' + spec[1]] = function (offset) {
      return readInt(this, offset || 0, spec[0], spec[2], signed);
    };
    PbBuffer.prototype['write' + spec[1]] = function (value, offset) {
      return writeInt(this, value, offset || 0, spec[0], spec[2]);
    };
  });
  function readBigInt(buf, offset, little, signed) {
    var value = 0n;
    for (var i = 0; i < 8; i++) {
      var idx = little ? offset + 7 - i : offset + i;
      value = (value << 8n) | BigInt(buf[idx]);
    }
    if (signed && value >= (1n << 63n)) value -= (1n << 64n);
    return value;
  }
  function writeBigInt(buf, value, offset, little) {
    var v = BigInt(value) & ((1n << 64n) - 1n);
    for (var i = 0; i < 8; i++) {
      var idx = little ? offset + i : offset + 7 - i;
      buf[idx] = Number(v & 0xffn);
      v >>= 8n;
    }
    return offset + 8;
  }
  [['BigInt64BE', false, true], ['BigInt64LE', true, true],
   ['BigUInt64BE', false, false],
   ['BigUInt64LE', true, false]].forEach(function (spec) {
    PbBuffer.prototype['read' + spec[0]] = function (offset) {
      return readBigInt(this, offset || 0, spec[1], spec[2]);
    };
    PbBuffer.prototype['write' + spec[0]] =
      function (value, offset) {
        return writeBigInt(this, value, offset || 0, spec[1]);
      };
  });
  [['FloatBE', 4, false], ['FloatLE', 4, true],
   ['DoubleBE', 8, false], ['DoubleLE', 8, true]]
    .forEach(function (spec) {
      PbBuffer.prototype['read' + spec[0]] = function (offset) {
        var view = new DataView(this.buffer,
          this.byteOffset, this.byteLength);
        return spec[1] === 4
          ? view.getFloat32(offset || 0, spec[2])
          : view.getFloat64(offset || 0, spec[2]);
      };
      PbBuffer.prototype['write' + spec[0]] =
        function (value, offset) {
          var view = new DataView(this.buffer,
            this.byteOffset, this.byteLength);
          if (spec[1] === 4) {
            view.setFloat32(offset || 0, value, spec[2]);
          } else {
            view.setFloat64(offset || 0, value, spec[2]);
          }
          return (offset || 0) + spec[1];
        };
    });
  PbBuffer.prototype.readUIntBE = function (offset, bytes) {
    return readInt(this, offset, bytes, false, false);
  };
  PbBuffer.prototype.readUIntLE = function (offset, bytes) {
    return readInt(this, offset, bytes, true, false);
  };
  PbBuffer.prototype.readIntBE = function (offset, bytes) {
    return readInt(this, offset, bytes, false, true);
  };
  PbBuffer.prototype.readIntLE = function (offset, bytes) {
    return readInt(this, offset, bytes, true, true);
  };
  PbBuffer.prototype.writeUIntBE = function (value, offset, bytes) {
    return writeInt(this, value, offset, bytes, false);
  };
  PbBuffer.prototype.writeUIntLE = function (value, offset, bytes) {
    return writeInt(this, value, offset, bytes, true);
  };
  PbBuffer.prototype.writeIntBE = function (value, offset, bytes) {
    return writeInt(this, value, offset, bytes, false);
  };
  PbBuffer.prototype.writeIntLE = function (value, offset, bytes) {
    return writeInt(this, value, offset, bytes, true);
  };
  [16, 32, 64].forEach(function (bits) {
    PbBuffer.prototype['swap' + bits] = function () {
      var size = bits / 8;
      for (var i = 0; i + size <= this.length; i += size) {
        for (var j = 0; j < size / 2; j++) {
          var tmp = this[i + j];
          this[i + j] = this[i + size - 1 - j];
          this[i + size - 1 - j] = tmp;
        }
      }
      return this;
    };
  });
  G.Buffer = PbBuffer;

  // ---- URL / URLSearchParams polyfills ----
  function PbURLSearchParams(init) {
    this._pairs = [];
    if (init === undefined || init === null) return;
    if (typeof init === 'string') {
      var text = init.charAt(0) === '?' ? init.slice(1) : init;
      var self = this;
      text.split('&').forEach(function (pair) {
        if (!pair) return;
        var idx = pair.indexOf('=');
        var k = idx < 0 ? pair : pair.slice(0, idx);
        var v = idx < 0 ? '' : pair.slice(idx + 1);
        self._pairs.push([decodeURIComponent(k.replace(/\+/g, ' ')),
          decodeURIComponent(v.replace(/\+/g, ' '))]);
      });
    } else if (Array.isArray(init)) {
      var self2 = this;
      init.forEach(function (pair) {
        self2._pairs.push([String(pair[0]), String(pair[1])]);
      });
    } else if (init instanceof PbURLSearchParams) {
      this._pairs = init._pairs.map(function (p) { return p.slice(); });
    } else if (typeof init === 'object') {
      var self3 = this;
      Object.keys(init).forEach(function (k) {
        self3._pairs.push([k, String(init[k])]);
      });
    }
  }
  PbURLSearchParams.prototype.get = function (k) {
    for (var i = 0; i < this._pairs.length; i++) {
      if (this._pairs[i][0] === k) return this._pairs[i][1];
    }
    return null;
  };
  PbURLSearchParams.prototype.getAll = function (k) {
    return this._pairs.filter(function (p) { return p[0] === k; })
      .map(function (p) { return p[1]; });
  };
  PbURLSearchParams.prototype.has = function (k) {
    return this.get(k) !== null;
  };
  PbURLSearchParams.prototype.set = function (k, v) {
    var found = false;
    this._pairs = this._pairs.filter(function (p) {
      if (p[0] !== k) return true;
      if (found) return false;
      found = true; p[1] = String(v); return true;
    });
    if (!found) this._pairs.push([k, String(v)]);
  };
  PbURLSearchParams.prototype.append = function (k, v) {
    this._pairs.push([k, String(v)]);
  };
  PbURLSearchParams.prototype.delete = function (k) {
    this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
  };
  PbURLSearchParams.prototype.toString = function () {
    return this._pairs.map(function (p) {
      return encodeURIComponent(p[0]) + '=' + encodeURIComponent(p[1]);
    }).join('&');
  };
  PbURLSearchParams.prototype.entries = function () {
    return this._pairs[Symbol.iterator]();
  };
  PbURLSearchParams.prototype.keys = function () {
    return this._pairs.map(function (p) { return p[0]; })[Symbol.iterator]();
  };
  PbURLSearchParams.prototype.values = function () {
    return this._pairs.map(function (p) { return p[1]; })[Symbol.iterator]();
  };
  PbURLSearchParams.prototype.forEach = function (fn, thisArg) {
    var self = this;
    this._pairs.forEach(function (p) {
      fn.call(thisArg, p[1], p[0], self);
    });
  };
  PbURLSearchParams.prototype[Symbol.iterator] =
    PbURLSearchParams.prototype.entries;
  Object.defineProperty(PbURLSearchParams.prototype, 'size', {
    get: function () { return this._pairs.length; },
  });
  if (typeof G.URLSearchParams === 'undefined') {
    G.URLSearchParams = PbURLSearchParams;
  }

  function PbURL(input, base) {
    var text = String(input);
    if (base !== undefined) {
      var baseURL = new PbURL(String(base));
      if (/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(text)) {
        // absolute, keep
      } else if (text.indexOf('//') === 0) {
        text = baseURL.protocol + text;
      } else if (text.charAt(0) === '/') {
        text = baseURL.origin + text;
      } else if (text.charAt(0) === '?') {
        text = baseURL.origin + baseURL.pathname + text;
      } else if (text.charAt(0) === '#') {
        text = baseURL.origin + baseURL.pathname + baseURL.search + text;
      } else if (text === '') {
        text = baseURL.href;
      } else {
        var dir = baseURL.pathname.replace(/[^/]*$/, '');
        text = baseURL.origin + dir + text;
      }
    }
    var match = /^([a-zA-Z][a-zA-Z0-9+.-]*:)(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/
      .exec(text);
    if (!match) throw new TypeError('Invalid URL: ' + text);
    this.protocol = match[1].toLowerCase();
    var authority = match[2] || '';
    this.username = ''; this.password = '';
    var at = authority.lastIndexOf('@');
    if (at >= 0) {
      var userinfo = authority.slice(0, at);
      authority = authority.slice(at + 1);
      var colon = userinfo.indexOf(':');
      this.username = colon < 0 ? userinfo : userinfo.slice(0, colon);
      this.password = colon < 0 ? '' : userinfo.slice(colon + 1);
    }
    var portMatch = /:(\d+)$/.exec(authority);
    this.port = portMatch ? portMatch[1] : '';
    this.hostname = (portMatch
      ? authority.slice(0, authority.length - portMatch[0].length)
      : authority).toLowerCase();
    this.host = this.hostname + (this.port ? ':' + this.port : '');
    this.pathname = match[3] || (authority ? '/' : '');
    // Resolve dot segments.
    if (this.pathname.indexOf('.') >= 0) {
      var parts = [];
      this.pathname.split('/').forEach(function (part) {
        if (part === '..') parts.pop();
        else if (part !== '.') parts.push(part);
      });
      this.pathname = parts.join('/');
      if (this.pathname.charAt(0) !== '/' && authority) {
        this.pathname = '/' + this.pathname;
      }
    }
    this.search = match[4] || '';
    this.hash = match[5] || '';
    this.searchParams = new PbURLSearchParams(this.search);
    this.origin = authority
      ? this.protocol + '//' + this.host : 'null';
  }
  Object.defineProperty(PbURL.prototype, 'href', {
    get: function () {
      var search = this.searchParams.toString();
      return this.protocol +
        (this.host ? '//' +
          (this.username
            ? this.username +
              (this.password ? ':' + this.password : '') + '@'
            : '') + this.host : '') +
        this.pathname +
        (search ? '?' + search : (this.search || '')) +
        this.hash;
    },
    set: function (value) {
      var parsed = new PbURL(String(value));
      Object.assign(this, parsed);
    },
  });
  PbURL.prototype.toString = function () { return this.href; };
  PbURL.prototype.toJSON = function () { return this.href; };
  if (typeof G.URL === 'undefined') G.URL = PbURL;

  // ---- EventEmitter / streams ----
  function EventEmitter() { this._events = {}; this._maxListeners = 0; }
  function eeEvents(self) {
    if (!self._events) self._events = {};
    return self._events;
  }
  EventEmitter.prototype.on = function (ev, fn) {
    var events = eeEvents(this);
    (events[ev] = events[ev] || []).push(fn);
    return this;
  };
  EventEmitter.prototype.addListener = EventEmitter.prototype.on;
  EventEmitter.prototype.once = function (ev, fn) {
    var self = this;
    function wrapper() {
      self.off(ev, wrapper);
      fn.apply(self, arguments);
    }
    wrapper.listener = fn;
    return this.on(ev, wrapper);
  };
  EventEmitter.prototype.off = function (ev, fn) {
    var events = eeEvents(this);
    if (!events[ev]) return this;
    if (!fn) { delete events[ev]; return this; }
    events[ev] = events[ev].filter(function (f) {
      return f !== fn && f.listener !== fn;
    });
    return this;
  };
  EventEmitter.prototype.removeListener = EventEmitter.prototype.off;
  EventEmitter.prototype.removeAllListeners = function (ev) {
    if (ev) delete eeEvents(this)[ev]; else this._events = {};
    return this;
  };
  EventEmitter.prototype.emit = function (ev) {
    var list = (eeEvents(this)[ev] || []).slice();
    if (ev === 'error' && list.length === 0) {
      var err = arguments[1];
      if (err instanceof Error) throw err;
      return false;
    }
    var args = [].slice.call(arguments, 1);
    var self = this;
    list.forEach(function (fn) { fn.apply(self, args); });
    return list.length > 0;
  };
  EventEmitter.prototype.listeners = function (ev) {
    return (eeEvents(this)[ev] || []).slice();
  };
  EventEmitter.prototype.listenerCount = function (ev) {
    return (eeEvents(this)[ev] || []).length;
  };
  EventEmitter.prototype.setMaxListeners = function () { return this; };
  EventEmitter.prototype.getMaxListeners = function () { return 0; };
  EventEmitter.prototype.eventNames = function () {
    return Object.keys(eeEvents(this));
  };
  EventEmitter.prototype.prependListener = function (ev, fn) {
    var events = eeEvents(this);
    (events[ev] = events[ev] || []).unshift(fn);
    return this;
  };
  EventEmitter.prototype.prependOnceListener =
    EventEmitter.prototype.once;
  EventEmitter.defaultMaxListeners = 0;
  EventEmitter.once = function (emitter, ev) {
    return new Promise(function (resolve, reject) {
      emitter.once(ev, function () {
        resolve([].slice.call(arguments));
      });
      if (ev !== 'error') emitter.once('error', reject);
    });
  };

  function inherits(ctor, superCtor) {
    if (!superCtor || !superCtor.prototype) {
      superCtor = EventEmitter;
    }
    ctor.prototype = Object.create(superCtor.prototype);
    ctor.prototype.constructor = ctor;
    ctor.super_ = superCtor;
    Object.setPrototypeOf(ctor, superCtor);
  }
  function makeStreamClass() {
    function Stream() {
      EventEmitter.call(this);
      this.readable = true; this.writable = true;
      this.destroyed = false; this._chunks = [];
      this._ended = false;
    }
    inherits(Stream, EventEmitter);
    Stream.prototype.write = function (chunk, enc, cb) {
      if (typeof enc === 'function') { cb = enc; enc = null; }
      if (chunk !== undefined && chunk !== null) {
        var buf = PbBuffer.isBuffer(chunk) ? chunk
          : chunk instanceof Uint8Array ? PbBuffer.from(chunk)
          : PbBuffer.from(String(chunk), enc);
        this._chunks.push(buf);
        this.emit('data', buf);
        if (this._pipeDest) this._pipeDest.write(buf);
      }
      if (cb) queueMicrotask(cb);
      return true;
    };
    Stream.prototype.end = function (chunk, enc, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = null; }
      if (typeof enc === 'function') { cb = enc; enc = null; }
      if (chunk !== undefined && chunk !== null) this.write(chunk, enc);
      if (!this._ended) {
        this._ended = true;
        this.readable = false; this.writable = false;
        var self = this;
        queueMicrotask(function () {
          self.emit('end');
          self.emit('finish');
          self.emit('close');
          if (self._pipeDest && self._pipeDest.end) {
            self._pipeDest.end();
          }
          if (cb) cb();
        });
      } else if (cb) queueMicrotask(cb);
      return this;
    };
    Stream.prototype.push = function (chunk) {
      if (chunk === null) { this.end(); return false; }
      this.write(chunk);
      return true;
    };
    Stream.prototype.read = function () {
      return this._chunks.length
        ? PbBuffer.concat(this._chunks.splice(0)) : null;
    };
    Stream.prototype.pipe = function (dest) {
      this._pipeDest = dest;
      var self = this;
      this._chunks.forEach(function (chunk) { dest.write(chunk); });
      if (this._ended && dest.end) {
        queueMicrotask(function () { dest.end(); });
      }
      dest.emit && dest.emit('pipe', self);
      return dest;
    };
    Stream.prototype.unpipe = function () {
      this._pipeDest = null; return this;
    };
    Stream.prototype.resume = function () { return this; };
    Stream.prototype.pause = function () { return this; };
    Stream.prototype.setEncoding = function () { return this; };
    Stream.prototype.destroy = function (err) {
      this.destroyed = true;
      if (err) this.emit('error', err);
      this.emit('close');
      return this;
    };
    Stream.prototype[Symbol.asyncIterator] = function () {
      var self = this;
      var queue = this._chunks.slice();
      var done = this._ended;
      var waiters = [];
      this.on('data', function (chunk) {
        if (waiters.length) waiters.shift()({ value: chunk, done: false });
        else queue.push(chunk);
      });
      this.on('end', function () {
        done = true;
        while (waiters.length) {
          waiters.shift()({ value: undefined, done: true });
        }
      });
      return {
        next: function () {
          if (queue.length) {
            return Promise.resolve({ value: queue.shift(), done: false });
          }
          if (done) {
            return Promise.resolve({ value: undefined, done: true });
          }
          return new Promise(function (resolve) { waiters.push(resolve); });
        },
      };
    };
    return Stream;
  }
  var PbStream = makeStreamClass();
  var streamModule = {
    Stream: PbStream, Readable: PbStream, Writable: PbStream,
    Duplex: PbStream, Transform: PbStream, PassThrough: PbStream,
    pipeline: function () {
      var args = [].slice.call(arguments);
      var cb = typeof args[args.length - 1] === 'function'
        ? args.pop() : null;
      for (var i = 0; i + 1 < args.length; i++) {
        args[i].pipe(args[i + 1]);
      }
      if (cb) {
        args[args.length - 1].once('finish', function () { cb(null); });
        args[args.length - 1].once('error', cb);
      }
    },
    finished: function (stream, cb) {
      stream.once('end', function () { cb && cb(null); });
      stream.once('error', function (e) { cb && cb(e); });
    },
    promises: {},
  };

  // ---- HTTP client: fetch / req / http module ----
  function PbHeaders(init) {
    this._map = {};
    if (!init) return;
    if (init instanceof PbHeaders) {
      var self = this;
      init.forEach(function (v, k) { self.set(k, v); });
    } else if (Array.isArray(init)) {
      var self2 = this;
      init.forEach(function (pair) { self2.set(pair[0], pair[1]); });
    } else if (typeof init.forEach === 'function') {
      var self3 = this;
      init.forEach(function (v, k) { self3.set(k, v); });
    } else {
      var self4 = this;
      Object.keys(init).forEach(function (k) { self4.set(k, init[k]); });
    }
  }
  PbHeaders.prototype.get = function (k) {
    var v = this._map[String(k).toLowerCase()];
    return v === undefined ? null : v;
  };
  PbHeaders.prototype.set = function (k, v) {
    this._map[String(k).toLowerCase()] = String(v);
  };
  PbHeaders.prototype.append = function (k, v) {
    var key = String(k).toLowerCase();
    this._map[key] = this._map[key]
      ? this._map[key] + ', ' + v : String(v);
  };
  PbHeaders.prototype.has = function (k) {
    return String(k).toLowerCase() in this._map;
  };
  PbHeaders.prototype.delete = function (k) {
    delete this._map[String(k).toLowerCase()];
  };
  PbHeaders.prototype.forEach = function (fn, thisArg) {
    var self = this;
    Object.keys(this._map).forEach(function (k) {
      fn.call(thisArg, self._map[k], k, self);
    });
  };
  PbHeaders.prototype.entries = function () {
    var self = this;
    return Object.keys(this._map).map(function (k) {
      return [k, self._map[k]];
    })[Symbol.iterator]();
  };
  PbHeaders.prototype.keys = function () {
    return Object.keys(this._map)[Symbol.iterator]();
  };
  PbHeaders.prototype.values = function () {
    var self = this;
    return Object.keys(this._map).map(function (k) {
      return self._map[k];
    })[Symbol.iterator]();
  };
  PbHeaders.prototype[Symbol.iterator] = PbHeaders.prototype.entries;
  if (typeof G.Headers === 'undefined') G.Headers = PbHeaders;

  function PbFormData() { this._pairs = []; }
  PbFormData.prototype.append = function (k, v) {
    this._pairs.push([String(k), v]);
  };
  PbFormData.prototype.set = function (k, v) {
    this.delete(k); this.append(k, v);
  };
  PbFormData.prototype.get = function (k) {
    for (var i = 0; i < this._pairs.length; i++) {
      if (this._pairs[i][0] === k) return this._pairs[i][1];
    }
    return null;
  };
  PbFormData.prototype.getAll = function (k) {
    return this._pairs.filter(function (p) { return p[0] === k; })
      .map(function (p) { return p[1]; });
  };
  PbFormData.prototype.has = function (k) { return this.get(k) !== null; };
  PbFormData.prototype.delete = function (k) {
    this._pairs = this._pairs.filter(function (p) { return p[0] !== k; });
  };
  PbFormData.prototype.entries = function () {
    return this._pairs[Symbol.iterator]();
  };
  PbFormData.prototype.keys = function () {
    return this._pairs.map(function (p) { return p[0]; })[Symbol.iterator]();
  };
  PbFormData.prototype.values = function () {
    return this._pairs.map(function (p) { return p[1]; })[Symbol.iterator]();
  };
  PbFormData.prototype.forEach = function (fn, thisArg) {
    var self = this;
    this._pairs.forEach(function (p) {
      fn.call(thisArg, p[1], p[0], self);
    });
  };
  PbFormData.prototype[Symbol.iterator] = PbFormData.prototype.entries;
  if (typeof G.FormData === 'undefined') G.FormData = PbFormData;

  function PbBlob(parts, options) {
    this.type = (options && options.type) || '';
    var chunks = (parts || []).map(function (part) {
      if (typeof part === 'string') return utf8Encode(part);
      if (part instanceof Uint8Array) return part;
      if (part instanceof ArrayBuffer) return new Uint8Array(part);
      return utf8Encode(String(part));
    });
    this._bytes = PbBuffer.concat(chunks.map(function (c) {
      return PbBuffer.from(c);
    }));
    this.size = this._bytes.length;
  }
  PbBlob.prototype.text = function () {
    return Promise.resolve(utf8Decode(this._bytes));
  };
  PbBlob.prototype.arrayBuffer = function () {
    return Promise.resolve(this._bytes.buffer.slice(
      this._bytes.byteOffset,
      this._bytes.byteOffset + this._bytes.length));
  };
  PbBlob.prototype.slice = function (start, end, type) {
    var blob = new PbBlob([], { type: type || this.type });
    blob._bytes = this._bytes.slice(start || 0, end);
    blob.size = blob._bytes.length;
    return blob;
  };
  if (typeof G.Blob === 'undefined') G.Blob = PbBlob;

  function PbAbortSignal() {
    EventEmitter.call(this);
    this.aborted = false; this.reason = undefined;
  }
  inherits(PbAbortSignal, EventEmitter);
  PbAbortSignal.prototype.addEventListener = function (ev, fn) {
    this.on(ev, fn);
  };
  PbAbortSignal.prototype.removeEventListener = function (ev, fn) {
    this.off(ev, fn);
  };
  PbAbortSignal.prototype.throwIfAborted = function () {
    if (this.aborted) throw this.reason || new Error('AbortError');
  };
  function PbAbortController() { this.signal = new PbAbortSignal(); }
  PbAbortController.prototype.abort = function (reason) {
    this.signal.aborted = true;
    this.signal.reason = reason || new Error('AbortError');
    this.signal.emit('abort');
  };
  if (typeof G.AbortController === 'undefined') {
    G.AbortController = PbAbortController;
    G.AbortSignal = PbAbortSignal;
  }

  function normalizeBody(body, headers) {
    if (body === undefined || body === null) return {};
    if (typeof body === 'string') return { body: body };
    if (body instanceof PbURLSearchParams ||
        (G.URLSearchParams && body instanceof G.URLSearchParams)) {
      if (!headers.get('content-type')) {
        headers.set('content-type',
          'application/x-www-form-urlencoded;charset=UTF-8');
      }
      return { body: body.toString() };
    }
    if (body instanceof PbFormData) {
      // Multipart upload is not supported by the host;
      // urlencoded covers the common spider form posts.
      if (!headers.get('content-type')) {
        headers.set('content-type',
          'application/x-www-form-urlencoded;charset=UTF-8');
      }
      var params = new PbURLSearchParams();
      body.forEach(function (v, k) { params.append(k, String(v)); });
      return { body: params.toString() };
    }
    if (PbBuffer.isBuffer(body) || body instanceof Uint8Array) {
      return { bodyBase64: bytesToBase64(body) };
    }
    if (body instanceof ArrayBuffer) {
      return { bodyBase64: bytesToBase64(new Uint8Array(body)) };
    }
    if (body instanceof PbBlob) {
      return { bodyBase64: bytesToBase64(body._bytes) };
    }
    return { body: String(body) };
  }

  var fetchSeq = 1;
  var fetchPending = {};
  G.__pbFetchDone = function (id, json) {
    var pending = fetchPending[id];
    if (!pending) return;
    delete fetchPending[id];
    var result;
    try { result = JSON.parse(json); }
    catch (e) { pending.reject(e); return; }
    if (result.error) {
      pending.reject(new TypeError('fetch failed: ' + result.error));
    } else {
      pending.resolve(result);
    }
  };
  function hostRequest(spec) {
    return new Promise(function (resolve, reject) {
      var id = 'f' + (fetchSeq++);
      fetchPending[id] = { resolve: resolve, reject: reject };
      host.asyncReq(id, JSON.stringify(spec));
    });
  }
  function makeResponse(result) {
    var headers = new PbHeaders(result.headers || {});
    var bytes = result.contentBase64
      ? base64ToBytes(result.contentBase64)
      : utf8Encode(result.content || '');
    var response = {
      ok: result.status >= 200 && result.status < 300,
      status: result.status,
      statusText: '',
      url: result.url || '',
      headers: headers,
      redirected: false,
      type: 'basic',
      bodyUsed: false,
      text: function () {
        return Promise.resolve(
          result.content !== undefined
            ? result.content : utf8Decode(bytes));
      },
      json: function () {
        return response.text().then(function (text) {
          return JSON.parse(text);
        });
      },
      arrayBuffer: function () {
        return Promise.resolve(bytes.buffer.slice(
          bytes.byteOffset, bytes.byteOffset + bytes.length));
      },
      blob: function () {
        return Promise.resolve(new PbBlob([bytes], {
          type: headers.get('content-type') || '',
        }));
      },
      clone: function () { return makeResponse(result); },
    };
    return response;
  }
  G.fetch = function (input, init) {
    init = init || {};
    var url, method, headers, body;
    if (typeof input === 'string' || input instanceof PbURL ||
        (G.URL && input instanceof G.URL)) {
      url = String(input);
      method = init.method;
      headers = new PbHeaders(init.headers);
      body = init.body;
    } else if (input && typeof input === 'object') {
      url = String(input.url);
      method = init.method || input.method;
      headers = new PbHeaders(init.headers || input.headers);
      body = init.body !== undefined ? init.body : input.body;
    } else {
      return Promise.reject(new TypeError('fetch 地址无效'));
    }
    if (init.signal && init.signal.aborted) {
      return Promise.reject(
        init.signal.reason || new Error('AbortError'));
    }
    var spec = {
      url: url,
      method: String(method || (body ? 'POST' : 'GET')).toUpperCase(),
      headers: {},
      timeoutMs: init.timeout || 20000,
    };
    var normalized = normalizeBody(body, headers);
    if (normalized.body !== undefined) spec.body = normalized.body;
    if (normalized.bodyBase64) spec.bodyBase64 = normalized.bodyBase64;
    headers.forEach(function (v, k) { spec.headers[k] = v; });
    return hostRequest(spec).then(makeResponse);
  };

  // TVBox/CatVod sync req(url, options) ->
  // {content, headers, code}; callback form is async.
  G.req = function (url, options, callback) {
    if (typeof options === 'function') {
      callback = options; options = {};
    }
    options = options || {};
    var headers = new PbHeaders(options.headers || options.header);
    var body = options.data !== undefined ? options.data : options.body;
    if (body !== undefined && body !== null &&
        typeof body === 'object' &&
        !PbBuffer.isBuffer(body) && !(body instanceof Uint8Array)) {
      var contentType = headers.get('content-type') || '';
      if (contentType.indexOf('application/x-www-form-urlencoded') >= 0) {
        var params = new PbURLSearchParams();
        Object.keys(body).forEach(function (k) {
          params.append(k, String(body[k]));
        });
        body = params.toString();
      } else {
        if (!contentType) headers.set('content-type', 'application/json');
        body = JSON.stringify(body);
      }
    }
    var spec = {
      url: String(url),
      method: String(options.method ||
        (body ? 'POST' : 'GET')).toUpperCase(),
      headers: {},
      timeoutMs: options.timeout || 20000,
    };
    var normalized = normalizeBody(body, headers);
    if (normalized.body !== undefined) spec.body = normalized.body;
    if (normalized.bodyBase64) spec.bodyBase64 = normalized.bodyBase64;
    headers.forEach(function (v, k) { spec.headers[k] = v; });
    function shape(result) {
      return {
        content: result.content || '',
        body: result.content || '',
        headers: result.headers || {},
        code: result.status || 0,
        statusCode: result.status || 0,
        url: result.url || String(url),
        error: result.error || null,
      };
    }
    if (callback) {
      hostRequest(spec).then(function (result) {
        callback(result.error ? new Error(result.error) : null,
          shape(result));
      }, function (error) { callback(error); });
      return undefined;
    }
    return shape(hostJSON(host.syncReq, spec));
  };
  // drpy-style request(): async, resolves to content.
  G.request = function (url, options) {
    return new Promise(function (resolve, reject) {
      G.req(url, options || {}, function (error, result) {
        if (error) reject(error);
        else resolve(result.content);
      });
    });
  };
  G.httpGet = function (url, headers) {
    return G.req(url, { headers: headers }).content;
  };
  G.httpPost = function (url, data, headers) {
    return G.req(url, { method: 'POST', data: data,
      headers: headers }).content;
  };
  // CryptoJS-style globals some spiders expect from host.
  function hostHash(alg, text) {
    var result = hostJSON(host.crypto, {
      op: 'hash', alg: alg,
      dataBase64: bytesToBase64(utf8Encode(String(text))),
    });
    if (result.error) throw new Error(result.error);
    return hexEncode(base64ToBytes(result.value));
  }
  G.md5 = function (text) { return hostHash('md5', text); };
  G.sha1 = function (text) { return hostHash('sha1', text); };
  G.sha256 = function (text) { return hostHash('sha256', text); };
  G.sleep = function (ms) {
    return new Promise(function (resolve) {
      G.setTimeout(resolve, ms);
    });
  };

  // XMLHttpRequest (async, fetch-backed).
  function PbXHR() {
    EventEmitter.call(this);
    this.readyState = 0; this.status = 0;
    this.responseText = ''; this.response = '';
    this._headers = {};
  }
  inherits(PbXHR, EventEmitter);
  PbXHR.prototype.open = function (method, url) {
    this._method = method; this._url = url; this.readyState = 1;
  };
  PbXHR.prototype.setRequestHeader = function (k, v) {
    this._headers[k] = v;
  };
  PbXHR.prototype.getResponseHeader = function (k) {
    return this._responseHeaders
      ? this._responseHeaders.get(k) : null;
  };
  PbXHR.prototype.getAllResponseHeaders = function () {
    if (!this._responseHeaders) return '';
    var out = '';
    this._responseHeaders.forEach(function (v, k) {
      out += k + ': ' + v + '\r\n';
    });
    return out;
  };
  PbXHR.prototype.send = function (body) {
    var self = this;
    G.fetch(this._url, {
      method: this._method, headers: this._headers, body: body,
    }).then(function (response) {
      self.status = response.status;
      self._responseHeaders = response.headers;
      return response.text();
    }).then(function (text) {
      self.responseText = text; self.response = text;
      self.readyState = 4;
      if (self.onreadystatechange) self.onreadystatechange();
      if (self.onload) self.onload();
      self.emit('load');
    }).catch(function (error) {
      self.readyState = 4;
      if (self.onerror) self.onerror(error);
      self.emit('error', error);
    });
  };
  PbXHR.prototype.abort = function () {};
  PbXHR.prototype.addEventListener = function (ev, fn) {
    this.on(ev, fn);
  };
  PbXHR.prototype.removeEventListener = function (ev, fn) {
    this.off(ev, fn);
  };
  if (typeof G.XMLHttpRequest === 'undefined') {
    G.XMLHttpRequest = PbXHR;
  }

  // ---- CatPaw fake server + synthetic dispatch ----
  var pbServers = [];
  var pbInject = null;
  function FakeServer(handler) {
    EventEmitter.call(this);
    this._handler = handler || null;
    this.listening = false;
    var self = this;
    this.on('request', function (req, res) {
      if (self._handler) self._handler(req, res);
    });
    pbServers.push(this);
  }
  inherits(FakeServer, EventEmitter);
  FakeServer.prototype.listen = function () {
    var args = [].slice.call(arguments);
    var cb = args.filter(function (a) {
      return typeof a === 'function';
    })[0];
    this.listening = true;
    var self = this;
    queueMicrotask(function () {
      self.emit('listening');
      if (cb) cb();
    });
    return this;
  };
  FakeServer.prototype.address = function () {
    return { port: 9988, address: '127.0.0.1', family: 'IPv4' };
  };
  FakeServer.prototype.close = function (cb) {
    this.listening = false;
    if (cb) queueMicrotask(cb);
    return this;
  };
  FakeServer.prototype.setTimeout = function () { return this; };
  FakeServer.prototype.unref = function () { return this; };
  FakeServer.prototype.ref = function () { return this; };
  // Fastify serverFactory signature: (handler, opts).
  G.catServerFactory = function (handler) {
    return new FakeServer(handler);
  };

  function syntheticRequest(method, path, bodyBytes, headers) {
    var req = new PbStream();
    req.method = method;
    req.url = path;
    req.httpVersion = '1.1';
    req.httpVersionMajor = 1; req.httpVersionMinor = 1;
    req.headers = headers;
    req.rawHeaders = [];
    Object.keys(headers).forEach(function (k) {
      req.rawHeaders.push(k, headers[k]);
    });
    req.socket = {
      remoteAddress: '127.0.0.1', remotePort: 0,
      localAddress: '127.0.0.1', localPort: 9988,
      encrypted: false,
      setTimeout: function () {}, setNoDelay: function () {},
      setKeepAlive: function () {},
      on: function () {}, once: function () {},
      write: function () { return true; }, end: function () {},
      destroy: function () {},
    };
    req.connection = req.socket;
    req.complete = false;
    req.aborted = false;
    var emitted = false;
    function emitBody() {
      if (emitted) return;
      emitted = true;
      queueMicrotask(function () {
        if (bodyBytes && bodyBytes.length) req.emit('data', PbBuffer.from(bodyBytes));
        req.complete = true;
        req.emit('end');
      });
    }
    var originalOn = req.on.bind(req);
    req.on = function (ev, fn) {
      originalOn(ev, fn);
      if (ev === 'data' || ev === 'end' || ev === 'readable') {
        emitBody();
      }
      return req;
    };
    req.addListener = req.on;
    var originalPipe = req.pipe.bind(req);
    req.pipe = function (dest) {
      var result = originalPipe(dest);
      emitBody();
      return result;
    };
    req.resume = function () { emitBody(); return req; };
    req.read = function () {
      emitBody();
      return bodyBytes && bodyBytes.length ? PbBuffer.from(bodyBytes) : null;
    };
    return req;
  }
  function syntheticResponse(onEnd) {
    var res = new EventEmitter();
    res.statusCode = 200;
    res.statusMessage = '';
    res.headersSent = false;
    res.writableEnded = false;
    res.finished = false;
    var headers = {};
    var chunks = [];
    res.setHeader = function (k, v) {
      headers[String(k).toLowerCase()] = v;
      return res;
    };
    res.getHeader = function (k) {
      return headers[String(k).toLowerCase()];
    };
    res.getHeaders = function () { return headers; };
    res.getHeaderNames = function () { return Object.keys(headers); };
    res.hasHeader = function (k) {
      return String(k).toLowerCase() in headers;
    };
    res.removeHeader = function (k) {
      delete headers[String(k).toLowerCase()];
    };
    res.writeHead = function (status, a, b) {
      res.statusCode = status;
      var hdrs = typeof a === 'object' ? a : b;
      if (hdrs) {
        Object.keys(hdrs).forEach(function (k) {
          res.setHeader(k, hdrs[k]);
        });
      }
      res.headersSent = true;
      return res;
    };
    res.write = function (chunk, enc, cb) {
      if (typeof enc === 'function') { cb = enc; }
      if (chunk !== undefined && chunk !== null) {
        chunks.push(PbBuffer.isBuffer(chunk) ? chunk
          : chunk instanceof Uint8Array ? PbBuffer.from(chunk)
          : PbBuffer.from(String(chunk),
              typeof enc === 'string' ? enc : undefined));
      }
      res.headersSent = true;
      if (cb) queueMicrotask(cb);
      return true;
    };
    res.end = function (chunk, enc, cb) {
      if (typeof chunk === 'function') { cb = chunk; chunk = null; }
      if (typeof enc === 'function') { cb = enc; enc = null; }
      if (chunk !== undefined && chunk !== null) {
        res.write(chunk, enc);
      }
      if (!res.writableEnded) {
        res.writableEnded = true;
        res.finished = true;
        res.headersSent = true;
        var rawBody = PbBuffer.concat(chunks);
        var body = rawBody.toString('utf8');
        queueMicrotask(function () {
          res.emit('finish');
          res.emit('close');
          onEnd({
            status: res.statusCode, headers: headers, body: body,
            bodyBase64: bytesToBase64(rawBody),
          });
          if (cb) cb();
        });
      }
      return res;
    };
    res.flushHeaders = function () { res.headersSent = true; };
    res.cork = function () {};
    res.uncork = function () {};
    res.setTimeout = function () { return res; };
    res.socket = {
      write: function () { return true; }, end: function () {},
      on: function () {}, once: function () {},
      setTimeout: function () {}, destroy: function () {},
    };
    res.connection = res.socket;
    return res;
  }
  // Raw HTTP dispatch for the CatPaw 配置中心 local
  // server: any method/path/headers/body bytes go to
  // the bundle handler, response bytes come back.
  function dispatchRaw(method, path, headers, bodyBytes) {
    if (pbInject) {
      var payload = undefined;
      var text = bodyBytes && bodyBytes.length
        ? stringFromBytes(bodyBytes, 'utf8') : '';
      if (text) {
        try { payload = JSON.parse(text); }
        catch (e) { payload = text; }
      }
      return Promise.resolve(pbInject({
        method: method, url: path,
        payload: payload,
        headers: headers || {},
      })).then(function (result) {
        var body = typeof result.body === 'string'
          ? result.body
          : result.body === undefined || result.body === null
            ? '' : JSON.stringify(result.body);
        return {
          status: result.statusCode || result.status || 200,
          headers: result.headers || {},
          body: body,
          bodyBase64: bytesToBase64(utf8Encode(body)),
        };
      });
    }
    var server = null;
    for (var i = pbServers.length - 1; i >= 0; i--) {
      if (pbServers[i]._handler) { server = pbServers[i]; break; }
    }
    if (!server) {
      return Promise.reject(new Error(
        'CatPaw bundle 未注册 HTTP handler' +
        '（catServerFactory 未被调用，无法分发 ' + path + '）'));
    }
    headers = headers || {};
    if (!headers.host) headers.host = '127.0.0.1:9988';
    if (bodyBytes && bodyBytes.length &&
        !headers['content-length']) {
      headers['content-length'] = String(bodyBytes.length);
    }
    return new Promise(function (resolve, reject) {
      var req = syntheticRequest(method, path, bodyBytes, headers);
      var res = syntheticResponse(resolve);
      req.res = res; res.req = req;
      try {
        var returned = server._handler(req, res);
        if (returned && typeof returned.catch === 'function') {
          returned.catch(reject);
        }
      } catch (e) { reject(e); }
    });
  }

  function dispatchHTTP(method, path, bodyObject) {
    var bodyText = bodyObject === undefined
      ? '' : JSON.stringify(bodyObject);
    var headers = {
      host: '127.0.0.1:9988',
      'user-agent': 'PlayBoxPlus-iOS',
      accept: 'application/json',
    };
    if (bodyText) headers['content-type'] = 'application/json';
    return dispatchRaw(method, path, headers,
      bodyText ? utf8Encode(bodyText) : null);
  }

  // ---- node builtin shims ----
  function fsCall(spec) {
    var result = hostJSON(host.fs, spec);
    if (result.error) {
      var error = new Error(result.error);
      error.code = result.code || 'EIO';
      throw error;
    }
    return result.value;
  }
  function fsAsync(fn) {
    return function () {
      var args = [].slice.call(arguments);
      var cb = args.pop();
      G.setTimeout(function () {
        try { cb(null, fn.apply(null, args)); }
        catch (e) { cb(e); }
      }, 0);
    };
  }
  var fsModule = {
    existsSync: function (p) {
      return hostJSON(host.fs, { op: 'exists', path: String(p) }).value;
    },
    readFileSync: function (p, enc) {
      var value = fsCall({ op: 'read', path: String(p) });
      var bytes = base64ToBytes(value);
      return enc ? stringFromBytes(bytes,
        typeof enc === 'string' ? enc : enc.encoding)
        : PbBuffer.from(bytes);
    },
    writeFileSync: function (p, data) {
      var bytes = typeof data === 'string'
        ? utf8Encode(data) : data;
      fsCall({ op: 'write', path: String(p),
        dataBase64: bytesToBase64(bytes) });
    },
    appendFileSync: function (p, data) {
      var existing = '';
      try { existing = fsModule.readFileSync(p, 'utf8'); } catch (e) {}
      fsModule.writeFileSync(p, existing + String(data));
    },
    mkdirSync: function (p) {
      fsCall({ op: 'mkdir', path: String(p) });
    },
    readdirSync: function (p) {
      return fsCall({ op: 'readdir', path: String(p) });
    },
    statSync: function (p) {
      var value = fsCall({ op: 'stat', path: String(p) });
      return {
        size: value.size,
        mtime: new Date(value.mtimeMs),
        mtimeMs: value.mtimeMs,
        isDirectory: function () { return value.isDirectory; },
        isFile: function () { return !value.isDirectory; },
        isSymbolicLink: function () { return false; },
      };
    },
    lstatSync: null,
    unlinkSync: function (p) {
      fsCall({ op: 'unlink', path: String(p) });
    },
    rmdirSync: function (p) {
      fsCall({ op: 'rmdir', path: String(p) });
    },
    rmSync: function (p) {
      fsCall({ op: 'unlink', path: String(p) });
    },
    renameSync: function (from, to) {
      fsCall({ op: 'rename', path: String(from), to: String(to) });
    },
    copyFileSync: function (from, to) {
      fsModule.writeFileSync(to, fsModule.readFileSync(from));
    },
    accessSync: function (p) {
      if (!fsModule.existsSync(p)) {
        var error = new Error('ENOENT: ' + p);
        error.code = 'ENOENT';
        throw error;
      }
    },
    realpathSync: function (p) { return String(p); },
    createReadStream: function (p) {
      var stream = new PbStream();
      G.setTimeout(function () {
        try { stream.end(fsModule.readFileSync(p)); }
        catch (e) { stream.emit('error', e); }
      }, 0);
      return stream;
    },
    createWriteStream: function (p) {
      var stream = new PbStream();
      var originalEnd = stream.end.bind(stream);
      stream.end = function (chunk, enc, cb) {
        var result = originalEnd(chunk, enc, cb);
        try {
          fsModule.writeFileSync(p,
            PbBuffer.concat(stream._chunks));
        } catch (e) { stream.emit('error', e); }
        return result;
      };
      return stream;
    },
    constants: { F_OK: 0, R_OK: 4, W_OK: 2, X_OK: 1 },
    watch: function () {
      return { close: function () {}, on: function () {} };
    },
  };
  fsModule.lstatSync = fsModule.statSync;
  ['readFile', 'writeFile', 'mkdir', 'readdir', 'stat', 'lstat',
   'unlink', 'rmdir', 'rm', 'rename', 'access', 'appendFile',
   'copyFile', 'realpath'].forEach(
    function (name) {
      fsModule[name] = fsAsync(fsModule[name + 'Sync']);
    });
  fsModule.exists = function (p, cb) {
    G.setTimeout(function () { cb(fsModule.existsSync(p)); }, 0);
  };
  fsModule.promises = {};
  ['readFile', 'writeFile', 'mkdir', 'readdir', 'stat', 'lstat',
   'unlink', 'rmdir', 'rm', 'rename', 'access', 'appendFile',
   'copyFile', 'realpath'].forEach(function (name) {
    fsModule.promises[name] = function () {
      var args = arguments;
      return Promise.resolve().then(function () {
        return fsModule[name + 'Sync'].apply(null, args);
      });
    };
  });

  var pathModule = {
    sep: '/', delimiter: ':',
    normalize: function (p) {
      var absolute = String(p).charAt(0) === '/';
      var parts = [];
      String(p).split('/').forEach(function (part) {
        if (part === '..') parts.pop();
        else if (part && part !== '.') parts.push(part);
      });
      return (absolute ? '/' : '') + parts.join('/') ||
        (absolute ? '/' : '.');
    },
    join: function () {
      return pathModule.normalize(
        [].slice.call(arguments).filter(Boolean).join('/'));
    },
    resolve: function () {
      var parts = [].slice.call(arguments).filter(Boolean);
      var joined = parts.join('/');
      if (joined.charAt(0) !== '/') joined = '/spider/' + joined;
      return pathModule.normalize(joined);
    },
    dirname: function (p) {
      var text = String(p).replace(/\/+$/, '');
      var idx = text.lastIndexOf('/');
      return idx < 0 ? '.' : (idx === 0 ? '/' : text.slice(0, idx));
    },
    basename: function (p, ext) {
      var base = String(p).replace(/\/+$/, '').split('/').pop();
      if (ext && base.slice(-ext.length) === ext) {
        base = base.slice(0, -ext.length);
      }
      return base;
    },
    extname: function (p) {
      var base = pathModule.basename(p);
      var idx = base.lastIndexOf('.');
      return idx <= 0 ? '' : base.slice(idx);
    },
    isAbsolute: function (p) { return String(p).charAt(0) === '/'; },
    relative: function (from, to) {
      var a = pathModule.resolve(from).split('/').filter(Boolean);
      var b = pathModule.resolve(to).split('/').filter(Boolean);
      var i = 0;
      while (i < a.length && i < b.length && a[i] === b[i]) i++;
      var parts = [];
      for (var j = i; j < a.length; j++) parts.push('..');
      return parts.concat(b.slice(i)).join('/');
    },
    parse: function (p) {
      var dir = pathModule.dirname(p);
      var base = pathModule.basename(p);
      var ext = pathModule.extname(p);
      return {
        root: String(p).charAt(0) === '/' ? '/' : '',
        dir: dir, base: base, ext: ext,
        name: ext ? base.slice(0, -ext.length) : base,
      };
    },
    format: function (obj) {
      return (obj.dir ? obj.dir + '/' : '') +
        (obj.base || ((obj.name || '') + (obj.ext || '')));
    },
  };
  pathModule.posix = pathModule;
  pathModule.win32 = pathModule;

  function cryptoCall(spec) {
    var result = hostJSON(host.crypto, spec);
    if (result.error) throw new Error(result.error);
    return base64ToBytes(result.value);
  }
  // ---- asymmetric keys (RSA / EC P-256) ----
  // KeyObject carries normalized key bytes: RSA in
  // PKCS#1 DER, EC in X9.63 (04||X||Y[||priv]).
  // Swift backend does the actual operations.
  function asn1Read(bytes, offset) {
    var tag = bytes[offset];
    var lenByte = bytes[offset + 1];
    var header = 2;
    var length = lenByte;
    if (lenByte & 0x80) {
      var count = lenByte & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = length * 256 + bytes[offset + 2 + i];
      }
      header = 2 + count;
    }
    return { tag: tag, start: offset + header,
      length: length, end: offset + header + length,
      total: header + length };
  }
  function asn1Children(bytes, node) {
    var children = [];
    var offset = node.start;
    while (offset < node.end) {
      var child = asn1Read(bytes, offset);
      children.push(child);
      offset += child.total;
    }
    return children;
  }
  function asn1OID(bytes, node) {
    var parts = [Math.floor(bytes[node.start] / 40),
      bytes[node.start] % 40];
    var value = 0;
    for (var i = node.start + 1; i < node.end; i++) {
      value = value * 128 + (bytes[i] & 0x7f);
      if (!(bytes[i] & 0x80)) {
        parts.push(value); value = 0;
      }
    }
    return parts.join('.');
  }
  function derLength(length) {
    if (length < 128) return [length];
    var bytes = [];
    while (length > 0) {
      bytes.unshift(length & 0xff);
      length = Math.floor(length / 256);
    }
    return [0x80 | bytes.length].concat(bytes);
  }
  function derWrap(tag, content) {
    return PbBuffer.from([tag].concat(
      derLength(content.length),
      Array.prototype.slice.call(content)));
  }
  var OID_RSA = '1.2.840.113549.1.1.1';
  var OID_EC = '1.2.840.10045.2.1';
  var OID_P256 = '1.2.840.10045.3.1.7';
  function oidBytes(oid) {
    var parts = oid.split('.').map(Number);
    var bytes = [parts[0] * 40 + parts[1]];
    for (var i = 2; i < parts.length; i++) {
      var value = parts[i];
      var encoded = [value & 0x7f];
      value = Math.floor(value / 128);
      while (value > 0) {
        encoded.unshift(0x80 | (value & 0x7f));
        value = Math.floor(value / 128);
      }
      bytes = bytes.concat(encoded);
    }
    return derWrap(0x06, bytes);
  }
  function algIdDER(keyType) {
    if (keyType === 'ec') {
      return derWrap(0x30, PbBuffer.concat([
        oidBytes(OID_EC), oidBytes(OID_P256)]));
    }
    return derWrap(0x30, PbBuffer.concat([
      oidBytes(OID_RSA),
      PbBuffer.from([0x05, 0x00])]));
  }
  function pemToDER(text) {
    var match = /-----BEGIN ([^-]+)-----([\s\S]*?)-----END/.exec(text);
    if (!match) return null;
    return { label: match[1].trim(),
      der: base64ToBytes(match[2].replace(/\s/g, '')) };
  }
  function derToPEM(label, der) {
    var b64 = bytesToBase64(der);
    var lines = b64.match(/.{1,64}/g) || [];
    return '-----BEGIN ' + label + '-----\n' +
      lines.join('\n') + '\n-----END ' + label + '-----\n';
  }
  function rsaModulusBits(der, isPrivate) {
    try {
      var seq = asn1Read(der, 0);
      var children = asn1Children(der, seq);
      var modulus = children[isPrivate ? 1 : 0];
      var length = modulus.length;
      if (der[modulus.start] === 0) length -= 1;
      return length * 8;
    } catch (e) { return 2048; }
  }
  function makeKeyObject(kind, keyType, der) {
    var obj = {
      __pbKey: true,
      type: kind,
      asymmetricKeyType: keyType,
      asymmetricKeyDetails: keyType === 'rsa'
        ? { modulusLength: rsaModulusBits(
            der, kind === 'private') }
        : { namedCurve: 'prime256v1' },
      _der: PbBuffer.from(der),
      export: function (options) {
        options = options || {};
        var type = options.type ||
          (kind === 'private' ? 'pkcs8' : 'spki');
        var format = options.format || 'pem';
        var out;
        if (type === 'spki') {
          var point = kind === 'private' && keyType === 'ec'
            ? der.slice(0, 65) : der;
          var bitString = derWrap(0x03,
            PbBuffer.concat([PbBuffer.from([0]), point]));
          out = derWrap(0x30, PbBuffer.concat([
            algIdDER(keyType), bitString]));
        } else if (type === 'pkcs8') {
          var inner = der;
          if (keyType === 'ec') {
            var priv = der.slice(65);
            var pubBits = derWrap(0xa1, derWrap(0x03,
              PbBuffer.concat([PbBuffer.from([0]),
                der.slice(0, 65)])));
            inner = derWrap(0x30, PbBuffer.concat([
              PbBuffer.from([0x02, 0x01, 0x01]),
              derWrap(0x04, priv), pubBits]));
          }
          out = derWrap(0x30, PbBuffer.concat([
            PbBuffer.from([0x02, 0x01, 0x00]),
            algIdDER(keyType), derWrap(0x04, inner)]));
        } else {
          out = der;
        }
        if (format === 'der') return PbBuffer.from(out);
        var label = type === 'spki' ? 'PUBLIC KEY'
          : type === 'pkcs8' ? 'PRIVATE KEY'
          : kind === 'private'
            ? (keyType === 'rsa'
              ? 'RSA PRIVATE KEY' : 'EC PRIVATE KEY')
            : 'RSA PUBLIC KEY';
        return derToPEM(label, out);
      },
    };
    return obj;
  }
  function parseKeyInput(input, kind) {
    if (input && input.__pbKey) return input;
    var options = {};
    var key = input;
    if (input && typeof input === 'object' &&
        !(input instanceof Uint8Array) &&
        input.key !== undefined) {
      options = input;
      key = input.key;
    }
    if (key && key.__pbKey) return key;
    var der = null;
    var label = '';
    if (typeof key === 'string') {
      var pem = pemToDER(key);
      if (pem) { der = pem.der; label = pem.label; }
      else der = base64ToBytes(key.replace(/\s/g, ''));
    } else if (key instanceof Uint8Array) {
      der = key;
      var asText = stringFromBytes(key, 'utf8');
      var pem2 = pemToDER(asText);
      if (pem2) { der = pem2.der; label = pem2.label; }
    }
    if (!der || !der.length) {
      throw new Error('无法解析密钥');
    }
    var format = options.format ||
      (label === 'PRIVATE KEY' ? 'pkcs8'
        : label === 'PUBLIC KEY' ? 'spki'
        : label.indexOf('RSA') === 0 ? 'pkcs1'
        : label === 'EC PRIVATE KEY' ? 'sec1' : '');
    var seq = asn1Read(der, 0);
    var children = asn1Children(der, seq);
    if (format === 'pkcs8' || (kind === 'private' &&
        children.length >= 3 &&
        children[1].tag === 0x30)) {
      var algChildren = asn1Children(der, children[1]);
      var oid = asn1OID(der, algChildren[0]);
      var inner = der.slice(children[2].start,
        children[2].end);
      if (oid === OID_EC) {
        return makeKeyObject(kind, 'ec',
          ecPrivateToX963(inner));
      }
      return makeKeyObject(kind, 'rsa', inner);
    }
    if (format === 'spki' || (kind === 'public' &&
        children.length === 2 &&
        children[0].tag === 0x30 &&
        children[1].tag === 0x03)) {
      var alg2 = asn1Children(der, children[0]);
      var oid2 = asn1OID(der, alg2[0]);
      var bitContent = der.slice(children[1].start + 1,
        children[1].end);
      return makeKeyObject(kind,
        oid2 === OID_EC ? 'ec' : 'rsa', bitContent);
    }
    if (format === 'sec1') {
      return makeKeyObject(kind, 'ec',
        ecPrivateToX963(der));
    }
    // Raw PKCS#1 (RSA) or X9.63 point (EC).
    if (der[0] === 0x04 && (der.length === 65 ||
        der.length === 97)) {
      return makeKeyObject(kind, 'ec', der);
    }
    return makeKeyObject(kind, 'rsa', der);
  }
  function ecPrivateToX963(sec1) {
    var seq = asn1Read(sec1, 0);
    var children = asn1Children(sec1, seq);
    var priv = sec1.slice(children[1].start,
      children[1].end);
    var pub = null;
    for (var i = 2; i < children.length; i++) {
      if (children[i].tag === 0xa1) {
        var bits = asn1Read(sec1, children[i].start);
        pub = sec1.slice(bits.start + 1, bits.end);
      }
    }
    if (!pub) {
      // Derive the public point via the backend.
      var result = hostJSON(host.crypto, {
        op: 'ecPublicFromPrivate',
        dataBase64: bytesToBase64(priv),
      });
      if (result.error) throw new Error(result.error);
      pub = base64ToBytes(result.value);
    }
    return PbBuffer.concat([pub, priv]);
  }
  function keyOpSpec(options, kind) {
    var keyObject = parseKeyInput(
      options && options.key !== undefined
        ? options : options,
      kind);
    return { keyObject: keyObject,
      padding: options && options.padding,
      oaepHash: options && options.oaepHash };
  }
  function rsaOperation(mode, options, data) {
    var kind = (mode === 'publicEncrypt' ||
      mode === 'publicDecrypt') ? 'public' : 'private';
    var spec = keyOpSpec(options, kind);
    var bytes = typeof data === 'string'
      ? utf8Encode(data) : data;
    var result = hostJSON(host.crypto, {
      op: 'rsa', mode: mode,
      keyBase64: bytesToBase64(spec.keyObject._der),
      keyClass: spec.keyObject.type,
      padding: spec.padding === undefined
        ? 1 : spec.padding,
      oaepHash: spec.oaepHash || 'sha1',
      dataBase64: bytesToBase64(bytes),
    });
    if (result.error) throw new Error(result.error);
    return PbBuffer.from(base64ToBytes(result.value));
  }
  function digestObject(compute) {
    var chunks = [];
    var obj = {
      update: function (data, enc) {
        chunks.push(typeof data === 'string'
          ? bytesFromString(data, enc) : data);
        return obj;
      },
      digest: function (enc) {
        var bytes = compute(PbBuffer.concat(chunks.map(
          function (c) { return PbBuffer.from(c); })));
        return enc ? stringFromBytes(bytes, enc)
          : PbBuffer.from(bytes);
      },
      copy: function () { return obj; },
    };
    return obj;
  }
  var cryptoModule = {
    createHash: function (alg) {
      return digestObject(function (data) {
        return cryptoCall({ op: 'hash', alg: alg,
          dataBase64: bytesToBase64(data) });
      });
    },
    createHmac: function (alg, key) {
      var keyBytes = typeof key === 'string'
        ? utf8Encode(key) : key;
      return digestObject(function (data) {
        return cryptoCall({ op: 'hmac', alg: alg,
          keyBase64: bytesToBase64(keyBytes),
          dataBase64: bytesToBase64(data) });
      });
    },
    randomBytes: function (size, cb) {
      var bytes = PbBuffer.from(cryptoCall(
        { op: 'random', count: size }));
      if (cb) { G.setTimeout(function () { cb(null, bytes); }, 0); }
      return bytes;
    },
    randomInt: function (min, max, cb) {
      if (max === undefined) { max = min; min = 0; }
      if (typeof max === 'function') {
        cb = max; max = min; min = 0;
      }
      var range = max - min;
      var bytes = cryptoCall({ op: 'random', count: 4 });
      var value = ((bytes[0] << 24) >>> 0) +
        (bytes[1] << 16) + (bytes[2] << 8) + bytes[3];
      var result = min + (range > 0 ? value % range : 0);
      if (cb) {
        G.setTimeout(function () { cb(null, result); }, 0);
        return undefined;
      }
      return result;
    },
    randomFill: function (buf, cb) {
      var result = cryptoModule.randomFillSync(buf);
      if (cb) G.setTimeout(function () { cb(null, result); }, 0);
    },
    getRandomValues: function (array) {
      array.set(cryptoCall(
        { op: 'random', count: array.length }));
      return array;
    },
    randomFillSync: function (buf) {
      buf.set(cryptoCall({ op: 'random', count: buf.length }));
      return buf;
    },
    randomUUID: function () {
      var bytes = cryptoCall({ op: 'random', count: 16 });
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      var hex = hexEncode(bytes);
      return hex.slice(0, 8) + '-' + hex.slice(8, 12) + '-' +
        hex.slice(12, 16) + '-' + hex.slice(16, 20) + '-' +
        hex.slice(20);
    },
    createCipheriv: function (alg, key, iv) {
      return cipherObject(alg, key, iv, true);
    },
    createDecipheriv: function (alg, key, iv) {
      return cipherObject(alg, key, iv, false);
    },
    timingSafeEqual: function (a, b) {
      if (a.length !== b.length) return false;
      var diff = 0;
      for (var i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
      return diff === 0;
    },
    getHashes: function () {
      return ['md5', 'sha1', 'sha256', 'sha512'];
    },
    pbkdf2Sync: function () {
      throw new Error('crypto.pbkdf2Sync 宿主不支持');
    },
    scryptSync: function () {
      throw new Error('crypto.scryptSync 宿主不支持');
    },
    createPrivateKey: function (input) {
      return parseKeyInput(input, 'private');
    },
    createPublicKey: function (input) {
      if (input && input.__pbKey &&
          input.type === 'private') {
        var der = input.asymmetricKeyType === 'ec'
          ? input._der.slice(0, 65) : input._der;
        if (input.asymmetricKeyType === 'rsa') {
          var result = hostJSON(host.crypto, {
            op: 'rsaPublicFromPrivate',
            keyBase64: bytesToBase64(input._der),
          });
          if (result.error) throw new Error(result.error);
          der = base64ToBytes(result.value);
        }
        return makeKeyObject('public',
          input.asymmetricKeyType, der);
      }
      return parseKeyInput(input, 'public');
    },
    publicEncrypt: function (options, data) {
      return rsaOperation('publicEncrypt', options, data);
    },
    privateDecrypt: function (options, data) {
      return rsaOperation('privateDecrypt', options, data);
    },
    publicDecrypt: function (options, data) {
      return rsaOperation('publicDecrypt', options, data);
    },
    privateEncrypt: function (options, data) {
      return rsaOperation('privateEncrypt', options, data);
    },
    generateKeyPairSync: function (type, options) {
      if (type !== 'ec') {
        throw new Error(
          'crypto.generateKeyPairSync 只支持 ec');
      }
      var result = hostJSON(host.crypto,
        { op: 'ecKeyPair' });
      if (result.error) throw new Error(result.error);
      var der = base64ToBytes(result.value);
      return {
        privateKey: makeKeyObject('private', 'ec', der),
        publicKey: makeKeyObject('public', 'ec',
          der.slice(0, 65)),
      };
    },
    diffieHellman: function (options) {
      var priv = parseKeyInput(options.privateKey,
        'private');
      var pub = parseKeyInput(options.publicKey,
        'public');
      var result = hostJSON(host.crypto, {
        op: 'ecdh',
        keyBase64: bytesToBase64(priv._der),
        dataBase64: bytesToBase64(pub._der),
      });
      if (result.error) throw new Error(result.error);
      return PbBuffer.from(base64ToBytes(result.value));
    },
    createECDH: function (curve) {
      if (curve !== 'prime256v1' && curve !== 'P-256') {
        throw new Error('createECDH 只支持 prime256v1');
      }
      var privateDer = null;
      var ecdh = {
        generateKeys: function () {
          var result = hostJSON(host.crypto,
            { op: 'ecKeyPair' });
          if (result.error) throw new Error(result.error);
          privateDer = base64ToBytes(result.value);
          return ecdh.getPublicKey();
        },
        getPublicKey: function (enc) {
          var point = privateDer.slice(0, 65);
          return enc ? stringFromBytes(point, enc)
            : PbBuffer.from(point);
        },
        getPrivateKey: function (enc) {
          var priv = privateDer.slice(65);
          return enc ? stringFromBytes(priv, enc)
            : PbBuffer.from(priv);
        },
        setPrivateKey: function (key, enc) {
          var priv = typeof key === 'string'
            ? bytesFromString(key, enc) : key;
          var result = hostJSON(host.crypto, {
            op: 'ecPublicFromPrivate',
            dataBase64: bytesToBase64(priv),
          });
          if (result.error) throw new Error(result.error);
          privateDer = PbBuffer.concat([
            base64ToBytes(result.value), priv]);
        },
        computeSecret: function (other, enc, outEnc) {
          var point = typeof other === 'string'
            ? bytesFromString(other, enc) : other;
          var result = hostJSON(host.crypto, {
            op: 'ecdh',
            keyBase64: bytesToBase64(privateDer),
            dataBase64: bytesToBase64(point),
          });
          if (result.error) throw new Error(result.error);
          var secret = base64ToBytes(result.value);
          return outEnc ? stringFromBytes(secret, outEnc)
            : PbBuffer.from(secret);
        },
      };
      return ecdh;
    },
    createSign: function (alg) {
      return signObject(alg, true);
    },
    createVerify: function (alg) {
      return signObject(alg, false);
    },
    X509Certificate: function (input) {
      var der = typeof input === 'string'
        ? (pemToDER(input) || {}).der : input;
      var result = hostJSON(host.crypto, {
        op: 'x509PublicKey',
        dataBase64: bytesToBase64(der),
      });
      if (result.error) throw new Error(result.error);
      this.publicKey = makeKeyObject('public',
        result.keyType || 'rsa',
        base64ToBytes(result.value));
      this.raw = PbBuffer.from(der);
    },
    constants: {
      RSA_PKCS1_PADDING: 1,
      RSA_SSLV23_PADDING: 2,
      RSA_NO_PADDING: 3,
      RSA_PKCS1_OAEP_PADDING: 4,
      RSA_X931_PADDING: 5,
      RSA_PKCS1_PSS_PADDING: 6,
    },
  };
  function signObject(alg, signing) {
    var chunks = [];
    var obj = {
      update: function (data, enc) {
        chunks.push(typeof data === 'string'
          ? bytesFromString(data, enc) : data);
        return obj;
      },
      sign: function (options, enc) {
        var keyObject = parseKeyInput(
          options && options.key !== undefined
            ? options : options, 'private');
        var result = hostJSON(host.crypto, {
          op: 'sign', alg: alg,
          keyBase64: bytesToBase64(keyObject._der),
          keyType: keyObject.asymmetricKeyType,
          dataBase64: bytesToBase64(
            PbBuffer.concat(chunks)),
        });
        if (result.error) throw new Error(result.error);
        var signature = base64ToBytes(result.value);
        return enc ? stringFromBytes(signature, enc)
          : PbBuffer.from(signature);
      },
      verify: function (options, signature) {
        var keyObject = parseKeyInput(
          options && options.key !== undefined
            ? options : options, 'public');
        var result = hostJSON(host.crypto, {
          op: 'verify', alg: alg,
          keyBase64: bytesToBase64(keyObject._der),
          keyType: keyObject.asymmetricKeyType,
          dataBase64: bytesToBase64(
            PbBuffer.concat(chunks)),
          signatureBase64: bytesToBase64(signature),
        });
        if (result.error) throw new Error(result.error);
        return result.value === true;
      },
    };
    obj.end = function () { return obj; };
    return obj;
  }
  function cipherObject(alg, key, iv, encrypt) {
    var match = /^aes-(\d+)-(cbc|ecb)$/i.exec(String(alg));
    if (!match) {
      throw new Error('宿主只支持 aes-*-cbc/ecb，不支持 ' + alg);
    }
    var chunks = [];
    var padding = true;
    var obj = new PbStream();
    obj.update = function (data, inputEnc, outputEnc) {
      var bytes = typeof data === 'string'
        ? bytesFromString(data, inputEnc) : data;
      chunks.push(PbBuffer.from(bytes));
      return outputEnc ? '' : PbBuffer.alloc(0);
    };
    obj.final = function (outputEnc) {
      var data = PbBuffer.concat(chunks);
      var result = cryptoCall({
        op: 'aes', encrypt: encrypt, mode: match[2].toLowerCase(),
        padding: padding,
        keyBase64: bytesToBase64(
          typeof key === 'string' ? utf8Encode(key) : key),
        ivBase64: bytesToBase64(iv
          ? (typeof iv === 'string' ? utf8Encode(iv) : iv)
          : new Uint8Array(0)),
        dataBase64: bytesToBase64(data),
      });
      return outputEnc ? stringFromBytes(result, outputEnc)
        : PbBuffer.from(result);
    };
    obj.setAutoPadding = function (value) {
      padding = value !== false;
      return obj;
    };
    return obj;
  }
  if (typeof G.crypto === 'undefined') {
    G.crypto = {
      getRandomValues: function (array) {
        array.set(cryptoCall(
          { op: 'random', count: array.length }));
        return array;
      },
      randomUUID: cryptoModule.randomUUID,
    };
  }

  function querystringModule() {
    return {
      parse: function (text) {
        var out = {};
        new PbURLSearchParams(text).forEach(function (v, k) {
          if (k in out) {
            out[k] = Array.isArray(out[k])
              ? out[k].concat(v) : [out[k], v];
          } else out[k] = v;
        });
        return out;
      },
      stringify: function (obj) {
        var params = new PbURLSearchParams();
        Object.keys(obj || {}).forEach(function (k) {
          var value = obj[k];
          if (Array.isArray(value)) {
            value.forEach(function (v) {
              params.append(k, String(v));
            });
          } else if (value !== undefined && value !== null) {
            params.append(k, String(value));
          }
        });
        return params.toString();
      },
      escape: encodeURIComponent,
      unescape: decodeURIComponent,
    };
  }
  function utilModule() {
    return {
      promisify: function (fn) {
        return function () {
          var args = [].slice.call(arguments);
          var self = this;
          return new Promise(function (resolve, reject) {
            args.push(function (error, value) {
              if (error) reject(error);
              else resolve(value);
            });
            fn.apply(self, args);
          });
        };
      },
      callbackify: function (fn) {
        return function () {
          var args = [].slice.call(arguments);
          var cb = args.pop();
          fn.apply(this, args).then(function (value) {
            cb(null, value);
          }, cb);
        };
      },
      inspect: function (value) {
        try { return JSON.stringify(value); }
        catch (e) { return String(value); }
      },
      format: function () {
        var args = [].slice.call(arguments);
        var format = String(args.shift() || '');
        return format.replace(/%[sdj%]/g, function (token) {
          if (token === '%%') return '%';
          var value = args.shift();
          if (token === '%j') {
            try { return JSON.stringify(value); }
            catch (e) { return '[Circular]'; }
          }
          return String(value);
        }) + (args.length
          ? ' ' + args.map(function (a) {
              return typeof a === 'string' ? a : fmtArg(a);
            }).join(' ') : '');
      },
      inherits: inherits,
      deprecate: function (fn) { return fn; },
      debuglog: function () { return function () {}; },
      TextEncoder: G.TextEncoder,
      TextDecoder: G.TextDecoder,
      types: {
        isPromise: function (v) {
          return !!v && typeof v.then === 'function';
        },
        isDate: function (v) { return v instanceof Date; },
        isRegExp: function (v) { return v instanceof RegExp; },
        isNativeError: function (v) { return v instanceof Error; },
        isArrayBuffer: function (v) {
          return v instanceof ArrayBuffer;
        },
        isUint8Array: function (v) {
          return v instanceof Uint8Array;
        },
      },
      parseArgs: function () {
        throw new Error('util.parseArgs 宿主不支持');
      },
    };
  }
  function assertModule() {
    function assert(value, message) {
      if (!value) {
        throw new Error(message || 'Assertion failed');
      }
    }
    assert.ok = assert;
    assert.equal = function (a, b, message) {
      if (a != b) throw new Error(message || (a + ' != ' + b));
    };
    assert.notEqual = function (a, b, message) {
      if (a == b) throw new Error(message || (a + ' == ' + b));
    };
    assert.strictEqual = function (a, b, message) {
      if (a !== b) throw new Error(message || (a + ' !== ' + b));
    };
    assert.notStrictEqual = function (a, b, message) {
      if (a === b) throw new Error(message || (a + ' === ' + b));
    };
    assert.deepEqual = function (a, b, message) {
      if (JSON.stringify(a) !== JSON.stringify(b)) {
        throw new Error(message || 'deepEqual failed');
      }
    };
    assert.deepStrictEqual = assert.deepEqual;
    assert.throws = function (fn) {
      var threw = false;
      try { fn(); } catch (e) { threw = true; }
      if (!threw) throw new Error('Missing expected exception');
    };
    assert.fail = function (message) {
      throw new Error(message || 'assert.fail');
    };
    assert.match = function (text, regex, message) {
      if (!regex.test(text)) {
        throw new Error(message || 'assert.match failed');
      }
    };
    return assert;
  }
  function unsupportedModule(name) {
    return new Proxy({}, {
      get: function (_, prop) {
        if (prop === Symbol.toPrimitive) return undefined;
        return function () {
          throw new Error(
            '宿主不支持 ' + name + '.' + String(prop));
        };
      },
    });
  }

  // http/https client module (request/get/createServer).
  function httpModule() {
    function request(options, callback) {
      if (typeof options === 'string' ||
          options instanceof PbURL ||
          (G.URL && options instanceof G.URL)) {
        options = { url: String(options) };
      }
      options = options || {};
      if (typeof callback === 'undefined' &&
          typeof options.callback === 'function') {
        callback = options.callback;
      }
      var url = options.url || options.href;
      if (!url) {
        var protocol = options.protocol || 'http:';
        var hostname = options.hostname || options.host ||
          '127.0.0.1';
        var port = options.port ? ':' + options.port : '';
        if (String(hostname).indexOf(':') >= 0) port = '';
        url = protocol + '//' + hostname + port +
          (options.path || '/');
      }
      var clientRequest = new PbStream();
      var headers = new PbHeaders(options.headers);
      var chunks = [];
      clientRequest.setHeader = function (k, v) {
        headers.set(k, v); return clientRequest;
      };
      clientRequest.getHeader = function (k) {
        return headers.get(k);
      };
      clientRequest.removeHeader = function (k) {
        headers.delete(k); return clientRequest;
      };
      clientRequest.write = function (chunk, enc, cb) {
        if (typeof enc === 'function') { cb = enc; enc = null; }
        if (chunk) {
          chunks.push(PbBuffer.isBuffer(chunk) ? chunk
            : PbBuffer.from(String(chunk), enc));
        }
        if (cb) queueMicrotask(cb);
        return true;
      };
      var sent = false;
      clientRequest.end = function (chunk, enc, cb) {
        if (typeof chunk === 'function') {
          cb = chunk; chunk = null;
        }
        if (chunk) clientRequest.write(chunk, enc);
        if (sent) return clientRequest;
        sent = true;
        var spec = {
          url: String(url),
          method: String(options.method ||
            (chunks.length ? 'POST' : 'GET')).toUpperCase(),
          headers: {},
          timeoutMs: options.timeout || 20000,
        };
        headers.forEach(function (v, k) {
          spec.headers[k] = v;
        });
        if (chunks.length) {
          spec.bodyBase64 = bytesToBase64(
            PbBuffer.concat(chunks));
        }
        hostRequest(spec).then(function (result) {
          var response = new PbStream();
          response.statusCode = result.status;
          response.statusMessage = '';
          response.headers = result.headers || {};
          response.httpVersion = '1.1';
          response.url = result.url || String(url);
          if (callback) callback(response);
          clientRequest.emit('response', response);
          var bytes = result.contentBase64
            ? base64ToBytes(result.contentBase64)
            : utf8Encode(result.content || '');
          G.setTimeout(function () {
            if (bytes.length) {
              response.emit('data', PbBuffer.from(bytes));
            }
            response.emit('end');
            response.emit('close');
          }, 0);
          if (cb) cb();
        }).catch(function (error) {
          clientRequest.emit('error', error);
          if (cb) cb(error);
        });
        return clientRequest;
      };
      clientRequest.abort = function () {};
      clientRequest.destroy = function (error) {
        if (error) clientRequest.emit('error', error);
        return clientRequest;
      };
      clientRequest.setTimeout = function () {
        return clientRequest;
      };
      clientRequest.flushHeaders = function () {};
      if (callback) clientRequest.once('response', function () {});
      return clientRequest;
    }
    function Agent() {}
    return {
      request: request,
      get: function (options, callback) {
        var req = request(options, callback);
        req.end();
        return req;
      },
      createServer: function (handler) {
        return new FakeServer(handler);
      },
      Agent: Agent,
      globalAgent: new Agent(),
      STATUS_CODES: { 200: 'OK', 404: 'Not Found',
        500: 'Internal Server Error' },
      METHODS: ['GET', 'POST', 'PUT', 'DELETE', 'HEAD',
        'OPTIONS', 'PATCH'],
    };
  }

  var builtinModules = null;
  function getBuiltins() {
    if (builtinModules) return builtinModules;
    var http = httpModule();
    builtinModules = {
      fs: fsModule,
      'fs/promises': fsModule.promises,
      path: pathModule,
      'path/posix': pathModule,
      url: {
        URL: G.URL, URLSearchParams: G.URLSearchParams,
        parse: function (text) {
          var parsed = new (G.URL)(text);
          return {
            href: parsed.href, protocol: parsed.protocol,
            host: parsed.host, hostname: parsed.hostname,
            port: parsed.port, pathname: parsed.pathname,
            search: parsed.search, hash: parsed.hash,
            query: parsed.search.replace(/^\?/, ''),
            path: parsed.pathname + parsed.search,
          };
        },
        format: function (obj) {
          if (typeof obj === 'string') return obj;
          return (obj.protocol || 'http:') + '//' +
            (obj.host || obj.hostname || '') +
            (obj.pathname || '/') + (obj.search || '');
        },
        fileURLToPath: function (url) {
          return decodeURIComponent(
            String(url).replace(/^file:\/\//, ''));
        },
        pathToFileURL: function (p) {
          return new (G.URL)('file://' + p);
        },
        domainToASCII: function (d) { return d; },
        domainToUnicode: function (d) { return d; },
      },
      crypto: cryptoModule,
      util: utilModule(),
      events: (function () {
        var mod = EventEmitter;
        mod.EventEmitter = EventEmitter;
        mod.once = EventEmitter.once;
        mod.defaultMaxListeners = 0;
        return mod;
      })(),
      stream: streamModule,
      'stream/promises': {
        pipeline: function () {
          return new Promise(function (resolve, reject) {
            var args = [].slice.call(arguments);
            args.push(function (e) {
              if (e) reject(e); else resolve();
            });
            streamModule.pipeline.apply(null, args);
          });
        },
        finished: function (stream) {
          return new Promise(function (resolve, reject) {
            streamModule.finished(stream, function (e) {
              if (e) reject(e); else resolve();
            });
          });
        },
      },
      buffer: { Buffer: PbBuffer, constants: {
        MAX_LENGTH: 2147483647 } },
      os: {
        platform: function () { return 'ios'; },
        arch: function () { return 'arm64'; },
        type: function () { return 'Darwin'; },
        release: function () { return '23.0.0'; },
        hostname: function () { return 'iphone'; },
        homedir: function () { return '/spider'; },
        tmpdir: function () { return '/spider/tmp'; },
        cpus: function () { return [{ model: 'Apple', speed: 0 }]; },
        totalmem: function () { return 0; },
        freemem: function () { return 0; },
        networkInterfaces: function () { return {}; },
        endianness: function () { return 'LE'; },
        EOL: '\n',
        userInfo: function () {
          return { username: 'mobile', homedir: '/spider' };
        },
      },
      querystring: querystringModule(),
      assert: assertModule(),
      'assert/strict': assertModule(),
      timers: {
        setTimeout: G.setTimeout, clearTimeout: G.clearTimeout,
        setInterval: G.setInterval,
        clearInterval: G.clearInterval,
        setImmediate: G.setImmediate,
        clearImmediate: G.clearImmediate,
      },
      'timers/promises': {
        setTimeout: function (ms, value) {
          return new Promise(function (resolve) {
            G.setTimeout(function () { resolve(value); }, ms);
          });
        },
        setImmediate: function (value) {
          return new Promise(function (resolve) {
            G.setImmediate(function () { resolve(value); });
          });
        },
      },
      http: http,
      https: http,
      zlib: unsupportedModule('zlib'),
      net: {
        createServer: function (handler) {
          return new FakeServer(handler);
        },
        connect: function () {
          throw new Error('net.connect 宿主不支持（无原始 socket）');
        },
        createConnection: function () {
          throw new Error('net.connect 宿主不支持（无原始 socket）');
        },
        isIP: function (text) {
          return /^\d+\.\d+\.\d+\.\d+$/.test(text) ? 4 : 0;
        },
        isIPv4: function (text) {
          return /^\d+\.\d+\.\d+\.\d+$/.test(text);
        },
        isIPv6: function (text) {
          return String(text).indexOf(':') >= 0;
        },
        Socket: PbStream,
        Server: FakeServer,
      },
      tls: unsupportedModule('tls'),
      http2: unsupportedModule('http2'),
      dgram: unsupportedModule('dgram'),
      dns: {
        lookup: function (hostname, options, cb) {
          if (typeof options === 'function') cb = options;
          G.setTimeout(function () {
            cb(null, '127.0.0.1', 4);
          }, 0);
        },
        resolve: function (hostname, cb) {
          G.setTimeout(function () { cb(null, []); }, 0);
        },
        promises: {
          lookup: function () {
            return Promise.resolve(
              { address: '127.0.0.1', family: 4 });
          },
        },
      },
      child_process: unsupportedModule('child_process'),
      worker_threads: {
        isMainThread: true, parentPort: null, workerData: null,
        Worker: function () {
          throw new Error('worker_threads 宿主不支持');
        },
      },
      string_decoder: {
        StringDecoder: function () {
          this.write = function (buf) {
            return PbBuffer.from(buf).toString('utf8');
          };
          this.end = function (buf) {
            return buf ? this.write(buf) : '';
          };
        },
      },
      readline: {
        createInterface: function () {
          return { on: function () {}, close: function () {},
            question: function (q, cb) { cb(''); } };
        },
      },
      vm: {
        runInThisContext: function (code) {
          return (0, eval)(code);
        },
        runInNewContext: function (code, context) {
          var keys = Object.keys(context || {});
          var fn = new Function(keys.join(','),
            'return eval(' + JSON.stringify(code) + ')');
          return fn.apply(null, keys.map(function (k) {
            return context[k];
          }));
        },
        createContext: function (obj) { return obj || {}; },
        Script: function (code) {
          this.runInThisContext = function () {
            return (0, eval)(code);
          };
          this.runInNewContext = function () {
            return (0, eval)(code);
          };
        },
      },
      module: {
        builtinModules: [],
        createRequire: function () { return G.require; },
        Module: function () {},
      },
      perf_hooks: { performance: G.performance },
      async_hooks: {
        AsyncLocalStorage: function () {
          var store;
          this.run = function (value, fn) {
            var previous = store;
            store = value;
            var result;
            try { result = fn(); }
            catch (e) { store = previous; throw e; }
            if (result && typeof result.then === 'function') {
              return result.then(function (v) {
                store = previous; return v;
              }, function (e) {
                store = previous; throw e;
              });
            }
            store = previous;
            return result;
          };
          this.getStore = function () { return store; };
          this.enterWith = function (value) { store = value; };
          this.disable = function () {};
        },
        AsyncResource: function (type, triggerAsyncId) {
          this.type = type;
          this._triggerAsyncId = triggerAsyncId || 0;
          this.runInAsyncScope = function (fn, thisArg) {
            var args = [].slice.call(arguments, 2);
            return fn.apply(thisArg, args);
          };
          this.emitDestroy = function () { return this; };
          this.asyncId = function () { return 0; };
          this.triggerAsyncId = function () {
            return this._triggerAsyncId;
          };
          this.bind = function (fn) { return fn; };
        },
        createHook: function () {
          return { enable: function () { return this; },
            disable: function () { return this; } };
        },
        executionAsyncId: function () { return 0; },
        triggerAsyncId: function () { return 0; },
        executionAsyncResource: function () { return {}; },
      },
      diagnostics_channel: {
        channel: function () {
          return { publish: function () {},
            subscribe: function () {},
            unsubscribe: function () {},
            hasSubscribers: false };
        },
        subscribe: function () {},
        unsubscribe: function () {},
      },
      constants: {},
      punycode: {
        toASCII: function (d) { return d; },
        toUnicode: function (d) { return d; },
      },
      tty: { isatty: function () { return false; } },
      v8: unsupportedModule('v8'),
      inspector: unsupportedModule('inspector'),
      cluster: { isPrimary: true, isMaster: true,
        isWorker: false },
      domain: unsupportedModule('domain'),
      repl: unsupportedModule('repl'),
      trace_events: unsupportedModule('trace_events'),
      wasi: unsupportedModule('wasi'),
    };
    builtinModules.module.builtinModules =
      Object.keys(builtinModules);
    return builtinModules;
  }

  G.module = { exports: {}, id: '/spider/index.js',
    filename: '/spider/index.js', loaded: false,
    children: [], paths: [] };
  G.exports = G.module.exports;
  G.require = function (name) {
    var key = String(name).replace(/^node:/, '');
    var builtins = getBuiltins();
    if (key in builtins) return builtins[key];
    throw new Error('宿主不支持 require("' + name + '")' +
      '（只支持 node 内置模块子集，第三方包需打进 bundle）');
  };
  G.require.resolve = function (name) { return String(name); };
  G.require.cache = {};

  // ---- boot / call bridge (Swift <-> JS) ----
  var pbMode = null;      // 'catpaw' | 'spider'
  var pbSpider = null;
  function parseExt(ext) {
    if (ext === null || ext === undefined) return ext;
    if (typeof ext === 'string') {
      var text = ext.trim();
      if (text.charAt(0) === '{' || text.charAt(0) === '[') {
        try { return JSON.parse(text); } catch (e) { return ext; }
      }
    }
    return ext;
  }
  function spiderMethods(obj) {
    if (!obj || (typeof obj !== 'object' &&
        typeof obj !== 'function')) return false;
    var names = ['home', 'homeContent', 'category',
      'categoryContent', 'detail', 'detailContent',
      'search', 'searchContent', 'play', 'playerContent'];
    return names.some(function (name) {
      return typeof obj[name] === 'function';
    });
  }
  G.__pbBoot = function (token, ext) {
    (async function () {
      var exp = G.module.exports;
      var startFn = null;
      if (exp && typeof exp.start === 'function') {
        startFn = exp.start;
      } else if (exp && exp.default &&
          typeof exp.default.start === 'function') {
        startFn = exp.default.start;
      } else if (typeof G.start === 'function') {
        startFn = G.start;
      }
      var hasBundle = typeof G.websiteBundle !== 'undefined';
      var autoStarted = pbServers.some(function (s) {
        return !!s._handler;
      });
      if ((startFn && (hasBundle || pbServers.length ||
          !spiderMethods(exp))) || (!startFn && autoStarted)) {
        pbMode = 'catpaw';
        if (!startFn) return { mode: pbMode };
        // Callable config: bundles take either
        // start(config) with config.catServerFactory or
        // start(catServerFactory) directly.
        var config = function (handler, opts) {
          return G.catServerFactory(handler, opts);
        };
        config.catServerFactory = G.catServerFactory;
        config.port = 9988;
        config.host = '127.0.0.1';
        config.websiteBundle = G.websiteBundle;
        config.dbPath = '/spider/db.json';
        config.configPath = '/spider/config.json';
        config.env = G.process.env;
        config.ext = parseExt(ext);
        var result = await startFn(config);
        if (result && typeof result.inject === 'function') {
          pbInject = result.inject.bind(result);
        } else if (result && result.server &&
            typeof result.server.inject === 'function') {
          pbInject = result.server.inject.bind(result.server);
        }
        return { mode: pbMode };
      }
      var spider = G.__JS_SPIDER__ || G.spider ||
        (exp && exp.spider) || (exp && exp.default) || exp;
      if (typeof spider === 'function' &&
          spider.prototype && spiderMethods(spider.prototype)) {
        spider = new spider();
      }
      if (!spiderMethods(spider)) {
        throw new Error(
          '未识别的 JS 源格式：没有 start()（CatPaw bundle）' +
          '也没有 spider 接口（home/category/detail/search/play）');
      }
      pbMode = 'spider';
      pbSpider = spider;
      if (typeof spider.init === 'function') {
        await spider.init(ext === null || ext === undefined
          ? '' : ext);
      }
      return { mode: pbMode };
    })().then(function (result) {
      host.done(token, JSON.stringify(result || {}));
    }, function (error) {
      host.fail(token, String(error && error.stack || error));
    });
  };

  function normalizeResult(result) {
    if (result === undefined || result === null) return {};
    if (typeof result === 'string') {
      var text = result.trim();
      if (text.charAt(0) === '{' || text.charAt(0) === '[') {
        try { return JSON.parse(text); } catch (e) { return {}; }
      }
      return {};
    }
    return result;
  }
  async function catpawCall(action, args, site) {
    if (action === 'http') {
      var raw = await dispatchRaw(
        args.method || 'GET', args.path || '/',
        args.headers || {},
        args.bodyBase64 ? base64ToBytes(args.bodyBase64)
          : null);
      return {
        status: raw.status, headers: raw.headers,
        bodyBase64: raw.bodyBase64,
      };
    }
    var path, method = 'POST', body = args || {};
    if (action === 'config') {
      path = '/config'; method = 'GET'; body = undefined;
    } else if (action === 'check') {
      path = '/check'; method = 'GET'; body = undefined;
    } else {
      if (!site) {
        throw new Error(
          'CatPaw bundle 未选站源（先展开 /config 站源列表）');
      }
      path = String(site).replace(/\/$/, '') + '/' + action;
    }
    var result = await dispatchHTTP(method, path, body);
    if ((result.status === 404 || result.status === 405) &&
        method === 'POST') {
      var query = new PbURLSearchParams();
      Object.keys(body || {}).forEach(function (k) {
        var value = body[k];
        query.append(k, typeof value === 'object'
          ? JSON.stringify(value) : String(value));
      });
      var queryText = query.toString();
      result = await dispatchHTTP('GET',
        path + (queryText ? '?' + queryText : ''), undefined);
    }
    var parsed = null;
    try { parsed = JSON.parse(result.body); } catch (e) {}
    if (result.status >= 400) {
      var message = parsed && (parsed.message || parsed.msg ||
        parsed.error);
      throw new Error('CatPaw ' + action + ' HTTP ' +
        result.status + (message ? '：' + message
          : '：' + String(result.body).slice(0, 200)));
    }
    if (parsed && typeof parsed === 'object' &&
        typeof parsed.code === 'number' && parsed.code >= 400 &&
        !parsed.list && !parsed.class && !parsed.url) {
      throw new Error('CatPaw ' + action + '：' +
        (parsed.msg || parsed.message || ('code ' + parsed.code)));
    }
    return normalizeResult(parsed === null ? result.body : parsed);
  }

  async function spiderCall(action, args) {
    var spider = pbSpider;
    var table = {
      home: ['home', 'homeContent'],
      category: ['category', 'categoryContent'],
      detail: ['detail', 'detailContent'],
      search: ['search', 'searchContent'],
      play: ['play', 'playerContent'],
    };
    var names = table[action] || [action];
    var name = null;
    for (var i = 0; i < names.length; i++) {
      if (typeof spider[names[i]] === 'function') {
        name = names[i]; break;
      }
    }
    if (!name) {
      throw new Error('JS spider 没有 ' + action + ' 接口');
    }
    var fn = spider[name];
    var contentStyle = /Content$/.test(name);
    function primaryArgs() {
      switch (action) {
        case 'home':
          return contentStyle || fn.length >= 1 ? [false] : [];
        case 'category':
          return contentStyle || fn.length >= 2
            ? [args.id, args.page || 1, !!args.filter,
               args.filters || {}]
            : [{ id: args.id, page: args.page || 1,
                 filter: !!args.filter,
                 filters: args.filters || {} }];
        case 'detail':
          return contentStyle ? [[args.id]]
            : fn.length >= 1 && !contentStyle &&
              fn.length === 1 && args.id !== undefined &&
              spider.__pbDetailObject === false
              ? [args.id]
              : [{ id: args.id }];
        case 'search':
          return contentStyle || fn.length >= 2
            ? [args.wd, false, args.page || 1]
            : [{ wd: args.wd, page: args.page || 1 }];
        case 'play':
          return contentStyle || fn.length >= 2
            ? [args.flag, args.id, []]
            : [{ flag: args.flag, id: args.id }];
        default: return [args];
      }
    }
    function alternateArgs() {
      switch (action) {
        case 'home': return [{}];
        case 'category':
          return [{ id: args.id, page: args.page || 1,
            filter: !!args.filter, filters: args.filters || {} }];
        case 'detail': return [args.id];
        case 'search': return [args.wd, args.page || 1];
        case 'play': return [args.flag, args.id];
        default: return null;
      }
    }
    var alternate = alternateArgs();
    try {
      var result = normalizeResult(
        await fn.apply(spider, primaryArgs()));
      // detail/play returning nothing usually means
      // the arg shape was wrong; retry positional.
      var empty = !result || (action === 'detail' &&
          !(result.list && result.list.length) &&
          !result.vod_play_url) ||
        (action === 'play' && !result.url);
      if (empty && alternate) {
        try {
          var retried = normalizeResult(
            await fn.apply(spider, alternate));
          if (retried && (retried.list || retried.url ||
              retried.vod_play_url)) return retried;
        } catch (e) { /* keep primary result */ }
      }
      return result;
    } catch (error) {
      if (!alternate) throw error;
      // Some single-file spiders take positional args
      // where CatPaw takes an object (and vice versa);
      // one retry with the other shape.
      return normalizeResult(
        await fn.apply(spider, alternate));
    }
  }

  G.__pbCall = function (token, action, args, site, ext) {
    (async function () {
      if (pbMode === 'catpaw') {
        return catpawCall(action, args, site);
      }
      if (action === 'config') return {};
      return spiderCall(action, args || {});
    })().then(function (result) {
      host.done(token, JSON.stringify(result || {}));
    }, function (error) {
      host.fail(token, String(error && error.stack || error));
    });
  };
})();
"""#
}
