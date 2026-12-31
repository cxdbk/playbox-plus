import Foundation

/// 合法公开在线源 (user 2026-12-31: 在线播放源
/// 加多、真播放 1080 即可): Internet Archive
/// 公版/CC 馆藏 (Prelinger 公版片、NASA、Blender
/// 开放电影、经典公版电影), advancedsearch +
/// metadata 公开 API, 详情取直链 mp4 (优先
/// ≤1080p 里最高的一档), 点开真在线播放,
/// 不是取链。2026-12-31 实测 API 与直链 200。
enum PublicArchiveClient {
    static let kind = "publicarchive"

    static let categories: [SourceCategory] = [
        SourceCategory(id: "openmovies",
                       name: "开放电影"),
        SourceCategory(id: "prelinger",
                       name: "公版影像"),
        SourceCategory(id: "nasa", name: "NASA"),
        SourceCategory(id: "classic",
                       name: "经典公版电影"),
        SourceCategory(id: "animation",
                       name: "公版动画"),
        SourceCategory(id: "silent",
                       name: "默片经典"),
        SourceCategory(id: "classictv",
                       name: "经典电视"),
    ]

    static func query(for categoryID: String)
        -> String {
        switch categoryID {
        case "prelinger":
            return "collection:prelinger"
                + " AND mediatype:movies"
        case "nasa":
            return "collection:nasa"
                + " AND mediatype:movies"
        case "classic":
            return "collection:feature_films"
                + " AND mediatype:movies"
        case "animation":
            return "collection:animationandcartoons"
                + " AND mediatype:movies"
        case "silent":
            return "collection:silent_films"
                + " AND mediatype:movies"
        case "classictv":
            return "collection:classic_tv"
                + " AND mediatype:movies"
        default:
            return "collection:blenderopenmovies"
                + " AND mediatype:movies"
        }
    }

    private struct SearchResponse: Decodable {
        struct Body: Decodable {
            struct Doc: Decodable {
                var identifier: String
                var title: String?
                var year: FlexibleInt?
                var description: FlexibleText?
            }
            var numFound: Int
            var docs: [Doc]
        }
        var response: Body
    }

    private struct FlexibleInt: Decodable {
        var value: Int?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let i = try? c.decode(Int.self) {
                value = i
            } else if let s = try? c.decode(String.self) {
                value = Int(s.prefix(4))
            }
        }
    }

    private struct FlexibleText: Decodable {
        var value: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) {
                value = s
            } else if let a = try? c.decode(
                [String].self) {
                value = a.first ?? ""
            } else {
                value = ""
            }
        }
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        try await fetch(source: source,
                        query: query(for: categoryID),
                        page: page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        let q = "(\(keyword)) AND mediatype:movies"
            + " AND (collection:prelinger"
            + " OR collection:feature_films"
            + " OR collection:blenderopenmovies"
            + " OR collection:nasa"
            + " OR collection:animationandcartoons"
            + " OR collection:silent_films"
            + " OR collection:classic_tv)"
        return try await fetch(source: source,
                               query: q, page: 1).videos
    }

    private static func fetch(source: VideoSource,
                              query: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var comps = URLComponents(
            string: "https://archive.org"
                + "/advancedsearch.php")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fl[]",
                         value: "identifier"),
            URLQueryItem(name: "fl[]", value: "title"),
            URLQueryItem(name: "fl[]", value: "year"),
            URLQueryItem(name: "fl[]",
                         value: "description"),
            URLQueryItem(name: "rows", value: "30"),
            URLQueryItem(name: "page",
                         value: String(max(1, page))),
            URLQueryItem(name: "output", value: "json"),
        ]
        let (data, _) = try await URLSession.shared
            .data(from: comps.url!)
        let decoded = try JSONDecoder().decode(
            SearchResponse.self, from: data)
        let videos = decoded.response.docs.map { doc in
            SourceVideo(
                sourceID: source.id,
                sourceName: source.name,
                vodID: doc.identifier,
                title: doc.title ?? doc.identifier,
                poster: "https://archive.org/services"
                    + "/img/\(doc.identifier)",
                remarks: "公版直链",
                year: doc.year?.value.map(String.init)
                    ?? "",
                area: "Internet Archive",
                typeName: "公版",
                intro: String(
                    (doc.description?.value ?? "")
                        .prefix(300)),
                lines: [],
                sourceKind: kind)
        }
        let pageCount = max(
            1, (decoded.response.numFound + 29) / 30)
        return (videos, pageCount)
    }

    private struct Metadata: Decodable {
        struct File: Decodable {
            var name: String
            var format: String?
            var height: FlexibleInt?
            var size: FlexibleInt?
        }
        var files: [File]
    }

    /// Pick the playable file: mp4/m4v/mov only,
    /// prefer the tallest at or under 1080p
    /// (真播放 1080 够), else the smallest
    /// over-cap, else largest mp4. Pure, tested.
    static func pickFileName(
        _ files: [(name: String, height: Int?)]
    ) -> String? {
        let playable = files.filter {
            let ext = ($0.name as NSString)
                .pathExtension.lowercased()
            return ["mp4", "m4v", "mov"].contains(ext)
                && !$0.name.contains(".thumbs/")
        }
        guard !playable.isEmpty else { return nil }
        let under = playable.filter {
            ($0.height ?? 0) <= 1080
                && ($0.height ?? 0) > 0
        }
        if let best = under.max(by: {
            ($0.height ?? 0) < ($1.height ?? 0)
        }) { return best.name }
        let over = playable.filter {
            ($0.height ?? 0) > 1080
        }
        if let best = over.min(by: {
            ($0.height ?? 0) < ($1.height ?? 0)
        }) { return best.name }
        return playable.first?.name
    }

    static func detail(source: VideoSource,
                       video: SourceVideo)
        async throws -> SourceVideo {
        let url = URL(string: "https://archive.org"
            + "/metadata/\(video.vodID)")!
        let (data, _) = try await URLSession.shared
            .data(from: url)
        let meta = try JSONDecoder().decode(
            Metadata.self, from: data)
        let files = meta.files.map {
            (name: $0.name, height: $0.height?.value)
        }
        guard let name = pickFileName(files) else {
            throw NSError(
                domain: "PublicArchive", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "这部公版片没有可直链播放的 mp4"])
        }
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)
            ?? name
        var out = video
        out.lines = [PlayLine(
            name: "在线播放",
            episodes: [Episode(
                name: "播放",
                url: "https://archive.org/download/"
                    + "\(video.vodID)/\(encoded)")])]
        return out
    }
}

/// NASA 影像库 (images.nasa.gov): 美国政府公开影像,
/// images-api.nasa.gov 公开 API 无需 key, 详情取
/// collection.json 里的 mp4 直链 (优先 ~large,
/// 约 1080p 档, 真播放 1080 够), 点开真在线播放。
/// 2026-12-31 实测 search + collection.json 200。
enum NASALibraryClient {
    static let kind = "nasalibrary"

    static let categories: [SourceCategory] = [
        SourceCategory(id: "apollo", name: "阿波罗登月"),
        SourceCategory(id: "iss", name: "空间站"),
        SourceCategory(id: "mars", name: "火星"),
        SourceCategory(id: "earth", name: "地球"),
        SourceCategory(id: "launch", name: "发射"),
        SourceCategory(id: "hubble", name: "哈勃"),
    ]

    private struct SearchResponse: Decodable {
        struct Collection: Decodable {
            struct Item: Decodable {
                struct Datum: Decodable {
                    var nasa_id: String
                    var title: String?
                    var description: String?
                    var date_created: String?
                }
                struct Link: Decodable {
                    var href: String
                    var render: String?
                }
                var href: String
                var data: [Datum]
                var links: [Link]?
            }
            struct Metadata: Decodable {
                var total_hits: Int
            }
            var items: [Item]
            var metadata: Metadata
        }
        var collection: Collection
    }

    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        try await fetch(source: source,
                        keyword: categoryID, page: page)
    }

    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        try await fetch(source: source,
                        keyword: keyword, page: 1).videos
    }

    private static func fetch(source: VideoSource,
                              keyword: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var comps = URLComponents(
            string: "https://images-api.nasa.gov"
                + "/search")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: keyword),
            URLQueryItem(name: "media_type",
                         value: "video"),
            URLQueryItem(name: "page_size", value: "30"),
            URLQueryItem(name: "page",
                         value: String(max(1, page))),
        ]
        let (data, _) = try await URLSession.shared
            .data(from: comps.url!)
        let decoded = try JSONDecoder().decode(
            SearchResponse.self, from: data)
        let videos = decoded.collection.items
            .compactMap { item -> SourceVideo? in
                guard let datum = item.data.first
                else { return nil }
                // Asset hrefs carry literal spaces;
                // URL(string:) would reject them.
                let poster = Self.encodedURLString(
                    item.links?.first {
                        $0.render == "image"
                    }?.href ?? "")
                return SourceVideo(
                    sourceID: source.id,
                    sourceName: source.name,
                    // vodID carries the asset-list URL:
                    // detail fetches it directly, so a
                    // favorited item still plays after
                    // the source row changes.
                    vodID: Self.encodedURLString(
                        item.href),
                    title: datum.title ?? datum.nasa_id,
                    poster: poster,
                    remarks: "NASA 直链",
                    year: String(
                        (datum.date_created ?? "")
                            .prefix(4)),
                    area: "NASA",
                    typeName: "公开影像",
                    intro: String(
                        (datum.description ?? "")
                            .prefix(300)),
                    lines: [],
                    sourceKind: kind)
            }
        let total = decoded.collection.metadata
            .total_hits
        return (videos, max(1, (total + 29) / 30))
    }

    /// Pick the playable rendition: mp4 only, prefer
    /// ~large (≈1080p) then ~medium/~small, orig last
    /// (can be far over 1080p / huge). Pure, tested.
    static func pickURL(_ urls: [String]) -> String? {
        let mp4 = urls.filter {
            $0.lowercased().hasSuffix(".mp4")
        }
        for marker in ["~large.mp4", "~medium.mp4",
                       "~small.mp4", "~mobile.mp4",
                       "~preview.mp4", "~orig.mp4"] {
            if let hit = mp4.first(where: {
                $0.lowercased().hasSuffix(marker)
            }) { return hit }
        }
        return mp4.first
    }

    /// https + percent-encode (spaces etc.), keeping
    /// existing % escapes intact. Pure, tested via
    /// pickURL neighbours.
    static func encodedURLString(
        _ raw: String) -> String {
        var text = raw
        if text.hasPrefix("http://") {
            text = "https://" + text.dropFirst(7)
        }
        return text.addingPercentEncoding(
            withAllowedCharacters:
                CharacterSet.urlQueryAllowed
                    .union(CharacterSet(
                        charactersIn: "/%")))
            ?? text
    }

    static func detail(source: VideoSource,
                       video: SourceVideo)
        async throws -> SourceVideo {
        guard let listURL = URL(
            string: encodedURLString(video.vodID))
        else {
            throw NSError(
                domain: "NASALibrary", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "NASA 资源地址无效"])
        }
        let (data, _) = try await URLSession.shared
            .data(from: listURL)
        let urls = try JSONDecoder().decode(
            [String].self, from: data)
        guard let picked = pickURL(urls) else {
            throw NSError(
                domain: "NASALibrary", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "这条 NASA 影像没有可直链播放的 mp4"])
        }
        let encoded = encodedURLString(picked)
        var out = video
        out.lines = [PlayLine(
            name: "在线播放",
            episodes: [Episode(
                name: "播放", url: encoded)])]
        return out
    }
}

/// PeerTube 公开搜索 (search.joinpeertube.org,
/// SepiaSearch): 联邦公开视频, 公开 API 无需 key,
/// 详情回源站取 HLS playlist 真在线播放。
/// 2026-12-31 实测 search + detail HLS 200。
enum PeerTubeClient {
    static let kind = "peertube"
    static let categories: [SourceCategory] = [
        SourceCategory(id: "music", name: "音乐"),
        SourceCategory(id: "film", name: "影视"),
        SourceCategory(id: "science", name: "科学"),
        SourceCategory(id: "nature", name: "自然"),
        SourceCategory(id: "cat", name: "萌宠"),
        SourceCategory(id: "animation", name: "动画"),
    ]
    private struct SearchResponse: Decodable {
        struct Item: Decodable {
            var uuid: String
            var name: String
            var description: String?
            var url: String
            var thumbnailUrl: String?
            var publishedAt: String?
            var nsfw: Bool?
        }
        var total: Int
        var data: [Item]
    }
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        try await fetch(source: source,
                        keyword: categoryID, page: page)
    }
    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        try await fetch(source: source,
                        keyword: keyword, page: 1).videos
    }
    private static func fetch(source: VideoSource,
                              keyword: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        var comps = URLComponents(
            string: "https://search.joinpeertube.org"
                + "/api/v1/search/videos")!
        comps.queryItems = [
            URLQueryItem(name: "search", value: keyword),
            URLQueryItem(name: "count", value: "30"),
            URLQueryItem(name: "start",
                         value: String(
                            (max(1, page) - 1) * 30)),
            URLQueryItem(name: "nsfw", value: "false"),
            URLQueryItem(name: "sort",
                         value: "-publishedAt"),
        ]
        let (data, _) = try await URLSession.shared
            .data(from: comps.url!)
        let decoded = try JSONDecoder().decode(
            SearchResponse.self, from: data)
        let videos = decoded.data
            .filter { $0.nsfw != true }
            .map { item in
                SourceVideo(
                    sourceID: source.id,
                    sourceName: source.name,
                    // vodID = 源站 watch URL,
                    // detail 由 host+uuid 取 HLS
                    vodID: item.url,
                    title: item.name,
                    poster: item.thumbnailUrl ?? "",
                    remarks: "PeerTube 在线",
                    year: String(
                        (item.publishedAt ?? "")
                            .prefix(4)),
                    area: "PeerTube",
                    typeName: "公开视频",
                    intro: String(
                        (item.description ?? "")
                            .prefix(300)),
                    lines: [],
                    sourceKind: kind)
            }
        return (videos,
                max(1, (min(decoded.total, 3000) + 29) / 30))
    }
    private struct Detail: Decodable {
        struct Playlist: Decodable {
            var playlistUrl: String
        }
        struct File: Decodable {
            var fileUrl: String?
            var resolution: Resolution?
            struct Resolution: Decodable {
                var id: Int
            }
        }
        var streamingPlaylists: [Playlist]?
        var files: [File]?
    }
    /// Pick HLS master first, else mp4 file
    /// tallest ≤1080. Pure, tested.
    static func pickPlayURL(
        playlists: [String],
        files: [(url: String, height: Int?)]) -> String? {
        if let hls = playlists.first { return hls }
        let mp4 = files.filter {
            $0.url.lowercased().contains(".mp4")
        }
        let under = mp4.filter {
            ($0.height ?? 0) <= 1080
                && ($0.height ?? 0) > 0
        }
        if let best = under.max(by: {
            ($0.height ?? 0) < ($1.height ?? 0)
        }) { return best.url }
        return mp4.first?.url
    }
    static func detail(source: VideoSource,
                       video: SourceVideo)
        async throws -> SourceVideo {
        // watch URL: https://host/videos/watch/uuid
        guard let watch = URL(string: video.vodID),
              let host = watch.host,
              let uuid = watch.pathComponents.last,
              uuid.count >= 8 else {
            throw NSError(
                domain: "PeerTube", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "PeerTube 地址无效"])
        }
        let url = URL(
            string: "https://\(host)/api/v1/videos/\(uuid)")!
        let (data, _) = try await URLSession.shared
            .data(from: url)
        let decoded = try JSONDecoder().decode(
            Detail.self, from: data)
        let picked = pickPlayURL(
            playlists: (decoded.streamingPlaylists ?? [])
                .map { $0.playlistUrl },
            files: (decoded.files ?? []).compactMap {
                guard let u = $0.fileUrl else {
                    return nil
                }
                return (u, $0.resolution?.id)
            })
        guard let picked else {
            throw NSError(
                domain: "PeerTube", code: -1,
                userInfo: [NSLocalizedDescriptionKey:
                    "这条 PeerTube 视频没有可在线播放的流"])
        }
        var out = video
        out.lines = [PlayLine(
            name: "在线播放",
            episodes: [Episode(
                name: "播放", url: picked)])]
        return out
    }
}

/// Wikimedia Commons 公开视频: CC/公版媒体,
/// Commons API 无需 key, 直链 webm/mp4 在线播放
/// (mpv/VLC 内核可播 webm)。
enum WikimediaClient {
    static let kind = "wikimedia"
    static let categories: [SourceCategory] = [
        SourceCategory(id: "nature", name: "自然"),
        SourceCategory(id: "space", name: "太空"),
        SourceCategory(id: "animals", name: "动物"),
        SourceCategory(id: "history", name: "历史"),
        SourceCategory(id: "science", name: "科学"),
    ]
    private struct Response: Decodable {
        struct Query: Decodable {
            struct Page: Decodable {
                var title: String
                var imageinfo: [Info]?
                struct Info: Decodable {
                    var url: String
                    var mime: String?
                    var thumburl: String?
                }
            }
            var pages: [String: Page]
        }
        var query: Query?
    }
    static func list(source: VideoSource,
                     categoryID: String, page: Int)
        async throws
        -> (videos: [SourceVideo], pageCount: Int) {
        (try await search(source: source,
                          keyword: categoryID), 1)
    }
    static func search(source: VideoSource,
                       keyword: String) async throws
        -> [SourceVideo] {
        var comps = URLComponents(
            string: "https://commons.wikimedia.org"
                + "/w/api.php")!
        comps.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "generator",
                         value: "search"),
            URLQueryItem(
                name: "gsrsearch",
                value: "filetype:video \(keyword)"),
            URLQueryItem(name: "gsrnamespace",
                         value: "6"),
            URLQueryItem(name: "gsrlimit", value: "30"),
            URLQueryItem(name: "prop",
                         value: "imageinfo"),
            URLQueryItem(name: "iiprop",
                         value: "url|mime"),
            URLQueryItem(name: "iiurlwidth",
                         value: "640"),
            URLQueryItem(name: "format", value: "json"),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("PlayBoxPlus/1.8 (public media)",
                     forHTTPHeaderField: "User-Agent")
        let (data, _) = try await URLSession.shared
            .data(for: req)
        let decoded = try JSONDecoder().decode(
            Response.self, from: data)
        return (decoded.query?.pages ?? [:]).values
            .compactMap { page -> SourceVideo? in
                guard let info = page.imageinfo?.first,
                      (info.mime ?? "")
                        .hasPrefix("video/")
                else { return nil }
                return SourceVideo(
                    sourceID: source.id,
                    sourceName: source.name,
                    vodID: info.url,
                    title: page.title
                        .replacingOccurrences(
                            of: "File:", with: ""),
                    poster: info.thumburl ?? "",
                    remarks: "Commons 直链",
                    year: "",
                    area: "Wikimedia",
                    typeName: "CC 公开",
                    intro: "",
                    lines: [],
                    sourceKind: kind)
            }
    }
    static func detail(source: VideoSource,
                       video: SourceVideo)
        async throws -> SourceVideo {
        var out = video
        out.lines = [PlayLine(
            name: "在线播放",
            episodes: [Episode(
                name: "播放", url: video.vodID)])]
        return out
    }
}
