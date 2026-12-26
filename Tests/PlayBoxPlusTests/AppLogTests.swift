import XCTest
@testable import PlayBoxPlus

final class AppLogTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "pb-applog-test-\(UUID().uuidString)",
                isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        super.tearDown()
    }

    private func makeLog(maxEntries: Int = 100,
                         maxFileBytes: Int = 64 * 1024,
                         maxFiles: Int = 3) -> AppLog {
        AppLog(directory: directory, maxEntries: maxEntries,
               maxFileBytes: maxFileBytes, maxFiles: maxFiles)
    }

    private let infoHash =
        "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"

    // MARK: - 脱敏:敏感键值

    func testRedactTokenKeyValue() {
        XCTAssertEqual(
            AppLog.redact("login ok token=abc123secret user=bob"),
            "login ok token=*** user=bob")
        XCTAssertEqual(
            AppLog.redact("access_token: xyz789 done"),
            "access_token: *** done")
    }

    func testRedactPasswordInJSON() {
        XCTAssertEqual(
            AppLog.redact(#"{"user":"bob","password":"hunter2"}"#),
            #"{"user":"bob","password":"***"}"#)
    }

    func testRedactQueryParamKeepsOtherParams() {
        XCTAssertEqual(
            AppLog.redact(
                "GET https://example.com/api?token=abc123&page=2"),
            "GET https://example.com/api?token=***&page=2")
    }

    func testRedactAuthorizationAndBearer() {
        XCTAssertEqual(
            AppLog.redact("Authorization: Bearer abc.def.ghi"),
            "Authorization: ***")
        XCTAssertEqual(
            AppLog.redact("header Bearer abc123XYZ sent"),
            "header Bearer *** sent")
    }

    func testRedactCookieWholeHeader() {
        // Cookie 值含分号分隔多对,整段打码到行尾。
        XCTAssertEqual(
            AppLog.redact("Cookie: session=abc; uid=42; theme=dark"),
            "Cookie: ***")
        XCTAssertEqual(
            AppLog.redact("Set-Cookie: sid=abc; Path=/; HttpOnly"),
            "Set-Cookie: ***")
    }

    func testRedactAPIKeyAndSecret() {
        XCTAssertEqual(
            AppLog.redact("x-api-key: KEY123456 retry"),
            "x-api-key: *** retry")
        XCTAssertEqual(
            AppLog.redact("client_secret=shhh value"),
            "client_secret=*** value")
    }

    func testRedactURLUserinfo() {
        XCTAssertEqual(
            AppLog.redact("open https://bob:p4ss@example.com/x"),
            "open https://***@example.com/x")
    }

    // MARK: - 脱敏:长串与磁链

    func testRedactMagnetKeepsInfoHashPrefixOnly() {
        let magnet = "magnet:?xt=urn:btih:\(infoHash)"
            + "&dn=Big+Buck+Bunny&tr=udp://tracker.example:80"
        XCTAssertEqual(
            AppLog.redact("parse \(magnet) ok"),
            "parse magnet:?xt=urn:btih:dd8255ec… ok")
    }

    func testRedactBareInfoHashAndLongHex() {
        XCTAssertEqual(
            AppLog.redact("hash \(infoHash) seen"),
            "hash dd8255ec…*** seen")
        let sha256 = String(repeating: "a1b2c3d4", count: 8)
        XCTAssertEqual(
            AppLog.redact("sha256 \(sha256)"),
            "sha256 a1b2c3d4…***")
    }

    func testRedactJWTAndLongBase64() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0"
            + ".SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV"
        XCTAssertEqual(AppLog.redact("jwt \(jwt) end"),
                       "jwt eyJ…*** end")

        let base64 = "aGVsbG8gV29ybGQhIFRoaXMgaXMgYSBzZWNyZXQ"
            + "gdG9rZW4xMjM0NTY3ODkw"
        XCTAssertGreaterThanOrEqual(base64.count, 40)
        XCTAssertEqual(
            AppLog.redact("blob \(base64) end"),
            "blob \(base64.prefix(8))…*** end")
    }

    func testRedactKeepsOrdinaryText() {
        // UUID、版本号、短哈希、中文、普通 URL 不误伤。
        let text = "任务 11111111-2222-3333-4444-555555555555 "
            + "版本 1.8.75 (89) 短哈希 dd8255ec "
            + "地址 https://example.com/poster.jpg 播放正常"
        XCTAssertEqual(AppLog.redact(text), text)
        // 小写长文件名(无大写)不按 base64 误伤。
        let fileName = "playbox-plus-log-export-2026-12-27-final-v2"
        XCTAssertEqual(AppLog.redact("file \(fileName)"),
                       "file \(fileName)")
    }

    // MARK: - 缓冲 / 落盘 / 轮转 / 导出 / 清空

    func testRingBufferCapsEntries() {
        let log = makeLog(maxEntries: 5)
        for index in 0..<12 {
            log.log("msg \(index)", category: "test")
        }
        let recent = log.recentEntries(limit: 100)
        XCTAssertEqual(recent.count, 5)
        XCTAssertEqual(recent.first?.message, "msg 7")
        XCTAssertEqual(recent.last?.message, "msg 11")
        XCTAssertEqual(log.recentEntries(limit: 2).count, 2)
    }

    func testLogRedactsBeforeStoring() {
        let log = makeLog()
        log.log("token=abc123secret", category: "cloud",
                level: .warning)
        let entry = log.recentEntries().last
        XCTAssertEqual(entry?.message, "token=***")
        XCTAssertEqual(entry?.category, "cloud")
        XCTAssertEqual(entry?.level, .warning)
    }

    func testPersistenceReloadsFromDisk() {
        let log = makeLog()
        log.log("第一条", category: "app")
        log.log("第二条 token=abc123", category: "cloud",
                level: .error)

        let reloaded = makeLog()
        let entries = reloaded.recentEntries(limit: 100)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.message, "第一条")
        XCTAssertEqual(entries.last?.message, "第二条 token=***")
        XCTAssertEqual(entries.last?.level, .error)
        XCTAssertEqual(entries.last?.category, "cloud")
    }

    func testRotationBoundsFiles() {
        // 每行约 60 字节,上限 200 字节/文件 × 3 个文件。
        let log = makeLog(maxEntries: 1_000, maxFileBytes: 200,
                          maxFiles: 3)
        for index in 0..<60 {
            log.log("rotation message number \(index)",
                    category: "test")
        }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]))
            ?? []
        XCTAssertLessThanOrEqual(files.count, 3)
        XCTAssertGreaterThan(files.count, 1, "应已发生轮转")
        for file in files {
            let size = (try? file.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            // 单行可略超上限,但不应无界增长。
            XCTAssertLessThanOrEqual(size, 200 + 128)
        }
        // 导出含最近一条,且按旧→新排列。
        let text = log.exportText()
        XCTAssertTrue(text.contains("rotation message number 59"))
    }

    func testExportFileIsRedactedText() throws {
        let log = makeLog()
        log.log("magnet:?xt=urn:btih:\(infoHash)&dn=SecretName",
                category: "parse")
        log.log("password=hunter2", category: "cloud")

        let url = try log.exportFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.pathExtension, "txt")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("PlayBoxPlus 日志导出"))
        XCTAssertTrue(text.contains("magnet:?xt=urn:btih:dd8255ec…"))
        XCTAssertFalse(text.contains(infoHash))
        XCTAssertFalse(text.contains("SecretName"))
        XCTAssertFalse(text.contains("hunter2"))
    }

    func testClearRemovesMemoryAndFiles() {
        let log = makeLog()
        log.log("to be cleared", category: "test")
        XCTAssertEqual(log.entryCount, 1)
        log.clear()
        XCTAssertEqual(log.entryCount, 0)
        XCTAssertTrue(log.recentEntries().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: log.currentLogFileURL.path))
        XCTAssertFalse(log.exportText().contains("to be cleared"))
        // 清空后仍可继续记录。
        log.log("after clear", category: "test")
        XCTAssertEqual(log.recentEntries().last?.message,
                       "after clear")
    }

    func testMultilineMessageStaysSingleLine() {
        let log = makeLog()
        log.log("line1\nline2", category: "test")
        XCTAssertEqual(log.recentEntries().last?.message,
                       "line1\\nline2")
        // 重载后仍是一条。
        XCTAssertEqual(makeLog().entryCount, 1)
    }
}
