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
