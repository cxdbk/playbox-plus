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
}
