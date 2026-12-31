import XCTest
@testable import PlayBoxPlus

final class CloudHelperTests: XCTestCase {
    /// One-tap cloud-task play defaults to the
    /// largest media file, not the first (samples /
    /// extras routinely sort first in result lists).
    func testLargestMediaDefaultPlayFile() {
        func file(_ name: String, _ size: Int64,
                  isDir: Bool = false) -> CloudFileItem {
            CloudFileItem(fileID: name, name: name,
                          size: size, isDir: isDir)
        }
        let files = [
            file("sample.mp4", 10),
            file("movie.mkv", 5_000),
            file("poster.jpg", 99_999),
            file("folder.mp4", 88_888, isDir: true),
            file("extra.mp4", 100),
        ]
        XCTAssertEqual(
            CloudFileItem.largestMedia(in: files)?.name,
            "movie.mkv")
        XCTAssertNil(CloudFileItem.largestMedia(in: [
            file("readme.txt", 10),
        ]))
        XCTAssertNil(CloudFileItem.largestMedia(in: []))
        // Deterministic on size ties.
        XCTAssertEqual(
            CloudFileItem.largestMedia(in: [
                file("b.mp4", 10), file("a.mp4", 10),
            ])?.name, "a.mp4")
    }

    func testExtract115CookieFields() {
        let fields = Pan115Client.extractCookieFields(
            "UID=123_abc; CID=xyz; SEID=seid-value; KID=kid-value; other=1")
        XCTAssertEqual(fields["UID"], "123_abc")
        XCTAssertEqual(fields["CID"], "xyz")
        XCTAssertEqual(fields["SEID"], "seid-value")
        XCTAssertEqual(fields["KID"], "kid-value")
        XCTAssertNil(fields["OTHER"])
    }

    func testExtract115CookieFieldsToleratesNewlinesAndCase() {
        let fields = Pan115Client.extractCookieFields("uid=1\ncid=2; seid=3")
        XCTAssertEqual(fields, ["UID": "1", "CID": "2", "SEID": "3"])
    }

    func testMagnetFromTorrentMetainfo() {
        let meta = TorrentMetainfo(
            name: "Example File.mp4",
            announce: nil,
            trackers: ["udp://tracker.example.com:1337/announce"],
            pieceLength: 262144,
            pieceCount: 1,
            totalLength: 12345,
            files: [],
            isPrivate: false,
            infoHashV1: "0123456789abcdef0123456789abcdef01234567",
            isV2: false,
            comment: nil,
            createdBy: nil)
        let magnet = CloudLinkBuilder.magnet(from: meta)
        XCTAssertTrue(magnet.hasPrefix(
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"))
        XCTAssertTrue(magnet.contains("xl=12345"))
        XCTAssertTrue(magnet.contains("tr="))
        // Round-trips through the magnet parser.
        let parsed = try? MagnetLinkParser.parse(magnet)
        XCTAssertEqual(parsed?.infoHashV1, meta.infoHashV1)
        XCTAssertEqual(parsed?.trackers, meta.trackers)
    }
}

@MainActor
final class DownloadQueueTests: XCTestCase {
    func testEtaAndSizeText() {
        var item = DownloadQueue.Item(
            title: "a.mp4", totalBytes: 200_000_000)
        item.downloadedBytes = 50_000_000
        item.speedBytesPerSecond = 5_000_000
        item.status = .downloading
        XCTAssertEqual(item.fraction, 0.25, accuracy: 0.001)
        XCTAssertEqual(item.etaSeconds ?? 0, 30, accuracy: 0.1)
        XCTAssertTrue(item.etaText.contains("30"))
        XCTAssertTrue(item.speedText.hasSuffix("/s"))
        XCTAssertTrue(item.sizeText.contains("/"))
    }

    /// Pause a waiting item: it must not take the slot
    /// until resumed; delete while paused cancels it.
    func testPauseWaitingThenDelete() async {
        let queue = DownloadQueue.shared
        // Occupy the slot with a gated first download.
        var releaseFirst: CheckedContinuation<Void, Never>?
        let first = Task { @MainActor in
            try? await queue.perform(
                title: "first.mp4", totalBytes: 1
            ) { _, _ in
                await withCheckedContinuation {
                    releaseFirst = $0
                }
                return 1
            }
        }
        // Let first acquire.
        try? await Task.sleep(nanoseconds: 200_000_000)
        var secondRan = false
        let second = Task { @MainActor in
            do {
                _ = try await queue.perform(
                    title: "second.mp4", totalBytes: 1
                ) { _, _ in
                    secondRan = true
                    return 2
                }
                return "done"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "error"
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard let secondItem = queue.items.first(
            where: { $0.title == "second.mp4" }) else {
            XCTFail("second item missing")
            releaseFirst?.resume()
            _ = await first.value
            return
        }
        queue.pause(secondItem.id)
        XCTAssertEqual(queue.items.first(
            where: { $0.id == secondItem.id })?.status, .paused)
        releaseFirst?.resume()
        _ = await first.value
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(secondRan,
                       "paused waiting item took the slot")
        queue.delete(secondItem.id)
        let outcome = await second.value
        XCTAssertEqual(outcome, "cancelled")
        XCTAssertFalse(queue.items.contains(
            where: { $0.id == secondItem.id }))
        queue.clearFinished()
    }

    func testDurationText() {
        XCTAssertEqual(DownloadQueue.Item.durationText(45),
                       "约 45 秒")
        XCTAssertEqual(DownloadQueue.Item.durationText(125),
                       "约 2 分 5 秒")
        XCTAssertEqual(DownloadQueue.Item.durationText(3725),
                       "约 1 小时 2 分")
    }

    /// Landing filename safety: separators, leading
    /// dot (hidden from local list) and the 255-byte
    /// filesystem limit that failed moveItem at 100%.
    func testSafeFileName() {
        XCTAssertEqual(
            CloudFileDownloader.safeFileName("a/b:c.mp4"),
            "a_b_c.mp4")
        XCTAssertEqual(
            CloudFileDownloader.safeFileName(".hidden.mkv"),
            "hidden.mkv")
        XCTAssertEqual(
            CloudFileDownloader.safeFileName("  "), "download")
        let long = String(repeating: "长", count: 200)
            + ".mp4"
        let safe = CloudFileDownloader.safeFileName(long)
        XCTAssertTrue(safe.hasSuffix(".mp4"))
        XCTAssertLessThanOrEqual(safe.utf8.count, 200)
        XCTAssertEqual(
            CloudFileDownloader.safeFileName("movie.mp4"),
            "movie.mp4")
    }
}

final class DownloadLandingTests: XCTestCase {
    /// Twin delegate already moved tmp; destination
    /// holds file but cloud expectedSize differs.
    /// Must succeed, not retry candidates -> 513.
    func testTmpGoneDestinationLanded() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-land-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("a.jpg")
        try Data(repeating: 1, count: 100).write(to: dest)
        let landed = try DownloadLanding.land(
            tmp: dir.appendingPathComponent("gone.tmp"),
            destination: dest, expectedSize: 999)
        XCTAssertEqual(landed, dest)
    }

    /// Tmp still readable + old file at destination:
    /// the new download must win, never report the
    /// pre-existing file as landed.
    func testTmpReadableOverwritesStaleDestination()
        throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-land-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("a.mp4")
        try Data(repeating: 1, count: 10).write(to: dest)
        let tmp = dir.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let landed = try DownloadLanding.land(
            tmp: tmp, destination: dest,
            expectedSize: 50)
        XCTAssertEqual(landed, dest)
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 50)
    }

    /// A folder owns the destination name: land
    /// beside it, never delete the folder.
    func testDestinationFolderLandsBeside() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-land-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("a.mp4")
        try fm.createDirectory(
            at: dest, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let landed = try DownloadLanding.land(
            tmp: tmp, destination: dest,
            expectedSize: 50)
        XCTAssertNotEqual(landed, dest)
        XCTAssertEqual(
            try Data(contentsOf: landed).count, 50)
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(
            atPath: dest.path, isDirectory: &isDir)
            && isDir.boolValue)
    }

    /// Downloads directory exists but is not writable
    /// (stale permissions/protection — the device
    /// 513 at 100%): landing must repair the
    /// directory (rename aside, recreate, contents
    /// back) and land at the real destination, not
    /// hide the file in a fallback folder. The
    /// pre-existing file inside must survive.
    func testReadOnlyDownloadsRepairedAndLands()
        throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-land-\(UUID().uuidString)",
                isDirectory: true)
        let downloads = root.appendingPathComponent(
            "Downloads", isDirectory: true)
        try fm.createDirectory(
            at: downloads,
            withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: downloads.path)
            try? fm.removeItem(at: root)
        }
        let old = downloads.appendingPathComponent(
            "old.mp4")
        try Data(repeating: 1, count: 10).write(to: old)
        try fm.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: downloads.path)
        let tmp = root.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let dest = downloads.appendingPathComponent(
            "a.mp4")
        let landed = try DownloadLanding.land(
            tmp: tmp, destination: dest,
            expectedSize: 50)
        XCTAssertEqual(landed, dest)
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 50)
        XCTAssertEqual(
            try Data(contentsOf: old).count, 10)
    }

    /// 1.8.240 staging: first move goes to the
    /// pre-built staging directory under a unique
    /// name — not the destination (name race /
    /// folder wall), no existence check, no log,
    /// no lock, no directory creation in the
    /// callback. Then land() renames to destination.
    func testStageSynchronouslyToStaging() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-stage-\(UUID().uuidString)",
                isDirectory: true)
        let staging = root.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
        try fm.createDirectory(
            at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let tmp = root.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let dest = root
            .appendingPathComponent(
                "Downloads", isDirectory: true)
            .appendingPathComponent("a.mp4")
        let result = DownloadLanding.stageSynchronously(
            tmp: tmp, destination: dest,
            stagingDirectory: staging)
        let staged = try XCTUnwrap(result.staged)
        XCTAssertNil(result.firstMoveError)
        XCTAssertEqual(
            staged.deletingLastPathComponent(), staging)
        XCTAssertTrue(
            staged.lastPathComponent.hasPrefix("stage-"))
        XCTAssertEqual(staged.pathExtension, "mp4")
        XCTAssertEqual(
            try Data(contentsOf: staged).count, 50)
        XCTAssertFalse(fm.fileExists(atPath: tmp.path))
        XCTAssertFalse(fm.fileExists(atPath: dest.path))
        let landed = try DownloadLanding.land(
            tmp: staged, destination: dest,
            expectedSize: 50)
        XCTAssertEqual(landed, dest)
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 50)
    }

    /// Destination name already taken: staging is
    /// unaffected (unique name elsewhere), land()
    /// replaces the stale destination.
    func testStageSynchronouslyBesideTakenDestination()
        throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-stage-\(UUID().uuidString)",
                isDirectory: true)
        let staging = dir.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
        try fm.createDirectory(
            at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("a.mp4")
        try Data(repeating: 1, count: 10).write(to: dest)
        let tmp = dir.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let staged = try XCTUnwrap(DownloadLanding
            .stageSynchronously(
                tmp: tmp, destination: dest,
                stagingDirectory: staging).staged)
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 10)
        let landed = try DownloadLanding.land(
            tmp: staged, destination: dest,
            expectedSize: 50)
        XCTAssertEqual(landed, dest)
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 50)
    }

    /// Tmp already gone (twin delegate landed it):
    /// staging reports the first-move error (with
    /// underlying errno for the log) and must NOT
    /// delete the destination; land() then reports
    /// it as already landed.
    func testStageSynchronouslyTmpGoneKeepsDestination()
        throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-stage-\(UUID().uuidString)",
                isDirectory: true)
        let staging = dir.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
        try fm.createDirectory(
            at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dest = dir.appendingPathComponent("a.mp4")
        try Data(repeating: 1, count: 100).write(to: dest)
        let gone = dir.appendingPathComponent("gone.tmp")
        let result = DownloadLanding.stageSynchronously(
            tmp: gone, destination: dest,
            stagingDirectory: staging)
        XCTAssertNil(result.staged)
        let error = try XCTUnwrap(result.firstMoveError)
        XCTAssertTrue(
            DownloadLanding.errorDescription(error)
                .contains("underlying="),
            DownloadLanding.errorDescription(error))
        XCTAssertEqual(
            try Data(contentsOf: dest).count, 100)
        let landed = try DownloadLanding.land(
            tmp: gone, destination: dest,
            expectedSize: 100)
        XCTAssertEqual(landed, dest)
    }

    /// Destination folder refuses writes (513
    /// wall): staging still rescues the tmp file
    /// because it never touches that folder.
    func testStageSynchronouslyReadOnlyDestinationDir()
        throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-stage-\(UUID().uuidString)",
                isDirectory: true)
        let downloads = root.appendingPathComponent(
            "Downloads", isDirectory: true)
        let staging = root.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
        try fm.createDirectory(
            at: downloads,
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: staging, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: downloads.path)
            try? fm.removeItem(at: root)
        }
        try fm.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: downloads.path)
        let tmp = root.appendingPathComponent("new.tmp")
        try Data(repeating: 2, count: 50).write(to: tmp)
        let dest = downloads.appendingPathComponent(
            "a.mp4")
        let staged = try XCTUnwrap(DownloadLanding
            .stageSynchronously(
                tmp: tmp, destination: dest,
                stagingDirectory: staging).staged)
        XCTAssertEqual(
            try Data(contentsOf: staged).count, 50)
        XCTAssertFalse(fm.fileExists(atPath: tmp.path))
    }

    /// Staging directory is pre-built (launch /
    /// pre-transfer), never in the callback.
    func testPrepareStagingDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-stage-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let staging = root.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
        XCTAssertTrue(DownloadLanding
            .prepareStagingDirectory(staging))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(
            atPath: staging.path,
            isDirectory: &isDir) && isDir.boolValue)
    }

    /// Pre-flight probe: a missing destination
    /// directory is created writable; a plain file
    /// blocking the path is moved aside, preserved.
    func testPrepareDestinationDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-land-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let downloads = root.appendingPathComponent(
            "Downloads", isDirectory: true)
        XCTAssertTrue(DownloadLanding
            .prepareDestinationDirectory(downloads))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(
            atPath: downloads.path,
            isDirectory: &isDir) && isDir.boolValue)
        // Blocker file at the directory path.
        try fm.removeItem(at: downloads)
        try Data(repeating: 3, count: 7)
            .write(to: downloads)
        XCTAssertTrue(DownloadLanding
            .prepareDestinationDirectory(downloads))
        XCTAssertTrue(fm.fileExists(
            atPath: downloads.path,
            isDirectory: &isDir) && isDir.boolValue)
        let siblings = try fm.contentsOfDirectory(
            atPath: root.path)
        XCTAssertTrue(siblings.contains {
            $0.hasPrefix("Downloads-冲突文件-")
        })
    }
}

/// 1.8.241: new downloads are FOREGROUND (.default)
/// sessions. The 1.8.72 background session's daemon
/// tmp (nsurlsessiond, outside the sandbox) was
/// unreadable on device — tmpReadable=false,
/// tmpSize=-1, move/copy all NSCocoa 513 EPERM at
/// 100%. A background identifier here is that
/// regression returning; pin it nil.
final class ForegroundDownloadTests: XCTestCase {
    func testNewDownloadConfigurationIsForeground() {
        let config = CloudFileDownloader
            .makeForegroundConfiguration()
        XCTAssertNil(config.identifier)
    }

    /// Grace assertion begin/end must be safe to call
    /// around every attempt (and idempotent on end:
    /// expiry handler + defer both call it).
    func testBackgroundGraceBeginEndIdempotent() async {
        let grace = await DownloadBackgroundGrace.begin(
            name: "PlayBoxDownloadTest")
        grace.end()
        grace.end()
    }

    func testAbnormalSuffixAutoRename() {
        let n = CloudFileDownloader
            .normalizedMediaFileName
        XCTAssertEqual(n("movie.mp4ltx"), "movie.mp4")
        XCTAssertEqual(n("movie.mp4.ltx"), "movie.mp4")
        XCTAssertEqual(n("movie.mp4_ltx"), "movie.mp4")
        XCTAssertEqual(n("a.mkvabc"), "a.mkv")
        // 正常不管
        XCTAssertEqual(n("movie.mp4"), "movie.mp4")
        XCTAssertEqual(n("movie.2024.1080p.mp4"),
                       "movie.2024.1080p.mp4")
        XCTAssertEqual(n("movie.mp4.srt"),
                       "movie.mp4.srt")
        XCTAssertEqual(n("archive.tar.gz"),
                       "archive.tar.gz")
        XCTAssertEqual(
            CloudFileDownloader
                .safeFileName("movie.mp4ltx"),
            "movie.mp4")
        // Longer / CJK junk tails also cut; a dotted
        // tail with its own extension stays.
        XCTAssertEqual(n("movie.mp4.backup2024"),
                       "movie.mp4")
        XCTAssertEqual(n("movie.mp4云解析"), "movie.mp4")
        XCTAssertEqual(n("movie.mp4.1080p.mkv"),
                       "movie.mp4.1080p.mkv")
        XCTAssertEqual(n("movie.MP4LTX"), "movie.MP4")
    }

    func testNASALibraryPickURL() {
        let pick = NASALibraryClient.pickURL
        XCTAssertEqual(pick([
            "https://x/a~orig.mp4",
            "https://x/a~medium.mp4",
            "https://x/a~large.mp4",
            "https://x/a.srt",
        ]), "https://x/a~large.mp4")
        XCTAssertEqual(pick([
            "https://x/a~orig.mp4",
            "https://x/a~small.mp4",
        ]), "https://x/a~small.mp4")
        XCTAssertEqual(pick(["https://x/a.mp4"]),
                       "https://x/a.mp4")
        XCTAssertNil(pick(["https://x/a.mov"]))
        XCTAssertEqual(
            NASALibraryClient.encodedURLString(
                "http://x/a b~large.mp4"),
            "https://x/a%20b~large.mp4")
        // Archive categories grew: 默片/经典电视.
        XCTAssertTrue(PublicArchiveClient.categories
            .contains { $0.id == "silent" })
        XCTAssertTrue(PublicArchiveClient.query(
            for: "classictv")
            .contains("classic_tv"))
    }

    func testPublicArchivePickFile() {
        let pick = PublicArchiveClient.pickFileName
        XCTAssertEqual(pick([
            ("a_720.mp4", 720), ("a_1080.mp4", 1080),
            ("a_2160.mp4", 2160), ("a.mkv", 1080),
        ]), "a_1080.mp4")
        XCTAssertEqual(pick([
            ("a_2160.mp4", 2160), ("a_1440.mp4", 1440),
        ]), "a_1440.mp4")
        XCTAssertNil(pick([("a.mkv", 1080)]))
    }
}
