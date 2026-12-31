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
