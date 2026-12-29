import XCTest
@testable import PlayBoxPlus

final class AdminBackendTests: XCTestCase {
    func testMergeAdoptsPresetOrdersAndRemovesManaged() {
        let preset = VideoSource(
            name: "黄果", apiBase: "https://old.example.com",
            enabled: true, preset: true, kind: "huangguo")
        let custom = VideoSource(
            name: "我的源",
            apiBase: "https://mine.example.com/api.php/provide/vod/")
        let staleManaged = VideoSource(
            name: "已下线源",
            apiBase: "https://stale.example.com/",
            enabled: true, preset: true)
        let remote = [
            AdminRemoteSource(
                id: "r1", name: "黄果", type: "huangguo",
                url: "https://new.example.com", note: "",
                sort: 2),
            AdminRemoteSource(
                id: "r2", name: "新源", type: "maccms",
                url: "https://api.example.com/",
                note: "备注", sort: 1),
        ]
        let result = AdminBackend.merge(
            existing: [preset, custom, staleManaged],
            remote: remote,
            mapping: ["old": staleManaged.id.uuidString])

        XCTAssertEqual(result.sources.map(\.name),
                       ["新源", "黄果", "我的源"])
        // 同名预置被后台接管:id 不变,地址热更新。
        XCTAssertEqual(result.sources[1].id, preset.id)
        XCTAssertEqual(result.sources[1].apiBase,
                       "https://new.example.com")
        XCTAssertEqual(result.mapping["r1"],
                       preset.id.uuidString)
        XCTAssertNotNil(result.mapping["r2"])
        XCTAssertNil(result.mapping["old"])
    }

    func testMergePreservesLocalDisabledState() {
        let existing = VideoSource(
            name: "采集源", apiBase: "https://a.example.com/",
            enabled: false, preset: true)
        let remote = [AdminRemoteSource(
            id: "r1", name: "采集源", type: "maccms",
            url: "https://b.example.com/", note: "")]
        let result = AdminBackend.merge(
            existing: [existing], remote: remote,
            mapping: ["r1": existing.id.uuidString])
        XCTAssertEqual(result.sources.count, 1)
        XCTAssertEqual(result.sources[0].apiBase,
                       "https://b.example.com/")
        XCTAssertFalse(result.sources[0].enabled)
    }

    func testMergeSkipsInvalidAndNormalizesKind() {
        let remote = [
            AdminRemoteSource(
                id: "bad", name: "坏源", type: "maccms",
                url: "not a url", note: ""),
            AdminRemoteSource(
                id: "ok", name: "未知类型源", type: "whatever",
                url: "https://api.example.com/", note: ""),
        ]
        let result = AdminBackend.merge(
            existing: [], remote: remote, mapping: [:])
        XCTAssertEqual(result.sources.map(\.name),
                       ["未知类型源"])
        XCTAssertEqual(result.sources[0].kind, "maccms")
        XCTAssertEqual(AdminBackend.normalizedKind("html"),
                       "html")
        XCTAssertEqual(AdminBackend.normalizedKind(""),
                       "maccms")
    }

    func testMergeOneEnabledWithoutToken() {
        // 后台推 ONE 接口域名后必须可选：没填 token
        // 也不能被合并逻辑强制禁用（用户反馈选不了）。
        let preset = VideoSource(
            name: "ONE", apiBase: "https://old.example.com",
            enabled: false, preset: true, kind: "one")
        let remote = [AdminRemoteSource(
            id: "one-preset", name: "ONE", type: "one",
            url: "https://api.example.com", note: "",
            sort: 92)]
        let result = AdminBackend.merge(
            existing: [preset], remote: remote, mapping: [:])
        XCTAssertEqual(result.sources.count, 1)
        XCTAssertEqual(result.sources[0].id, preset.id)
        XCTAssertTrue(result.sources[0].enabled)
    }

    /// 2026-12-30: deleting a backend-managed
    /// source lasted only until relaunch — merge
    /// recreated it. Tombstoned remote sources
    /// must stay deleted (and out of mapping).
    func testMergeSkipsTombstonedRemoteSource() {
        let remote = [
            AdminRemoteSource(
                id: "ltx-preset", name: "LTX",
                type: "ltx",
                url: "https://ltxlib.dpdns.org",
                note: ""),
            AdminRemoteSource(
                id: "javdb-preset", name: "JavDB",
                type: "javdb",
                url: "https://javdb.com", note: ""),
        ]
        let deleted = VideoSourceStore.tombstoneKeys(
            name: "LTX",
            apiBase: "https://ltxlib.dpdns.org",
            kind: "ltx")
        let result = AdminBackend.merge(
            existing: [], remote: remote, mapping: [:],
            deletedKeys: deleted)
        XCTAssertEqual(result.sources.map(\.name),
                       ["JavDB"])
        XCTAssertNil(result.mapping["ltx-preset"])
        XCTAssertNotNil(result.mapping["javdb-preset"])
        // Same host, different source: deleting one
        // must not tombstone the other.
        XCTAssertFalse(VideoSourceStore.isTombstoned(
            name: "别的源",
            apiBase: "https://ltxlib.dpdns.org",
            kind: "maccms", deletedKeys: deleted))
    }

    func testAnnouncementReadKeyTracksContent() {
        let first = AdminAnnouncement(
            id: "a1", title: "公告", content: "第一版")
        let same = AdminAnnouncement(
            id: "a1", title: "公告", content: "第一版")
        let edited = AdminAnnouncement(
            id: "a1", title: "公告", content: "第二版")
        XCTAssertEqual(first.readKey, same.readKey)
        XCTAssertNotEqual(first.readKey, edited.readKey)
    }
}
