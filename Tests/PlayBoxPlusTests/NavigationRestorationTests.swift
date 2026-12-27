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
}
