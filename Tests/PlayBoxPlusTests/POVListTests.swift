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

    func testFailureMessageAlwaysNamesVerification() {
        let bare = NSError(
            domain: "x", code: -1,
            userInfo: [NSLocalizedDescriptionKey:
                           "网络连接已断开"])
        XCTAssertTrue(
            POVMagnet.failureMessage(for: bare)
                .contains("过验证"))
        XCTAssertTrue(
            POVMagnet.notFoundError(code: "WAAA-697")
                .localizedDescription.contains("过验证"))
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
