import XCTest
@testable import PlayBoxPlus

/// 我的 groups: >3 rows fold into one first-level entry,
/// <=3 stay flat; expanded ids persist as a comma list
/// (AppStorage) so 切后台/进程被杀后展开状态保持.
final class MeSectionFoldingTests: XCTestCase {

    func testThresholdBoundary() {
        XCTAssertFalse(MeSectionFolding.shouldFold(rowCount: 0))
        XCTAssertFalse(MeSectionFolding.shouldFold(rowCount: 1))
        // 主题 (3 styles) and 云下载账号 (2) stay flat.
        XCTAssertFalse(MeSectionFolding.shouldFold(rowCount: 3))
        XCTAssertTrue(MeSectionFolding.shouldFold(rowCount: 4))
        // 本地下载 7 / 存储与清理 5 / 关于 5 fold.
        XCTAssertTrue(MeSectionFolding.shouldFold(rowCount: 5))
        XCTAssertTrue(MeSectionFolding.shouldFold(rowCount: 7))
    }

    func testToggleRoundTrip() {
        var raw = ""
        raw = MeSectionFolding.toggled("local-download", in: raw)
        XCTAssertEqual(MeSectionFolding.decode(raw),
                       ["local-download"])
        raw = MeSectionFolding.toggled("about", in: raw)
        XCTAssertEqual(MeSectionFolding.decode(raw),
                       ["about", "local-download"])
        // Tapping again collapses only that group.
        raw = MeSectionFolding.toggled("local-download", in: raw)
        XCTAssertEqual(MeSectionFolding.decode(raw), ["about"])
        raw = MeSectionFolding.toggled("about", in: raw)
        XCTAssertEqual(raw, "")
    }

    func testDecodeToleratesJunk() {
        XCTAssertEqual(MeSectionFolding.decode(""), [])
        XCTAssertEqual(MeSectionFolding.decode(",,about,,"),
                       ["about"])
        // Encode is sorted/deterministic for storage.
        XCTAssertEqual(
            MeSectionFolding.encode(["storage", "about"]),
            "about,storage")
    }
}
