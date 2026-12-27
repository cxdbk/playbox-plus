import XCTest
@testable import PlayBoxPlus

final class SpiderNormalizeTests: XCTestCase {
    func testMD5URLBecomesSiblingIndexJS() {
        let result = SpiderSources.normalize(
            "https://example.com/cat/index.js.md5")
        XCTAssertEqual(result?.kind, "js")
        let ref = SpiderSources.ref(
            kind: "js", apiBase: result?.apiBase ?? "")
        XCTAssertEqual(ref?.scriptURL.absoluteString,
                       "https://example.com/cat/index.js")
        XCTAssertEqual(ref?.md5URL?.absoluteString,
                       "https://example.com/cat/index.js.md5")
        XCTAssertNil(ref?.site)
    }

    func testDirectJSAndPy() {
        XCTAssertEqual(SpiderSources.normalize(
            "https://example.com/spider.js")?.kind, "js")
        XCTAssertEqual(SpiderSources.normalize(
            "https://example.com/spider.py;md5;abc")?.kind,
            "py")
        XCTAssertNil(SpiderSources.normalize(
            "https://example.com/api.php/provide/vod/"))
        XCTAssertNil(SpiderSources.normalize(
            "csp_XPath"))
    }

    func testFragmentRoundTrip() {
        let apiBase = SpiderSources.makeAPIBase(
            scriptURL: "https://example.com/index.js",
            site: "/spider/douban/3",
            ext: "{\"a\":\"b c\"}",
            md5URL: "https://example.com/index.js.md5")
        let ref = SpiderSources.ref(kind: "js",
                                    apiBase: apiBase)
        XCTAssertEqual(ref?.site, "/spider/douban/3")
        XCTAssertEqual(ref?.ext, "{\"a\":\"b c\"}")
        XCTAssertEqual(ref?.md5URL?.absoluteString,
                       "https://example.com/index.js.md5")
    }

    func testPlaceholderRoundTrip() {
        let source = VideoSource(
            name: "站源",
            apiBase: "https://example.com/index.js#site=%2Fspider%2Fx%2F3",
            kind: "js")
        let url = SpiderSources.placeholderURL(
            source: source, flag: "线路一", id: "ep$1/2")
        XCTAssertTrue(url.hasPrefix(
            "htmlpage://pb-spider://"))
        let page = String(url.dropFirst("htmlpage://".count))
        let payload = SpiderSources.decodePlaceholder(page)
        XCTAssertEqual(payload?.kind, "js")
        XCTAssertEqual(payload?.apiBase, source.apiBase)
        XCTAssertEqual(payload?.flag, "线路一")
        XCTAssertEqual(payload?.id, "ep$1/2")
    }
}

final class SpiderImportTests: XCTestCase {
    func testDirectScriptURLImport() throws {
        let imported = try SourceConfigImport.parse(
            data: Data("d41d8cd98f00b204e9800998ecf8427e".utf8),
            sourceURL: "https://example.com/cat/index.js.md5")
        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported[0].kind, "js")
        XCTAssertTrue(imported[0].apiBase.hasPrefix(
            "https://example.com/cat/index.js#md5="))

        let py = try SourceConfigImport.parse(
            data: Data("class Spider: pass".utf8),
            sourceURL: "https://example.com/spider/demo.py")
        XCTAssertEqual(py.first?.kind, "py")
        XCTAssertEqual(py.first?.apiBase,
                       "https://example.com/spider/demo.py")
    }

    func testTVBoxSpiderSites() throws {
        let config = #"""
        {"sites":[
          {"key":"a","name":"采集","type":1,"api":"https://a.example/api.php/provide/vod/"},
          {"key":"b","name":"jar爬虫","type":3,"api":"csp_XPath"},
          {"key":"c","name":"py源","type":3,"api":"csp_Demo","ext":"https://example.com/py/demo.py"},
          {"key":"d","name":"drpy源","type":3,"api":"https://example.com/drpy2.min.js","ext":"https://example.com/js/rule.js"},
          {"key":"e","name":"直链py","type":3,"api":"https://example.com/py/direct.py","ext":"https://host.example"},
          {"key":"f","name":"md5源","type":3,"api":"https://example.com/cat/index.js.md5"}
        ]}
        """#
        let imported = try SourceConfigImport.parse(
            data: Data(config.utf8))
        XCTAssertEqual(imported.map { $0.name },
                       ["采集", "py源", "drpy源", "直链py",
                        "md5源"])
        XCTAssertEqual(imported.map { $0.kind },
                       ["maccms", "py", "js", "py", "js"])
        let drpy = SpiderSources.ref(
            kind: "js", apiBase: imported[2].apiBase)
        XCTAssertEqual(drpy?.scriptURL.absoluteString,
                       "https://example.com/drpy2.min.js")
        XCTAssertEqual(drpy?.ext,
                       "https://example.com/js/rule.js")
        let directPy = SpiderSources.ref(
            kind: "py", apiBase: imported[3].apiBase)
        XCTAssertEqual(directPy?.ext, "https://host.example")
    }

    func testCatPawBundleConfigChildren() throws {
        let config = #"""
        {"spider":"https://example.com/cat/index.js.md5",
         "video":{"sites":[
           {"key":"douban","name":"豆瓣","type":3,"api":"/spider/douban/3"},
           {"key":"push","name":"推送","type":4,"api":"/spider/push/4"},
           {"key":"wogg","name":"玩偶","type":3,"api":"/spider/wogg/3"}
         ]}}
        """#
        let imported = try SourceConfigImport.parse(
            data: Data(config.utf8))
        XCTAssertEqual(imported.map { $0.name },
                       ["豆瓣", "玩偶"])
        XCTAssertTrue(imported.allSatisfy { $0.kind == "js" })
        let ref = SpiderSources.ref(
            kind: "js", apiBase: imported[0].apiBase)
        XCTAssertEqual(ref?.scriptURL.absoluteString,
                       "https://example.com/cat/index.js")
        XCTAssertEqual(ref?.site, "/spider/douban/3")
        XCTAssertEqual(ref?.md5URL?.absoluteString,
                       "https://example.com/cat/index.js.md5")
    }

    func testBareBundleAndGenericArray() throws {
        let bundle = try SourceConfigImport.parse(
            data: Data(#"{"spider":"https://example.com/index.js","sites":[]}"#.utf8))
        XCTAssertEqual(bundle.count, 1)
        XCTAssertEqual(bundle[0].kind, "js")
        XCTAssertNil(SpiderSources.ref(
            kind: "js", apiBase: bundle[0].apiBase)?.site)

        let generic = try SourceConfigImport.parse(
            data: Data(#"[{"name":"A","api":"https://a.example/x.py"},{"name":"B","url":"https://b.example","kind":"html"}]"#.utf8))
        XCTAssertEqual(generic.map { $0.kind },
                       ["py", "html"])
    }

    func testRelativeScriptExtResolved() throws {
        let config = #"""
        {"sites":[{"key":"c","name":"py源","type":3,"api":"csp_Demo","ext":"./py/demo.py"}]}
        """#
        let imported = try SourceConfigImport.parse(
            data: Data(config.utf8),
            sourceURL: "https://example.com/config/tvbox.json")
        XCTAssertEqual(imported.first?.apiBase,
                       "https://example.com/config/py/demo.py")
    }
}

final class SpiderResultParserTests: XCTestCase {
    private var source: VideoSource {
        VideoSource(
            name: "站源",
            apiBase: "https://example.com/index.js#site=%2Fspider%2Fx%2F3",
            kind: "js")
    }

    func testCategoriesAndList() {
        let home: [String: Any] = [
            "class": [
                ["type_id": "hot", "type_name": "热门"],
                ["type_id": 2, "type_name": "电视剧"],
                ["type_id": "hot", "type_name": "重复"],
            ],
            "list": [
                ["vod_id": 12, "vod_name": "演示片",
                 "vod_pic": "https://img.example/p.jpg",
                 "vod_remarks": "更新至3集"],
            ],
            "pagecount": 5,
        ]
        XCTAssertEqual(
            SpiderResultParser.categories(from: home)
                .map { $0.id }, ["hot", "2"])
        let videos = SpiderResultParser.videos(
            from: home, source: source)
        XCTAssertEqual(videos.count, 1)
        XCTAssertEqual(videos[0].vodID, "12")
        XCTAssertEqual(videos[0].sourceKind, "js")
        XCTAssertTrue(videos[0].lines[0].episodes[0].url
            .hasPrefix("tokendetail://js/"))
        XCTAssertEqual(SpiderResultParser.pageCount(
            from: home, fallback: 1), 5)
    }

    func testDetailLinesPlaceholderVsDirect() throws {
        let fallback = SourceVideo(
            sourceID: source.id, sourceName: source.name,
            vodID: "12", title: "演示片", poster: "p",
            remarks: "", year: "", area: "",
            typeName: "", intro: "", lines: [],
            sourceKind: "js")
        let result: [String: Any] = ["list": [[
            "vod_id": "12", "vod_name": "演示片",
            "vod_play_from": "线路一$$$线路二",
            "vod_play_url":
                "第1集$ep1#第2集$https://cdn.example/v.m3u8"
                + "$$$正片$https://page.example/play/1",
        ]]]
        let detailed = try SpiderResultParser.detail(
            from: result, source: source,
            fallback: fallback)
        XCTAssertEqual(detailed.lines.count, 2)
        XCTAssertTrue(detailed.lines[0].episodes[0].url
            .hasPrefix("htmlpage://pb-spider://"))
        XCTAssertEqual(detailed.lines[0].episodes[1].url,
                       "https://cdn.example/v.m3u8")
        // Webpage episode id still goes through play().
        XCTAssertTrue(detailed.lines[1].episodes[0].url
            .hasPrefix("htmlpage://pb-spider://"))
        let payload = SpiderSources.decodePlaceholder(
            String(detailed.lines[0].episodes[0].url
                .dropFirst("htmlpage://".count)))
        XCTAssertEqual(payload?.flag, "线路一")
        XCTAssertEqual(payload?.id, "ep1")
    }

    func testPlayURLShapes() {
        XCTAssertEqual(SpiderResultParser.playURL(
            from: ["parse": 0,
                   "url": "https://cdn.example/v.m3u8"]),
            "https://cdn.example/v.m3u8")
        // CatPaw [name, url, ...] array.
        XCTAssertEqual(SpiderResultParser.playURL(
            from: ["url": ["原画",
                           "https://cdn.example/a.m3u8",
                           "超清",
                           "https://cdn.example/b.m3u8"]]),
            "https://cdn.example/a.m3u8")
        XCTAssertEqual(SpiderResultParser.playURL(
            from: ["url": [["name": "原画",
                            "url": "https://cdn.example/c.mp4"]]]),
            "https://cdn.example/c.mp4")
        XCTAssertNil(SpiderResultParser.playURL(
            from: ["parse": 1]))
    }

    func testSitesFromConfig() {
        let config: [String: Any] = ["video": ["sites": [
            ["key": "a", "name": "甲", "type": 3,
             "api": "/spider/a/3"],
            ["key": "b", "name": "推送", "type": 4,
             "api": "/spider/b/4"],
            ["key": "c", "name": "外站", "type": 3,
             "api": "https://example.com"],
        ]]]
        let sites = SpiderResultParser.sites(from: config)
        XCTAssertEqual(sites.map { $0.name }, ["甲"])
        XCTAssertEqual(sites[0].api, "/spider/a/3")
    }
}

final class PySpiderClientTests: XCTestCase {
    func testRequestBody() {
        let ref = SpiderSources.ref(
            kind: "py",
            apiBase: "https://example.com/demo.py#ext=https%3A%2F%2Fhost.example")!
        let body = PySpiderClient.requestBody(
            ref: ref, action: "search",
            args: ["wd": "演示", "page": 1])
        XCTAssertEqual(body["url"] as? String,
                       "https://example.com/demo.py")
        XCTAssertEqual(body["extend"] as? String,
                       "https://host.example")
        XCTAssertEqual(
            (body["args"] as? [String: Any])?["key"]
                as? String, "演示")
        XCTAssertEqual(body["action"] as? String, "search")
        XCTAssertEqual(
            PySpiderClient.endpoint.absoluteString,
            "https://admin.cxdbks.cc.cd/api/py-spider")
    }

    func testParseResponseShapes() throws {
        let wrapped = try PySpiderClient.parseResponse(
            data: Data(#"{"ok":true,"data":{"list":[]}}"#.utf8),
            statusCode: 200) as? [String: Any]
        XCTAssertNotNil(wrapped?["list"])

        // TVBox py spiders return JSON strings.
        let stringResult = try PySpiderClient.parseResponse(
            data: Data(#"{"ok":true,"result":"{\"list\":[{\"vod_id\":\"1\"}]}"}"#.utf8),
            statusCode: 200)
        let object = SpiderResultParser.object(
            from: stringResult)
        XCTAssertEqual((object["list"] as? [Any])?.count, 1)

        XCTAssertThrowsError(try PySpiderClient
            .parseResponse(
                data: Data(#"{"ok":false,"error":"脚本超时"}"#.utf8),
                statusCode: 200)) { error in
            XCTAssertTrue(error.localizedDescription
                .contains("脚本超时"))
        }
        XCTAssertThrowsError(try PySpiderClient
            .parseResponse(data: Data("nope".utf8),
                           statusCode: 502))
    }
}

final class JSSpiderRuntimeTests: XCTestCase {
    func testSingleFileSpider() async throws {
        let script = #"""
        globalThis.__JS_SPIDER__ = {
          async init(ext) { this.ext = ext; },
          async home() {
            await new Promise(r => setTimeout(r, 5));
            return { class: [{type_id: '1', type_name: '电影'}],
                     list: [{vod_id: '9', vod_name: '片',
                             vod_remarks: md5('abc')}] };
          },
          async category({id, page}) {
            return { page: page, pagecount: 3,
                     list: [{vod_id: id, vod_name: 'x'}] };
          },
          async detail({id}) {
            return { list: [{vod_id: id, vod_name: 'x',
              vod_play_from: '线路',
              vod_play_url: '第1集$ep1'}] };
          },
          async play({flag, id}) {
            return { parse: 0,
                     url: 'https://cdn.example/' + id + '.m3u8' };
          },
        };
        """#
        let home = try await JSSpiderRuntime
            .evaluateForTesting(script: script,
                                action: "home")
        let homeObject = SpiderResultParser.object(from: home)
        let list = homeObject["list"] as? [[String: Any]]
        XCTAssertEqual(list?.first?["vod_remarks"] as? String,
                       "900150983cd24fb0d6963f7d28e17f72")
        let play = try await JSSpiderRuntime
            .evaluateForTesting(
                script: script, action: "play",
                args: ["flag": "线路", "id": "ep1"])
        XCTAssertEqual(SpiderResultParser.playURL(
            from: SpiderResultParser.object(from: play)),
            "https://cdn.example/ep1.m3u8")
    }

    func testCatPawBundleDispatch() async throws {
        let script = #"""
        // CatPaw bundle calls this at load (v1.8.121).
        const __t0 = process.hrtime.bigint();
        if (typeof __t0 !== 'bigint') {
          throw new Error('hrtime.bigint missing');
        }
        globalThis.websiteBundle = function () {
          return '<html>config</html>';
        };
        async function handler(req, res) {
          let body = '';
          await new Promise((resolve) => {
            req.on('data', (c) => { body += c.toString(); });
            req.on('end', resolve);
          });
          const send = (obj) => {
            res.writeHead(200,
              {'content-type': 'application/json'});
            res.end(JSON.stringify(obj));
          };
          if (req.url === '/config') {
            return send({video: {sites: [
              {key: 'x', name: '站源', type: 3,
               api: '/spider/x/3'}]}});
          }
          if (req.url === '/spider/x/3/home') {
            return send({class: [
              {type_id: 'hot', type_name: '热门'}]});
          }
          if (req.url === '/spider/x/3/category') {
            const args = JSON.parse(body || '{}');
            return send({page: args.page, pagecount: 2,
              list: [{vod_id: '5', vod_name: '片'}]});
          }
          res.writeHead(404,
            {'content-type': 'application/json'});
          res.end(JSON.stringify({message: 'not found'}));
        }
        module.exports = {
          start: async (config) => {
            const server =
              config.catServerFactory(handler, {});
            await new Promise((resolve) =>
              server.listen(config.port, '127.0.0.1',
                            resolve));
            return server;
          },
        };
        """#
        let config = try await JSSpiderRuntime
            .evaluateForTesting(script: script,
                                action: "config")
        let sites = SpiderResultParser.sites(
            from: SpiderResultParser.object(from: config))
        XCTAssertEqual(sites.map { $0.api },
                       ["/spider/x/3"])
        let home = try await JSSpiderRuntime
            .evaluateForTesting(
                script: script, action: "home",
                site: "/spider/x/3")
        XCTAssertEqual(SpiderResultParser.categories(
            from: SpiderResultParser.object(from: home))
            .map { $0.id }, ["hot"])
    }

    func testTVBoxContentStyleSpider() async throws {
        let script = #"""
        globalThis.__JS_SPIDER__ = {
          init(ext) {},
          homeContent(filter) {
            return JSON.stringify(
              {class: [{type_id: '2', type_name: '剧'}]});
          },
          categoryContent(tid, pg, filter, extend) {
            return {list: [{vod_id: tid,
                            vod_name: 'pg' + pg}]};
          },
          playerContent(flag, id, vip) {
            return {parse: 0,
                    url: 'https://cdn.example/' + id + '.mp4'};
          },
        };
        """#
        let category = try await JSSpiderRuntime
            .evaluateForTesting(
                script: script, action: "category",
                args: ["id": "2", "page": 3,
                       "filter": false,
                       "filters": [String: Any]()])
        let videos = SpiderResultParser.videos(
            from: SpiderResultParser.object(from: category),
            source: VideoSource(
                name: "t",
                apiBase: "https://example.com/x.js",
                kind: "js"))
        XCTAssertEqual(videos.first?.title, "pg3")
    }

    /// Host shims a real CatPaw bundle needed at
    /// load/boot/home (2026-12-27 user bundle):
    /// fs.promises.rm, structuredClone,
    /// async_hooks.AsyncResource, Buffer BigInt,
    /// crypto.randomInt, RSA pkcs8 privateDecrypt,
    /// EC keypair + diffieHellman.
    func testHostCompatShims() async throws {
        let script = #"""
        const fs = require('node:fs');
        const crypto = require('node:crypto');
        const { AsyncResource } =
          require('node:async_hooks');
        globalThis.__JS_SPIDER__ = {
          async home() {
            await fs.promises.rm('/spider/nope',
              { recursive: true, force: true });
            const cloned = structuredClone(
              { a: [1, { b: 2 }] });
            if (cloned.a[1].b !== 2) {
              throw new Error('structuredClone');
            }
            const resource =
              new AsyncResource('test', 0);
            const scoped = resource.runInAsyncScope(
              () => 42);
            resource.emitDestroy();
            if (scoped !== 42) {
              throw new Error('AsyncResource');
            }
            const buf = Buffer.alloc(8);
            buf.writeBigInt64BE(-2n);
            if (buf.readBigInt64BE() !== -2n) {
              throw new Error('Buffer BigInt');
            }
            const n = crypto.randomInt(5, 6);
            if (n !== 5) throw new Error('randomInt');
            const der = Buffer.from(
              'MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDTgYWntUlu3k81+1zRy376H6NgdTXhdNREeopkQ0Ihl55oAe3g072PoGL8mngwOpoFDm5zwlFCgx1LSfO8YT289b2M4GwjYHTh6GBAves3iEIX0kKV3f5iG8aoO8/BMAHyrNj0UzH52Sb7Omn57aFwtbr9pXc42ChrTd+/8tmIsklJadGm0OVyQ6a2STgeqfxzGPo01P9tT5n7noY2WXV9nfxOphO5y5J1ZBcagINGc8lKMmsbmzA+jBFMSF4vE2DF9/gMoOQDTutFAw/BSwN/+RObJ7dMw698MYudUpQp+raBwZkYeuKQd+c0qzEjaAZeduRCrhz3ZHEBb1D4iNMhAgMBAAECggEAWVRRfmEfaC+Flf+ZltQTR5HYP3ORs6zTwC5fR/RuOGDgmv4BmZzkaYZseFLHY1tE1NDhDowqJOTamQNdaZlKaYYCrj7U/WYOR6GNEZsE/tnSTFxWGhT+DTK9By3n06iykeu14A9JQsSX5bCotNHMBx4CIYHipkQJYjSsRVZM0SHy4nVBOOPzIieHI2ibTO//cQVN7T4cW9sZQX2jSnwkmwimp9qGOEVhNSPV8iJoposrRB6Tk0BhLttv4Z78rW3h+lYIymT23Qu5Kwn/iGUDI/vbA7HLF/wvtwNJ8qZKan3nwu9AZjUBI1egFr62ojtgW9jOGfe9rb08A8lZVMwY9wKBgQD1dxIv8yHvaH/KWekdi9z4SAr1xcna50oqPqKsbAz5ZE6zzFrz9GPYpo8lkGhlzJ65SeJuk9tQaaMnVfQZ0d+BkwzDGDC7oVw2y8AUDnOAVBvVIR10Ea6NApIapwsrWP4veNn33vS/QE/g+gqwn5sTfGPxGgP4jcI2VxFvxq8+4wKBgQDclVdQxjPRmhJHKmla71TgYnwVDHTYaoVDFHa8ZFwmuOc87MW3GcCqlZh/aRUNGfrttEx0zV/ShUSZUnPIr7Iv6RTcp0Aj/6WwWwaqwAoTJ83YTj1rVKcWPxZuWY6g7P0Uftb6n4wqN/yr7Pn9OHJPeYB4FDZoMSvK1GrTqGohKwKBgQCw3/QDCTdSxAIRVWhdGgNIBOGg57zkN/WBK1Ec3V8b9eOgO4jucRPhcWOEteIEOMXGzi6Tb4eBEh22ooEaediMDeIMUsoK6eMAuSDXUvJ3biQAF7SZhoQ4p7mP6v5pZd8DZhnqOoYxqa3ld0dsrhWYnPGHMi/aUou3jFXMLWbp8QKBgGa4aPPliMYH4JEhb/R31We0lSHcLiGF4U7unah3d+5UVuKpRB1TMcR+a4iRr8rtGUxOlPgjl4bapqpbmi2PnAPxn9RtUlIxP8BTc1Ran5ZyB8q+DJ4JytFySYjTzbalBengc048tDII5nJNpdDE036tDyVcDEYS99i5eJHeMKYHAoGAVEYf4B/enED9xfUo1BC4YOv/qGPu+abVgBgSciFLwo/gLWZqRvFXAIdxw32VTAxyDa3jCqe8Qu3Z6Gyz9+GiLAggSnRPHp4kYOua6h0IkfimbCkyEACOQyXIDhidRUa/qTJdAO1m4SB0knU7mI16m22mFwr0GNisx/uw+RB5io8=',
              'base64');
            const priv = crypto.createPrivateKey(
              { key: der, format: 'der', type: 'pkcs8' });
            const pub = crypto.createPublicKey(priv);
            if (pub.asymmetricKeyDetails.modulusLength
                !== 2048) {
              throw new Error('modulusLength');
            }
            const cipher = crypto.publicEncrypt(
              { key: pub,
                padding: crypto.constants
                  .RSA_PKCS1_PADDING },
              Buffer.from('hello', 'utf8'));
            const plain = crypto.privateDecrypt(
              { key: priv,
                padding: crypto.constants
                  .RSA_PKCS1_PADDING },
              cipher).toString('utf8');
            if (plain !== 'hello') {
              throw new Error('RSA roundtrip ' + plain);
            }
            const a = crypto.generateKeyPairSync('ec',
              { namedCurve: 'prime256v1' });
            const b = crypto.generateKeyPairSync('ec',
              { namedCurve: 'prime256v1' });
            const spki = a.publicKey.export(
              { type: 'spki', format: 'der' });
            const aPub = crypto.createPublicKey(
              { key: spki, format: 'der', type: 'spki' });
            const s1 = crypto.diffieHellman(
              { privateKey: a.privateKey,
                publicKey: b.publicKey });
            const s2 = crypto.diffieHellman(
              { privateKey: b.privateKey,
                publicKey: aPub });
            if (!s1.equals(s2) || s1.length !== 32) {
              throw new Error('ECDH mismatch');
            }
            const ecdh = crypto.createECDH('prime256v1');
            ecdh.generateKeys();
            if (ecdh.getPublicKey().length !== 65) {
              throw new Error('createECDH');
            }
            return { class: [], list: [
              { vod_id: '1', vod_name: 'ok' }] };
          },
        };
        """#
        let home = try await JSSpiderRuntime
            .evaluateForTesting(script: script,
                                action: "home")
        let list = SpiderResultParser.object(
            from: home)["list"] as? [[String: Any]]
        XCTAssertEqual(list?.first?["vod_name"] as? String,
                       "ok")
    }

    func testScriptCacheMD5() {
        XCTAssertEqual(SpiderScriptCache.md5Hex(Data()),
                       "d41d8cd98f00b204e9800998ecf8427e")
        XCTAssertEqual(SpiderSources.maxScriptBytes,
                       24 * 1024 * 1024)
    }

    func testConfigCenterRawHTTPDispatch() async throws {
        let script = #"""
        globalThis.websiteBundle = '<html>cfg</html>';
        function handler(req, res) {
          let body = '';
          req.on('data', (c) => { body += c.toString(); });
          req.on('end', () => {
            if (req.url === '/') {
              res.writeHead(200,
                {'content-type': 'text/html'});
              res.end('<html>配置中心</html>');
            } else if (req.url === '/api/qr') {
              res.writeHead(200,
                {'content-type': 'application/json'});
              res.end(JSON.stringify(
                {echo: JSON.parse(body || '{}').code}));
            } else {
              res.writeHead(404, {});
              res.end('nope');
            }
          });
        }
        module.exports = { start: async (config) => {
          const server =
            config.catServerFactory(handler, {});
          server.listen(9988, '127.0.0.1');
          return server;
        } };
        """#
        let page = SpiderResultParser.object(
            from: try await JSSpiderRuntime
                .evaluateForTesting(
                    script: script, action: "http",
                    args: ["method": "GET", "path": "/",
                           "headers": [:],
                           "bodyBase64": ""]))
        XCTAssertEqual(
            (page["status"] as? NSNumber)?.intValue, 200)
        let html = String(
            decoding: Data(base64Encoded:
                page["bodyBase64"] as? String ?? "")
                ?? Data(), as: UTF8.self)
        XCTAssertTrue(html.contains("配置中心"))
        let post = SpiderResultParser.object(
            from: try await JSSpiderRuntime
                .evaluateForTesting(
                    script: script, action: "http",
                    args: ["method": "POST",
                           "path": "/api/qr",
                           "headers": ["content-type":
                               "application/json"],
                           "bodyBase64": Data(
                               "{\"code\":7}".utf8)
                               .base64EncodedString()]))
        let echoed = String(
            decoding: Data(base64Encoded:
                post["bodyBase64"] as? String ?? "")
                ?? Data(), as: UTF8.self)
        XCTAssertTrue(echoed.contains("7"))
    }

    func testConfigServerParseSerialize() {
        let raw = Data(
            ("POST /api/qr?x=1 HTTP/1.1\r\n"
             + "Host: 127.0.0.1:9988\r\n"
             + "Content-Length: 2\r\n\r\nok").utf8)
        let request = CatPawConfigServer.parse(raw)
        XCTAssertEqual(request?.method, "POST")
        XCTAssertEqual(request?.path, "/api/qr?x=1")
        XCTAssertEqual(request?.body, Data("ok".utf8))
        XCTAssertNil(CatPawConfigServer.parse(
            Data("GET / HTTP/1.1\r\n".utf8)))
        let response = CatPawConfigServer.serialize(
            status: 200,
            headers: ["content-type": "text/html",
                      "content-length": "999"],
            body: Data("hi".utf8))
        let text = String(decoding: response,
                          as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertTrue(text.contains("Content-Length: 2"))
        XCTAssertTrue(text.hasSuffix("hi"))
    }

    /// Regression: start() must not return before the
    /// listener is ready, or the first connection is
    /// refused. Non-JS source makes the handler 502,
    /// which still proves the socket accepted us.
    func testConfigServerStartWaitsReady() async throws {
        let source = VideoSource(
            name: "ready-probe", apiBase: "")
        try await CatPawConfigServer.shared
            .start(source: source)
        defer { CatPawConfigServer.shared.stop() }
        var request = URLRequest(
            url: CatPawConfigServer.shared.url)
        request.timeoutInterval = 5
        let (_, response) = try await URLSession(
            configuration: .ephemeral)
            .data(for: request)
        XCTAssertEqual(
            (response as? HTTPURLResponse)?.statusCode,
            502)
    }
}
