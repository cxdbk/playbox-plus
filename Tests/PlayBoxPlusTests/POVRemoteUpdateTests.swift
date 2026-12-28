import XCTest
@testable import PlayBoxPlus

/// 片单远程更新：下载页必须大小/哈希/标记全对
/// 才进缓存，错误页绝不覆盖缓存/内置兜底。
final class POVRemoteUpdateTests: XCTestCase {

    private func makePage() -> Data {
        var html = "<title>主观视角片单（静态版）</title>"
        html += String(
            repeating: "<div>作品</div>", count: 20000)
        return Data(html.utf8)
    }

    func testValidPagePasses() {
        let data = makePage()
        let info = POVRemoteUpdate.VersionInfo(
            ok: true,
            version: String(
                POVRemoteUpdate.sha256Hex(data).prefix(16)),
            size: data.count,
            sha256: POVRemoteUpdate.sha256Hex(data))
        XCTAssertTrue(
            POVRemoteUpdate.isValid(data: data, info: info))
    }

    func testHashMismatchRejected() {
        let data = makePage()
        let info = POVRemoteUpdate.VersionInfo(
            ok: true, version: "x", size: data.count,
            sha256: String(repeating: "0", count: 64))
        XCTAssertFalse(
            POVRemoteUpdate.isValid(data: data, info: info))
    }

    func testErrorPageRejected() {
        let data = Data(
            repeating: 65, count: 200_000)
        let info = POVRemoteUpdate.VersionInfo(
            ok: true, version: "x", size: data.count,
            sha256: POVRemoteUpdate.sha256Hex(data))
        XCTAssertFalse(
            POVRemoteUpdate.isValid(data: data, info: info),
            "no POV marker -> never cache")
    }

    func testVersionInfoDecodes() throws {
        let json = Data("""
        {"ok":true,"version":"abc123","size":2093564,\
        "sha256":"deadbeef"}
        """.utf8)
        let info = try JSONDecoder().decode(
            POVRemoteUpdate.VersionInfo.self, from: json)
        XCTAssertEqual(info.version, "abc123")
        XCTAssertEqual(info.size, 2093564)
    }
}
