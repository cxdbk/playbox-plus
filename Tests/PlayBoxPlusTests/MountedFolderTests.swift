import XCTest
@testable import PlayBoxPlus

final class MountedFolderTests: XCTestCase {
    /// Folder mount is in-place security-scoped
    /// access (picker asCopy=false); declaring
    /// LSSupportsOpeningDocumentsInPlace=false
    /// made the picker's 打开 dead on device.
    func testSupportsOpeningDocumentsInPlace() {
        XCTAssertEqual(
            Bundle.main.infoDictionary?[
                "LSSupportsOpeningDocumentsInPlace"]
                as? Bool, true)
        XCTAssertEqual(
            Bundle.main.infoDictionary?[
                "UIFileSharingEnabled"] as? Bool, true)
    }

    /// rPlayer 8.1.0 shape (2026-12-30对照）: one
    /// broad document type (public.data/item/
    /// movie/video + folder/audio) and no imported
    /// declarations redeclaring other owners' UTIs
    /// — broad public.data covers mkv/rmvb/flv/
    /// m2ts. Only our torrent type stays imported.
    /// Deviation from rPlayer: CFBundleTypeRole=
    /// Viewer on the broad entry (Apple requires
    /// the key; 1.8.220 logged video:MISSING with
    /// the folder picker closing as cancelled).
    /// public.folder must stay declared so the
    /// folderOnly picker's [.folder] agrees with
    /// the declaration.
    func testDocumentTypesDeclareVideoAudio() {
        let types = Bundle.main.infoDictionary?[
            "CFBundleDocumentTypes"]
            as? [[String: Any]] ?? []
        let contentTypes = types.flatMap {
            $0["LSItemContentTypes"] as? [String] ?? []
        }
        for expected in ["public.data", "public.item",
                         "public.folder",
                         "public.movie", "public.video",
                         "public.audio"] {
            XCTAssertTrue(
                contentTypes.contains(expected),
                "missing document type \(expected)")
        }
        // Every entry carries a role; the broad
        // entry that declares public.folder (the
        // folder picker's only type) is Viewer.
        for entry in types {
            XCTAssertNotNil(
                entry["CFBundleTypeRole"] as? String,
                "document type "
                    + "\(entry["CFBundleTypeName"] ?? "?")"
                    + " missing CFBundleTypeRole")
        }
        let broad = types.filter {
            ($0["LSItemContentTypes"] as? [String] ?? [])
                .contains("public.folder")
        }
        XCTAssertEqual(broad.count, 1)
        XCTAssertEqual(
            broad.first?["CFBundleTypeRole"] as? String,
            "Viewer")
        let imported = Bundle.main.infoDictionary?[
            "UTImportedTypeDeclarations"]
            as? [[String: Any]] ?? []
        let importedIDs = imported.compactMap {
            $0["UTTypeIdentifier"] as? String
        }
        XCTAssertEqual(
            importedIDs,
            ["com.blmay.playboxplus.torrent"])
    }

    @MainActor
    func testMountListAndRemove() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "pb-mount-test-\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent(
            "sub", isDirectory: true)
        try fm.createDirectory(at: sub,
                               withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        for url in [root.appendingPathComponent("a.mp4"),
                    sub.appendingPathComponent("b.mkv"),
                    root.appendingPathComponent("note.txt")] {
            try Data(repeating: 0, count: 16).write(to: url)
        }

        let store = MountedFolderStore.shared
        XCTAssertNil(store.add(url: root), "mount should succeed")
        let folder = try XCTUnwrap(
            store.folders.first { $0.name == root.lastPathComponent })
        defer { store.remove(folder) }

        XCTAssertTrue(store.isAvailable(folder))
        let names = store.videos(in: folder).map(\.lastPathComponent)
        XCTAssertEqual(names, ["a.mp4", "b.mkv"],
                       "recursive media only, sorted")
        XCTAssertEqual(
            store.relativePath(
                of: sub.appendingPathComponent("b.mkv"),
                in: folder),
            "sub/b.mkv")

        // Duplicate mount is a no-op.
        XCTAssertNil(store.add(url: root))
        XCTAssertEqual(
            store.folders.filter {
                $0.name == root.lastPathComponent
            }.count, 1)

        store.remove(folder)
        XCTAssertFalse(store.folders.contains(folder))
        XCTAssertFalse(store.isAvailable(folder))
        // Files untouched by remove.
        XCTAssertTrue(fm.fileExists(
            atPath: root.appendingPathComponent("a.mp4").path))
    }

    /// A bookmark that cannot round-trip to a
    /// readable folder must fail at mount time, not
    /// mount a dead row that lists nothing.
    @MainActor
    func testMountUnreadableFolderFails() {
        let store = MountedFolderStore.shared
        let missing = FileManager.default
            .temporaryDirectory.appendingPathComponent(
                "pb-mount-missing-\(UUID().uuidString)",
                isDirectory: true)
        let before = store.folders.count
        XCTAssertNotNil(store.add(url: missing))
        XCTAssertEqual(store.folders.count, before)
        XCTAssertFalse(
            MountedFolderStore.isReadableDirectory(missing))
    }

    /// Drag/paste mount: bookmark minted while the
    /// in-place grant was live, store resolves it.
    @MainActor
    func testMountByBookmarkData() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "pb-mount-bookmark-\(UUID().uuidString)",
            isDirectory: true)
        try fm.createDirectory(at: root,
                               withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data(repeating: 0, count: 16).write(
            to: root.appendingPathComponent("a.mp4"))
        let bookmark = try root.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil)

        let store = MountedFolderStore.shared
        XCTAssertNil(store.add(
            bookmarkData: bookmark,
            name: root.lastPathComponent))
        let folder = try XCTUnwrap(
            store.folders.first {
                $0.name == root.lastPathComponent
            })
        defer { store.remove(folder) }
        XCTAssertTrue(store.isAvailable(folder))
        XCTAssertEqual(
            store.videos(in: folder)
                .map(\.lastPathComponent),
            ["a.mp4"])
        // Duplicate bookmark mount is a no-op.
        XCTAssertNil(store.add(
            bookmarkData: bookmark,
            name: root.lastPathComponent))
        XCTAssertEqual(
            store.folders.filter {
                $0.name == root.lastPathComponent
            }.count, 1)
        // Garbage bookmark mounts nothing.
        let before = store.folders.count
        XCTAssertNotNil(store.add(
            bookmarkData: Data([1, 2, 3]), name: "junk"))
        XCTAssertEqual(store.folders.count, before)
    }

    /// A folder copied into Documents/Inbox by the
    /// system is a sandbox copy, not an in-place
    /// mount, and must be recognised as such.
    func testSandboxInboxCopyDetection() {
        let documents = URL(
            fileURLWithPath: "/tmp/pb-docs",
            isDirectory: true)
        XCTAssertTrue(
            MountedFolderStore.isSandboxInboxCopy(
                documents.appendingPathComponent(
                    "Inbox/Movies", isDirectory: true),
                documents: documents))
        XCTAssertFalse(
            MountedFolderStore.isSandboxInboxCopy(
                URL(fileURLWithPath: "/tmp/elsewhere/Movies",
                    isDirectory: true),
                documents: documents))
        // Sibling whose name merely starts with
        // "Inbox" is not inside the Inbox.
        XCTAssertFalse(
            MountedFolderStore.isSandboxInboxCopy(
                documents.appendingPathComponent(
                    "InboxMovies", isDirectory: true),
                documents: documents))
    }

    /// 1.8.186: picker vended a copy in
    /// com.blmay.playboxplus-Inbox; mounting its
    /// parent (scoped=false) left a row that
    /// crashed on open. Inbox copies must be
    /// recognised and refused as mounts.
    @MainActor
    func testPickerInboxCopyDetectionAndRefusal() throws {
        XCTAssertTrue(
            MountedFolderStore.isPickerInboxCopy(
                URL(fileURLWithPath:
                    "/tmp/com.blmay.playboxplus-Inbox"
                    + "/movie (1).mp4")))
        XCTAssertTrue(
            MountedFolderStore.isPickerInboxCopy(
                URL(fileURLWithPath:
                    "/var/mobile/Containers/Data"
                    + "/Application/X/Documents/Inbox"
                    + "/Movies", isDirectory: true)))
        XCTAssertFalse(
            MountedFolderStore.isPickerInboxCopy(
                URL(fileURLWithPath:
                    "/var/mobile/Media/DCIM/Movies",
                    isDirectory: true)))
        // User folder merely ending in -Inbox
        // (no bundle-like dot) is not a copy box.
        XCTAssertFalse(
            MountedFolderStore.isPickerInboxCopy(
                URL(fileURLWithPath:
                    "/var/mobile/Media/My-Inbox/a.mp4")))
        XCTAssertFalse(
            MountedFolderStore.isPickerInboxCopy(
                URL(fileURLWithPath:
                    "/var/mobile/Media/InboxMovies/a.mp4")))

        let fm = FileManager.default
        let inbox = fm.temporaryDirectory
            .appendingPathComponent(
                "com.example.app-Inbox",
                isDirectory: true)
        try fm.createDirectory(
            at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: inbox) }
        let file = inbox.appendingPathComponent("a.mp4")
        try Data(repeating: 0, count: 16).write(to: file)
        let store = MountedFolderStore.shared
        let before = store.folders.count
        XCTAssertNotNil(store.add(url: inbox))
        XCTAssertNotNil(store.add(url: file))
        XCTAssertEqual(store.folders.count, before)
    }

    /// Single video file mount (picker allows files
    /// as well as folders, v1.8.140).
    @MainActor
    func testMountSingleVideoFile() throws {
        let fm = FileManager.default
        let file = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-mount-file-\(UUID().uuidString).mp4")
        try Data(repeating: 0, count: 16).write(to: file)
        defer { try? fm.removeItem(at: file) }
        XCTAssertTrue(
            MountedFolderStore.isReadableMount(file))
        let store = MountedFolderStore.shared
        XCTAssertNil(store.add(url: file))
        let folder = try XCTUnwrap(
            store.folders.first {
                $0.name == file.lastPathComponent
            })
        defer { store.remove(folder) }
        XCTAssertEqual(
            store.videos(in: folder)
                .map(\.lastPathComponent),
            [file.lastPathComponent])
    }
}

