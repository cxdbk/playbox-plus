import XCTest
@testable import PlayBoxPlus

final class MagnetLinkParserTests: XCTestCase {
    func testMagnetWebSeedAndExactSource() throws {
        let raw = "magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
            + "&dn=Big+Buck+Bunny"
            + "&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F"
            + "&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fbig-buck-bunny.torrent"
        let link = try MagnetLinkParser.parse(raw)
        XCTAssertEqual(link.webSeeds, ["https://webtorrent.io/torrents/"])
        XCTAssertEqual(link.exactSources,
                       ["https://webtorrent.io/torrents/big-buck-bunny.torrent"])
    }

    func testHexV1WithNameTrackersAndSize() throws {
        let raw = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
            + "&dn=Example+File.mp4&xl=123456789"
            + "&tr=udp%3A%2F%2Ftracker.example.com%3A1337%2Fannounce"
            + "&tr=https%3A%2F%2Ftracker2.example.com%2Fannounce"
        let link = try MagnetLinkParser.parse(raw)
        XCTAssertEqual(link.infoHashV1, "0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(link.displayName, "Example File.mp4")
        XCTAssertEqual(link.exactLength, 123456789)
        XCTAssertEqual(link.trackers, [
            "udp://tracker.example.com:1337/announce",
            "https://tracker2.example.com/announce"
        ])
    }

    func testBase32V1Hash() throws {
        // 20 zero bytes base32-encode to 32 'A' characters.
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        XCTAssertEqual(link.infoHashV1, "0000000000000000000000000000000000000000")
    }

    func testV2HashStripsMultihashPrefix() throws {
        let hash = String(repeating: "ab", count: 32)
        let link = try MagnetLinkParser.parse("magnet:?xt=urn:btmh:1220\(hash)")
        XCTAssertEqual(link.infoHashV2, hash)
        XCTAssertNil(link.infoHashV1)
    }

    func testHybridLinkKeepsBothHashes() throws {
        let v1 = String(repeating: "cd", count: 20)
        let v2 = String(repeating: "ef", count: 32)
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(v1)&xt=urn:btmh:1220\(v2)")
        XCTAssertEqual(link.infoHashV1, v1)
        XCTAssertEqual(link.infoHashV2, v2)
    }

    func testRejectsNonMagnetAndMissingHash() {
        XCTAssertThrowsError(try MagnetLinkParser.parse("https://example.com/file.torrent"))
        XCTAssertThrowsError(try MagnetLinkParser.parse("magnet:?dn=no-hash-here"))
        XCTAssertThrowsError(try MagnetLinkParser.parse("magnet:?xt=urn:btih:nothex"))
    }
}

final class Ed2kLinkParserTests: XCTestCase {
    func testFileLink() throws {
        let raw = "ed2k://|file|Example%20Movie.mp4|734003200|"
            + "0123456789abcdef0123456789abcdef|/"
        let link = try Ed2kLinkParser.parse(raw)
        XCTAssertEqual(link.kind, .file)
        XCTAssertEqual(link.fileName, "Example Movie.mp4")
        XCTAssertEqual(link.fileSize, 734003200)
        XCTAssertEqual(link.fileHash, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(link.chunkCount, 76) // ceil(734003200 / 9728000)
    }

    func testFileLinkWithPartHashesAichAndSource() throws {
        let part = String(repeating: "11", count: 16)
        let raw = "ed2k://|file|a.bin|100|\(String(repeating: "22", count: 16))"
            + "|p=\(part):\(part)|h=ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
            + "|s=http%3A%2F%2Fexample.com%2Fa.bin|/"
        let link = try Ed2kLinkParser.parse(raw)
        XCTAssertEqual(link.partHashes, [part, part])
        XCTAssertEqual(link.aichHash, "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        XCTAssertEqual(link.sources, ["http://example.com/a.bin"])
    }

    func testServerLink() throws {
        let link = try Ed2kLinkParser.parse("ed2k://|server|192.0.2.1|4661|/")
        XCTAssertEqual(link.kind, .server)
        XCTAssertEqual(link.serverHost, "192.0.2.1")
        XCTAssertEqual(link.serverPort, 4661)
    }

    func testRejectsBadHashAndSize() {
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|100|xyz|/"))
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|notanumber|0123456789abcdef0123456789abcdef|/"))
        XCTAssertThrowsError(try Ed2kLinkParser.parse("magnet:?xt=urn:btih:00"))
    }
}

final class MD4Tests: XCTestCase {
    // RFC 1320 test suite.
    func testRFC1320Vectors() {
        let vectors: [(String, String)] = [
            ("", "31d6cfe0d16ae931b73c59d7e0c089c0"),
            ("a", "bde52cb31de33e46245e05fbdbd6fb24"),
            ("abc", "a448017aaf21d8525fc10ae87aa6729d"),
            ("message digest", "d9130a8164549fe818874806e1c7014b"),
            ("abcdefghijklmnopqrstuvwxyz", "d79e1c308aa5bbcdeea8ed63df412da9"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789",
             "043f8582f241db351ce627e153e7f0e4"),
            (String(repeating: "1234567890", count: 8),
             "e33b4ddc9c38f2199c3e7b164fcc0536")
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(MD4.hexDigest(Data(input.utf8)), expected,
                           "MD4 mismatch for \(input.prefix(20))")
        }
    }

    func testEd2kFileHashSingleChunkEqualsPlainMD4() {
        let data = Data("hello ed2k".utf8)
        XCTAssertEqual(MD4.ed2kFileHash(data), MD4.hexDigest(data))
    }
}
