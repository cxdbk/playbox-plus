import XCTest
@testable import PlayBoxPlus

final class MountedFolderTests: XCTestCase {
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

@MainActor
final class MountImportCopyTests: XCTestCase {
    func testCopyIntoSandbox() throws {
        let fm = FileManager.default
        let src = fm.temporaryDirectory
            .appendingPathComponent(
                "pb-import-\(UUID().uuidString).mp4")
        try Data(repeating: 1, count: 32).write(to: src)
        defer { try? fm.removeItem(at: src) }
        let dest = try MountImportCopy
            .copyIntoSandbox(src)
        defer { try? fm.removeItem(at: dest) }
        XCTAssertTrue(fm.fileExists(atPath: dest.path))
        XCTAssertTrue(dest.path.contains("MountedImports"))
        XCTAssertTrue(
            MountedFolderStore.isReadableMount(dest))
    }
}
