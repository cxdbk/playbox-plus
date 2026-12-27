import XCTest
@testable import PlayBoxPlus

final class FeedbackTests: XCTestCase {
    func testTokenShape() {
        XCTAssertTrue(TelegramFeedback.isPlausibleToken(
            "123456:AAEabcdefghijklmnopqrstuvwxyz0123456789"))
        XCTAssertFalse(TelegramFeedback.isPlausibleToken("hello"))
        XCTAssertFalse(TelegramFeedback.isPlausibleToken("123456:short"))
        XCTAssertFalse(TelegramFeedback.isPlausibleToken(":AAEabcdefghijklmnopqrstuv"))
    }

    func testChatIDShape() {
        XCTAssertTrue(TelegramFeedback.isPlausibleChatID("123456789"))
        XCTAssertTrue(TelegramFeedback.isPlausibleChatID("-1001234567890"))
        XCTAssertTrue(TelegramFeedback.isPlausibleChatID("@mychannel"))
        XCTAssertFalse(TelegramFeedback.isPlausibleChatID(""))
        XCTAssertFalse(TelegramFeedback.isPlausibleChatID("abc"))
        XCTAssertFalse(TelegramFeedback.isPlausibleChatID("@"))
    }

    func testChunks() {
        XCTAssertEqual(TelegramFeedback.chunks("短文本"), ["短文本"])
        let long = String(repeating: "字", count: 9000)
        let parts = TelegramFeedback.chunks(long)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts.joined(), long)
        XCTAssertTrue(parts.allSatisfy { $0.count <= 4000 })
    }

    func testCaptionLimit() {
        XCTAssertTrue(TelegramFeedback.captionFits(
            String(repeating: "a", count: 1024)))
        XCTAssertFalse(TelegramFeedback.captionFits(
            String(repeating: "a", count: 1025)))
    }

    func testMultipartBody() {
        let photo = Data([0xFF, 0xD8, 0xFF])
        let body = TelegramFeedback.multipartBody(
            boundary: "BOUND",
            fields: [("chat_id", "42"), ("caption", "你好")],
            photo: photo)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("--BOUND\r\n"))
        XCTAssertTrue(text.contains("name=\"chat_id\"\r\n\r\n42\r\n"))
        XCTAssertTrue(text.contains("name=\"caption\"\r\n\r\n你好\r\n"))
        XCTAssertTrue(text.contains(
            "name=\"photo\"; filename=\"feedback.jpg\""))
        XCTAssertTrue(text.hasSuffix("--BOUND--\r\n"))
        XCTAssertNotNil(body.range(of: photo))
    }

    func testMultipartWithoutPhoto() {
        let body = TelegramFeedback.multipartBody(
            boundary: "B", fields: [("text", "hi")], photo: nil)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(text.contains("photo"))
        XCTAssertTrue(text.hasSuffix("--B--\r\n"))
    }

    func testRelayURLValidation() {
        XCTAssertNotNil(FeedbackRelay.validatedURL(
            "https://playbox-feedback.example.workers.dev/feedback"))
        XCTAssertNil(FeedbackRelay.validatedURL(
            "http://example.com/feedback"))
        XCTAssertNil(FeedbackRelay.validatedURL(""))
        XCTAssertNil(FeedbackRelay.validatedURL("not a url"))
    }

    /// 预置中转地址已部署:开箱即用,断言地址本身有效
    /// (https + host + /feedback),防止改空/改错后
    /// 所有人反馈通道静默失效。只断言预置,不读
    /// resolvedURL(手动地址优先,测试机上可能有残留)。
    func testPresetRelayURLIsValid() {
        XCTAssertEqual(
            FeedbackRelay.presetURLString,
            "https://playbox-feedback.3586661.workers.dev/feedback")
        let url = FeedbackRelay.validatedURL(
            FeedbackRelay.presetURLString)
        XCTAssertNotNil(url)
        XCTAssertEqual(url?.scheme, "https")
        XCTAssertEqual(url?.host,
                       "playbox-feedback.3586661.workers.dev")
        XCTAssertEqual(url?.path, "/feedback")
    }

    func testCategoryLabels() {
        XCTAssertEqual(FeedbackCategory.bug.label, "Bug")
        XCTAssertEqual(FeedbackCategory.feature.label, "功能建议")
        XCTAssertEqual(FeedbackCategory.feature.rawValue, "feature")
    }

    func testMultipartWithLog() {
        let body = TelegramFeedback.multipartBody(
            boundary: "B", fields: [("category", "bug")],
            photo: nil, log: Data("log line".utf8))
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"category\"\r\n\r\nbug\r\n"))
        XCTAssertTrue(text.contains(
            "name=\"log\"; filename=\"playbox-log.txt\""))
        XCTAssertTrue(text.contains("log line"))
    }
}
