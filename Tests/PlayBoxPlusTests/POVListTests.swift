import XCTest
@testable import PlayBoxPlus

/// 主观视角片单内嵌:资源必须随包 shipped、是完整静态页
/// (番号复制 hook 在)、且路由可恢复(切后台回来还在片单)。
final class POVListTests: XCTestCase {

    func testBundledPOVPageShipsInApp() throws {
        let url = try XCTUnwrap(
            POVListView.bundledURL,
            "pov-index.html must be in the app bundle")
        let size = try FileManager.default
            .attributesOfItem(atPath: url.path)[.size]
            as? NSNumber
        XCTAssertGreaterThan(size?.intValue ?? 0, 1_000_000,
                             "bundled page should be the full 2MB list")
        let html = try String(contentsOf: url,
                              encoding: .utf8)
        XCTAssertTrue(html.contains("主观视角片单"))
        XCTAssertTrue(html.contains("data-act=\"copy\"")
                      || html.contains("data-act=\\\"copy\\\"")
                      || html.contains("'copy'"),
                      "番号复制 buttons must be present")
    }

    func testPOVRouteSurvivesRestoreSanitizing() {
        let path: [MeRoute] = [.povList]
        XCTAssertEqual(
            PBNavRestore.sanitizedMePath(
                path, mountedIDs: []),
            path)
    }
}

/// 复制ed2k bridge (v1.8.110): injected button script,
/// code verification before copying LTX's native
/// ed2k link, and
/// failure copy that always names 过验证.
final class POVMagnetTests: XCTestCase {

    private func video(vodID: String,
                       episodes: [Episode]) -> SourceVideo {
        SourceVideo(
            sourceID: UUID(), sourceName: "LTX",
            vodID: vodID, title: vodID, poster: "",
            remarks: "", year: "", area: "",
            typeName: "LTX", intro: "",
            lines: [PlayLine(name: "磁链",
                             episodes: episodes)],
            sourceKind: "ltx")
    }

    func testBridgeScriptInjectsMagnetButton() {
        let script = POVMagnet.bridgeScript
        XCTAssertTrue(script.contains("复制ed2k"))
        XCTAssertFalse(script.contains("复制磁链"))
        XCTAssertTrue(script.contains("pbMagnet"))
        XCTAssertTrue(script.contains("MutationObserver"))
        XCTAssertTrue(script.contains(".code-row"))
        XCTAssertTrue(script.contains("__pbMagnetResult"))
    }

    func testPlausibleCodeGuard() {
        XCTAssertTrue(POVMagnet.isPlausibleCode("WAAA-697"))
        XCTAssertTrue(POVMagnet.isPlausibleCode("5642REHODV-20531"))
        XCTAssertFalse(POVMagnet.isPlausibleCode(""))
        XCTAssertFalse(POVMagnet.isPlausibleCode("a b"))
        XCTAssertFalse(POVMagnet.isPlausibleCode("../etc"))
        XCTAssertFalse(POVMagnet.isPlausibleCode(
            String(repeating: "A", count: 65)))
    }

    func testMagnetLinkRequiresMatchingCode() {
        let magnet = "magnet:?xt=urn:btih:"
            + "0123456789abcdef0123456789abcdef01234567"
        let detail = video(vodID: "WAAA-697", episodes: [
            Episode(name: "磁链", url: magnet),
        ])
        XCTAssertEqual(
            POVMagnet.magnetLink(from: detail,
                                 requestedCode: "waaa697"),
            magnet)
        // LTX findItem falls back to the first SSR
        // item: a different work's magnet must never
        // be copied for the requested code.
        XCTAssertNil(
            POVMagnet.magnetLink(from: detail,
                                 requestedCode: "MIDA-794"))
    }

    /// The button mirrors LTX's own 复制 ed2k:
    /// LTX's native ed2k wins over a magnet
    /// regardless of episode order; a magnet is
    /// only the fallback when there is no ed2k.
    func testMagnetLinkPrefersNativeEd2kOverMagnet() {
        let magnet = "magnet:?xt=urn:btih:"
            + "0123456789abcdef0123456789abcdef01234567"
        let ed2k = "ed2k://|file|a.mp4|123|"
            + "0123456789abcdef0123456789abcdef|/"
        for episodes in [
            [Episode(name: "磁链", url: magnet),
             Episode(name: "ed2k", url: ed2k)],
            [Episode(name: "ed2k", url: ed2k),
             Episode(name: "磁链", url: magnet)],
        ] {
            let both = video(vodID: "WAAA-697",
                             episodes: episodes)
            XCTAssertEqual(
                POVMagnet.magnetLink(
                    from: both,
                    requestedCode: "WAAA-697"),
                ed2k)
        }
        let magnetOnly = video(
            vodID: "WAAA-697", episodes: [
                Episode(name: "磁链", url: magnet),
            ])
        XCTAssertEqual(
            POVMagnet.magnetLink(
                from: magnetOnly,
                requestedCode: "WAAA-697"),
            magnet)
    }

    func testCopiedMessageNamesActualLinkKind() {
        let ed2kMessage = POVMagnet.copiedMessage(
            for: "ed2k://|file|a.mp4|123|ABC|/")
        XCTAssertTrue(
            ed2kMessage.contains("ed2k 链接已复制"))
        XCTAssertFalse(ed2kMessage.contains("磁链已复制"))
        // Magnet fallback still names itself.
        XCTAssertTrue(POVMagnet.copiedMessage(
            for: "magnet:?xt=urn:btih:abc")
            .contains("磁链已复制"))
    }

    func testMagnetLinkSkipsPlaceholders() {
        let detail = video(vodID: "WAAA-697", episodes: [
            Episode(name: "取磁链",
                    url: "ltxdetail://WAAA-697"),
        ])
        XCTAssertNil(
            POVMagnet.magnetLink(from: detail,
                                 requestedCode: "WAAA-697"))
    }

    /// Device report v1.8.137: LTX gated items serve
    /// the masked placeholder "ed2k://|file|..." as
    /// the link; copying it filled 首页 with garbage
    /// 解析 rejected. Masked/truncated links must
    /// never be copied — magnet fallback wins, and
    /// placeholder-only means 取不到.
    func testMaskedEd2kPlaceholderNeverCopied() {
        let magnet = "magnet:?xt=urn:btih:"
            + "0123456789abcdef0123456789abcdef01234567"
        let masked = video(vodID: "WAAA-697", episodes: [
            Episode(name: "ed2k",
                    url: "ed2k://|file|..."),
            Episode(name: "磁链", url: magnet),
        ])
        XCTAssertEqual(
            POVMagnet.magnetLink(from: masked,
                                 requestedCode: "WAAA-697"),
            magnet)
        let maskedOnly = video(
            vodID: "WAAA-697", episodes: [
                Episode(name: "ed2k",
                        url: "ed2k://|file|..."),
            ])
        XCTAssertNil(
            POVMagnet.magnetLink(
                from: maskedOnly,
                requestedCode: "WAAA-697"))
        // Completeness rules themselves.
        XCTAssertFalse(MagnetLinkEpisodes
            .isCompleteDownloadLink("ed2k://|file|..."))
        XCTAssertFalse(MagnetLinkEpisodes
            .isCompleteDownloadLink(
                "ed2k://|file|a.mp4|123|short|/"))
        XCTAssertTrue(MagnetLinkEpisodes
            .isCompleteDownloadLink(
                "ed2k://|file|a.mp4|123|"
                + "0123456789abcdef0123456789abcdef|/"))
        XCTAssertFalse(MagnetLinkEpisodes
            .isCompleteDownloadLink(
                "magnet:?xt=urn:btih:abc"))
        XCTAssertTrue(MagnetLinkEpisodes
            .isCompleteDownloadLink(magnet))
        // Copied ed2k must round-trip through the
        // 首页 parser.
        let ed2k = "ed2k://|file|a.mp4|123|"
            + "0123456789abcdef0123456789abcdef|/"
        XCTAssertNoThrow(
            try Ed2kLinkParser.parse(ed2k))
    }

    /// v1.8.143: the verified-page scan regex was an
    /// alternation matching fragments, so a verified
    /// LTX page never yielded a complete ed2k and the
    /// button fell back to JavDB. Lock the whole-link
    /// pattern and candidate decoding.
    func testLTXScanScriptMatchesWholeEd2k() {
        XCTAssertTrue(LTXVerifiedPage.scanScript
            .contains(#"ed2k:\/\/|file\|"#) == false)
        XCTAssertTrue(LTXVerifiedPage.scanScript
            .contains(#"ed2k:\/\/\|file\|"#))
        let complete = "ed2k://|file|a.mp4|123|"
            + "0123456789abcdef0123456789abcdef|/"
        XCTAssertEqual(
            LTXVerifiedPage.completeEd2k(
                from: ["ed2k://", "|file|...", complete]),
            complete)
        XCTAssertNil(LTXVerifiedPage.completeEd2k(
            from: ["ed2k://|file|..."]))
        XCTAssertEqual(
            LTXVerifiedPage.completeEd2k(from: [
                "ed2k://|file|a.mp4|123|"
                + "0123456789abcdef0123456789abcdef|/&amp;x=1"
            ])?.hasPrefix("ed2k://|file|"), true)
    }

    /// 2026-12-28 device report: verification
    /// cookie saved, yet every failure told the
    /// user to go verify again. Messages must name
    /// the real cause; only a genuine wall may
    /// mention 过验证.
    func testFailureMessageNamesRealCause() {
        let network = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorTimedOut,
            userInfo: [NSLocalizedDescriptionKey:
                           "请求超时"])
        let networkText = POVMagnet
            .failureMessage(for: network)
        XCTAssertTrue(networkText.contains("网络失败"))
        XCTAssertTrue(
            networkText.contains("不用重新过验证"))
        XCTAssertFalse(
            POVMagnet.notFoundError(code: "WAAA-697")
                .localizedDescription.contains("过验证"))
        XCTAssertTrue(
            POVMagnet.notFoundError(code: "WAAA-697")
                .localizedDescription.contains("未收录"))
        // Gated is its own outcome: UI opens the
        // in-app LTX page instead of re-verify copy.
        let gated = POVMagnet.gatedError(
            code: "WAAA-697")
        XCTAssertTrue(POVMagnet.isGatedError(gated))
        XCTAssertFalse(
            POVMagnet.failureMessage(for: gated)
                .contains("源管理"))
        // Rate limit is not a verification wall.
        XCTAssertTrue(
            GatedSiteFetch.verificationError(
                status: 429)
                .localizedDescription
                .contains("不用重新过验证"))
        XCTAssertTrue(
            GatedSiteFetch.verificationError(
                status: 403)
                .localizedDescription.contains("过验证"))
    }

    func testScanScriptGatedSignals() {
        let script = LTXVerifiedPage.scanScript
        XCTAssertTrue(script.contains(
            #""gated"\s*:\s*true"#))
        XCTAssertTrue(script.contains(
            "ed2k://|file|..."))
        XCTAssertTrue(script.contains("loginHint"))
        XCTAssertTrue(script.contains("secureHint"))
        // 2026-12-30 waited=50s loop: secureHint
        // was a bare 安全会话 substring over the
        // whole innerHTML (always true), so native
        // reloaded 3s after every copy tap and
        // killed the in-flight request. Only
        // visible failure phrases may set it.
        XCTAssertFalse(script.contains(
            "indexOf('安全会话') >= 0"))
        XCTAssertTrue(script.contains("安全会话未建立"))
        XCTAssertTrue(script.contains("innerText"))
        // Re-click policy bounds (2026-12-30
        // 14:40 log): secureHint is a persistent
        // banner — never reload for it (reloads=1
        // + clicks=2 + waited=30s, four titles),
        // re-tap behind it every few seconds so
        // the first tap after the session
        // establishes takes the 1.8.214 ~3s
        // intercept path (clicks=1 reloads=0).
        XCTAssertLessThanOrEqual(
            LTXVerifiedPage.reclickInterval, 8)
        XCTAssertGreaterThanOrEqual(
            LTXVerifiedPage.maxCopyClicks, 3)
        XCTAssertTrue(script.contains("hasCopyButton"))
    }

    /// Link is not in DOM: copy hook must intercept
    /// clipboard + fetch/XHR results, click script
    /// taps LTX's own button.
    func testLTXCopyHookInterceptsResult() {
        let hook = LTXVerifiedPage.copyHookScript
        XCTAssertTrue(hook.contains("clipboard.writeText"))
        XCTAssertTrue(hook.contains("window.fetch"))
        XCTAssertTrue(hook.contains("XMLHttpRequest"))
        XCTAssertTrue(hook.contains("pbLTXCopy"))
        // Diag dedupe+cap: mutation repeats flooded
        // the 1.8.169 device log; complete-ed2k
        // forwarding stays before the diag branch.
        XCTAssertTrue(hook.contains("diagCount < 6"))
        // Mutation diag off + main-frame-only
        // hook-installed: JS cap is per-frame, the
        // native cap in LTXVerifiedPage bounds total.
        XCTAssertTrue(hook.contains("via !== 'mutation'"))
        XCTAssertTrue(hook.contains("window.top === window"))
        XCTAssertTrue(hook.contains("diagSeen"))
        XCTAssertTrue(LTXVerifiedPage.clickCopyScript
            .contains("ed2k/i"))
        // Speed: in-page watcher taps as soon as the
        // button is stable instead of native waiting
        // for didFinish + 3 scans (waited=21s log).
        let early = LTXVerifiedPage.earlyClickScript
        XCTAssertTrue(early.contains("ed2k/i"))
        XCTAssertTrue(early.contains("early-click"))
        XCTAssertTrue(early.contains("250"))
        // Hint must not postpone the first tap.
        XCTAssertFalse(early.contains("安全会话未建立"))
    }
}

/// 片单详情层 (2026-12-28): cover/title tap opens
/// the injected detail sheet; LTX works jump to
/// the LTX detail page for manual fetch, non-LTX
/// works to a JavDB search, 复制ed2k reuses the
/// pbMagnet bridge, 番号 copy reuses pbCopy.
final class POVDetailTests: XCTestCase {

    func testLTXBridgeName() {
        // 去 LTX 取链接 crosses this bridge into
        // the in-app LTX page; native validates the
        // posted 番号 with isPlausibleCode.
        XCTAssertEqual(POVDetail.ltxBridgeName,
                       "pbLTXDetail")
        XCTAssertTrue(
            POVMagnet.isPlausibleCode("WAAA-697"))
        XCTAssertFalse(POVMagnet.isPlausibleCode(""))
        XCTAssertFalse(
            POVMagnet.isPlausibleCode("../etc"))
        XCTAssertFalse(
            POVMagnet.isPlausibleCode("a b"))
    }

    func testJavDBSearchURL() {
        XCTAssertEqual(
            POVDetail.javdbSearchURL(code: "WAAA-697"),
            "https://javdb.com/search?q=WAAA-697&f=all")
        XCTAssertNil(POVDetail.javdbSearchURL(code: ""))
        XCTAssertNil(
            POVDetail.javdbSearchURL(code: "a/b"))
    }

    func testDetailScriptWiring() {
        let script = POVDetail.bridgeScript
        // Cover + title are the entry points, fav
        // heart stays a favorite toggle.
        XCTAssertTrue(script.contains(
            "'.card .cover, .card .title'"))
        XCTAssertTrue(script.contains("closest('.fav')"))
        // Actions: LTX manual fetch in-app via the
        // pbLTXDetail bridge (button posting the
        // 番号， never an external LTX anchor),
        // JavDB fallback stays an external link,
        // existing bridges for copy / ed2k.
        XCTAssertTrue(script.contains("去 LTX 取链接"))
        XCTAssertTrue(script.contains("pb-ltx-detail"))
        XCTAssertTrue(script.contains(
            ".pbLTXDetail.postMessage(d.code)"))
        XCTAssertFalse(script.contains(
            "'/movie/' + d.code"))
        XCTAssertFalse(script.contains("ltxlib"))
        XCTAssertTrue(script.contains("去 JavDB 找链接"))
        XCTAssertTrue(script.contains(
            "'/search?q=' + d.code"))
        XCTAssertTrue(script.contains(
            "jump.target = '_blank'"))
        XCTAssertTrue(script.contains(
            "setAttribute('data-act', 'copy')"))
        XCTAssertTrue(script.contains("pb-magnet"))
        XCTAssertTrue(script.contains(
            "data-pb-magnet-code"))
        // Detail code-row must not get a second
        // injected 复制ed2k from POVMagnet.decorate.
        XCTAssertTrue(script.contains(
            "setAttribute('data-pb-magnet', '1')"))
        // Preview + favorite stay reachable, sheet
        // closes without touching list state.
        XCTAssertTrue(script.contains("openPreview"))
        XCTAssertTrue(script.contains("Escape"))
        XCTAssertTrue(script.contains("pb-detail"))
    }
}

/// 回前台剪贴板磁链检测 (v1.8.110): extraction from
/// share text and the changeCount/hasStrings gate
/// that keeps plain foreground returns from reading
/// the pasteboard (system paste banner).
final class ClipboardMagnetTests: XCTestCase {

    private let magnet = "magnet:?xt=urn:btih:"
        + "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
        + "&dn=Big+Buck+Bunny"

    func testExtractBareMagnet() {
        XCTAssertEqual(
            ClipboardMagnet.extractLink(from: magnet),
            magnet)
    }

    func testExtractMagnetFromShareText() {
        let text = "分享给你：\(magnet) 。记得下"
        XCTAssertEqual(
            ClipboardMagnet.extractLink(from: text),
            magnet)
    }

    func testExtractRejectsNonLinks() {
        XCTAssertNil(ClipboardMagnet.extractLink(
            from: "magnet: 这个词不是链接"))
        XCTAssertNil(ClipboardMagnet.extractLink(
            from: "https://example.com/movie"))
        XCTAssertNil(ClipboardMagnet.extractLink(from: ""))
    }

    func testShouldReadGate() {
        // First run baselines, never reads.
        XCTAssertFalse(ClipboardMagnet.shouldRead(
            changeCount: 5, lastSeen: nil,
            hasStrings: true))
        // Unchanged clipboard: no read, no banner.
        XCTAssertFalse(ClipboardMagnet.shouldRead(
            changeCount: 5, lastSeen: 5,
            hasStrings: true))
        // Changed but no text: no read.
        XCTAssertFalse(ClipboardMagnet.shouldRead(
            changeCount: 6, lastSeen: 5,
            hasStrings: false))
        // Changed with text: the one allowed read.
        XCTAssertTrue(ClipboardMagnet.shouldRead(
            changeCount: 6, lastSeen: 5,
            hasStrings: true))
    }
}
