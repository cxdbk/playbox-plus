import XCTest
@testable import PlayBoxPlus

/// Boundary cases for the link/file parsers (v1.4.1 magnet self-test
/// expansion). Complements ParserTests / TorrentFileTests without
/// repeating their cases: empty/garbage input, bad sizes and hash
/// lengths, oversized forged torrent data, and duplicate identity.
final class MagnetEdgeCaseTests: XCTestCase {
    func testRejectsEmptyAndGarbage() {
        XCTAssertThrowsError(try MagnetLinkParser.parse(""))
        XCTAssertThrowsError(try MagnetLinkParser.parse("   \n\t "))
        XCTAssertThrowsError(try MagnetLinkParser.parse("hello world"))
        XCTAssertThrowsError(try MagnetLinkParser.parse("magnet:?"))
        XCTAssertThrowsError(try MagnetLinkParser.parse("magnet:?xt=urn:btih:"))
    }

    func testRejectsWrongLengthAndNonHexHash() {
        // 39 hex chars (one short) and 41 hex chars (one long).
        XCTAssertThrowsError(try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(String(repeating: "a", count: 39))"))
        XCTAssertThrowsError(try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(String(repeating: "a", count: 41))"))
        // Right length, not hex.
        XCTAssertThrowsError(try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(String(repeating: "g", count: 40))"))
        // v2 hash with wrong length.
        XCTAssertThrowsError(try MagnetLinkParser.parse(
            "magnet:?xt=urn:btmh:1220\(String(repeating: "ab", count: 16))"))
    }
}

final class Ed2kEdgeCaseTests: XCTestCase {
    private let sampleHash = "0123456789abcdef0123456789abcdef"

    func testRejectsEmptyAndGarbage() {
        XCTAssertThrowsError(try Ed2kLinkParser.parse(""))
        XCTAssertThrowsError(try Ed2kLinkParser.parse("   "))
        XCTAssertThrowsError(try Ed2kLinkParser.parse("not a link"))
        XCTAssertThrowsError(try Ed2kLinkParser.parse("ed2k://"))
        XCTAssertThrowsError(try Ed2kLinkParser.parse("ed2k://|file|only-name|/"))
    }

    func testRejectsZeroAndNegativeSize() {
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|0|\(sampleHash)|/"))
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|-1|\(sampleHash)|/"))
    }

    func testRejectsWrongHashLengthAndNonHex() {
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|100|\(String(sampleHash.dropLast()))|/")) // 31
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|100|\(sampleHash)a|/")) // 33
        XCTAssertThrowsError(try Ed2kLinkParser.parse(
            "ed2k://|file|a.bin|100|\(String(repeating: "z", count: 32))|/"))
    }
}

final class TorrentEdgeCaseTests: XCTestCase {
    func testRejectsEmptyAndGarbage() {
        XCTAssertThrowsError(try TorrentFileParser.parse(Data()))
        XCTAssertThrowsError(try TorrentFileParser.parse(Data("not a torrent".utf8)))
        XCTAssertThrowsError(try TorrentFileParser.parse(Data("d4:inf".utf8)))
        XCTAssertThrowsError(try TorrentFileParser.parse(Data("le".utf8)))
    }

    func testRejectsOversizedGarbageWithoutCrashing() {
        // >10 MB of junk: the parser has no explicit size cap, so this
        // asserts it throws (invalid token) instead of crashing/hanging.
        let junk = Data(repeating: UInt8(ascii: "x"), count: 11 * 1024 * 1024)
        XCTAssertThrowsError(try TorrentFileParser.parse(junk))
    }

    func testRejectsForgedHugeStringLength() {
        // Length prefix near Int.max must throw, not overflow `index + length`.
        let forged = Data("9223372036854775807:x".utf8)
        XCTAssertThrowsError(try TorrentFileParser.parse(forged))
        let forgedDict = Data("d9223372036854775807:x".utf8)
        XCTAssertThrowsError(try TorrentFileParser.parse(forgedDict))
    }
}

/// Duplicate-add identity. TaskStore itself is not instantiated here:
/// its init loads persisted tasks, starts cloud polling and resumes
/// downloading tasks, and addLink persists into Documents — none of
/// that is isolated in a unit-test host. The de-duplication key is
/// the infohash, so assert identity at the parse/task-model layer
/// that TaskStore.addLink compares on.
final class DuplicateIdentityTests: XCTestCase {
    func testSameMagnetParsesToSamePrimaryInfoHash() throws {
        let hash = "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"
        let first = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(sampleHash)&dn=Big+Buck+Bunny")
        // Same torrent, different name/trackers and uppercase hash.
        let second = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash.uppercased())&dn=Other+Name"
                + "&tr=https%3A%2F%2Ftracker.example.com%2Fannounce")
        XCTAssertEqual(first.primaryInfoHash, hash)
        XCTAssertEqual(first.primaryInfoHash, second.primaryInfoHash)

        let taskA = DownloadTask.from(magnet: first, raw: "magnet:?xt=urn:btih:\(sampleHash)")
        let taskB = DownloadTask.from(magnet: second, raw: "magnet:?xt=urn:btih:\(sampleHash)")
        XCTAssertEqual(taskA.infoHash, taskB.infoHash)
    }

    func testSameEd2kParsesToSameFileHash() throws {
        let raw = "ed2k://|file|a.bin|100|0123456789ABCDEF0123456789ABCDEF|/"
        let first = try Ed2kLinkParser.parse(raw)
        let second = try Ed2kLinkParser.parse(raw.lowercased())
        XCTAssertEqual(first.fileHash, second.fileHash)
        XCTAssertEqual(DownloadTask.from(ed2k: first, raw: raw).infoHash,
                       DownloadTask.from(ed2k: second, raw: raw).infoHash)
    }
}
