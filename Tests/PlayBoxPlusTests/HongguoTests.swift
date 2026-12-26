import XCTest
@testable import PlayBoxPlus

final class HongguoSourceTests: XCTestCase {
    func testBuiltinEnabledByDefault() {
        let builtin = HongguoSource.builtin
        XCTAssertEqual(builtin.name, "红果短剧")
        XCTAssertEqual(builtin.kind, "hongguo")
        XCTAssertTrue(builtin.enabled)
        XCTAssertFalse(builtin.apiBase.isEmpty)
        // Presets lead with hongguo so a fresh install can
        // search it immediately (anonymous, no config).
        XCTAssertEqual(VideoSourceStore.presets.first?.kind,
                       "hongguo")
        XCTAssertTrue(VideoSourceStore.presets.first?
            .enabled ?? false)
    }

    func testMockDetailEpisodes() {
        let video = HongguoSource.mockVideo(
            source: HongguoSource.builtin)
        XCTAssertEqual(video.sourceKind, "hongguo")
        XCTAssertTrue(video.lines.isEmpty)
        let detail = HongguoSource.mockDetail(video)
        XCTAssertEqual(detail.lines.first?.episodes.count, 2)
        XCTAssertTrue(detail.lines[0].episodes[0].url
            .hasPrefix(HongguoSource.episodeScheme))
    }

    func testSanitize() {
        XCTAssertEqual(HongguoSource.sanitize("a/b:c*d"),
                       "a_b_c_d")
        XCTAssertEqual(HongguoSource.sanitize("  "), "红果短剧")
    }
}

final class CENCDecryptorTests: XCTestCase {
    func testAESCTRKnownVector() throws {
        // NIST SP 800-38A F.5.1 CTR-AES128.
        let key = try CENCDecryptor.parseKey(
            "2b7e151628aed2a6abf7158809cf4f3c")
        let iv: [UInt8] = [0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5,
                           0xf6, 0xf7, 0xf8, 0xf9, 0xfa, 0xfb,
                           0xfc, 0xfd, 0xfe, 0xff]
        let plain: [UInt8] = [0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40,
                              0x9f, 0x96, 0xe9, 0x3d, 0x7e, 0x11,
                              0x73, 0x93, 0x17, 0x2a]
        let cipher = try CENCDecryptor.aesCTR(
            key: key, iv: iv, data: plain)
        XCTAssertEqual(
            cipher.map { String(format: "%02x", $0) }.joined(),
            "874d6191b620e3261bef6864990db6ce")
    }

    func testParseKeyRejectsBadHex() {
        XCTAssertThrowsError(
            try CENCDecryptor.parseKey("xyz"))
        XCTAssertThrowsError(
            try CENCDecryptor.parseKey("0011"))
    }

    /// Synthetic CENC MP4: one track, two samples (first
    /// with a clear subsample prefix), 8-byte IVs, encv +
    /// sinf/tenc. Decrypt must restore the plaintext and
    /// neutralize the protection boxes.
    func testDecryptSyntheticMP4() throws {
        let keyHex = "00112233445566778899aabbccddeeff"
        let key = try CENCDecryptor.parseKey(keyHex)
        let iv1: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let iv2: [UInt8] = [8, 7, 6, 5, 4, 3, 2, 1]
        let plain1 = (0..<40).map { UInt8($0) }
        let plain2 = (0..<32).map { UInt8(100 + $0) }
        var cipher1 = plain1
        cipher1.replaceSubrange(
            8..<40,
            with: try CENCDecryptor.aesCTR(
                key: key, iv: iv1,
                data: Array(plain1[8..<40])))
        let cipher2 = try CENCDecryptor.aesCTR(
            key: key, iv: iv2, data: plain2)

        func u32(_ value: UInt32) -> [UInt8] {
            [UInt8(value >> 24), UInt8(value >> 16 & 0xFF),
             UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
        }
        func u16(_ value: UInt16) -> [UInt8] {
            [UInt8(value >> 8), UInt8(value & 0xFF)]
        }
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            u32(UInt32(payload.count + 8))
                + Array(type.utf8) + payload
        }
        let tenc = box("tenc",
                       u32(0) + [0, 0, 1, 8]
                       + [UInt8](repeating: 0xAA, count: 16))
        let sinf = box("sinf",
                       box("frma", Array("hvc1".utf8))
                       + box("schi", tenc))
        let encv = box("encv", sinf)
        let stsd = box("stsd", u32(0) + u32(1) + encv)
        let stsz = box("stsz",
                       u32(0) + u32(0) + u32(2)
                       + u32(40) + u32(32))
        let stsc = box("stsc",
                       u32(0) + u32(1) + u32(1) + u32(2)
                       + u32(1))
        // senc flags=2 (subsample info present).
        var sencPayload = u32(2) + u32(2)
        sencPayload += iv1 + u16(1) + u16(8) + u32(32)
        sencPayload += iv2 + u16(1) + u16(0) + u32(32)
        let senc = box("senc", sencPayload)
        // stco offset depends on total header size; build
        // once with a placeholder, measure, rebuild.
        func assemble(chunkOffset: UInt32) -> [UInt8] {
            let stco = box("stco", u32(0) + u32(1)
                           + u32(chunkOffset))
            let stbl = box("stbl", stsd + stsz + stsc + stco
                           + senc)
            let minf = box("minf", stbl)
            let mdia = box("mdia", minf)
            let tkhd = box("tkhd",
                           u32(0) + u32(0) + u32(0) + u32(1))
            let trak = box("trak", tkhd + mdia)
            let moov = box("moov", trak)
            let ftyp = box("ftyp", Array("isom".utf8) + u32(0))
            return ftyp + moov
        }
        let header = assemble(chunkOffset: 0)
        let chunkOffset = UInt32(header.count + 8)
        let file = assemble(chunkOffset: chunkOffset)
            + box("mdat", cipher1 + cipher2)

        let decrypted = [UInt8](try CENCDecryptor.decrypt(
            data: Data(file), keyHex: keyHex))
        let sampleStart = Int(chunkOffset)
        XCTAssertEqual(
            Array(decrypted[sampleStart..<(sampleStart + 40)]),
            plain1)
        XCTAssertEqual(
            Array(decrypted[(sampleStart + 40)
                            ..<(sampleStart + 72)]),
            plain2)
        let text = String(decoding: decrypted, as: UTF8.self)
        XCTAssertTrue(text.contains("hvc1"))
        XCTAssertFalse(text.contains("encv"))
        XCTAssertFalse(text.contains("sinf"))
        XCTAssertFalse(text.contains("senc"))
    }

    func testDecryptRejectsNonMP4() {
        XCTAssertThrowsError(try CENCDecryptor.decrypt(
            data: Data("not a video".utf8),
            keyHex: "00112233445566778899aabbccddeeff"))
    }
}
