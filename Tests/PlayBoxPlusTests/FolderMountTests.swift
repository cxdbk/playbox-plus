import XCTest
@testable import PlayBoxPlus

/// Mount shape: in-place + file sharing, NO
/// public.folder declaration (SenPlayer package
/// shape), UIKit picker [.folder] asCopy=false
/// (1.8.240 A/B off fileImporter),
/// minimalBookmark first.
final class FolderMountTests: XCTestCase {

    func testPlistCanonicalMountShape() {
        let info = Bundle.main.infoDictionary
        XCTAssertEqual(
            info?["LSSupportsOpeningDocumentsInPlace"]
                as? Bool, true)
        XCTAssertEqual(
            info?["UIFileSharingEnabled"] as? Bool, true)
        let types = info?["CFBundleDocumentTypes"]
            as? [[String: Any]] ?? []
        let contentTypes = types.flatMap {
            $0["LSItemContentTypes"] as? [String] ?? []
        }
        for expected in ["public.movie", "public.video",
                         "public.iso-image"] {
            XCTAssertTrue(contentTypes.contains(expected),
                          "missing \(expected)")
        }
        // Neither reference app declares these; the
        // folder declaration was the deviation.
        for absent in ["public.folder", "public.data",
                       "public.item", "public.audio"] {
            XCTAssertFalse(contentTypes.contains(absent),
                           "\(absent) must stay undeclared")
        }
        // SenPlayer: per-extension entries are
        // Viewer/Default; the public.video/movie/
        // iso-image entries carry NO role.
        for entry in types
        where entry["CFBundleTypeExtensions"] != nil {
            XCTAssertEqual(
                entry["CFBundleTypeRole"] as? String,
                "Viewer")
        }
        for entry in types {
            let contents = entry["LSItemContentTypes"]
                as? [String] ?? []
            if contents.contains(where: {
                ["public.video", "public.movie",
                 "public.iso-image"].contains($0)
            }) {
                XCTAssertNil(
                    entry["CFBundleTypeRole"],
                    "SenPlayer shape: no role on "
                    + "\(contents)")
            }
        }
        // SenPlayer Info.plist literally carries
        // these macOS sandbox keys (inert on iOS).
        XCTAssertEqual(
            info?["com.apple.security.files.bookmarks.app-scope"]
                as? Bool, true)
        XCTAssertEqual(
            info?["com.apple.security.files.user-selected.read-write"]
                as? Bool, true)
        let imported = (info?["UTImportedTypeDeclarations"]
            as? [[String: Any]] ?? [])
            .compactMap { $0["UTTypeIdentifier"] as? String }
        XCTAssertEqual(
            imported,
            ["com.blmay.playboxplus.torrent",
             "com.blmay.playboxplus.subtitle"])
    }

    /// 1.8.241: cancelled-after-Open on a folder
    /// pick = refused in-place grant (identity-less
    /// package), surfaced as failure; quick cancels
    /// and asCopy picks stay silent.
    func testCancelIsRefusedGrant() {
        XCTAssertTrue(DocumentPickerPresenter
            .cancelIsRefusedGrant(
                asCopy: false, openSeconds: 3))
        XCTAssertTrue(DocumentPickerPresenter
            .cancelIsRefusedGrant(
                asCopy: false, openSeconds: 13))
        XCTAssertFalse(DocumentPickerPresenter
            .cancelIsRefusedGrant(
                asCopy: false, openSeconds: 1))
        XCTAssertFalse(DocumentPickerPresenter
            .cancelIsRefusedGrant(
                asCopy: true, openSeconds: 13))
    }

    @MainActor
    func testMountListAndRemove() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-mount-test-\(UUID().uuidString)",
                isDirectory: true)
        let sub = root.appendingPathComponent(
            "sub", isDirectory: true)
        try fm.createDirectory(
            at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for url in [root.appendingPathComponent("a.mp4"),
                    sub.appendingPathComponent("b.mkv"),
                    root.appendingPathComponent("note.txt")] {
            try Data(repeating: 0, count: 16).write(to: url)
        }

        let store = MountedFolderStore.shared
        XCTAssertNil(store.add(url: root),
                     "mount should succeed")
        let folder = try XCTUnwrap(
            store.folders.first {
                $0.name == root.lastPathComponent
            })
        defer { store.remove(folder) }

        XCTAssertTrue(store.isAvailable(folder))
        _ = await store.refreshVideos(in: folder)
        XCTAssertEqual(
            store.videos(in: folder).map(\.lastPathComponent),
            ["a.mp4", "b.mkv"])
        // Duplicate mount is a no-op success.
        XCTAssertNil(store.add(url: root))
        XCTAssertEqual(
            store.folders.filter {
                $0.name == root.lastPathComponent
            }.count, 1)

        store.remove(folder)
        XCTAssertFalse(store.folders.contains(folder))
        XCTAssertFalse(store.isAvailable(folder))
    }

    @MainActor
    func testMountRefusesMissingFolderWithGuidance() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "pb-mount-missing-\(UUID().uuidString)",
                isDirectory: true)
        let error = MountedFolderStore.shared.add(url: missing)
        let message = try? XCTUnwrap(error)
        XCTAssertNotNil(message)
        // Refusal must carry the discriminating
        // checks, not a bare failure.
        XCTAssertTrue(
            MountedFolderStore.failureGuidance
                .contains("iCloud"))
        XCTAssertTrue(
            MountedFolderStore.failureGuidance
                .contains("文件和文件夹"))
        XCTAssertTrue(
            MountedFolderStore.failureGuidance
                .contains("旧授权"))
        XCTAssertTrue(
            (message ?? "").contains("判别办法"))
    }

    func testInboxCopyDetection() {
        let documents = URL(
            fileURLWithPath: "/private/var/mobile/Containers"
                + "/Data/Application/X/Documents")
        XCTAssertTrue(MountedFolderStore.isSandboxInboxCopy(
            documents.appendingPathComponent("Inbox/a.mp4"),
            documents: documents))
        XCTAssertFalse(MountedFolderStore.isSandboxInboxCopy(
            documents.appendingPathComponent("Downloads/a.mp4"),
            documents: documents))
        XCTAssertTrue(MountedFolderStore.isPickerInboxCopy(
            URL(fileURLWithPath:
                "/tmp/com.blmay.playboxplus-Inbox/a.mp4")))
        XCTAssertFalse(MountedFolderStore.isPickerInboxCopy(
            URL(fileURLWithPath: "/var/mobile/Media/Inbox/a.mp4")))
    }

    /// 1.8.240 mount channel: single UIKit
    /// request, [.folder] only, asCopy=false
    /// (never a copy), single selection.
    func testMountPickerRequestShape() {
        let request = DocumentPickerRequest.mount
        XCTAssertEqual(request.typeIdentifiers,
                       ["public.folder"])
        XCTAssertFalse(request.asCopy)
        XCTAssertFalse(request.allowsMultipleSelection)
        XCTAssertEqual(request.context, "mount")
    }

    func testBookmarkMintOrderMinimalFirst() {
        let order = MountedFolderStore.bookmarkMintOrder
        XCTAssertEqual(order.map(\.1),
                       ["minimal", "plain"])
        XCTAssertEqual(order.first?.0, .minimalBookmark)
    }

    /// 列表 / 封面展示切换：选择持久化的
    /// rawValue 稳定、未知值回退列表、按钮
    /// 图标/文案指向将切换到的模式。
    func testDisplayModeToggleAndPersistence() {
        XCTAssertEqual(
            MountedFolderDisplayMode.list.rawValue, "list")
        XCTAssertEqual(
            MountedFolderDisplayMode.cover.rawValue, "cover")
        XCTAssertEqual(
            MountedFolderDisplayMode(storedRawValue: "cover"),
            .cover)
        XCTAssertEqual(
            MountedFolderDisplayMode(storedRawValue: "list"),
            .list)
        XCTAssertEqual(
            MountedFolderDisplayMode(storedRawValue: ""),
            .list)
        XCTAssertEqual(
            MountedFolderDisplayMode(storedRawValue: "grid"),
            .list)
        XCTAssertEqual(
            MountedFolderDisplayMode.list.toggled, .cover)
        XCTAssertEqual(
            MountedFolderDisplayMode.cover.toggled, .list)
        XCTAssertEqual(
            MountedFolderDisplayMode.list.toggleIconName,
            "square.grid.2x2")
        XCTAssertEqual(
            MountedFolderDisplayMode.cover.toggleIconName,
            "list.bullet")
        XCTAssertEqual(
            MountedFolderDisplayMode.list
                .toggleAccessibilityLabel,
            "切换到封面展示")
        XCTAssertEqual(
            MountedFolderDisplayMode.cover
                .toggleAccessibilityLabel,
            "切换到列表展示")
        XCTAssertFalse(
            MountedFolderDisplayMode.storageKey.isEmpty)
    }

    /// 封面缩略图取帧时刻：避开片头黑帧、
    /// 长片不深 seek、未知/极短时长取开头。
    func testThumbnailTimeSeconds() {
        typealias T = MountedVideoThumbnailer
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: 0), 0)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: 0.5), 0)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: .nan), 0)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: .infinity),
            0)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: 10), 1)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: 30), 3)
        XCTAssertEqual(
            T.thumbnailTimeSeconds(durationSeconds: 3600), 5)
    }

    /// 缩略图缓存键：同文件同键，文件被替换
    /// （大小/修改时间变化）必须换键重新生成。
    func testThumbnailCacheKey() {
        typealias T = MountedVideoThumbnailer
        let base = T.cacheKey(
            path: "/Films/a.mp4", fileSize: 100,
            modifiedSeconds: 1_700_000_000)
        XCTAssertEqual(
            base,
            T.cacheKey(path: "/Films/a.mp4", fileSize: 100,
                       modifiedSeconds: 1_700_000_000))
        XCTAssertNotEqual(
            base,
            T.cacheKey(path: "/Films/b.mp4", fileSize: 100,
                       modifiedSeconds: 1_700_000_000))
        XCTAssertNotEqual(
            base,
            T.cacheKey(path: "/Films/a.mp4", fileSize: 200,
                       modifiedSeconds: 1_700_000_000))
        XCTAssertNotEqual(
            base,
            T.cacheKey(path: "/Films/a.mp4", fileSize: 100,
                       modifiedSeconds: 1_700_000_100))
    }

    func testURLInsideBoundary() {
        let root = URL(fileURLWithPath: "/var/mobile/Media/Films")
        XCTAssertTrue(MountedFolderStore.url(
            root.appendingPathComponent("a.mp4"),
            isInside: root))
        XCTAssertTrue(MountedFolderStore.url(root, isInside: root))
        // Sibling sharing a name prefix is not inside.
        XCTAssertFalse(MountedFolderStore.url(
            URL(fileURLWithPath: "/var/mobile/Media/Films2/a.mp4"),
            isInside: root))
    }
}
