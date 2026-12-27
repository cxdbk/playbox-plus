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
        XCTAssertEqual(media.first?.episodeCount, 46)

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
        // No episode spelled out in the upload title:
        // unlabelled, so auto-match fallback only.
        XCTAssertEqual(video.first?.episodeExplicit, false)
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
        XCTAssertEqual(candidates.first?.episodeExplicit,
                       true)
        // Unlabelled file: the template was queried by
        // episode, so it counts as the requested one.
        XCTAssertEqual(candidates.last?.episode, 3)
        XCTAssertEqual(candidates.last?.episodeExplicit,
                       true)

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

    func testDanmakuPresetAPIs() {
        XCTAssertEqual(DanmakuStore.presetAPIs.count, 5)
        XCTAssertEqual(
            DanmakuStore.presetAPIs.map { $0.name },
            ["弹幕API-1", "弹幕API-2", "弹幕API-3",
             "弹幕API-4", "弹幕API-5"])
        for preset in DanmakuStore.presetAPIs {
            XCTAssertEqual(preset.kind, "dandan")
            XCTAssertTrue(preset.builtin)
            XCTAssertTrue(preset.enabled)
            XCTAssertTrue(preset.url.hasPrefix("https://"))
            XCTAssertNotNil(DanmakuClient.dandanSearchURL(
                base: preset.url, name: "庆余年", episode: 1))
        }
        // Fresh installs: presets first, B站 after.
        XCTAssertEqual(DanmakuStore.builtins.count, 6)
        XCTAssertEqual(DanmakuStore.builtins.last?.kind,
                       "bilibili")
    }

    func testDanmakuPresetMigrationOnce() {
        let old = [
            DanmakuSource(name: "B站直连", kind: "bilibili",
                          builtin: true),
            DanmakuSource(name: "我的源", kind: "dandan",
                          url: "https://example.com/x"),
        ]
        let migrated = DanmakuStore.applyingPresets(
            to: old, seeded: false)
        XCTAssertEqual(migrated.count, 7)
        XCTAssertEqual(
            Array(migrated.prefix(5)).map { $0.name },
            DanmakuStore.presetAPIs.map { $0.name })
        XCTAssertEqual(Array(migrated.suffix(2)), old)
        // Already-present preset address is not duplicated
        // (trailing slash ignored).
        var withOne = old
        withOne.append(DanmakuSource(
            name: "改过名", kind: "dandan",
            url: DanmakuStore.presetAPIs[0].url + "/"))
        let deduped = DanmakuStore.applyingPresets(
            to: withOne, seeded: false)
        XCTAssertEqual(deduped.count, 3 + 4)
        XCTAssertTrue(deduped.contains {
            $0.name == "改过名"
        })
        // Old empty placeholders are cleaned up once;
        // a configured one stays.
        let withPlaceholders = [
            DanmakuSource(name: "FongMi弹幕搜索",
                          kind: "fongmi", builtin: true),
            DanmakuSource(name: "弹弹play兼容",
                          kind: "dandan",
                          url: "https://example.com/d",
                          builtin: true),
        ]
        let cleaned = DanmakuStore.applyingPresets(
            to: withPlaceholders, seeded: false)
        XCTAssertEqual(cleaned.count, 5 + 1)
        XCTAssertFalse(cleaned.contains {
            $0.name == "FongMi弹幕搜索"
        })
        XCTAssertTrue(cleaned.contains {
            $0.name == "弹弹play兼容"
        })
        // Seeded installs are untouched: a deleted preset
        // never resurrects.
        XCTAssertEqual(
            DanmakuStore.applyingPresets(
                to: old, seeded: true), old)
        XCTAssertEqual(
            DanmakuStore.applyingPresets(
                to: [], seeded: true), [])
    }

    func testDanmakuAutoOrderAndExplicitEpisode() {
        XCTAssertEqual(
            DanmakuClient.explicitEpisodeNumber(
                in: "庆余年_01"), 1)
        XCTAssertEqual(
            DanmakuClient.explicitEpisodeNumber(
                in: "【qq】 庆余年第二季 第1集 范闲"), 1)
        XCTAssertNil(DanmakuClient.explicitEpisodeNumber(
            in: "【qq】 荣誉：年度卓越演员——张若昀"))
        func candidate(_ id: String, _ episode: Int,
                       _ explicit: Bool)
            -> DanmakuCandidate {
            DanmakuCandidate(
                id: id, sourceName: "弹幕API-1",
                kind: "dandan", title: id, episode: episode,
                episodeExplicit: explicit,
                locator: .dandanEpisode(
                    base: "https://example.com",
                    episodeID: 1))
        }
        let ordered = DanmakuClient.autoOrder([
            candidate("花絮", 1, false),
            candidate("第五集", 5, true),
            candidate("第一集", 1, true),
            candidate("第一集备用", 1, true),
        ], episode: 1)
        XCTAssertEqual(ordered.map { $0.id },
                       ["第一集", "第一集备用", "花絮",
                        "第五集"])
    }

    // MARK: Auto-match across sources

    private func autoCandidate(
        _ id: String, source: String = "弹幕API-1",
        title: String, episode: Int = 1,
        explicit: Bool = true, detail: String? = nil,
        episodeCount: Int? = nil,
        locator: DanmakuCandidateLocator? = nil)
        -> DanmakuCandidate {
        DanmakuCandidate(
            id: id, sourceName: source, kind: "dandan",
            title: title, episode: episode,
            episodeExplicit: explicit,
            episodeCount: episodeCount, detail: detail,
            locator: locator ?? .dandanEpisode(
                base: "https://\(id).example.com",
                episodeID: 1))
    }

    private func autoResult(
        _ candidate: DanmakuCandidate, count: Int)
        -> DanmakuAutoResult {
        DanmakuAutoResult(
            candidate: candidate,
            comments: (0..<count).map {
                DanmakuComment(
                    time: Double($0), mode: 1,
                    color: 0xFFFFFF, text: "弹幕")
            })
    }

    func testDanmakuAutoTitleScoreAndExtra() {
        let name = "庆余年第二季"
        let exact = DanmakuClient.autoTitleScore(
            candidateTitle: "庆余年第二季", name: name)
        XCTAssertNotNil(exact)
        // Season spellings are the same season.
        XCTAssertEqual(
            DanmakuClient.autoTitleScore(
                candidateTitle: "庆余年2", name: name),
            exact)
        XCTAssertEqual(
            DanmakuClient.autoTitleScore(
                candidateTitle: "庆余年 第2季 第1集",
                name: name),
            exact)
        XCTAssertEqual(
            DanmakuClient.autoTitleScore(
                candidateTitle: "庆余年 S02E01", name: name),
            exact)
        XCTAssertEqual(
            DanmakuClient.autoTitleScore(
                candidateTitle:
                    "庆余年 Season 2 Episode 1",
                name: name),
            exact)
        // Upload titles carrying the title + episode.
        XCTAssertNotNil(DanmakuClient.autoTitleScore(
            candidateTitle: "【庆余年第二季】第1集 范闲",
            name: name))
        // Known season mismatch never matches; a
        // seasonless candidate matches but scores less.
        XCTAssertNil(DanmakuClient.autoTitleScore(
            candidateTitle: "庆余年第一季", name: name))
        let seasonless = DanmakuClient.autoTitleScore(
            candidateTitle: "庆余年", name: name)
        XCTAssertNotNil(seasonless)
        XCTAssertLessThan(seasonless ?? 999, exact ?? 0)
        XCTAssertNil(DanmakuClient.autoTitleScore(
            candidateTitle: "葬送的芙莉莲", name: name))
        XCTAssertNotNil(DanmakuClient.autoTitleScore(
            candidateTitle: "芙莉莲",
            name: "葬送的芙莉莲"))

        // 花絮 detail disqualifies even an explicit
        // episode match; watching the 花絮 itself does
        // not.
        let extra = autoCandidate(
            "extra", title: name, detail: "第1集 花絮")
        XCTAssertTrue(DanmakuClient.isAutoExtra(
            extra, name: name))
        XCTAssertNil(DanmakuClient.autoMatchScore(
            extra, name: name, episode: 1))
        XCTAssertFalse(DanmakuClient.isAutoExtra(
            autoCandidate("extra2", title: "庆余年花絮"),
            name: "庆余年花絮"))
        // Wrong episode, unlabelled episode, and past
        // the known total are all ineligible strict.
        XCTAssertNil(DanmakuClient.autoMatchScore(
            autoCandidate("wrong", title: name,
                          episode: 5),
            name: name, episode: 1))
        XCTAssertNil(DanmakuClient.autoMatchScore(
            autoCandidate("unlabelled", title: name,
                          explicit: false),
            name: name, episode: 1))
        XCTAssertNil(DanmakuClient.autoMatchScore(
            autoCandidate("past-end", title: name,
                          episode: 2, episodeCount: 1),
            name: name, episode: 2))
        XCTAssertNotNil(DanmakuClient.autoMatchScore(
            autoCandidate("ok", title: name,
                          detail: "第1集"),
            name: name, episode: 1))
    }

    func testDanmakuAutoFetchPlanStrictCrossSource() {
        let name = "庆余年第二季"
        let plan = DanmakuClient.autoFetchPlan(
            groups: [
                [autoCandidate(
                    "extra", title: name,
                    detail: "第1集 花絮"),
                 autoCandidate(
                    "wrong", title: name, episode: 5),
                 autoCandidate(
                    "seasonless", title: "庆余年"),
                 autoCandidate("exact1", title: name)],
                [autoCandidate(
                    "unlabelled", source: "弹幕API-2",
                    title: name, explicit: false,
                    detail: "正片"),
                 autoCandidate(
                    "exact2", source: "弹幕API-2",
                    title: name)],
                [autoCandidate(
                    "alias", source: "B站直连",
                    title: "Joy of Life"),
                 autoCandidate(
                    "exact3", source: "B站直连",
                    title: name)],
            ],
            name: name, episode: 1)
        // Best title match per source first (round
        // robin), then the next match; 花絮/错集/
        // unlabelled/alias never enter the plan while
        // strict matches exist.
        XCTAssertEqual(plan.map { $0.id },
                       ["exact1", "exact2", "exact3",
                        "seasonless"])
    }

    func testDanmakuAutoFetchPlanCapsFetches() {
        // 6 sources (preset 5 + B站) with 4 strict
        // matches each: 12 comment fetches total, the
        // best 2 per source, every source represented
        // before any second fetch.
        let groups = (1...6).map { source in
            (1...4).map { index in
                autoCandidate(
                    "s\(source)-c\(index)",
                    source: "源\(source)",
                    title: "庆余年第二季")
            }
        }
        let plan = DanmakuClient.autoFetchPlan(
            groups: groups, name: "庆余年第二季",
            episode: 1)
        XCTAssertEqual(
            plan.count,
            DanmakuClient.autoMaxCommentFetches)
        XCTAssertEqual(
            Array(plan.prefix(6)).map { $0.sourceName },
            (1...6).map { "源\($0)" })
        let perSource = Dictionary(
            grouping: plan, by: { $0.sourceName })
        XCTAssertEqual(perSource.count, 6)
        XCTAssertTrue(perSource.values.allSatisfy {
            $0.count == 2
        })
        XCTAssertEqual(Set(plan.map { $0.id }).count,
                       plan.count)
        // Same comments behind two sources fetch once.
        let shared = DanmakuCandidateLocator
            .dandanEpisode(
                base: "https://example.com",
                episodeID: 9)
        let deduped = DanmakuClient.autoFetchPlan(
            groups: [
                [autoCandidate(
                    "first", title: "庆余年第二季",
                    locator: shared)],
                [autoCandidate(
                    "second", source: "弹幕API-2",
                    title: "庆余年第二季",
                    locator: shared)],
            ],
            name: "庆余年第二季", episode: 1)
        XCTAssertEqual(deduped.map { $0.id }, ["first"])
    }

    func testDanmakuAutoFetchPlanFallback() {
        let name = "庆余年第二季"
        // No strict candidate anywhere (alias title,
        // unlabelled 正片): fallback plans those, but
        // 花絮 and explicit wrong episodes stay out.
        let plan = DanmakuClient.autoFetchPlan(
            groups: [
                [autoCandidate(
                    "extra", title: name,
                    detail: "花絮"),
                 autoCandidate(
                    "wrong", title: name, episode: 5),
                 autoCandidate(
                    "alias", title: "Joy of Life")],
                [autoCandidate(
                    "unlabelled", source: "弹幕API-2",
                    title: name, explicit: false,
                    detail: "正片")],
            ],
            name: name, episode: 1)
        XCTAssertEqual(plan.map { $0.id },
                       ["alias", "unlabelled"])
        // Fallback fetches are capped tighter.
        let many = (1...4).map { source in
            (1...4).map { index in
                autoCandidate(
                    "f\(source)-c\(index)",
                    source: "源\(source)",
                    title: "Joy of Life")
            }
        }
        let capped = DanmakuClient.autoFetchPlan(
            groups: many, name: name, episode: 1)
        XCTAssertEqual(
            capped.count,
            DanmakuClient.autoFallbackMaxCommentFetches)
        XCTAssertEqual(
            Array(capped.prefix(4)).map {
                $0.sourceName
            },
            (1...4).map { "源\($0)" })
    }

    func testDanmakuBestAutoResultMostComments() {
        let name = "庆余年第二季"
        let exact = autoCandidate("exact", title: name)
        let seasonless = autoCandidate(
            "seasonless", source: "弹幕API-2",
            title: "庆余年")
        // Count wins over title score and source order:
        // the first source no longer wins by being
        // first, and >=30 is not "good enough" to stop.
        XCTAssertEqual(
            DanmakuClient.bestAutoResult(
                [autoResult(exact, count: 100),
                 autoResult(seasonless, count: 500)],
                name: name)?.candidate.id,
            "seasonless")
        // Sparse results are compared too.
        XCTAssertEqual(
            DanmakuClient.bestAutoResult(
                [autoResult(exact, count: 12),
                 autoResult(seasonless, count: 29)],
                name: name)?.candidate.id,
            "seasonless")
        // Ties: better title match, then earlier plan
        // order.
        XCTAssertEqual(
            DanmakuClient.bestAutoResult(
                [autoResult(seasonless, count: 100),
                 autoResult(exact, count: 100)],
                name: name)?.candidate.id,
            "exact")
        let exact2 = autoCandidate(
            "exact2", source: "弹幕API-3", title: name)
        XCTAssertEqual(
            DanmakuClient.bestAutoResult(
                [autoResult(exact, count: 100),
                 autoResult(exact2, count: 100)],
                name: name)?.candidate.id,
            "exact")
        XCTAssertNil(DanmakuClient.bestAutoResult(
            [autoResult(exact, count: 0)], name: name))
        XCTAssertNil(DanmakuClient.bestAutoResult(
            [], name: name))
    }

    func testDanmakuParseEpisodeEvidence() throws {
        // B站 upload spelling out another episode is
        // recorded as that episode, not the requested
        // one, so auto-match excludes it.
        let bilibili = DanmakuSource(
            name: "B站直连", kind: "bilibili",
            builtin: true)
        let video = DanmakuClient.parseBilibiliCandidates(
            items: [[
                "title": "庆余年第二季 第5集",
                "bvid": "BV1xx411c7mD",
            ]],
            type: "video", source: bilibili, episode: 1)
        XCTAssertEqual(video.first?.episode, 5)
        XCTAssertEqual(video.first?.episodeExplicit, true)
        if let candidate = video.first {
            XCTAssertNil(DanmakuClient.autoMatchScore(
                candidate, name: "庆余年第二季",
                episode: 1))
        } else {
            XCTFail("expected a video candidate")
        }
        // Same for template files.
        let fongmi = DanmakuSource(
            name: "配置弹幕源", kind: "fongmi",
            url: "https://example.com/s?name={name}"
                + "&episode={episode}")
        let searchURL = try XCTUnwrap(
            DanmakuClient.fongmiSearchURL(
                template: fongmi.url, name: "庆余年",
                episode: 3))
        let files = DanmakuClient.parseFongmiCandidates(
            data: Data(#"""
            [{"name":"庆余年 第5集",
              "url":"https://example.com/5.xml"},
             {"name":"庆余年 备用",
              "url":"https://example.com/3.xml"}]
            """#.utf8),
            source: fongmi, name: "庆余年", episode: 3,
            searchURL: searchURL)
        XCTAssertEqual(files.map { $0.episode }, [5, 3])
        XCTAssertEqual(
            files.map { $0.episodeExplicit },
            [true, true])
    }

    // MARK: Mounted-but-invisible regressions

    func testDanmakuMountNoticeText() {
        XCTAssertEqual(
            DanmakuStore.mountNoticeText(count: 1234),
            "已挂载 1234 条弹幕")
        XCTAssertEqual(
            DanmakuStore.mountNoticeText(count: 1),
            "已挂载 1 条弹幕")
    }

    func testDanmakuDisplaySettingsClampedVisible() {
        // Stored 0 / garbage must never render invisible.
        XCTAssertEqual(DanmakuLayout.clampedFontSize(0), 17)
        XCTAssertEqual(
            DanmakuLayout.clampedFontSize(.nan), 17)
        XCTAssertEqual(DanmakuLayout.clampedFontSize(4), 12)
        XCTAssertEqual(DanmakuLayout.clampedFontSize(99), 28)
        XCTAssertEqual(DanmakuLayout.clampedOpacity(0), 0.9)
        XCTAssertEqual(
            DanmakuLayout.clampedOpacity(-1), 0.9)
        XCTAssertEqual(
            DanmakuLayout.clampedOpacity(0.05), 0.2)
        XCTAssertEqual(DanmakuLayout.clampedOpacity(2), 1)
        XCTAssertEqual(DanmakuLayout.clampedSpeed(0), 1)
        XCTAssertEqual(DanmakuLayout.clampedSpeed(0.1), 0.5)
        XCTAssertEqual(DanmakuLayout.clampedSpeed(9), 2)
    }

    func testDanmakuActiveWindowAndEntry() {
        func comment(_ time: Double, _ mode: Int = 1)
            -> DanmakuComment {
            DanmakuComment(time: time, mode: mode,
                           color: 0xFFFFFF, text: "弹幕\(time)")
        }
        let comments = [comment(0), comment(5),
                        comment(9.9), comment(10),
                        comment(10.1), comment(30)]
        // At t=10: 0 has crossed (11s travel at 1x is
        // not yet over at age 10, so it is still on
        // screen leaving), future ones excluded.
        let active = DanmakuLayout.activeComments(
            comments, at: 10, speed: 1)
        XCTAssertEqual(active.map { $0.time },
                       [0, 5, 9.9, 10])
        // At t=11.5 the t=0 comment has left.
        XCTAssertFalse(
            DanmakuLayout.activeComments(
                comments, at: 11.5, speed: 1)
                .contains { $0.time == 0 })
        // Top/bottom dwell is shorter than travel.
        let topped = [comment(0, 5), comment(0, 4),
                      comment(0, 1)]
        XCTAssertEqual(
            DanmakuLayout.activeComments(
                topped, at: 7, speed: 1).map { $0.mode },
            [1])
        // Faster danmaku speed = shorter window.
        XCTAssertTrue(
            DanmakuLayout.activeComments(
                comments, at: 10, speed: 2)
                .allSatisfy { $0.time >= 4.5 })
        XCTAssertTrue(
            DanmakuLayout.activeComments(
                [], at: 10, speed: 1).isEmpty)
        XCTAssertTrue(
            DanmakuLayout.activeComments(
                comments, at: .nan, speed: 1).isEmpty)
    }

    func testDanmakuActiveCapKeepsMidScreen() {
        // 600 comments inside one travel window: the cap
        // must sample across the window, not keep only
        // the newest still entering at the right edge.
        let comments = (0..<600).map {
            DanmakuComment(time: Double($0) / 100,
                           mode: 1, color: 0xFFFFFF,
                           text: "第\($0)条")
        }
        let active = DanmakuLayout.activeComments(
            comments, at: 6, speed: 1)
        XCTAssertEqual(active.count, DanmakuLayout.maxActive)
        XCTAssertLessThan(active.first?.time ?? 99, 0.5)
        XCTAssertGreaterThan(active.last?.time ?? 0, 5.5)
    }

    func testDanmakuXPositionEntersImmediately() {
        let width: CGFloat = 390
        let textWidth = DanmakuLayout.estimatedTextWidth(
            "好看好看", fontSize: 17)
        XCTAssertGreaterThan(textWidth, 60)
        // Age 0: left edge exactly on the right edge.
        let start = DanmakuLayout.xPosition(
            mode: 1, age: 0, width: width,
            textWidth: textWidth, speed: 1)
        XCTAssertEqual(start - textWidth / 2, width,
                       accuracy: 0.001)
        // Half a second in it is already partly visible
        // (old fixed +160pt start needed ~2-3s).
        let entered = DanmakuLayout.xPosition(
            mode: 1, age: 0.5, width: width,
            textWidth: textWidth, speed: 1)
        XCTAssertLessThan(entered - textWidth / 2, width)
        // End of travel: right edge on the left edge.
        let end = DanmakuLayout.xPosition(
            mode: 1,
            age: DanmakuLayout.travelDuration(speed: 1),
            width: width, textWidth: textWidth, speed: 1)
        XCTAssertEqual(end + textWidth / 2, 0,
                       accuracy: 0.001)
        // Top/bottom stay centred.
        XCTAssertEqual(
            DanmakuLayout.xPosition(
                mode: 5, age: 3, width: width,
                textWidth: textWidth, speed: 1),
            width / 2)
    }

    func testDanmakuLaneAndYInsideFrame() {
        let item = DanmakuComment(
            time: 12.5, mode: 1, color: 0, text: " lane ")
        let lane = DanmakuLayout.lane(for: item, lanes: 8)
        XCTAssertTrue((0..<8).contains(lane))
        XCTAssertEqual(
            lane, DanmakuLayout.lane(for: item, lanes: 8))
        XCTAssertEqual(
            DanmakuLayout.lane(for: item, lanes: 1), 0)
        // Short landscape height: every lane/mode centre
        // stays inside the frame.
        for height in [CGFloat(300), 390, 844] {
            let lanes = DanmakuLayout.laneCount(
                height: height, laneHeight: 25)
            XCTAssertTrue((3...8).contains(lanes))
            for mode in [1, 4, 5] {
                for laneIndex in 0..<lanes {
                    let y = DanmakuLayout.yPosition(
                        mode: mode, lane: laneIndex,
                        laneHeight: 25, height: height)
                    XCTAssertGreaterThanOrEqual(y, 12.5)
                    XCTAssertLessThanOrEqual(
                        y, height - 12.5)
                }
            }
        }
    }

    func testDanmakuEffectiveTimeSync() {
        let anchor = Date(timeIntervalSince1970: 1000)
        // Paused: frozen at the anchor like the picture.
        XCTAssertEqual(
            DanmakuLayout.effectiveTime(
                anchorTime: 42, anchorDate: anchor,
                now: anchor.addingTimeInterval(30),
                isPlaying: false, rate: 1),
            42)
        // Playing between 0.5s polls: extrapolates.
        XCTAssertEqual(
            DanmakuLayout.effectiveTime(
                anchorTime: 42, anchorDate: anchor,
                now: anchor.addingTimeInterval(0.4),
                isPlaying: true, rate: 1),
            42.4, accuracy: 0.001)
        // 倍速 scales, and the cap stops a buffering
        // kernel running danmaku ahead of the picture.
        XCTAssertEqual(
            DanmakuLayout.effectiveTime(
                anchorTime: 42, anchorDate: anchor,
                now: anchor.addingTimeInterval(0.4),
                isPlaying: true, rate: 2),
            42.8, accuracy: 0.001)
        XCTAssertEqual(
            DanmakuLayout.effectiveTime(
                anchorTime: 42, anchorDate: anchor,
                now: anchor.addingTimeInterval(30),
                isPlaying: true, rate: 1),
            42.75, accuracy: 0.001)
        // Garbage rate falls back to 1x.
        XCTAssertEqual(
            DanmakuLayout.effectiveTime(
                anchorTime: 42, anchorDate: anchor,
                now: anchor.addingTimeInterval(0.4),
                isPlaying: true, rate: 0),
            42.4, accuracy: 0.001)
    }

    func testDanmakuParseDropsBadTimes() {
        let xml = """
        <i><d p="-3,1,25,16777215,0,0,a,1">负</d>\
        <d p="nan,1,25,16777215,0,0,a,2">坏</d>\
        <d p="2,1,25,16777215,0,0,a,3">好</d></i>
        """
        let comments = DanmakuClient.parse(Data(xml.utf8))
        XCTAssertEqual(comments.map { $0.text }, ["好"])
    }

    func testAspectOnlyFitFill() {
        XCTAssertEqual(PlayerAspect.allCases.count, 2)
        XCTAssertEqual(PlayerAspect.fit.next, .fill)
        XCTAssertEqual(PlayerAspect.fill.next, .fit)
    }
}
