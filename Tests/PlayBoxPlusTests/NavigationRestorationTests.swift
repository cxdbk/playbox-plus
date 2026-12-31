import XCTest
@testable import PlayBoxPlus

/// 二级界面恢复:路径编解码、tab 校验、失效路由截断。
/// SceneStorage 本身是系统行为,这里只测纯逻辑层。
final class NavigationRestorationTests: XCTestCase {

    private func sampleVideo() -> SourceVideo {
        SourceVideo(
            sourceID: UUID(
                uuidString: "11111111-1111-1111-1111-111111111111")!,
            sourceName: "演示源", vodID: "42", title: "演示影片",
            poster: "https://example.com/p.jpg", remarks: "HD",
            year: "2026", area: "大陆", typeName: "电影",
            intro: "简介",
            lines: [PlayLine(name: "线路1", episodes: [
                Episode(name: "第1集",
                        url: "https://example.com/1.m3u8"),
                Episode(name: "第2集",
                        url: "https://example.com/2.m3u8"),
            ])],
            sourceKind: "maccms")
    }

    func testValidatedTab() {
        XCTAssertEqual(PBNavRestore.validatedTab(0), 0)
        XCTAssertEqual(PBNavRestore.validatedTab(2), 2)
        XCTAssertEqual(PBNavRestore.validatedTab(4), 4)
        XCTAssertEqual(PBNavRestore.validatedTab(3), 3)
        // 1 was the removed 解析 tab.
        XCTAssertEqual(PBNavRestore.validatedTab(1), 0)
        XCTAssertEqual(PBNavRestore.validatedTab(99), 0)
        XCTAssertEqual(PBNavRestore.validatedTab(-1), 0)
    }

    func testColdLaunchSuppressesRestore() {
        // 退出再打开回首页: cold launch never restores
        // tab/stack/sheet from storage.
        XCTAssertFalse(PBNavRestore
            .shouldRestoreFromStorage(
                coldLaunch: true, uiTest: false))
        XCTAssertFalse(PBNavRestore
            .shouldRestoreFromStorage(
                coldLaunch: false, uiTest: true))
        XCTAssertTrue(PBNavRestore
            .shouldRestoreFromStorage(
                coldLaunch: false, uiTest: false))
        XCTAssertTrue(PBNavRestore
            .coldLaunchSuppressesRestore)
        // 已下载 is a dock section (id 5).
        XCTAssertEqual(PBNavRestore.validatedTab(5), 5)
    }

    func testEmptyPathEncodesToEmptyAndDecodesToNil() {
        XCTAssertEqual(
            PBNavRestore.encodePath([HomeRoute]()), "")
        XCTAssertNil(
            PBNavRestore.decodePath("") as [HomeRoute]?)
        XCTAssertNil(
            PBNavRestore.decodePath("  ") as [MeRoute]?)
        XCTAssertNil(
            PBNavRestore.decodePath("not json") as [UUID]?)
        XCTAssertNil(
            PBNavRestore.decodePath("[]") as [UUID]?)
    }

    func testSourcesPathRoundTripKeepsLines() {
        let path = [sampleVideo()]
        let stored = PBNavRestore.encodePath(path)
        XCTAssertFalse(stored.isEmpty)
        let restored: [SourceVideo]? =
            PBNavRestore.decodePath(stored)
        XCTAssertEqual(restored, path)
        XCTAssertEqual(restored?.first?.lines.first?
            .episodes.count, 2)
        XCTAssertEqual(restored?.first?.sourceKind, "maccms")
    }

    func testHomePathRoundTrip() {
        let taskID = UUID()
        let mountID = UUID()
        let path: [HomeRoute] = [
            .favorites, .source(sampleVideo()),
        ]
        XCTAssertEqual(
            PBNavRestore.decodePath(
                PBNavRestore.encodePath(path)) as [HomeRoute]?,
            path)
        let path2: [HomeRoute] = [
            .localFiles, .mountedFolder(mountID),
        ]
        XCTAssertEqual(
            PBNavRestore.decodePath(
                PBNavRestore.encodePath(path2)) as [HomeRoute]?,
            path2)
        XCTAssertEqual(
            PBNavRestore.decodePath(PBNavRestore.encodePath(
                [HomeRoute.task(taskID)])) as [HomeRoute]?,
            [.task(taskID)])
    }

    func testMePathRoundTrip() {
        let path: [MeRoute] = [.feedback]
        XCTAssertEqual(
            PBNavRestore.decodePath(
                PBNavRestore.encodePath(path)) as [MeRoute]?,
            path)
        let path2: [MeRoute] = [.favorites, .source(sampleVideo())]
        XCTAssertEqual(
            PBNavRestore.decodePath(
                PBNavRestore.encodePath(path2)) as [MeRoute]?,
            path2)
    }

    func testTaskPathRoundTrip() {
        let path = [UUID(), UUID()]
        XCTAssertEqual(
            PBNavRestore.decodePath(
                PBNavRestore.encodePath(path)) as [UUID]?,
            path)
    }

    /// 旧版本存的 SourceVideo 缺新字段也要能恢复,
    /// 不能整栈丢弃。
    func testSourceVideoTolerantDecode() throws {
        let json = """
        {"sourceID":"11111111-1111-1111-1111-111111111111",\
        "vodID":"7","title":"旧条目"}
        """
        let video = try JSONDecoder().decode(
            SourceVideo.self, from: Data(json.utf8))
        XCTAssertEqual(video.title, "旧条目")
        XCTAssertEqual(video.lines, [])
        XCTAssertEqual(video.sourceKind, "")
        XCTAssertEqual(video.poster, "")
    }

    func testSanitizedHomePathTruncatesAtDeadTask() {
        let alive = UUID()
        let dead = UUID()
        XCTAssertEqual(
            PBNavRestore.sanitizedHomePath(
                [.task(dead)], taskIDs: [alive],
                mountedIDs: []),
            [])
        XCTAssertEqual(
            PBNavRestore.sanitizedHomePath(
                [.task(alive)], taskIDs: [alive],
                mountedIDs: []),
            [.task(alive)])
        // Levels below a dead level go too.
        XCTAssertEqual(
            PBNavRestore.sanitizedHomePath(
                [.localFiles, .mountedFolder(dead)],
                taskIDs: [], mountedIDs: []),
            [.localFiles])
        XCTAssertEqual(
            PBNavRestore.sanitizedHomePath(
                [.favorites, .source(sampleVideo())],
                taskIDs: [], mountedIDs: []),
            [.favorites, .source(sampleVideo())])
    }

    func testSanitizedMeAndTaskPaths() {
        let mount = UUID()
        XCTAssertEqual(
            PBNavRestore.sanitizedMePath(
                [.localFiles, .mountedFolder(mount)],
                mountedIDs: [mount]),
            [.localFiles, .mountedFolder(mount)])
        XCTAssertEqual(
            PBNavRestore.sanitizedMePath(
                [.feedback], mountedIDs: []),
            [.feedback])
        let alive = UUID()
        XCTAssertEqual(
            PBNavRestore.sanitizedTaskPath(
                [alive, UUID()], taskIDs: [alive]),
            [alive])
        XCTAssertEqual(
            PBNavRestore.sanitizedTaskPath(
                [UUID()], taskIDs: [alive]),
            [])
    }

    // MARK: - 光鸭 breadcrumb chain

    private func crumb(_ id: String, _ name: String)
        -> GuangYaCrumb {
        GuangYaCrumb(id: id, name: name)
    }

    func testGuangYaPathRoundTrip() {
        let path = [GuangYaCrumb.root,
                    crumb("dir-a", "电影"),
                    crumb("dir-b", "2026")]
        let stored = PBNavRestore.encodeGuangYaPath(path)
        XCTAssertFalse(stored.isEmpty)
        XCTAssertEqual(
            PBNavRestore.decodeGuangYaPath(stored), path)
    }

    func testGuangYaRootOnlyEncodesEmpty() {
        XCTAssertEqual(
            PBNavRestore.encodeGuangYaPath([.root]), "")
        XCTAssertEqual(
            PBNavRestore.encodeGuangYaPath([]), "")
        XCTAssertNil(PBNavRestore.decodeGuangYaPath(""))
        XCTAssertNil(
            PBNavRestore.decodeGuangYaPath("not json"))
        // A stored root-only chain restores to nothing.
        XCTAssertNil(PBNavRestore.decodeGuangYaPath(
            PBNavRestore.encodePath([GuangYaCrumb.root])))
    }

    func testGuangYaNormalizedPath() {
        // Missing root is re-added; empty names fall back.
        XCTAssertEqual(
            PBNavRestore.normalizedGuangYaPath(
                [crumb("a", "")]),
            [.root, crumb("a", "文件夹")])
        // Repeated folder id (corrupt/cycle) truncates.
        XCTAssertEqual(
            PBNavRestore.normalizedGuangYaPath(
                [.root, crumb("a", "甲"), crumb("b", "乙"),
                 crumb("a", "甲"), crumb("c", "丙")]),
            [.root, crumb("a", "甲"), crumb("b", "乙")])
        // Depth capped at 20 like route paths.
        let deep = (0..<30).map {
            crumb("d\($0)", "层\($0)")
        }
        XCTAssertEqual(
            PBNavRestore.normalizedGuangYaPath(deep).count,
            20)
    }

    func testSanitizedGuangYaPathTruncatesAtDeadFolder() {
        let path = [GuangYaCrumb.root,
                    crumb("a", "电影"), crumb("b", "2026"),
                    crumb("c", "动作")]
        // b deleted while away: chain stops at a, c goes too.
        XCTAssertEqual(
            PBNavRestore.sanitizedGuangYaPath(
                path,
                childrenByParent: [
                    "": [crumb("a", "电影")],
                    "a": [crumb("x", "剧集")],
                ]),
            [.root, crumb("a", "电影")])
        // Root folder itself dead: back to drive root.
        XCTAssertEqual(
            PBNavRestore.sanitizedGuangYaPath(
                path, childrenByParent: ["": []]),
            [.root])
    }

    func testSanitizedGuangYaPathUnknownParentKeepsChain() {
        let path = [GuangYaCrumb.root,
                    crumb("a", "电影"), crumb("b", "2026")]
        // a's listing failed (network): unknown, not dead,
        // so b survives; a's renamed name is refreshed.
        XCTAssertEqual(
            PBNavRestore.sanitizedGuangYaPath(
                path,
                childrenByParent: [
                    "": [crumb("a", "影片")],
                ]),
            [.root, crumb("a", "影片"), crumb("b", "2026")])
        // Nothing listed at all: chain kept verbatim.
        XCTAssertEqual(
            PBNavRestore.sanitizedGuangYaPath(
                path, childrenByParent: [:]),
            path)
    }

    // MARK: - Durable mirror

    func testDurableMirrorRoundTripAndClear() {
        let suite = "pb-nav-restore-tests"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(
            forName: suite) }
        XCTAssertEqual(
            PBNavRestore.durableValue(
                forKey: PBNavRestore.guangyaKey,
                defaults: defaults),
            "")
        PBNavRestore.setDurableValue(
            "stored", forKey: PBNavRestore.guangyaKey,
            defaults: defaults)
        XCTAssertEqual(
            PBNavRestore.durableValue(
                forKey: PBNavRestore.guangyaKey,
                defaults: defaults),
            "stored")
        // Durable wins over the scene copy; empty durable
        // falls back to the scene copy (older builds).
        XCTAssertEqual(
            PBNavRestore.restoreCandidate(
                sceneValue: "scene",
                storageKey: PBNavRestore.guangyaKey,
                defaults: defaults),
            "stored")
        PBNavRestore.setDurableValue(
            "", forKey: PBNavRestore.guangyaKey,
            defaults: defaults)
        XCTAssertEqual(
            PBNavRestore.durableValue(
                forKey: PBNavRestore.guangyaKey,
                defaults: defaults),
            "")
        XCTAssertEqual(
            PBNavRestore.restoreCandidate(
                sceneValue: "scene",
                storageKey: PBNavRestore.guangyaKey,
                defaults: defaults),
            "scene")
        XCTAssertEqual(
            PBNavRestore.restoreCandidate(
                sceneValue: "scene", storageKey: nil,
                defaults: defaults),
            "scene")
    }

    // MARK: - 视频源 detail / category

    func testSanitizedSourcePathTruncatesAtInvalid() {
        var invalid = sampleVideo()
        invalid.vodID = "  "
        XCTAssertEqual(
            PBNavRestore.sanitizedSourcePath(
                [sampleVideo(), invalid]),
            [sampleVideo()])
        XCTAssertEqual(
            PBNavRestore.sanitizedSourcePath([invalid]), [])
        // Same truncation inside home/me stacks.
        XCTAssertEqual(
            PBNavRestore.sanitizedHomePath(
                [.favorites, .source(invalid)],
                taskIDs: [], mountedIDs: []),
            [.favorites])
        XCTAssertEqual(
            PBNavRestore.sanitizedMePath(
                [.favorites, .source(invalid)],
                mountedIDs: []),
            [.favorites])
    }

    /// Route identity is source+vod only: a refreshed
    /// snapshot (new poster fallback / lines) is the
    /// same route, so the detail stack is not popped
    /// when the list or detail data updates.
    func testSourceVideoIdentityIgnoresSnapshot() {
        var refreshed = sampleVideo()
        refreshed.posterFallback =
            "https://example.com/shot.jpg"
        refreshed.remarks = "磁链已取到"
        refreshed.lines = [PlayLine(name: "磁链", episodes: [
            Episode(name: "磁链",
                    url: "magnet:?xt=urn:btih:abc"),
        ])]
        XCTAssertEqual(sampleVideo(), refreshed)
        XCTAssertEqual(sampleVideo().hashValue,
                       refreshed.hashValue)
        var other = sampleVideo()
        other.vodID = "43"
        XCTAssertNotEqual(sampleVideo(), other)
    }

    func testSourcesCategoryRoundTrip() {
        let sourceID = UUID()
        let stored = PBNavRestore.encodeSourcesCategory(
            sourceID: sourceID, categoryID: "12")
        XCTAssertEqual(
            PBNavRestore.decodeSourcesCategory(
                stored, sourceID: sourceID),
            "12")
        // Another source's category never applies.
        XCTAssertNil(PBNavRestore.decodeSourcesCategory(
            stored, sourceID: UUID()))
        XCTAssertNil(PBNavRestore.decodeSourcesCategory(
            "", sourceID: sourceID))
        XCTAssertNil(PBNavRestore.decodeSourcesCategory(
            "garbage", sourceID: sourceID))
        // 全部 category is the empty id and round-trips.
        XCTAssertEqual(
            PBNavRestore.decodeSourcesCategory(
                PBNavRestore.encodeSourcesCategory(
                    sourceID: sourceID, categoryID: ""),
                sourceID: sourceID),
            "")
    }
}
