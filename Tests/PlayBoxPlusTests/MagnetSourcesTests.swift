import XCTest
@testable import PlayBoxPlus

final class MagnetSourcesTests: XCTestCase {
    private let ltxSource = VideoSource(
        name: "LTX", apiBase: "https://ltxlib.dpdns.org",
        preset: true, kind: "ltx")
    private let javdbSource = VideoSource(
        name: "JavDB", apiBase: "https://javdb.com",
        preset: true, kind: "javdb")

    // MARK: LTX SSR

    func testLTXParseInitHomepage() throws {
        let html = """
        <html><head><script id="__LTX_INIT__">
        {"firstPage":{"items":[
          {"code":"SNIS-614","title":"Original",
           "title_zh":"中文标题","actors":["演员甲","演员乙"],
           "date":"2024-01-02","maker":"厂商",
           "cover":"https://img.example.com/c.jpg",
           "url":"https://javdb.com/v/abc123",
           "score":4.5,"genres":[12,"34"],
           "subtitle":true,"size":"5.2GB",
           "link":"","gated":true},
          {"code":"ABC-001","title":"Has Link",
           "actors":[],"date":"2023-05-06","maker":"",
           "cover":"","url":"","score":0,"genres":[],
           "subtitle":false,"size":"",
           "link":"magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567",
           "gated":false}
        ],"genres":{"12":"剧情","34":"字幕版"}}}
        </script></head></html>
        """
        let data = try XCTUnwrap(
            LTXClient.parseInit(html: html))
        XCTAssertEqual(data.items.count, 2)
        XCTAssertEqual(data.genreNames["12"], "剧情")
        XCTAssertEqual(data.genreNames["34"], "字幕版")

        let gated = LTXClient.video(
            from: data.items[0], source: ltxSource,
            genreNames: data.genreNames)
        XCTAssertEqual(gated.vodID, "SNIS-614")
        XCTAssertEqual(gated.title, "SNIS-614 中文标题")
        XCTAssertEqual(gated.typeName, "剧情/字幕版")
        XCTAssertTrue(gated.remarks.contains("★4.5"))
        XCTAssertTrue(gated.remarks.contains("字幕"))
        XCTAssertTrue(gated.intro.contains("演员甲"))
        // Gated link → JavDB detail placeholder.
        XCTAssertEqual(
            gated.lines.first?.episodes.first?.url,
            "javdbpage://https://javdb.com/v/abc123")

        let linked = LTXClient.video(
            from: data.items[1], source: ltxSource,
            genreNames: data.genreNames)
        let episode = try XCTUnwrap(
            linked.lines.first?.episodes.first)
        XCTAssertTrue(episode.url.hasPrefix("magnet:"))
        XCTAssertTrue(
            MagnetLinkEpisodes.isDownloadLink(episode.url))
    }

    func testLTXParseInitDetailAndGenreArray() throws {
        let html = """
        <script id=__LTX_INIT__>
        {"item":{"code":"XYZ-999","title":"Detail",
         "link":"ed2k://|file|a.mp4|123|0123456789abcdef0123456789abcdef|/",
         "genres":[{"code":7,"name":"分类七"}]},
         "genres":[{"id":7,"name":"分类七"}]}
        </script>
        """
        let data = try XCTUnwrap(
            LTXClient.parseInit(html: html))
        XCTAssertEqual(data.genreNames["7"], "分类七")
        let item = try XCTUnwrap(
            LTXClient.findItem(in: data, code: "XYZ-999"))
        let video = LTXClient.video(
            from: item, source: ltxSource,
            genreNames: data.genreNames)
        XCTAssertEqual(video.typeName, "分类七")
        XCTAssertTrue(
            video.lines.first?.episodes.first?.url
                .hasPrefix("ed2k://") ?? false)
    }

    func testLTXNormalizedCode() {
        XCTAssertEqual(
            LTXClient.normalizedCode("snis614"), "SNIS-614")
        XCTAssertEqual(
            LTXClient.normalizedCode("SNIS-614"), "SNIS-614")
        XCTAssertNil(LTXClient.normalizedCode("演员名字"))
        XCTAssertNil(LTXClient.normalizedCode("abc"))
    }

    func testLTXBalancedJSONWithBracesInStrings() {
        let json = LTXClient.balancedJSON(
            from: #"{"a":"} not end","b":1} trailing"#)
        XCTAssertEqual(json, #"{"a":"} not end","b":1}"#)
    }

    // MARK: JavDB HTML

    func testJavDBParseCards() {
        let html = """
        <div class="movie-list">
          <a href="/v/abc123" class="box">
            <div class="cover">
              <img src="https://img.example.com/a.jpg">
            </div>
            <div class="video-title">
              <strong>SNIS-614</strong> 某标题
            </div>
            <div class="meta">2024-01-02</div>
          </a>
          <a href="https://javdb.com/v/def456" class="box">
            <img data-src="https://img.example.com/b.jpg">
            <strong>ABC-001</strong> 另一标题
          </a>
          <a href="/v/abc123">duplicate</a>
        </div>
        """
        let videos = JavDBClient.parseCards(
            html: html, source: javdbSource)
        XCTAssertEqual(videos.count, 2)
        XCTAssertEqual(videos[0].vodID, "abc123")
        XCTAssertTrue(videos[0].title.contains("SNIS-614"))
        XCTAssertEqual(videos[0].poster,
                       "https://img.example.com/a.jpg")
        XCTAssertEqual(videos[0].year, "2024")
        XCTAssertEqual(
            videos[0].lines.first?.episodes.first?.url,
            "javdbdetail://abc123")
        XCTAssertEqual(videos[1].poster,
                       "https://img.example.com/b.jpg")
    }

    func testJavDBParseMagnetsWithSizeAndSubtitle() {
        let html = """
        <div id="magnets-content">
          <div class="item">
            <a href="magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&amp;dn=SNIS-614">
              SNIS-614-C.mp4</a>
            <span class="tag is-warning">字幕</span>
            <span class="meta">5.2GB</span>
          </div>
          <div class="item">
            <a data-clipboard-text="magnet:?xt=urn:btih:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb">
              copy</a>
            <span class="meta">1.1GB</span>
          </div>
          <a href="magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&amp;dn=dup">dup</a>
          <a href="ed2k://|file|movie.mp4|123456|0123456789abcdef0123456789abcdef|/">ed2k</a>
        </div>
        """
        let episodes = JavDBClient.parseMagnets(html: html)
        XCTAssertEqual(episodes.count, 3)
        XCTAssertTrue(episodes[0].url.hasPrefix("magnet:"))
        XCTAssertFalse(episodes[0].url.contains("&amp;"))
        XCTAssertTrue(episodes[0].name.contains("5.2GB"))
        XCTAssertTrue(episodes[0].name.contains("字幕"))
        XCTAssertTrue(episodes[1].name.contains("1.1GB"))
        XCTAssertTrue(episodes[2].url.hasPrefix("ed2k://"))
        for episode in episodes {
            XCTAssertTrue(MagnetLinkEpisodes
                .isDownloadLink(episode.url))
        }
    }

    // MARK: Cookie header / challenge

    func testCookieHeaderDomainFilter() {
        let header = SiteCookieStore.header(
            cookies: [
                (name: "cf_clearance", value: "v1",
                 domain: ".javdb.com"),
                (name: "session", value: "v2",
                 domain: "javdb.com"),
                (name: "other", value: "v3",
                 domain: ".example.com"),
                (name: "session", value: "v2b",
                 domain: ".javdb.com"),
            ],
            host: "javdb.com")
        XCTAssertEqual(
            header, "cf_clearance=v1; session=v2b")
    }

    func testMergedCookieHeaderDefaultsUnderSaved() {
        let merged = SiteCookieStore.mergedHeader(
            defaults: ["over18": "1"],
            saved: "cf_clearance=abc; over18=1")
        XCTAssertEqual(
            merged, "over18=1; cf_clearance=abc")
        XCTAssertEqual(
            SiteCookieStore.mergedHeader(
                defaults: ["over18": "1"], saved: nil),
            "over18=1")
        XCTAssertNil(SiteCookieStore.mergedHeader(
            defaults: [:], saved: nil))
        // Empty later value must not wipe saved login.
        XCTAssertEqual(
            SiteCookieStore.mergedHeader(
                defaults: [:],
                saved: "session=abc; session="),
            "session=abc")
    }

    func testJavDBCookieHostPrioritized() {
        let hosts = JavDBClient.prioritizedHosts(
            ["javdb36.com", "javdb.com", "javdb37.com"]
        ) { $0 == "javdb.com" }
        XCTAssertEqual(
            hosts,
            ["javdb36.com", "javdb.com", "javdb37.com"])
        let rotated = JavDBClient.prioritizedHosts(
            ["a.com", "b.com", "c.com"]
        ) { $0 == "c.com" }
        XCTAssertEqual(rotated, ["a.com", "c.com", "b.com"])
    }

    func testParseMagnetsPercentEncoded() {
        let html = "<a data-clipboard-text=\"magnet%3A"
            + "%3Fxt%3Durn%3Abtih%3A"
            + "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
            + "%26dn%3Dx\">copy</a>"
        let episodes = JavDBClient.parseMagnets(html: html)
        XCTAssertEqual(episodes.count, 1)
        XCTAssertTrue(episodes[0].url.hasPrefix("magnet:"))
    }

    func testChallengeDetection() {
        XCTAssertTrue(GatedSiteFetch.isChallenge(
            status: 403, body: ""))
        XCTAssertTrue(GatedSiteFetch.isChallenge(
            status: 200,
            body: "<title>Just a moment...</title>"))
        XCTAssertFalse(GatedSiteFetch.isChallenge(
            status: 200,
            body: "<script id=__LTX_INIT__>{}</script>"
                + "turnstile widget"))
        let error = GatedSiteFetch.verificationError(
            status: 403)
        XCTAssertTrue(error.localizedDescription
            .contains("过验证"))
    }

    func testJSIntermediateChallengeDetection() {
        // 200, small, no title, no cards, bounce script.
        XCTAssertTrue(GatedSiteFetch.isChallenge(
            status: 200,
            body: "<html><head><script src=\"/cdn-cgi/x.js\">"
                + "</script><script>window.location=\"/\""
                + "</script></head><body></body></html>"))
        // Titled normal page with scripts is not one.
        XCTAssertFalse(GatedSiteFetch.isChallenge(
            status: 200,
            body: "<title>JavDB</title>"
                + "<script src=\"/app.js\"></script>"
                + "<a href=\"/v/abc123\">SNIS-614</a>"))
        // LTX SSR payload page is not one either.
        XCTAssertFalse(GatedSiteFetch.isChallenge(
            status: 200,
            body: "<script id=__LTX_INIT__>{}</script>"
                + "<script>document.cookie=\"a=b\"</script>"))
    }

    func testJavDBPageClassification() {
        // Login wall: password form, no content.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "<title>登录</title><form "
                    + "action=\"/login\"><input "
                    + "type=\"password\"></form>",
                acceptPassed: false),
            .loginWall)
        // Same markup but expected content present
        // (hidden login modal): normal.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "<input type=\"password\">"
                    + "<a href=\"/v/abc123\">x</a>",
                acceptPassed: true),
            .normal)
        // 200, no content, no wall markers.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200, body: "<title>x</title>",
                acceptPassed: false),
            .noContent)
        // Non-200 without wall markers: upstream.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 500, body: "<title>err</title>",
                acceptPassed: false),
            .upstream)
        // Regression 2026-12-31: login-walled
        // detail page (no magnets, accept failed)
        // still links other /v/ pages and carries
        // the login modal — must classify as
        // loginWall, never normal, or the backend
        // proxy returns a magnet-less page as
        // success and no fallback ever runs.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "<title>详情</title>"
                    + "<a href=\"/v/other1\">x</a>"
                    + "<input type=\"password\">",
                acceptPassed: false),
            .loginWall)
        // Same shape without login markers:
        // noContent, still not normal.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "<title>详情</title>"
                    + "<a href=\"/v/other1\">x</a>",
                acceptPassed: false),
            .noContent)
        // Region block wins over everything.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "Due to copyright restrictions, "
                    + "access is prohibited in the country",
                acceptPassed: false),
            .regionBlocked)
        XCTAssertTrue(JavDBClient.loginWallError()
            .localizedDescription.contains("需要登录"))
    }

    func testJavDBParkedDomainAndBackoff() {
        // Lapsed numbered mirror serving a for-sale
        // page (javdb36.com live 2026-12-30) is its
        // own class, not no_content.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "<h1>This domain is for sale</h1>",
                acceptPassed: false),
            .parkedDomain)
        XCTAssertTrue(JavDBClient.isParkedDomain(
            html: "Buy this domain"))
        XCTAssertFalse(JavDBClient.isParkedDomain(
            html: "<title>JavDB</title>"))
        // Content present beats a stray sale phrase.
        XCTAssertEqual(
            JavDBClient.classify(
                status: 200,
                body: "domain for sale"
                    + "<a href=\"/v/abc\">x</a>",
                acceptPassed: true),
            .normal)
        // Failure backoff window math.
        let failedAt = Date(
            timeIntervalSince1970: 1_000)
        XCTAssertEqual(
            JavDBClient.backoffRemaining(
                failedAt: failedAt,
                now: failedAt.addingTimeInterval(10)),
            JavDBClient.failureBackoff - 10)
        XCTAssertEqual(
            JavDBClient.backoffRemaining(
                failedAt: failedAt,
                now: failedAt.addingTimeInterval(
                    JavDBClient.failureBackoff + 5)),
            0)
    }

    func testJavDBSearchPageAcceptance() {
        XCTAssertTrue(JavDBClient.acceptsSearchPage(
            html: "<a href=\"/v/abc123\">"
                + "<strong>SNIS-614</strong></a>",
            source: javdbSource))
        XCTAssertTrue(JavDBClient.acceptsSearchPage(
            html: "<title>搜索</title><p>没有找到相关影片</p>",
            source: javdbSource))
        // Login/intermediate pages are not accepted
        // as an empty search result.
        XCTAssertFalse(JavDBClient.acceptsSearchPage(
            html: "<form action=\"/login\">"
                + "<input type=\"password\"></form>",
            source: javdbSource))
    }

    // MARK: JavDB region block / mirror rotation

    func testJavDBRegionBlockedDetection() {
        // The real copyright page (HTTP 200).
        XCTAssertTrue(JavDBClient.isRegionBlocked(html: """
        <html><body><p>Due to copyright restrictions,
        access to this site is prohibited in the country
        where your internet is located.</p></body></html>
        """))
        // Sentence split across markup still matches.
        XCTAssertTrue(JavDBClient.isRegionBlocked(html:
            "<p>Due to <b>copyright restrictions</b>, "
            + "access is prohibited in the country</p>"))
        XCTAssertTrue(JavDBClient.isRegionBlocked(html:
            "<p>因版权限制，您所在国家/地区禁止访问本站</p>"))
        // Normal page footer must not match.
        XCTAssertFalse(JavDBClient.isRegionBlocked(html:
            "<footer>© JavDB 版权所有</footer>"
            + "<a href=\"/v/abc123\">SNIS-614</a>"))
        XCTAssertFalse(JavDBClient.isRegionBlocked(html:
            "<div class=\"movie-list\"></div>"))
        let error = JavDBClient.regionBlockedError(
            triedHosts: ["javdb.com", "javdb36.com"])
        XCTAssertTrue(error.localizedDescription
            .contains("地区封锁"))
        XCTAssertTrue(error.localizedDescription
            .contains("换一个地区的节点"))
        XCTAssertTrue(error.localizedDescription
            .contains("自定义域名"))
    }

    func testJavDBNormalizedHost() {
        XCTAssertEqual(
            JavDBClient.normalizedHost("javdb36.com"),
            "javdb36.com")
        XCTAssertEqual(
            JavDBClient.normalizedHost(
                " https://JavDB36.com/v/abc123 "),
            "javdb36.com")
        XCTAssertEqual(
            JavDBClient.normalizedHost(
                "https://javdb36.com:443/"),
            "javdb36.com")
        XCTAssertNil(JavDBClient.normalizedHost(""))
        XCTAssertNil(JavDBClient.normalizedHost("没域名"))
        XCTAssertNil(JavDBClient.normalizedHost(
            "javdb 36.com"))
    }

    func testJavDBCandidateHostsOrder() {
        // Custom first, then last working, then the
        // configured address, then built-in mirrors;
        // duplicates removed.
        let hosts = JavDBClient.candidateHosts(
            custom: "https://mirror.example.com/",
            apiBase: "https://javdb.com",
            working: "javdb37.com")
        XCTAssertEqual(hosts.first, "mirror.example.com")
        XCTAssertEqual(hosts[1], "javdb37.com")
        XCTAssertEqual(hosts[2], "javdb.com")
        XCTAssertTrue(hosts.contains("javdb36.com"))
        XCTAssertEqual(
            hosts.filter { $0 == "javdb37.com" }.count, 1)
        XCTAssertEqual(
            hosts.filter { $0 == "javdb.com" }.count, 1)
        // No custom/working: source address, then mirrors.
        let plain = JavDBClient.candidateHosts(
            custom: nil, apiBase: "https://javdb.com",
            working: nil)
        XCTAssertEqual(plain.first, "javdb.com")
        XCTAssertTrue(plain.count > 2)
        // 后台热推域名排在配置地址后、内置前。
        let remote = JavDBClient.candidateHosts(
            custom: nil, apiBase: "https://javdb36.com",
            working: nil,
            remote: ["javdb36.com", "mirror2.example.com"])
        XCTAssertEqual(remote[0], "javdb36.com")
        XCTAssertEqual(remote[1], "mirror2.example.com")
    }

    func testJavDBCustomDomainPersists() {
        let saved = JavDBClient.customDomain
        defer { JavDBClient.customDomain = saved }
        JavDBClient.customDomain = "https://javdb36.com/"
        XCTAssertEqual(
            JavDBClient.customDomain, "javdb36.com")
        XCTAssertEqual(
            JavDBClient.effectiveBaseURL(
                source: javdbSource)?.host,
            "javdb36.com")
        JavDBClient.customDomain = nil
        XCTAssertNil(JavDBClient.customDomain)
        XCTAssertEqual(
            JavDBClient.effectiveBaseURL(
                source: javdbSource)?.host,
            "javdb.com")
    }

    func testAdminNormalizedKindNewSources() {
        XCTAssertEqual(
            AdminBackend.normalizedKind("ltx"), "ltx")
        XCTAssertEqual(
            AdminBackend.normalizedKind("JavDB"), "javdb")
    }

    func testCookieHeaderSubdomainAndEmptyDuplicate() {
        // Verification cookie set on www.<host> must
        // not be dropped; a stale empty duplicate must
        // not overwrite the real value.
        let header = SiteCookieStore.header(
            cookies: [
                (name: "verify", value: "real",
                 domain: "www.ltxlib.dpdns.org"),
                (name: "verify", value: "",
                 domain: "ltxlib.dpdns.org"),
                (name: "other", value: "x",
                 domain: ".example.com"),
            ],
            host: "ltxlib.dpdns.org")
        XCTAssertEqual(header, "verify=real")
    }

    func testCookieHeaderParseAndWebViewSeed() {
        // Saved header -> pairs -> HTTPCookies for
        // seeding the shared web-view store; values
        // with "=" survive, empties are dropped.
        let pairs = SiteCookieStore.parseHeader(
            "cf_clearance=abc=def; session=xyz; "
            + "empty=; novalue")
        XCTAssertEqual(pairs.map(\.name),
                       ["cf_clearance", "session"])
        XCTAssertEqual(pairs.first?.value, "abc=def")
        // Header-direct overload: the Keychain is
        // unavailable in the unsigned simulator
        // (CI #192), and this test is about cookie
        // construction, not Keychain persistence.
        let cookies = SiteCookieStore.webViewCookies(
            header: "cf_clearance=abc; session=xyz",
            host: "ltxlib.dpdns.org")
        XCTAssertEqual(
            Set(cookies.map(\.name)),
            ["cf_clearance", "session"])
        XCTAssertTrue(cookies.allSatisfy {
            $0.domain == "ltxlib.dpdns.org"
                && $0.path == "/"
        })
        // No saved header -> no seed cookies.
        XCTAssertTrue(SiteCookieStore.webViewCookies(
            host: "no-such-host.example").isEmpty)
        // Live session wins: seeding must not
        // overwrite cookies the store already holds
        // (LTX 安全会话 rotation).
        let toSeed = SiteCookieStore.cookiesToSeed(
            saved: cookies,
            existingNames: ["cf_clearance"])
        XCTAssertEqual(toSeed.map(\.name), ["session"])
    }

    func testLTXGatedFlagAndPosterFallback() throws {
        let html = """
        <script id=__LTX_INIT__>
        {"gated":true,"mode":"movie","firstPage":
         {"items":[{"code":"SNIS-614","title":"T",
          "cover":"https://c0.example.com/c.jpg",
          "shot":"https://shot.example.com/s.jpg",
          "url":"https://javdb.com/v/abc","link":""}],
          "genres":{}}}
        </script>
        """
        let data = try XCTUnwrap(
            LTXClient.parseInit(html: html))
        XCTAssertTrue(data.gated)
        let video = LTXClient.video(
            from: data.items[0], source: ltxSource,
            genreNames: [:])
        XCTAssertEqual(video.poster,
                       "https://c0.example.com/c.jpg")
        XCTAssertEqual(video.posterFallback,
                       "https://shot.example.com/s.jpg")
    }

    func testLTXLiveGenreArrayNames() throws {
        // Live shape verified 2026-12-29:
        // {"c7=148":["主觀視角","POV","主観"]} in
        // firstPage.genres — first name wins, and
        // categories must not come up empty.
        let html = """
        <script id=__LTX_INIT__>
        {"firstPage":{"items":[],
         "genres":{"c7=148":["主觀視角","POV","主観"],
                   "c1=103":["戀物癖","Fetish"]}},
         "gated":true}
        </script>
        """
        let data = try XCTUnwrap(
            LTXClient.parseInit(html: html))
        XCTAssertEqual(data.genreNames["c7=148"],
                       "主觀視角")
        XCTAssertEqual(data.genreNames["c1=103"],
                       "戀物癖")
        XCTAssertEqual(data.genreNames.count, 2)
    }

    func testLTXGroupedGenresAndItemGenreNames() throws {
        // Grouped facets (c7=148 form the site's own
        // ?genre= links use) nested away from
        // firstPage.genres, plus names carried on the
        // items themselves: categories must not come
        // up empty (device report: LTX 源没有分类）.
        let html = """
        <script id=__LTX_INIT__>
        {"firstPage":{"items":[
          {"code":"ABC-001","title":"T",
           "cover":"covers/abc.jpg",
           "shot":"http://img.example.com/s.jpg",
           "genres":[{"code":"148","name":"主观视角"}],
           "url":"","link":""}]},
         "meta":{"genres":{"c7":[
           {"code":"148","name":"主观视角"},
           {"code":149,"name":"另一类"}],
          "c1":{"3":"剧情"}}}}
        </script>
        """
        let data = try XCTUnwrap(
            LTXClient.parseInit(html: html))
        XCTAssertEqual(data.genreNames["c7=148"],
                       "主观视角")
        XCTAssertEqual(data.genreNames["c7=149"],
                       "另一类")
        XCTAssertEqual(data.genreNames["c1=3"], "剧情")
        // No duplicate chip under the bare id.
        XCTAssertNil(data.genreNames["148"])
        // Item genre code is the bare number; the
        // grouped category id still matches it, and
        // the type name resolves through the group.
        XCTAssertTrue(LTXClient.genreMatches(
            LTXClient.genreCodes(of: data.items[0]),
            categoryID: "c7=148"))
        let video = LTXClient.video(
            from: data.items[0], source: ltxSource,
            genreNames: data.genreNames)
        XCTAssertEqual(video.typeName, "主观视角")
        // Relative cover resolves against the site;
        // http preview upgrades to https (ATS).
        XCTAssertEqual(
            video.poster,
            "https://ltxlib.dpdns.org/covers/abc.jpg")
        XCTAssertEqual(
            video.posterFallback,
            "https://img.example.com/s.jpg")
    }

    func testLTXListCoverDetailPreview() {
        // 列表封面图，详情预览图： the grid never falls
        // back to the preview shot for LTX; detail
        // puts the preview first, cover second.
        var video = SourceVideo(
            sourceID: UUID(), sourceName: "LTX",
            vodID: "ABC-001", title: "T",
            poster: "https://img.example.com/cover.jpg",
            remarks: "", year: "", area: "",
            typeName: "LTX", intro: "", lines: [],
            sourceKind: "ltx")
        video.posterFallback =
            "https://img.example.com/shot.jpg"
        XCTAssertEqual(
            PosterImage.imageURLs(
                video: video, previewFirst: false)
                .map(\.absoluteString),
            ["https://img.example.com/cover.jpg"])
        XCTAssertEqual(
            PosterImage.imageURLs(
                video: video, previewFirst: true)
                .map(\.absoluteString),
            ["https://img.example.com/shot.jpg",
             "https://img.example.com/cover.jpg"])
        // Non-LTX sources keep cover-then-fallback.
        video.sourceKind = "javdb"
        XCTAssertEqual(
            PosterImage.imageURLs(
                video: video, previewFirst: false)
                .map(\.absoluteString),
            ["https://img.example.com/cover.jpg",
             "https://img.example.com/shot.jpg"])
    }

    func testLTXNormalizedImageURL() {
        let base = URL(string: "https://ltxlib.dpdns.org")
        XCTAssertEqual(
            LTXClient.normalizedImageURL(
                "//img.example.com/a.jpg", base: base),
            "https://img.example.com/a.jpg")
        XCTAssertEqual(
            LTXClient.normalizedImageURL(
                "/covers/a b.jpg", base: base),
            "https://ltxlib.dpdns.org/covers/a%20b.jpg")
        XCTAssertEqual(
            LTXClient.normalizedImageURL(
                "  ", base: base), "")
    }

    func testJableCandidateBases() {
        let source = VideoSource(
            name: "Jable", apiBase: "https://jable.tv",
            preset: true, kind: "jable")
        let hosts = JableClient.candidateBases(
            source: source).compactMap(\.host)
        XCTAssertEqual(hosts, ["jable.tv", "www.jable.tv"])
        let custom = VideoSource(
            name: "Jable",
            apiBase: "https://mirror.example.com",
            preset: false, kind: "jable")
        let customHosts = JableClient.candidateBases(
            source: custom).compactMap(\.host)
        XCTAssertEqual(customHosts.first,
                       "mirror.example.com")
        XCTAssertTrue(customHosts.contains("jable.tv"))
    }

    func testJavDBTypeCategoriesAndPaths() {
        XCTAssertEqual(
            JavDBClient.categories.map(\.name),
            ["最新", "有码", "无码", "欧美", "排行"])
        XCTAssertEqual(
            JavDBClient.listPath(
                categoryID: "western", page: 2),
            "/western?page=2")
        XCTAssertEqual(
            JavDBClient.listPath(
                categoryID: "rankings", page: 1),
            "/rankings/movies")
        XCTAssertEqual(
            JavDBClient.listPath(
                categoryID: "latest", page: 1), "/")
    }

    // MARK: 番号磁链备用源 (JavBus / Sukebei / 后台）

    func testCodeMagnetNormalizedCode() {
        XCTAssertEqual(CodeMagnetClient
            .normalizedCode(from: "ABC-123 标题"),
            "ABC-123")
        XCTAssertEqual(CodeMagnetClient
            .normalizedCode(from: "abc123"),
            "ABC-123")
        XCTAssertEqual(CodeMagnetClient
            .normalizedCode(from: "FC2-PPV-1234567"),
            "FC2-PPV-1234567")
        XCTAssertNil(CodeMagnetClient
            .normalizedCode(from: "没有番号"))
    }

    func testCodeMagnetSukebeiRSS() {
        let hashA = String(repeating: "a", count: 40)
        let hashB = String(repeating: "b", count: 40)
        let hashC = String(repeating: "c", count: 40)
        let xml = """
        <rss><channel>
        <item><title><![CDATA[ABC-123 演示 中字]]></title>
        <nyaa:seeders>5</nyaa:seeders>
        <nyaa:size>1.5 GiB</nyaa:size>
        <nyaa:infoHash>\(hashA)</nyaa:infoHash></item>
        <item><title>ABC123 演示</title>
        <nyaa:seeders>50</nyaa:seeders>
        <nyaa:size>2.0 GiB</nyaa:size>
        <nyaa:infoHash>\(hashB)</nyaa:infoHash></item>
        <item><title>XYZ-999 别的片</title>
        <nyaa:seeders>99</nyaa:seeders>
        <nyaa:size>3.0 GiB</nyaa:size>
        <nyaa:infoHash>\(hashC)</nyaa:infoHash></item>
        </channel></rss>
        """
        let episodes = CodeMagnetClient
            .parseSukebeiRSS(xml: xml, code: "ABC-123")
        // Wrong-番号 hit dropped; 做种 desc order.
        XCTAssertEqual(episodes.count, 2)
        XCTAssertTrue(episodes[0].url.contains(hashB))
        XCTAssertTrue(episodes[0].name.contains("做种50"))
        XCTAssertTrue(episodes[1].name.contains("字幕"))
        XCTAssertTrue(episodes.allSatisfy {
            MagnetLinkEpisodes
                .isCompleteDownloadLink($0.url)
        })
    }

    func testCodeMagnetJavBusParamsAndBackend() {
        let html = "var gid = 123456; var uc = 0; "
            + "var img = 'https://img.example/c.jpg';"
        let params = CodeMagnetClient
            .javbusParams(html: html)
        XCTAssertEqual(params?.gid, "123456")
        XCTAssertEqual(params?.uc, "0")
        XCTAssertEqual(params?.img,
                       "https://img.example/c.jpg")
        XCTAssertNil(CodeMagnetClient
            .javbusParams(html: "<html>no params</html>"))
        let hash = String(repeating: "d", count: 40)
        let json = Data("""
        {"ok":true,"code":"ABC-123","magnets":[
          {"name":"1. 磁链 · 2 GB · JavBus",
           "link":"magnet:?xt=urn:btih:\(hash)",
           "source":"JavBus","size":"2 GB","seeders":0},
          {"name":"dup",
           "link":"magnet:?xt=urn:btih:\(hash)&dn=x",
           "source":"Sukebei","size":"","seeders":3},
          {"name":"bad","link":"magnet:?xt=urn:btih:xyz",
           "source":"Sukebei","size":"","seeders":0}]}
        """.utf8)
        let episodes = CodeMagnetClient
            .parseBackendMagnets(data: json)
        XCTAssertEqual(episodes.count, 1)
        XCTAssertTrue(episodes[0].name.contains("JavBus"))
    }

    func testPresetsContainLTXAndJavDB() {
        let kinds = VideoSourceStore.presets.map(\.kind)
        XCTAssertTrue(kinds.contains("ltx"))
        XCTAssertTrue(kinds.contains("javdb"))
        // 合法公开在线源 (2026-12-31): 公版直链 +
        // NASA 影像 both preset and enabled.
        XCTAssertTrue(kinds.contains("publicarchive"))
        XCTAssertTrue(kinds.contains("nasalibrary"))
        XCTAssertTrue(kinds.contains("peertube"))
        XCTAssertTrue(kinds.contains("wikimedia"))
    }
}
