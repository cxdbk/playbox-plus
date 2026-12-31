import UIKit
import XCTest
@testable import PlayBoxPlus

final class MacCMSParseTests: XCTestCase {
    func testParseLines() {
        let lines = MacCMSClient.parseLines(
            from: "线路一$$$线路二",
            urls: "第1集$https://a.example/1.m3u8#第2集$https://a.example/2.m3u8$$$正片$https://b.example/v.mp4")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].name, "线路一")
        XCTAssertEqual(lines[0].episodes.count, 2)
        XCTAssertEqual(lines[0].episodes[1].name, "第2集")
        XCTAssertEqual(lines[1].episodes.first?.url,
                       "https://b.example/v.mp4")
    }

    func testParseLinesSkipsBadEpisodes() {
        let lines = MacCMSClient.parseLines(
            from: "", urls: "坏集#第1集$https://a.example/1.mp4")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].name, "线路1")
        XCTAssertEqual(lines[0].episodes.count, 1)
    }
}

final class SubtitleParserTests: XCTestCase {
    func testSRT() {
        let cues = SubtitleParser.parseSRTVTT("""
        1
        00:00:01,000 --> 00:00:03,500
        你好，世界

        2
        00:00:04,000 --> 00:00:06,000
        第二行
        """)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 1, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(cues[1].text, "第二行")
    }

    func testVTT() {
        let cues = SubtitleParser.parseSRTVTT("""
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        Hello
        """)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Hello")
    }

    func testASS() {
        let cues = SubtitleParser.parseASS("""
        [Events]
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(1,2)}你好\\N世界
        """)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "你好\n世界")
    }
}

final class ReverseSourceTests: XCTestCase {
    func testHTMLParseSearchAndStream() {
        let source = VideoSource(name: "HTML源", apiBase: "https://example.com", kind: "html")
        let html = """
        <a href="/videos/abc" title="演示影片"><img data-src="https://img.example/p.jpg">演示影片</a>
        <a href="/about">关于</a>
        """
        let videos = HTMLSourceClient.parseSearch(
            html: html, base: URL(string: "https://example.com")!,
            source: source)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(videos[0].title, "演示影片")
        XCTAssertTrue(videos[0].lines[0].episodes[0].url
            .hasPrefix("htmlpage://"))
        let stream = HTMLSourceClient.extractStream(
            html: #"{"file":"https:\/\/cdn.example\/v.m3u8?token=1"}"#,
            base: URL(string: "https://example.com")!)
        XCTAssertEqual(stream?.absoluteString,
                       "https://cdn.example/v.m3u8?token=1")
        // SupJav cards use single-quoted attributes.
        let single = HTMLSourceClient.parseSearch(
            html: "<a href='video/demo-1'><img src='https://img.example/a.jpg' alt='演示标题'></a>",
            base: URL(string: "https://example.com")!,
            source: source)
        XCTAssertEqual(single.count, 1)
        XCTAssertEqual(single[0].title, "演示标题")
        XCTAssertEqual(single[0].poster,
                       "https://img.example/a.jpg")
    }

    func testTXParseAndConfigImport() throws {
        let source = VideoSource(name: "TX", apiBase: "https://api.example.com", kind: "txapi")
        let json: [String: Any] = ["data": ["list": [
            ["id": 7, "title": "演示剧",
             "m3u8": "https://cdn.example/v.m3u8",
             "pic": "https://img.example/p.jpg"],
        ]]]
        let videos = TXSourceClient.parse(json: json, source: source)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(videos[0].title, "演示剧")
        let config = #"{"sources":[{"name":"源A","api":"https://a.example/api.php/provide/vod/"},{"name":"源B","url":"https://b.example","kind":"html"}]}"#
        let imported = try SourceConfigImport.parse(
            data: Data(config.utf8))
        XCTAssertEqual(imported.count, 2)
        XCTAssertEqual(imported[1].kind, "html")
    }

    func testPresetStationsAndTVBoxImport() throws {
        XCTAssertEqual(VideoSourceStore.presets
            .filter { $0.enabled && !$0.apiBase.isEmpty }
            .map { $0.name },
            ["公版直链", "NASA 影像", "PeerTube 公开", "Wikimedia 视频",
             "黄果", "采集源2", "Jable",
             "JaponX", "LTX", "JavDB"])
        // Dead slots deleted v1.8.67; Perverzija removed
        // 2026-12-28. 2026-12-29 full-chain audit:
        // SupJav play URL unreachable, ONE/TXVlog
        // no-token dead — presets removed (clients
        // kept for user-added). Jable: removed in
        // that audit, then explicitly added back by
        // the user 2026-12-30 with playback-speed
        // work (host race + stream cache + prefetch).
        XCTAssertFalse(VideoSourceStore.presets.contains {
            ["采集源1", "采集源3", "GetAV", "INSAV",
             "MRDS", "HDDJ", "Perverzija",
             "SupJav", "ONE", "TXVlog"]
                .contains($0.name)
        })
        XCTAssertEqual(VideoSourceStore.mockCategories
            .map { $0.name }, ["电影", "电视剧", "动漫"])
        XCTAssertEqual(VideoSourceStore
            .mockVideos(categoryID: "1").count, 9)
        // TVBox config: collection sites kept, spider dropped.
        let tvbox = #"{"sites":[{"key":"a","name":"源A","type":1,"api":"https://a.example/api.php/provide/vod/"},{"key":"b","name":"爬虫","type":3,"api":"csp_X"},{"key":"c","name":"源C","type":0,"api":"https://c.example/api.php/provide/vod/"}]}"#
        let imported = try SourceConfigImport.parse(
            data: Data(tvbox.utf8))
        XCTAssertEqual(imported.map { $0.name }, ["源A", "源C"])
    }

    func testHuangguoParseAndDetail() {
        let source = VideoSource(
            name: "黄果", apiBase: "https://huangguoai.io",
            kind: "huangguo")
        let json: [String: Any] = ["data": ["items": [
            ["id": 12, "title": "演示黄果剧",
             "cover": "https://img.example/p.jpg",
             "episode_count": 21, "score": 9.5,
             "description": "简介"],
        ]]]
        let videos = HuangguoClient.parseItems(
            json: json, source: source)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(videos[0].remarks, "全21集")
        XCTAssertEqual(videos[0].sourceKind, "huangguo")
        let detail: [String: Any] = ["data": [
            "description": "详情简介",
            "episodes": [["ep_num": 1], ["ep_num": 2]],
        ]]
        let detailed = HuangguoClient.applyDetail(
            json: detail, to: videos[0])
        XCTAssertEqual(
            detailed.lines[0].episodes.map { $0.url },
            ["huangguo://12/1", "huangguo://12/2"])
        XCTAssertEqual(HuangguoClient.categories
            .map { $0.id }, ["ai-duanju", "ai-manju"])
    }

    func testManualTokenExtractAndParse() {
        XCTAssertEqual(TokenAPIClient.extractPastedToken(
            " abc123 ", kind: "one"), "abc123")
        XCTAssertEqual(TokenAPIClient.extractPastedToken(
            #"{"token_one":"tok-one","token_txvlog":"tok-tx"}"#,
            kind: "one"), "tok-one")
        XCTAssertEqual(TokenAPIClient.extractPastedToken(
            #"{"data":{"token_txvlog":"tok-tx"}}"#,
            kind: "txapi"), "tok-tx")
        let source = VideoSource(name: "ONE", apiBase: "https://api.example.com", kind: "one")
        let json: [String: Any] = ["data": ["list": [
            ["id": 9, "title": "演示短剧",
             "cover": "https://img.example/p.jpg"],
            ["id": 10, "title": "有直链的剧",
             "m3u8": "https://cdn.example/v.m3u8"],
        ]]]
        let videos = TokenAPIClient.parse(json: json, source: source)
        XCTAssertEqual(videos.count, 2)
        XCTAssertTrue(videos[0].lines[0].episodes[0].url
            .hasPrefix("tokendetail://one/"))
        XCTAssertEqual(videos[1].lines[0].episodes[0].url,
                       "https://cdn.example/v.m3u8")
        XCTAssertEqual(videos[0].sourceKind, "one")
        // ONE real fields from the original IPA.
        let oneJSON: [String: Any] = ["data": ["list": [
            ["video_id": 42, "video_name": "演示ONE片",
             "video_cover": "https://img.example/o.jpg",
             "video_hls": "https://cdn.example/o.m3u8"],
        ]]]
        let oneVideos = TokenAPIClient.parse(
            json: oneJSON, source: source)
        XCTAssertEqual(oneVideos.count, 1)
        XCTAssertEqual(oneVideos[0].vodID, "42")
        XCTAssertEqual(oneVideos[0].poster,
                       "https://img.example/o.jpg")
        XCTAssertEqual(
            oneVideos[0].lines[0].episodes[0].url,
            "https://cdn.example/o.m3u8")
        XCTAssertEqual(TokenAPIClient.oneAPIBases.count, 9)
    }

    func testSubtitleCatParse() {
        let html = #"<a href="/subs/123/Demo.html">Demo 2026</a>"#
        let items = OnlineSubtitles.parseSubtitleCat(html: html)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].source, "SubtitleCat")
    }

    func testJableEmbeddedConfigParse() {
        let source = VideoSource(
            name: "Jable", apiBase: "https://jable.tv",
            kind: "jable")
        XCTAssertEqual(JableClient.categories
            .map { $0.name }, ["最近更新", "全新上市"])
        let html = """
        <div class="video-img-box">
          <img data-src="https://img.example/a.jpg">
          <span class="label">HD</span>
          <h6><a href="/videos/demo-1/">演示标题一</a></h6>
        </div>
        <div class="video-img-box">
          <img data-src="https://img.example/b.jpg">
          <h6><a href="https://jable.tv/videos/demo-2/">演示标题二</a></h6>
        </div>
        """
        let videos = JableClient.parseCards(
            html: html,
            base: URL(string: "https://jable.tv")!,
            source: source)
        XCTAssertEqual(videos.count, 2)
        XCTAssertEqual(videos[0].poster,
                       "https://img.example/a.jpg")
        XCTAssertEqual(videos[0].remarks, "HD")
        XCTAssertEqual(videos[1].poster,
                       "https://img.example/b.jpg")
        XCTAssertTrue(videos[0].lines[0].episodes[0].url
            .hasPrefix("htmlpage://"))
        // Embedded play rule: hlsUrl in detail page.
        let stream = HTMLSourceClient.extractStream(
            html: "hlsUrl = 'https://cdn.example/v.m3u8'",
            base: URL(string: "https://jable.tv")!)
        XCTAssertEqual(stream?.absoluteString,
                       "https://cdn.example/v.m3u8")
        // Speed work: working host races first, and
        // the resolved-stream cache honors its TTL.
        let raced = JableClient.candidateBases(
            source: source,
            workingHost: "www.jable.tv")
            .compactMap(\.host)
        XCTAssertEqual(raced,
                       ["www.jable.tv", "jable.tv"])
        let page = "https://jable.tv/videos/demo-1/"
        let now = Date()
        JableClient.storeStream(
            URL(string: "https://cdn.example/v.m3u8")!,
            page: page, now: now)
        XCTAssertEqual(
            JableClient.cachedStream(
                page: page, now: now)?.absoluteString,
            "https://cdn.example/v.m3u8")
        XCTAssertNil(JableClient.cachedStream(
            page: page,
            now: now.addingTimeInterval(
                JableClient.streamCacheTTL + 1)))
    }

    func testJaponXEmbeddedParseAndPOVDefault() throws {
        // Free-only: 免费观看 is the first/default
        // category (tag 285 aggregated to zero free
        // items on 2026-12-30 — landing on
        // 主观视角·免费 read as a broken source),
        // 主观视角·免费 second; no VIP sections.
        XCTAssertEqual(JaponXClient.headCategories
            .map(\.name),
            ["免费观看", "主观视角·免费"])
        XCTAssertEqual(JaponXClient.headCategories
            .first?.id, "section:free")
        // Empty aggregate explains itself with
        // counts and points at 免费观看.
        let empty = JaponXClient.emptyAggregateError(
            categoryID: "free-pov",
            scannedPages: 18, total: 210)
        XCTAssertTrue(empty.localizedDescription
            .contains("没有免费片"))
        XCTAssertTrue(empty.localizedDescription
            .contains("210"))
        XCTAssertTrue(empty.localizedDescription
            .contains("免费观看"))
        XCTAssertEqual(
            JaponXClient.aggregateCacheTTL(
                videoCount: 3), 600)
        XCTAssertEqual(
            JaponXClient.aggregateCacheTTL(
                videoCount: 0), 120)
        XCTAssertEqual(
            JaponXClient.listQuery(
                categoryID: "free-pov", page: 2),
            "tag=285&page=2")
        XCTAssertEqual(
            JaponXClient.listQuery(
                categoryID: "section:free", page: 1),
            "section=free")
        // VIP markers in any shape drop the item.
        XCTAssertTrue(JaponXClient.isFree(
            item: ["vip": false]))
        XCTAssertFalse(JaponXClient.isFree(
            item: ["vip": true]))
        XCTAssertFalse(JaponXClient.isFree(
            item: ["is_vip": 1]))
        XCTAssertFalse(JaponXClient.isFree(
            item: ["vip": "vip"]))
        let source = VideoSource(
            name: "JaponX",
            apiBase: "https://japonx.net",
            kind: "japonx")
        // Embedded __MOVIE_APP__ JSON with JS escapes.
        let html = "window.__MOVIE_APP__ = "
            + "JSON.parse('{\\u0022catalog\\u0022:"
            + "{\\u0022items\\u0022:[{"
            + "\\u0022id\\u0022:\\u0022abc123"
            + "\\u0022,\\u0022number\\u0022:"
            + "\\u0022DSOD-149\\u0022,"
            + "\\u0022title\\u0022:\\u0022演示"
            + "\\u0022,\\u0022poster\\u0022:"
            + "\\u0022\\/uploads\\/p.jpg"
            + "\\u0022,\\u0022vip\\u0022:true,"
            + "\\u0022qualities\\u0022:[{"
            + "\\u0022id\\u0022:1,"
            + "\\u0022label\\u0022:\\u0022标准"
            + "\\u0022}]}],\\u0022lastPage"
            + "\\u0022:18}}');"
        let root = try XCTUnwrap(
            JaponXClient.embeddedJSON(html: html))
        let catalog = try XCTUnwrap(
            root["catalog"] as? [String: Any])
        let items = try XCTUnwrap(
            catalog["items"] as? [[String: Any]])
        let video = try XCTUnwrap(
            JaponXClient.video(from: items[0],
                               source: source))
        XCTAssertEqual(video.title, "DSOD-149 演示")
        XCTAssertEqual(video.poster,
                       "https://japonx.net/uploads/p.jpg")
        XCTAssertTrue(video.remarks.hasPrefix("VIP"))
        XCTAssertEqual(
            video.lines[0].episodes[0].url,
            "japonx://abc123?type=1")
        // Free-only filter drops the VIP fixture
        // item, keeps a free twin, dedupes by id.
        let freeItem: [String: Any] = [
            "id": "free1", "number": "DSOD-150",
            "title": "免费演示", "vip": false]
        let filtered = JaponXClient.freeVideos(
            items: [items[0], freeItem, freeItem],
            source: source)
        XCTAssertEqual(filtered.map(\.vodID), ["free1"])
        XCTAssertEqual(
            JaponXClient.code(fromTitle: video.title),
            "DSOD-149")
        XCTAssertNil(
            JaponXClient.code(fromTitle: "没有番号"))
        // Play response: free src vs VIP refusal.
        let ok = Data(#"{"code":200,"msg":"success","data":{"src":"https://cdn.example/v.m3u8?sig=x","type":"application/x-mpegURL"}}"#.utf8)
        XCTAssertEqual(
            try JaponXClient.parsePlayResponse(
                data: ok, status: 200).absoluteString,
            "https://cdn.example/v.m3u8?sig=x")
        let vip = Data(#"{"code":-1,"msg":"Please log in first","data":{}}"#.utf8)
        XCTAssertThrowsError(
            try JaponXClient.parsePlayResponse(
                data: vip, status: 200)) { error in
            XCTAssertTrue(error.localizedDescription
                .contains("VIP"))
            // Guides to the in-app login entry.
            XCTAssertTrue(error.localizedDescription
                .contains("源管理"))
            XCTAssertTrue(error.localizedDescription
                .contains("登录"))
        }
        // Play POST carries the saved login cookie
        // (fixture value only) + CSRF, same UA as
        // the login page; anonymous stays cookieless.
        let play = try JaponXClient.makePlayRequest(
            playURL: URL(
                string: "https://japonx.net"
                    + "/frontend/play/abc123")!,
            watchURL: URL(
                string: "https://japonx.net"
                    + "/watch/abc123")!,
            csrf: "csrf-fixture", type: 2,
            cookie: "session=fixture")
        XCTAssertEqual(play.httpMethod, "POST")
        XCTAssertEqual(
            play.value(forHTTPHeaderField: "Cookie"),
            "session=fixture")
        XCTAssertFalse(play.httpShouldHandleCookies)
        XCTAssertEqual(
            play.value(
                forHTTPHeaderField: "X-CSRF-TOKEN"),
            "csrf-fixture")
        XCTAssertEqual(
            play.value(forHTTPHeaderField: "User-Agent"),
            SiteCookieStore.browserUA)
        let anon = try JaponXClient.makePlayRequest(
            playURL: URL(
                string: "https://japonx.net"
                    + "/frontend/play/abc123")!,
            watchURL: URL(
                string: "https://japonx.net"
                    + "/watch/abc123")!,
            csrf: "csrf-fixture", type: 1,
            cookie: nil)
        XCTAssertNil(
            anon.value(forHTTPHeaderField: "Cookie"))
        // Login marker key is per-host, distinct
        // from the cookie key itself.
        XCTAssertEqual(
            SiteCookieStore.loginMarkerKey(
                host: "JaponX.net"),
            "pb-site-login-saved-japonx.net")
        // 1080p cap: quality variants sort best
        // at/under 1080 first, 4K last.
        let qualityItem: [String: Any] = [
            "id": "q1", "number": "DSOD-151",
            "title": "画质演示", "vip": false,
            "qualities": [
                ["id": 1, "label": "4K"],
                ["id": 2, "label": "720p"],
                ["id": 3, "label": "1080p"],
                ["id": 4, "label": "480p"],
            ],
        ]
        let qualityVideo = try XCTUnwrap(
            JaponXClient.video(from: qualityItem,
                               source: source))
        XCTAssertEqual(
            qualityVideo.lines[0].episodes
                .map(\.name),
            ["1080p", "720p", "480p", "4K"])
        XCTAssertEqual(
            PlaybackQuality.bestEpisode(
                lines: qualityVideo.lines)?.name,
            "1080p")
    }

    func testPlaybackQualityPriority() {
        XCTAssertEqual(
            PlaybackQuality.height(fromLabel: "1080p"),
            1080)
        XCTAssertEqual(
            PlaybackQuality.height(fromLabel: "4K"),
            2160)
        XCTAssertEqual(
            PlaybackQuality.height(fromLabel: "超清"),
            1080)
        XCTAssertNil(
            PlaybackQuality.height(fromLabel: "第1集"))
        // Series line: first episode wins, quality
        // in a later episode name never reorders.
        let series = [PlayLine(
            name: "采集源2", episodes: [
                Episode(name: "第1集",
                        url: "https://cdn.example/1.m3u8"),
                Episode(name: "第2集 1080p",
                        url: "https://cdn.example/2.m3u8"),
            ])]
        XCTAssertEqual(
            PlaybackQuality.bestEpisode(
                lines: series)?.name, "第1集")
        // Magnet-only lines have no playable
        // stream (JavDB/LTX detail 播放 stays
        // the取链云播 path, never a fake stream).
        let magnetOnly = [PlayLine(
            name: "磁链", episodes: [
                Episode(
                    name: "取磁链",
                    url: "javdbdetail://abc123"),
            ])]
        XCTAssertNil(
            PlaybackQuality.bestEpisode(
                lines: magnetOnly))
        XCTAssertFalse(PlaybackQuality
            .isPlayableStream("magnet:?xt=urn:btih:x"))
        XCTAssertTrue(PlaybackQuality
            .isPlayableStream("japonx://1?type=1"))
        XCTAssertTrue(PlaybackQuality
            .isPlayableStream("htmlpage://https://jable.tv/x"))
    }
}

final class AutoSubtitleTests: XCTestCase {
    func testScoreMatchesTitleAndEpisode() {
        XCTAssertGreaterThan(
            AutoSubtitle.score(video: "庆余年 第3集",
                               candidate: "庆余年.E03.1080p.srt"),
            0.5)
        // Wrong episode never mounts, even glued to the title.
        XCTAssertEqual(
            AutoSubtitle.score(video: "庆余年 第3集",
                               candidate: "庆余年.E04.srt"), 0)
        XCTAssertEqual(
            AutoSubtitle.score(video: "庆余年 第3集",
                               candidate: "庆余年E04.srt"), 0)
        XCTAssertLessThan(
            AutoSubtitle.score(video: "庆余年",
                               candidate: "完全无关的电影.srt"),
            0.5)
    }

    func testBestLocalAndKeyword() {
        let files = [URL(fileURLWithPath: "/tmp/庆余年.E03.srt"),
                     URL(fileURLWithPath: "/tmp/别的.srt")]
        XCTAssertEqual(
            AutoSubtitle.bestLocal(video: "庆余年 第3集",
                                   files: files)?
                .lastPathComponent, "庆余年.E03.srt")
        XCTAssertEqual(AutoSubtitle.keyword(for: "庆余年 第3集"),
                       "庆余年")
    }

    /// Same-directory sidecar (1.8.222):
    /// exact stem wins, language tags next,
    /// prefix-sharing names never match.
    func testSidecarRankAndPick() {
        XCTAssertEqual(
            AutoSubtitle.sidecarRank(
                videoStem: "movie",
                candidateName: "movie.srt"), 0)
        XCTAssertEqual(
            AutoSubtitle.sidecarRank(
                videoStem: "Movie",
                candidateName: "movie.ASS"), 0)
        XCTAssertEqual(
            AutoSubtitle.sidecarRank(
                videoStem: "movie",
                candidateName: "movie.zh.srt"), 1)
        XCTAssertEqual(
            AutoSubtitle.sidecarRank(
                videoStem: "movie",
                candidateName: "movie.简体.vtt"), 1)
        XCTAssertEqual(
            AutoSubtitle.sidecarRank(
                videoStem: "movie",
                candidateName: "movie.en.srt"), 2)
        XCTAssertNil(AutoSubtitle.sidecarRank(
            videoStem: "movie",
            candidateName: "movie2.srt"))
        XCTAssertNil(AutoSubtitle.sidecarRank(
            videoStem: "movie",
            candidateName: "movie.2024.srt"))
        XCTAssertNil(AutoSubtitle.sidecarRank(
            videoStem: "movie",
            candidateName: "movie.extended.srt"))
        XCTAssertNil(AutoSubtitle.sidecarRank(
            videoStem: "movie",
            candidateName: "other.srt"))
        XCTAssertNil(AutoSubtitle.sidecarRank(
            videoStem: "movie",
            candidateName: "movie.txt"))

        let video = URL(
            fileURLWithPath: "/tmp/films/movie.mkv")
        let candidates = [
            "movie.en.srt", "movie.zh.ass",
            "movie2.srt", "movie.2024.srt",
        ].map {
            URL(fileURLWithPath: "/tmp/films/\($0)")
        }
        XCTAssertEqual(
            AutoSubtitle.pickSidecar(
                videoURL: video,
                candidates: candidates)?
                .lastPathComponent,
            "movie.zh.ass",
            "Chinese tag beats English")
        XCTAssertEqual(
            AutoSubtitle.pickSidecar(
                videoURL: video,
                candidates: candidates + [
                    URL(fileURLWithPath:
                        "/tmp/films/movie.vtt"),
                    URL(fileURLWithPath:
                        "/tmp/films/movie.srt"),
                ])?.lastPathComponent,
            "movie.srt",
            "exact stem wins, srt before vtt")
        XCTAssertNil(AutoSubtitle.pickSidecar(
            videoURL: video,
            candidates: [
                URL(fileURLWithPath:
                    "/tmp/films/other.srt"),
            ]))
    }

    /// End to end: a mounted/local video with
    /// a same-name .srt beside it auto-mounts
    /// that file; no sidecar is just nil from
    /// the finder (mount then falls through).
    @MainActor
    func testSidecarAutoMountBesideVideo() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-sidecar-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let video = dir.appendingPathComponent(
            "sidecar-movie.mkv")
        try Data(repeating: 0, count: 16).write(to: video)
        XCTAssertNil(
            AutoSubtitle.sidecarSubtitle(for: video))
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n你好\n"
        try Data(srt.utf8).write(
            to: dir.appendingPathComponent(
                "sidecar-movie.srt"))
        XCTAssertEqual(
            AutoSubtitle.sidecarSubtitle(for: video)?
                .lastPathComponent,
            "sidecar-movie.srt")
        // Network URLs never sidecar-match.
        XCTAssertNil(AutoSubtitle.sidecarSubtitle(
            for: URL(string:
                "https://example.com/sidecar-movie.mkv")!))

        let store = SubtitleStore.shared
        store.clear()
        defer { store.clear() }
        let mounted = await AutoSubtitle.mount(
            videoTitle: "sidecar-movie.mkv",
            videoURL: video)
        XCTAssertEqual(mounted, "sidecar-movie.srt")
        XCTAssertEqual(store.loadedName, "sidecar-movie.srt")
        XCTAssertEqual(store.ownerTitle, "sidecar-movie.mkv")
        XCTAssertFalse(store.cues.isEmpty)
    }

    @MainActor
    func testSubtitleAutoDeletesWithVideo() {
        let store = SubtitleStore.shared
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n你好\n"
        XCTAssertTrue(store.load(data: Data(srt.utf8),
                                 filename: "a.srt",
                                 owner: "庆余年 第3集",
                                 auto: true))
        // Another video ending does not clear it.
        store.clearIfOwner("别的视频")
        XCTAssertEqual(store.loadedName, "a.srt")
        // Its own video ending deletes it.
        store.clearIfOwner("庆余年 第3集")
        XCTAssertNil(store.loadedName)
        XCTAssertTrue(store.cues.isEmpty)
    }
}

final class SubtitlePositionTests: XCTestCase {
    func testClampRanges() {
        XCTAssertEqual(
            SubtitlePosition.clampHorizontal(0.2), 0.2)
        XCTAssertEqual(
            SubtitlePosition.clampHorizontal(9),
            SubtitlePosition.horizontalRange.upperBound)
        XCTAssertEqual(
            SubtitlePosition.clampHorizontal(-9),
            SubtitlePosition.horizontalRange.lowerBound)
        XCTAssertEqual(
            SubtitlePosition.clampVertical(9),
            SubtitlePosition.verticalRange.upperBound)
        XCTAssertEqual(
            SubtitlePosition.clampVertical(-9),
            SubtitlePosition.verticalRange.lowerBound)
        // Default is inside both ranges.
        XCTAssertTrue(SubtitlePosition.horizontalRange
            .contains(0))
        XCTAssertTrue(SubtitlePosition.verticalRange
            .contains(0))
    }

    func testPixelOffsetSignAndScale() {
        let size = CGSize(width: 400, height: 800)
        // Default: no shift.
        XCTAssertEqual(
            SubtitlePosition.pixelOffset(
                horizontal: 0, vertical: 0, in: size),
            .zero)
        // Right + up: +x, -y (SwiftUI offset space).
        let rightUp = SubtitlePosition.pixelOffset(
            horizontal: 0.25, vertical: 0.5, in: size)
        XCTAssertEqual(rightUp.width, 100, accuracy: 0.001)
        XCTAssertEqual(rightUp.height, -400, accuracy: 0.001)
        // Left + down: -x, +y.
        let leftDown = SubtitlePosition.pixelOffset(
            horizontal: -0.25, vertical: -0.05, in: size)
        XCTAssertEqual(leftDown.width, -100, accuracy: 0.001)
        XCTAssertEqual(leftDown.height, 40, accuracy: 0.001)
        // Out-of-range inputs clamp instead of leaving
        // the screen.
        let clamped = SubtitlePosition.pixelOffset(
            horizontal: 9, vertical: 9, in: size)
        XCTAssertEqual(
            clamped.width,
            SubtitlePosition.horizontalRange.upperBound
                * 400, accuracy: 0.001)
        XCTAssertEqual(
            clamped.height,
            -SubtitlePosition.verticalRange.upperBound
                * 800, accuracy: 0.001)
        XCTAssertTrue(SubtitlePosition.isDefault(
            horizontal: 0, vertical: 0))
        XCTAssertFalse(SubtitlePosition.isDefault(
            horizontal: 0.01, vertical: 0))
    }

    @MainActor
    func testStorePersistsClampsAndResets() {
        let store = SubtitleStore.shared
        let oldX = store.offsetX, oldY = store.offsetY
        defer { store.offsetX = oldX; store.offsetY = oldY }
        let defaults = UserDefaults.standard

        store.offsetX = 0.2
        store.offsetY = 0.6
        XCTAssertFalse(store.isPositionDefault)
        XCTAssertEqual(
            defaults.double(
                forKey: "pb-subtitle-offset-x"),
            0.2, accuracy: 0.001)
        XCTAssertEqual(
            defaults.double(
                forKey: "pb-subtitle-offset-y"),
            0.6, accuracy: 0.001)

        // Writes beyond the slider range clamp, in the
        // property and in what gets persisted.
        store.offsetX = 9
        store.offsetY = -9
        XCTAssertEqual(
            store.offsetX,
            SubtitlePosition.horizontalRange.upperBound)
        XCTAssertEqual(
            store.offsetY,
            SubtitlePosition.verticalRange.lowerBound)
        XCTAssertEqual(
            defaults.double(
                forKey: "pb-subtitle-offset-x"),
            store.offsetX, accuracy: 0.001)

        store.resetPosition()
        XCTAssertEqual(store.offsetX, 0)
        XCTAssertEqual(store.offsetY, 0)
        XCTAssertTrue(store.isPositionDefault)
        XCTAssertEqual(
            defaults.double(
                forKey: "pb-subtitle-offset-x"), 0)
        XCTAssertEqual(
            defaults.double(
                forKey: "pb-subtitle-offset-y"), 0)
    }
}

final class SubtitleFontStyleTests: XCTestCase {
    func testSongtiOptionAndPersistenceValue() {
        XCTAssertTrue(
            SubtitleFontStyle.allCases.contains(.songti))
        XCTAssertEqual(SubtitleFontStyle.songti.label, "宋体")
        // Persisted raw value round-trips; existing
        // styles keep their stored values.
        XCTAssertEqual(
            SubtitleFontStyle(
                rawValue: SubtitleFontStyle.songti.rawValue),
            .songti)
        XCTAssertEqual(
            SubtitleFontStyle(rawValue: "serif"), .serif)
        XCTAssertEqual(
            SubtitleFontStyle(rawValue: "system"), .system)
    }

    func testSongtiFontExistsOnIOS() {
        // Songti SC is not preinstalled on iOS (CI #127),
        // so uiFont must still resolve: installed Songti
        // face if present, else system serif design.
        let font = SubtitleFontStyle.songti.uiFont(size: 18)
        XCTAssertEqual(font.pointSize, 18)
        if let name = SubtitleFontStyle
            .resolvedSongtiName() {
            XCTAssertEqual(font.fontName, name)
        } else {
            XCTAssertTrue(font.fontDescriptor
                .symbolicTraits.contains(.traitMonoSpace)
                == false)
            XCTAssertNotNil(font.fontDescriptor
                .withDesign(.serif))
        }
    }

    @MainActor
    func testStorePersistsSongti() {
        let store = SubtitleStore.shared
        let old = store.fontStyle
        defer { store.fontStyle = old }
        store.fontStyle = .songti
        XCTAssertEqual(
            UserDefaults.standard.string(
                forKey: "pb-subtitle-font"),
            SubtitleFontStyle.songti.rawValue)
    }

    func testMacCMSExpandCategories() throws {
        // 采集源2: parent ids list empty, children carry
        // content — expand 父·子, keep childless tops.
        let json = """
        [{"type_id":1,"type_name":"电影","type_pid":0},
         {"type_id":6,"type_name":"动作片","type_pid":1},
         {"type_id":30,"type_name":"伦理片","type_pid":0}]
        """
        let items = try JSONDecoder().decode(
            [MacCMSClient.CategoryItem].self,
            from: Data(json.utf8))
        let cats = MacCMSClient.expandCategories(items)
        XCTAssertEqual(cats.map { $0.name },
                       ["电影·动作片", "伦理片"])
        XCTAssertEqual(cats.map { $0.id }, ["6", "30"])
    }
}
