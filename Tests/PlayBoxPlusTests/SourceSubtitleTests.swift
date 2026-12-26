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
            ["黄果", "采集源2",
             "Perverzija", "SupJav", "Jable"])
        // Dead slots deleted v1.8.67; ONE/TXVlog token
        // slots kept for the user's own token.
        XCTAssertFalse(VideoSourceStore.presets.contains {
            ["采集源1", "采集源3", "GetAV", "INSAV",
             "MRDS", "HDDJ"].contains($0.name)
        })
        XCTAssertTrue(VideoSourceStore.presets.contains {
            $0.name == "ONE"
        })
        XCTAssertTrue(VideoSourceStore.presets.contains {
            $0.name == "TXVlog"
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
