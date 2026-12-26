import XCTest
@testable import PlayBoxPlus

final class MacCMSParseTests: XCTestCase {
    func testParseLines() {
        let lines = MacCMSClient.parseLines(
            from: "线路一$$$线路二",
            urls: "第1集$https://a.example/1.m3u8#第2集$https://a.example/2.m3u8$$$正片$https://b.example/v.mp4")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].name, "线路一")
        XCTAssertEqual(lines[0].episodes.count, 2)
        XCTAssertEqual(lines[0].episodes[1].name, "第2集")
        XCTAssertEqual(lines[1].episodes.first?.url,
                       "https://b.example/v.mp4")
    }

    func testParseLinesSkipsBadEpisodes() {
        let lines = MacCMSClient.parseLines(
            from: "", urls: "坏集#第1集$https://a.example/1.mp4")
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines[0].name, "线路1")
        XCTAssertEqual(lines[0].episodes.count, 1)
    }
}

final class SubtitleParserTests: XCTestCase {
    func testSRT() {
        let cues = SubtitleParser.parseSRTVTT("""
        1
        00:00:01,000 --> 00:00:03,500
        你好，世界

        2
        00:00:04,000 --> 00:00:06,000
        第二行
        """)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 1, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(cues[1].text, "第二行")
    }

    func testVTT() {
        let cues = SubtitleParser.parseSRTVTT("""
        WEBVTT

        00:00:01.000 --> 00:00:02.000
        Hello
        """)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "Hello")
    }

    func testASS() {
        let cues = SubtitleParser.parseASS("""
        [Events]
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(1,2)}你好\\N世界
        """)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].text, "你好\n世界")
    }
}
