import CryptoKit
import XCTest
@testable import PlayBoxPlus

final class BencodeTests: XCTestCase {
    func testParsesNestedStructures() throws {
        var parser = BencodeParser(data: Data("d3:cow3:moo4:spamli1ei2eee".utf8))
        let root = try parser.parseTopLevel()
        XCTAssertEqual(root.value(forKey: "cow")?.asString, "moo")
        XCTAssertEqual(root.value(forKey: "spam")?.asList?.compactMap(\.asInt), [1, 2])
    }

    func testRejectsInvalidIntegersAndTrailingBytes() {
        var p1 = BencodeParser(data: Data("i03e".utf8))
        XCTAssertThrowsError(try p1.parseTopLevel())
        var p2 = BencodeParser(data: Data("i42eextra".utf8))
        XCTAssertThrowsError(try p2.parseTopLevel())
        var p3 = BencodeParser(data: Data("5:abc".utf8))
        XCTAssertThrowsError(try p3.parseTopLevel())
    }
}

final class TorrentFileParserTests: XCTestCase {
    /// Minimal bencoder for building test metainfo.
    private func encode(_ value: Any) -> Data {
        switch value {
        case let int as Int:
            return Data("i\(int)e".utf8)
        case let string as String:
            return encode(Data(string.utf8))
        case let data as Data:
            return Data("\(data.count):".utf8) + data
        case let list as [Any]:
            return Data("l".utf8) + list.map(encode).reduce(Data(), +) + Data("e".utf8)
        case let dict as [String: Any]:
            var out = Data("d".utf8)
            for key in dict.keys.sorted() {
                out += encode(key)
                out += encode(dict[key]!)
            }
            out += Data("e".utf8)
            return out
        default:
            fatalError("unsupported test value")
        }
    }

    func testMultiFileTorrent() throws {
        let pieces = Data(repeating: 0, count: 20) + Data(repeating: 0x11, count: 20)
        let info: [String: Any] = [
            "name": "Example",
            "piece length": 262144,
            "pieces": pieces,
            "files": [
                ["length": 1000, "path": ["movie.mp4"]],
                ["length": 200, "path": ["subs", "movie.srt"]]
            ]
        ]
        let metainfo: [String: Any] = [
            "announce": "udp://tracker.example.com:1337/announce",
            "announce-list": [
                ["udp://tracker.example.com:1337/announce"],
                ["https://tracker2.example.com/announce"]
            ],
            "info": info
        ]
        let parsed = try TorrentFileParser.parse(encode(metainfo))
        XCTAssertEqual(parsed.name, "Example")
        XCTAssertEqual(parsed.pieceLength, 262144)
        XCTAssertEqual(parsed.pieceCount, 2)
        XCTAssertEqual(parsed.totalLength, 1200)
        XCTAssertEqual(parsed.files, [
            TorrentFileEntry(path: "Example/movie.mp4", length: 1000),
            TorrentFileEntry(path: "Example/subs/movie.srt", length: 200)
        ])
        XCTAssertEqual(parsed.trackers, [
            "udp://tracker.example.com:1337/announce",
            "https://tracker2.example.com/announce"
        ])
        // Infohash must be SHA-1 of the exact raw `info` bencoding.
        let expected = Insecure.SHA1.hash(data: encode(info))
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(parsed.infoHashV1, expected)
        XCTAssertFalse(parsed.isPrivate)
        XCTAssertFalse(parsed.isV2)
    }

    func testSingleFilePrivateTorrent() throws {
        let info: [String: Any] = [
            "name": "solo.mp4",
            "piece length": 16384,
            "pieces": Data(repeating: 0x22, count: 20),
            "length": 5000,
            "private": 1
        ]
        let parsed = try TorrentFileParser.parse(encode(["info": info]))
        XCTAssertEqual(parsed.files, [TorrentFileEntry(path: "solo.mp4", length: 5000)])
        XCTAssertEqual(parsed.totalLength, 5000)
        XCTAssertTrue(parsed.isPrivate)
    }

    func testRejectsMissingInfo() {
        XCTAssertThrowsError(try TorrentFileParser.parse(
            encode(["announce": "udp://tracker.example.com:1337/announce"])))
    }
}
