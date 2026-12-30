import XCTest
@testable import PlayBoxPlus

/// 1.8.236 mount rewrite: canonical minimal shape
/// (SenPlayer/rPlayer) — in-place + file sharing,
/// NO public.folder declaration, single UIKit
/// [.folder] asCopy=false channel.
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
        for entry in types {
            XCTAssertNotNil(
                entry["CFBundleTypeRole"] as? String,
                "document type missing role")
        }
        let imported = (info?["UTImportedTypeDeclarations"]
            as? [[String: Any]] ?? [])
            .compactMap { $0["UTTypeIdentifier"] as? String }
        XCTAssertEqual(
            imported,
            ["com.blmay.playboxplus.torrent",
             "com.blmay.playboxplus.subtitle"])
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
