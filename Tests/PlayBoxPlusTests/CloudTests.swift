import XCTest
@testable import PlayBoxPlus

final class CloudHelperTests: XCTestCase {
    func testExtract115CookieFields() {
        let fields = Pan115Client.extractCookieFields(
            "UID=123_abc; CID=xyz; SEID=seid-value; KID=kid-value; other=1")
        XCTAssertEqual(fields["UID"], "123_abc")
        XCTAssertEqual(fields["CID"], "xyz")
        XCTAssertEqual(fields["SEID"], "seid-value")
        XCTAssertEqual(fields["KID"], "kid-value")
        XCTAssertNil(fields["OTHER"])
    }

    func testExtract115CookieFieldsToleratesNewlinesAndCase() {
        let fields = Pan115Client.extractCookieFields("uid=1\ncid=2; seid=3")
        XCTAssertEqual(fields, ["UID": "1", "CID": "2", "SEID": "3"])
    }

    func testMagnetFromTorrentMetainfo() {
        let meta = TorrentMetainfo(
            name: "Example File.mp4",
            announce: nil,
            trackers: ["udp://tracker.example.com:1337/announce"],
            pieceLength: 262144,
            pieceCount: 1,
            totalLength: 12345,
            files: [],
            isPrivate: false,
            infoHashV1: "0123456789abcdef0123456789abcdef01234567",
            isV2: false,
            comment: nil,
            createdBy: nil)
        let magnet = CloudLinkBuilder.magnet(from: meta)
        XCTAssertTrue(magnet.hasPrefix(
            "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"))
        XCTAssertTrue(magnet.contains("xl=12345"))
        XCTAssertTrue(magnet.contains("tr="))
        // Round-trips through the magnet parser.
        let parsed = try? MagnetLinkParser.parse(magnet)
        XCTAssertEqual(parsed?.infoHashV1, meta.infoHashV1)
        XCTAssertEqual(parsed?.trackers, meta.trackers)
    }
}

@MainActor
final class DownloadQueueTests: XCTestCase {
    func testEtaAndSizeText() {
        var item = DownloadQueue.Item(
            title: "a.mp4", totalBytes: 200_000_000)
        item.downloadedBytes = 50_000_000
        item.speedBytesPerSecond = 5_000_000
        item.status = .downloading
        XCTAssertEqual(item.fraction, 0.25, accuracy: 0.001)
        XCTAssertEqual(item.etaSeconds ?? 0, 30, accuracy: 0.1)
        XCTAssertTrue(item.etaText.contains("30"))
        XCTAssertTrue(item.speedText.hasSuffix("/s"))
        XCTAssertTrue(item.sizeText.contains("/"))
    }

    func testDurationText() {
        XCTAssertEqual(DownloadQueue.Item.durationText(45),
                       "约 45 秒")
        XCTAssertEqual(DownloadQueue.Item.durationText(125),
                       "约 2 分 5 秒")
        XCTAssertEqual(DownloadQueue.Item.durationText(3725),
                       "约 1 小时 2 分")
    }
}
