import XCTest
@testable import PlayBoxPlus

final class FileImportTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "pb-fileimport-test-\(UUID().uuidString)",
                isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        super.tearDown()
    }

    func testSigningDiagPlistBoolTolerance() {
        // Signer-rewritten Info.plist shapes: real
        // bool, NSNumber and String must all read
        // true; missing/false/garbage read false,
        // and the raw description distinguishes
        // "stripped" from "type-mangled".
        XCTAssertTrue(
            SigningDiagnostics.boolValue(true))
        XCTAssertTrue(
            SigningDiagnostics.boolValue(
                NSNumber(value: 1)))
        XCTAssertTrue(
            SigningDiagnostics.boolValue("true"))
        XCTAssertTrue(
            SigningDiagnostics.boolValue(" YES "))
        XCTAssertFalse(
            SigningDiagnostics.boolValue(false))
        XCTAssertFalse(
            SigningDiagnostics.boolValue(nil))
        XCTAssertFalse(
            SigningDiagnostics.boolValue("no"))
        XCTAssertEqual(
            SigningDiagnostics.rawDescription(nil),
            "missing")
        XCTAssertTrue(
            SigningDiagnostics.rawDescription("true")
                .hasSuffix(":true"))
    }

    func testClassifyByExtension() {
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/a.torrent")),
            .torrent)
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/A.TORRENT")),
            .torrent)
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/src.json")),
            .sourceConfig)
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/src.txt")),
            .sourceConfig)
        // Media opened in place mounts, never goes
        // through the 10MB torrent/config reader.
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/movie.mp4")),
            .media)
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/movie.mkv")),
            .media)
        XCTAssertEqual(
            FileImportKind.classify(
                URL(fileURLWithPath: "/tmp/note.pdf")),
            .other)
    }

    func testDeduperSuppressesRepeatWithinWindow() {
        var deduper = FileImportDeduper(window: 5)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(deduper.shouldHandle(
            key: "file:/Inbox/a.torrent", now: t0))
        // AppDelegate + onOpenURL 双路同 URL：第二次忽略。
        XCTAssertFalse(deduper.shouldHandle(
            key: "file:/Inbox/a.torrent",
            now: t0.addingTimeInterval(1)))
        // 不同文件不受影响。
        XCTAssertTrue(deduper.shouldHandle(
            key: "file:/Inbox/b.torrent",
            now: t0.addingTimeInterval(1)))
        // 窗口外同一文件可再处理。
        XCTAssertTrue(deduper.shouldHandle(
            key: "file:/Inbox/a.torrent",
            now: t0.addingTimeInterval(10)))
    }

    func testInboxScanFiltersAndSorts() throws {
        let inbox = directory.appendingPathComponent(
            "Inbox", isDirectory: true)
        try FileManager.default.createDirectory(
            at: inbox, withIntermediateDirectories: true)
        for name in ["b.torrent", "a.json", "c.mp4",
                     "d.txt", ".hidden.torrent"] {
            try Data([1]).write(
                to: inbox.appendingPathComponent(name))
        }
        let pending = FileImportInbox.pendingFiles(
            documents: directory)
        XCTAssertEqual(
            pending.map(\.lastPathComponent),
            ["a.json", "b.torrent", "d.txt"])
    }

    func testInboxScanMissingDirectoryIsEmpty() {
        XCTAssertTrue(
            FileImportInbox.pendingFiles(
                documents: directory).isEmpty)
    }

    func testReaderReadsCopiedFile() throws {
        let url = directory.appendingPathComponent(
            "x.torrent")
        try Data([4, 2]).write(to: url)
        XCTAssertEqual(
            try FileImportReader.readData(at: url),
            Data([4, 2]))
    }

    /// Copy-import (Inbox sandbox copy, not a mount)
    /// must never overwrite an existing download.
    func testCopyImportDestinationNeverOverwrites() throws {
        XCTAssertEqual(
            FileImportCoordinator.uniqueDestination(
                for: "movie.mkv", in: directory)
                .lastPathComponent,
            "movie.mkv")
        try Data([1]).write(
            to: directory.appendingPathComponent(
                "movie.mkv"))
        try Data([2]).write(
            to: directory.appendingPathComponent(
                "movie-1.mkv"))
        XCTAssertEqual(
            FileImportCoordinator.uniqueDestination(
                for: "movie.mkv", in: directory)
                .lastPathComponent,
            "movie-2.mkv")
    }

    func testReaderRejectsEmptyFile() throws {
        let url = directory.appendingPathComponent(
            "empty.torrent")
        try Data().write(to: url)
        XCTAssertThrowsError(
            try FileImportReader.readData(at: url)) {
            XCTAssertEqual(
                ($0 as? FileImportError)?
                    .errorDescription,
                FileImportError.empty.errorDescription)
        }
    }
}
