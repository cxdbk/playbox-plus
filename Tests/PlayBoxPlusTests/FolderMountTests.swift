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

    // MARK: - 证书签挂载：签名诊断 + 拷贝兜底

    /// verdict 判别：后缀一致 ok、缺失、改 bundle
    /// id 后缀不一致、通配、读不到。
    func testSigningVerdict() {
        typealias D = SigningDiagnostics
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier:
                    "PLAYBOX001.com.blmay.playboxplus"),
            .ok)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier:
                    "ABCDE12345.com.blmay.playboxplus"),
            .ok)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier: nil),
            .missing)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier: ""),
            .missing)
        // 签名工具改了 bundle id 加随机后缀，
        // entitlements 后缀没跟上。
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus.X7K2",
                applicationIdentifier:
                    "ABCDE12345.com.blmay.playboxplus"),
            .suffixMismatch)
        // 保留假身份 + 改 bundle id。
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.other.app",
                applicationIdentifier:
                    "PLAYBOX001.com.blmay.playboxplus"),
            .suffixMismatch)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier: "ABCDE12345.*"),
            .wildcard)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier:
                    "ABCDE12345.com.blmay.*"),
            .wildcard)
        XCTAssertEqual(
            D.verdict(
                bundleID: "com.blmay.playboxplus",
                applicationIdentifier:
                    "ABCDE12345.com.blmay.playboxplus",
                entitlementsReadable: false),
            .unreadable)
    }

    /// 假 entitlements 被证书签保留的判别与
    /// 针对性说法；巨魔（无描述文件）不误判。
    func testFakeEntitlementsPreservedGuidance() {
        typealias D = SigningDiagnostics
        let certKeptFake = D.Identity(
            bundleID: "com.blmay.playboxplus",
            applicationIdentifier:
                "PLAYBOX001.com.blmay.playboxplus",
            teamIdentifier: "PLAYBOX001",
            keychainGroups: [], appGroups: [],
            provisionPresent: true,
            provisionAppID:
                "ABCDE12345.com.blmay.playboxplus",
            provisionTeam: "ABCDE12345",
            entitlementsReadable: true)
        XCTAssertTrue(
            certKeptFake.fakeEntitlementsPreserved)
        XCTAssertTrue(
            D.guidance(for: certKeptFake)
                .contains("保留"))
        var troll = certKeptFake
        troll.provisionPresent = false
        troll.provisionAppID = nil
        troll.provisionTeam = nil
        XCTAssertFalse(troll.fakeEntitlementsPreserved)
        XCTAssertEqual(troll.verdict, .ok)
        XCTAssertTrue(
            D.guidance(for: troll).contains("正常"))
    }

    /// suffix-mismatch 指导必须给确切二选一：
    /// bundle id 改成从身份算出的 app-id 后缀，
    /// 或导入 PlayBoxPlus-cert.entitlements +
    /// 「开启文件访问」、不要「修复文件导入」。
    func testSuffixMismatchGuidanceExactFix() {
        typealias D = SigningDiagnostics
        let identity = D.Identity(
            bundleID: "com.blmay.playboxplus",
            applicationIdentifier:
                "ABCDE12345.com.XyZ123.aBcD",
            teamIdentifier: "ABCDE12345",
            keychainGroups: [], appGroups: [],
            provisionPresent: true,
            provisionAppID:
                "ABCDE12345.com.XyZ123.aBcD",
            provisionTeam: "ABCDE12345",
            entitlementsReadable: true)
        XCTAssertEqual(identity.verdict,
                       .suffixMismatch)
        XCTAssertEqual(
            D.applicationIdentifierSuffix(
                identity.applicationIdentifier),
            "com.XyZ123.aBcD")
        XCTAssertNil(
            D.applicationIdentifierSuffix(nil))
        XCTAssertNil(
            D.applicationIdentifierSuffix("nodot"))
        XCTAssertNil(
            D.applicationIdentifierSuffix("TEAM."))
        let guidance = D.guidance(for: identity)
        XCTAssertTrue(
            guidance.contains("com.XyZ123.aBcD"))
        XCTAssertTrue(guidance.contains(
            "PlayBoxPlus-cert.entitlements"))
        XCTAssertTrue(
            guidance.contains("开启文件访问"))
        XCTAssertTrue(guidance.contains(
            "不要选「修复文件导入」"))
        XCTAssertTrue(
            guidance.contains("verdict=ok"))
    }

    /// 拷贝兜底呈现闪退防线：top 是弹窗/正在
    /// 关闭/转场/无 window 时绝不呈现（等待
    /// 重试），稳定 top 才放行。
    func testPresentationBlocker() {
        typealias P = DocumentPickerPresenter
        func blocker(
            alert: Bool = false, picker: Bool = false,
            dismissed: Bool = false,
            presented: Bool = false,
            transitioning: Bool = false,
            window: Bool = true
        ) -> String? {
            P.presentationBlocker(
                isAlert: alert,
                isDocumentPicker: picker,
                isBeingDismissed: dismissed,
                isBeingPresented: presented,
                hasTransitionCoordinator:
                    transitioning,
                hasWindow: window)
        }
        XCTAssertNil(blocker())
        XCTAssertEqual(blocker(alert: true),
                       "alert-top")
        XCTAssertEqual(blocker(picker: true),
                       "document-picker-already-top")
        XCTAssertEqual(blocker(dismissed: true),
                       "top-being-dismissed")
        XCTAssertEqual(blocker(presented: true),
                       "top-being-presented")
        XCTAssertEqual(blocker(transitioning: true),
                       "top-transitioning")
        XCTAssertEqual(blocker(window: false),
                       "top-no-window")
        XCTAssertGreaterThan(
            P.maxPresentationAttempts, 0)
        XCTAssertGreaterThan(
            P.presentationRetryDelay, 0)
    }

    /// 描述文件解析：CMS 包里截 XML plist 段，
    /// 取 app-id/team；垃圾数据返回 nil 不崩。
    func testProvisionPlistParsing() {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>TeamIdentifier</key>
        <array><string>ABCDE12345</string></array>
        <key>Entitlements</key><dict>
        <key>application-identifier</key>
        <string>ABCDE12345.com.blmay.playboxplus</string>
        </dict></dict></plist>
        """
        var blob = Data([0x30, 0x82, 0x00, 0x01])
        blob.append(Data(plist.utf8))
        blob.append(Data([0x00, 0xFF, 0x10]))
        let parsed = SigningDiagnostics
            .parseProvisionPlist(blob)
        let fields = SigningDiagnostics
            .provisionFields(try! XCTUnwrap(parsed))
        XCTAssertEqual(
            fields.appID,
            "ABCDE12345.com.blmay.playboxplus")
        XCTAssertEqual(fields.team, "ABCDE12345")
        XCTAssertNil(SigningDiagnostics
            .parseProvisionPlist(Data([1, 2, 3])))
    }

    /// 兜底 picker 形状：拷贝文件夹 asCopy=true，
    /// 选文件原地挂载 asCopy=false 多选。
    func testFallbackPickerRequestShapes() {
        let copy = DocumentPickerRequest.copyFolder
        XCTAssertEqual(copy.typeIdentifiers,
                       ["public.folder"])
        XCTAssertTrue(copy.asCopy)
        XCTAssertFalse(copy.allowsMultipleSelection)
        let files = DocumentPickerRequest.mountFiles
        XCTAssertFalse(files.asCopy)
        XCTAssertTrue(files.allowsMultipleSelection)
        XCTAssertTrue(files.typeIdentifiers
            .contains("public.movie"))
    }

    /// 拷贝兜底落点：保留相对结构、不写出目标外、
    /// 目标文件夹不重名、空间判定留余量。
    func testFolderCopyDestinationLogic() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-copy-dest-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: parent, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: parent) }
        let first = FolderCopyImport
            .uniqueDestinationDirectory(
                name: "Films", in: parent)
        XCTAssertEqual(first.lastPathComponent, "Films")
        try fm.createDirectory(
            at: first, withIntermediateDirectories: true)
        XCTAssertEqual(
            FolderCopyImport.uniqueDestinationDirectory(
                name: "Films", in: parent)
                .lastPathComponent,
            "Films-1")
        XCTAssertEqual(
            FolderCopyImport.uniqueDestinationDirectory(
                name: "", in: parent).lastPathComponent,
            "文件夹拷贝")
        let source = URL(
            fileURLWithPath: "/tmp/src/Films")
        XCTAssertEqual(
            FolderCopyImport.destinationURL(
                for: source.appendingPathComponent(
                    "sub/a.mp4"),
                sourceRoot: source,
                destinationRoot: first).path,
            first.appendingPathComponent("sub/a.mp4")
                .path)
        // 源根外文件退回文件名，不逃逸。
        XCTAssertEqual(
            FolderCopyImport.destinationURL(
                for: URL(fileURLWithPath: "/etc/a.mp4"),
                sourceRoot: source,
                destinationRoot: first).path,
            first.appendingPathComponent("a.mp4").path)
        XCTAssertTrue(FolderCopyImport.hasEnoughSpace(
            needed: 100, available: nil))
        XCTAssertFalse(FolderCopyImport.hasEnoughSpace(
            needed: 1_000_000_000,
            available: 1_000_000_000))
        XCTAssertTrue(FolderCopyImport.hasEnoughSpace(
            needed: 1_000_000,
            available: 1_000_000_000))
    }

    /// 拷贝兜底集成：只拷媒体、保留子目录、
    /// 非媒体跳过、计数/字节正确；无媒体抛错。
    func testFolderCopyImportIntegration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-copy-src-\(UUID().uuidString)",
                isDirectory: true)
        let downloads = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-copy-dl-\(UUID().uuidString)",
                isDirectory: true)
        let sub = root.appendingPathComponent(
            "sub", isDirectory: true)
        try fm.createDirectory(
            at: sub, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: downloads,
            withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: downloads)
        }
        try Data(repeating: 1, count: 100).write(
            to: root.appendingPathComponent("a.mp4"))
        try Data(repeating: 2, count: 200).write(
            to: sub.appendingPathComponent("b.mkv"))
        try Data(repeating: 3, count: 50).write(
            to: root.appendingPathComponent("note.txt"))
        var progressPercents: [Int] = []
        let result = try FolderCopyImport
            .copyMediaFiles(
                from: root, intoDownloads: downloads,
                move: false
            ) { _, _, percent in
                progressPercents.append(percent)
            }
        XCTAssertEqual(result.copied, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.bytes, 300)
        XCTAssertEqual(
            result.destination.lastPathComponent,
            root.lastPathComponent)
        XCTAssertTrue(fm.fileExists(atPath: result
            .destination.appendingPathComponent("a.mp4")
            .path))
        XCTAssertTrue(fm.fileExists(atPath: result
            .destination
            .appendingPathComponent("sub/b.mkv").path))
        XCTAssertFalse(fm.fileExists(atPath: result
            .destination.appendingPathComponent(
                "note.txt").path))
        XCTAssertEqual(progressPercents.last, 100)
        // 源文件 copy 模式保留。
        XCTAssertTrue(fm.fileExists(atPath: root
            .appendingPathComponent("a.mp4").path))

        let empty = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-copy-empty-\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: empty, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: empty) }
        XCTAssertThrowsError(
            try FolderCopyImport.copyMediaFiles(
                from: empty, intoDownloads: downloads,
                move: false)) {
            XCTAssertEqual(
                $0 as? FolderCopyImport.CopyError,
                .noMediaFiles)
        }
    }

    /// 被拒判别办法含证书签说法与拷贝兜底，
    /// 不再只让用户换巨魔。
    func testFailureGuidanceCoversCertSigning() {
        let guidance = MountedFolderStore
            .failureGuidance
        XCTAssertTrue(guidance.contains("证书签"))
        XCTAssertTrue(guidance.contains("bundle id"))
        XCTAssertTrue(guidance.contains("拷贝文件夹"))
        XCTAssertTrue(guidance.contains("signing"))
    }
}
