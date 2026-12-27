import XCTest
import CommonCrypto
@testable import PlayBoxPlus

final class DanmakuConfigTests: XCTestCase {
    private func aesEncrypt(_ plain: Data, key: Data,
                            iv: Data?) -> Data {
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var moved = 0
        let options = CCOptions(
            kCCOptionPKCS7Padding
                | (iv == nil ? kCCOptionECBMode : 0))
        _ = out.withUnsafeMutableBytes { outBuf in
            plain.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyBuf.baseAddress, key.count,
                        iv?.withUnsafeBytes { $0.baseAddress },
                        inBuf.baseAddress, plain.count,
                        outBuf.baseAddress, outBuf.count,
                        &moved)
                }
            }
        }
        return out.prefix(moved)
    }

    private func padEnd16(_ text: String) -> Data {
        Data(String((text + "0000000000000000")
            .prefix(16)).utf8)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    func testMD5ConfigCBC2423() throws {
        let config = #"{"sites":[{"name":"源A","type":1,"api":"https://a.example/api.php/provide/vod/"}]}"#
        let key = "mykey123"
        let iv = "1735689600000"
        let cipher = aesEncrypt(Data(config.utf8),
                                key: padEnd16(key),
                                iv: padEnd16(iv))
        var raw = Data("$#\(key)#$".utf8)
        raw.append(cipher)
        raw.append(Data(iv.utf8))
        let shell = hex(raw)
        XCTAssertTrue(shell.hasPrefix("2423"))
        let imported = try SourceConfigImport.parse(
            data: Data(shell.utf8))
        XCTAssertEqual(imported.map { $0.name }, ["源A"])
    }

    func testMD5ConfigECBPk() throws {
        let config = #"{"sites":[{"name":"源B","type":1,"api":"https://b.example/api.php/provide/vod/"}]}"#
        let cipher = aesEncrypt(Data(config.utf8),
                                key: padEnd16("secret"),
                                iv: nil)
        let imported = try SourceConfigImport.parse(
            data: Data(hex(cipher).utf8),
            sourceURL: "https://example.com/c.txt;pk;secret")
        XCTAssertEqual(imported.map { $0.name }, ["源B"])
    }

    func testDanmakuParseAndSplit() {
        let xml = """
        <i><d p="12.5,1,25,16777215,1700000000,0,abc,1">好看</d>\
        <d p="3,5,25,255,1700000000,0,abc,2">顶部</d></i>
        """
        let comments = DanmakuClient.parse(Data(xml.utf8))
        XCTAssertEqual(comments.count, 2)
        XCTAssertEqual(comments[0].text, "好看")
        XCTAssertEqual(comments[1].mode, 5)
        XCTAssertEqual(comments[1].color, 255)

        let json = #"{"comments":[{"cid":1,"p":"1.5,1,16711680,9","m":"红"}]}"#
        let parsed = DanmakuClient.parse(Data(json.utf8))
        XCTAssertEqual(parsed.first?.color, 16711680)

        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年 第3集").0, "庆余年")
        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年 第3集").1, 3)
        XCTAssertEqual(
            DanmakuStore.splitTitle("Show S01E12").1, 12)
    }

    func testDanmakuCleanTitleAndEpisodeNumber() {
        XCTAssertEqual(
            DanmakuClient.cleanTitle(
                #"<em class="keyword">庆余年</em> 第二季"#),
            "庆余年 第二季")
        XCTAssertEqual(
            DanmakuClient.cleanTitle("A &amp; B&nbsp; C"),
            "A & B C")
        XCTAssertEqual(
            DanmakuClient.cleanTitle("  多余   空格  "),
            "多余 空格")
        XCTAssertEqual(
            DanmakuClient.episodeNumber(
                in: "第3话", fallback: 1), 3)
        XCTAssertEqual(
            DanmakuClient.episodeNumber(
                in: "S01E12", fallback: 1), 12)
        XCTAssertEqual(
            DanmakuClient.episodeNumber(
                in: "OVA 特典", fallback: 5), 5)
        // Prefill split: name without episode suffix.
        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年").0, "庆余年")
        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年").1, 1)
        XCTAssertEqual(
            DanmakuStore.splitTitle("Show S02E05").0, "Show")
        XCTAssertEqual(
            DanmakuStore.splitTitle("Show S02E05").1, 5)
    }

    func testDanmakuBilibiliCandidates() {
        let source = DanmakuSource(
            name: "B站直连", kind: "bilibili", builtin: true)
        let media = DanmakuClient.parseBilibiliCandidates(
            items: [[
                "title": #"<em class="keyword">庆余年</em>"#,
                "season_id": 12345,
                "season_type_name": "电视剧",
                "areas": "内地",
                "index_show": "全46集",
            ], [
                "title": "无季号条目",
            ]],
            type: "media_ft", source: source, episode: 3)
        XCTAssertEqual(media.count, 1)
        XCTAssertEqual(media.first?.title, "庆余年")
        XCTAssertEqual(media.first?.episode, 3)
        XCTAssertEqual(media.first?.sourceName, "B站直连")
        XCTAssertEqual(media.first?.locator,
                       .bilibiliSeason(12345))
        XCTAssertTrue(
            media.first?.detail?.contains("全46集") == true)

        let video = DanmakuClient.parseBilibiliCandidates(
            items: [[
                "title": "庆余年 &amp; 花絮",
                "bvid": "BV1xx411c7mD",
                "author": "某UP主",
                "duration": "12:34",
            ]],
            type: "video", source: source, episode: 1)
        XCTAssertEqual(video.first?.title, "庆余年 & 花絮")
        XCTAssertEqual(video.first?.locator,
                       .bilibiliVideo("BV1xx411c7mD"))
        XCTAssertTrue(
            video.first?.detail?.contains("某UP主") == true)
    }

    func testDanmakuDandanCandidates() {
        let source = DanmakuSource(
            name: "弹弹play兼容", kind: "dandan",
            url: "https://example.com/", builtin: true)
        let json = #"""
        {"animes":[{"animeTitle":"葬送的芙莉莲",
        "typeDescription":"TV","startDate":"2023-09-29",
        "episodeCount":28,
        "episodes":[{"episodeId":1001,
        "episodeTitle":"第3话 杀人魔法"}]}]}
        """#
        let candidates = DanmakuClient.parseDandanCandidates(
            data: Data(json.utf8), source: source,
            base: "https://example.com/", episode: 3)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.title, "葬送的芙莉莲")
        XCTAssertEqual(candidates.first?.episode, 3)
        XCTAssertEqual(candidates.first?.episodeCount, 28)
        XCTAssertEqual(
            candidates.first?.locator,
            .dandanEpisode(base: "https://example.com",
                           episodeID: 1001))
        XCTAssertTrue(candidates.first?.detail?
            .contains("第3话") == true)
        // Garbage / empty base -> no candidates.
        XCTAssertTrue(DanmakuClient.parseDandanCandidates(
            data: Data("{}".utf8), source: source,
            base: "https://example.com", episode: 1).isEmpty)
        XCTAssertTrue(DanmakuClient.parseDandanCandidates(
            data: Data(json.utf8), source: source,
            base: "  ", episode: 1).isEmpty)
        XCTAssertEqual(
            DanmakuClient.dandanSearchURL(
                base: "https://example.com//", name: "芙莉莲",
                episode: 3)?.absoluteString.contains(
                    "/api/v2/search/episodes?anime="), true)
        XCTAssertNil(DanmakuClient.dandanSearchURL(
            base: "", name: "x", episode: 1))
    }

    func testDanmakuFongmiCandidates() throws {
        let source = DanmakuSource(
            name: "FongMi弹幕搜索", kind: "fongmi",
            url: "https://example.com/s?name={name}&episode={episode}",
            builtin: true)
        let searchURL = try XCTUnwrap(
            DanmakuClient.fongmiSearchURL(
                template: source.url, name: "庆余年",
                episode: 3))
        XCTAssertTrue(searchURL.absoluteString
            .contains("episode=3"))
        XCTAssertFalse(searchURL.absoluteString
            .contains("{name}"))
        // No placeholders -> appended as query params.
        let appended = DanmakuClient.fongmiSearchURL(
            template: "https://example.com/s?from=tv",
            name: "庆余年", episode: 2)
        XCTAssertTrue(appended?.absoluteString
            .contains("&name=") == true)
        XCTAssertTrue(appended?.absoluteString
            .contains("episode=2") == true)
        XCTAssertNil(DanmakuClient.fongmiSearchURL(
            template: "  ", name: "x", episode: 1))

        let list = #"""
        [{"name":"庆余年 第3集",
          "url":"https://example.com/danmaku/3.xml"},
         {"title":"庆余年 备用",
          "url":"https://example.com/danmaku/3b.xml"},
         {"name":"缺地址"}]
        """#
        let candidates = DanmakuClient.parseFongmiCandidates(
            data: Data(list.utf8), source: source,
            name: "庆余年", episode: 3, searchURL: searchURL)
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates.first?.title, "庆余年 第3集")
        XCTAssertEqual(
            candidates.first?.locator,
            .remoteFile("https://example.com/danmaku/3.xml"))

        // Wrapped list form.
        let wrapped = #"{"data":[{"name":"甲","url":"https://e.com/a.xml"}]}"#
        XCTAssertEqual(
            DanmakuClient.parseFongmiCandidates(
                data: Data(wrapped.utf8), source: source,
                name: "甲", episode: 1,
                searchURL: searchURL).count, 1)

        // Response already is a danmaku file.
        let direct = #"<i><d p="1,1,25,16777215,0,0,a,1">好</d></i>"#
        let directCandidates = DanmakuClient
            .parseFongmiCandidates(
                data: Data(direct.utf8), source: source,
                name: "庆余年", episode: 3,
                searchURL: searchURL)
        XCTAssertEqual(directCandidates.count, 1)
        XCTAssertEqual(directCandidates.first?.title, "庆余年")
        XCTAssertEqual(directCandidates.first?.locator,
                       .remoteFile(searchURL.absoluteString))

        XCTAssertTrue(DanmakuClient.parseFongmiCandidates(
            data: Data("[]".utf8), source: source,
            name: "庆余年", episode: 3,
            searchURL: searchURL).isEmpty)
    }

    func testDanmakuCandidateDedupe() {
        func candidate(_ id: String, _ title: String)
            -> DanmakuCandidate {
            DanmakuCandidate(
                id: id, sourceName: "B站直连",
                kind: "bilibili", title: title, episode: 1,
                locator: .bilibiliSeason(1))
        }
        let deduped = DanmakuClient.deduped([
            candidate("a", "甲"), candidate("b", "乙"),
            candidate("a", "甲（重复）"),
        ])
        XCTAssertEqual(deduped.map { $0.title }, ["甲", "乙"])
    }

    func testAspectOnlyFitFill() {
        XCTAssertEqual(PlayerAspect.allCases.count, 2)
        XCTAssertEqual(PlayerAspect.fit.next, .fill)
        XCTAssertEqual(PlayerAspect.fill.next, .fit)
    }
}
