import CommonCrypto
import Foundation

/// CENC (cenc-aes-ctr) whole-file decryptor for protected
/// Hongguo episodes. openhongguo returns the content key
/// (ffmpeg `-decryption_key` form); none of the three
/// kernels can take a ClearKey directly (AVPlayer needs
/// FairPlay, VLCKit has no CENC key API, mpv/FFmpeg key
/// plumbing is per-demuxer and unproven on device), so a
/// protected episode is downloaded, decrypted in place
/// here, and handed to the kernels as a plain local MP4.
///
/// Handles progressive MP4 (stsz/stsc/stco/co64 + senc in
/// stbl) and fragmented MP4 (moof/traf/tfhd/trun + senc),
/// per-sample IVs (8/16 byte or tenc constant IV),
/// subsample clear/protected ranges and pattern
/// encryption (crypt/skip byte blocks). After decrypting,
/// encv/enca sample entries are renamed back to their
/// frma original format and sinf/senc/saiz/saio become
/// free boxes, so players see an ordinary MP4.
enum CENCDecryptor {
    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func decrypt(data: Data, keyHex: String) throws -> Data {
        let key = try parseKey(keyHex)
        var bytes = [UInt8](data)
        let top = try boxes(in: bytes, range: 0..<bytes.count)
        guard top.contains(where: { $0.type == "moov" }) else {
            throw Failure(message: "不是 MP4 文件，无法解密")
        }
        // tenc per track id (for fragmented files) and the
        // first tenc overall (single-track fallback).
        var tencByTrack: [UInt32: Tenc] = [:]
        var firstTenc: Tenc?
        var decryptedSamples = 0
        for moov in top where moov.type == "moov" {
            for trak in try children(of: moov, in: bytes)
            where trak.type == "trak" {
                let trackID = trackID(of: trak, in: bytes)
                if let tencBox = find("tenc", under: trak, in: bytes),
                   let tenc = parseTenc(tencBox, in: bytes) {
                    if let trackID { tencByTrack[trackID] = tenc }
                    if firstTenc == nil { firstTenc = tenc }
                }
                decryptedSamples += try decryptProgressiveTrack(
                    trak, bytes: &bytes, key: key)
            }
        }
        // Fragmented samples (moof at top level).
        for moof in top where moof.type == "moof" {
            decryptedSamples += try decryptMoof(
                moof, bytes: &bytes, key: key,
                tencByTrack: tencByTrack, fallback: firstTenc)
        }
        guard decryptedSamples > 0 else {
            throw Failure(
                message: "文件里没找到加密样本（senc），可能不是 CENC 加密或结构不受支持")
        }
        neutralizeProtectionBoxes(&bytes)
        return Data(bytes)
    }

    static func parseKey(_ hex: String) throws -> [UInt8] {
        let clean = hex.trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard clean.count == 32 else {
            throw Failure(message: "内容密钥长度不对（需 16 字节十六进制）")
        }
        var key: [UInt8] = []
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16)
            else {
                throw Failure(message: "内容密钥不是十六进制")
            }
            key.append(byte)
            index = next
        }
        return key
    }

    /// AES-CTR (big-endian counter, as CENC specifies).
    /// Symmetric: encrypting ciphertext decrypts it.
    static func aesCTR(key: [UInt8], iv: [UInt8],
                       data: [UInt8]) throws -> [UInt8] {
        var counter = iv
        if counter.count == 8 {
            counter += [UInt8](repeating: 0, count: 8)
        }
        guard counter.count == 16 else {
            throw Failure(message: "IV 长度不支持（\(iv.count) 字节）")
        }
        var cryptor: CCCryptorRef?
        let status = CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR),
            CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
            counter, key, key.count, nil, 0, 0,
            CCOptions(kCCModeOptionCTR_BE), &cryptor)
        guard status == kCCSuccess, let cryptor else {
            throw Failure(message: "AES 初始化失败（\(status)）")
        }
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        let updateStatus = data.withUnsafeBytes { input in
            out.withUnsafeMutableBytes { output in
                CCCryptorUpdate(
                    cryptor, input.baseAddress, data.count,
                    output.baseAddress, output.count, &moved)
            }
        }
        guard updateStatus == kCCSuccess else {
            throw Failure(message: "AES 解密失败（\(updateStatus)）")
        }
        return out
    }

    // MARK: - Sample decryption

    struct Tenc {
        var isProtected: Bool
        var ivSize: Int
        var constantIV: [UInt8]
        var cryptBlocks: Int
        var skipBlocks: Int
    }

    struct SencEntry {
        var iv: [UInt8]
        /// (clear, protected) subsample ranges; empty = the
        /// whole sample is protected.
        var subsamples: [(clear: Int, protected: Int)]
    }

    /// Decrypt one sample in place. Protected ranges feed
    /// the CTR keystream in order (subsample clear ranges
    /// and pattern skip blocks do not consume keystream).
    private static func decryptSample(
        bytes: inout [UInt8], offset: Int, size: Int,
        entry: SencEntry, tenc: Tenc?, key: [UInt8]
    ) throws {
        guard offset >= 0, size >= 0,
              offset + size <= bytes.count else {
            throw Failure(message: "样本偏移超出文件（文件可能损坏）")
        }
        let iv = entry.iv.isEmpty
            ? (tenc?.constantIV ?? []) : entry.iv
        guard !iv.isEmpty else {
            throw Failure(message: "加密样本缺少 IV")
        }
        var ranges: [(start: Int, length: Int)] = []
        if entry.subsamples.isEmpty {
            ranges = [(offset, size)]
        } else {
            var cursor = offset
            for sub in entry.subsamples {
                cursor += sub.clear
                if sub.protected > 0 {
                    ranges.append((cursor, sub.protected))
                }
                cursor += sub.protected
            }
        }
        let cryptBlocks = tenc?.cryptBlocks ?? 0
        let skipBlocks = tenc?.skipBlocks ?? 0
        // Collect the byte segments that actually carry
        // ciphertext (pattern encryption leaves skip
        // blocks in the clear).
        var segments: [(start: Int, length: Int)] = []
        for range in ranges {
            if cryptBlocks == 0 && skipBlocks == 0 {
                segments.append(range)
                continue
            }
            var cursor = range.start
            let end = range.start + range.length
            while cursor < end {
                let cryptLength = min(cryptBlocks * 16,
                                      end - cursor)
                if cryptLength > 0 {
                    segments.append((cursor, cryptLength))
                }
                cursor += cryptLength + skipBlocks * 16
            }
        }
        let cipher = segments.flatMap {
            Array(bytes[$0.start..<($0.start + $0.length)])
        }
        let plain = try aesCTR(key: key, iv: iv, data: cipher)
        var read = 0
        for segment in segments {
            bytes.replaceSubrange(
                segment.start..<(segment.start + segment.length),
                with: plain[read..<(read + segment.length)])
            read += segment.length
        }
    }

    // MARK: - Progressive MP4

    private static func decryptProgressiveTrack(
        _ trak: Box, bytes: inout [UInt8], key: [UInt8]
    ) throws -> Int {
        guard let sencBox = find("senc", under: trak, in: bytes)
        else { return 0 }
        let tenc = find("tenc", under: trak, in: bytes)
            .flatMap { parseTenc($0, in: bytes) }
        let entries = try parseSenc(sencBox, in: bytes,
                                    ivSize: tenc?.ivSize ?? 8)
        let sizes = try sampleSizes(trak, in: bytes)
        let offsets = try sampleOffsets(trak, in: bytes,
                                        sizes: sizes)
        guard entries.count == sizes.count,
              offsets.count == sizes.count else {
            throw Failure(
                message: "加密样本数与样本表不一致（\(entries.count)/\(sizes.count)）")
        }
        for index in sizes.indices {
            try decryptSample(
                bytes: &bytes, offset: offsets[index],
                size: sizes[index], entry: entries[index],
                tenc: tenc, key: key)
        }
        return sizes.count
    }

    private static func sampleSizes(
        _ trak: Box, in bytes: [UInt8]
    ) throws -> [Int] {
        if let stsz = find("stsz", under: trak, in: bytes) {
            var reader = Reader(bytes: bytes,
                                range: stsz.content)
            _ = try reader.u32() // version/flags
            let fixed = try reader.u32()
            let count = try reader.u32()
            if fixed > 0 {
                return [Int](repeating: Int(fixed),
                             count: Int(count))
            }
            return try (0..<count).map { _ in
                Int(try reader.u32())
            }
        }
        if let stz2 = find("stz2", under: trak, in: bytes) {
            var reader = Reader(bytes: bytes,
                                range: stz2.content)
            _ = try reader.u32()
            _ = try reader.u24()
            let fieldSize = try reader.u8()
            let count = try reader.u32()
            var sizes: [Int] = []
            for index in 0..<count {
                switch fieldSize {
                case 4:
                    let byte = bytes[reader.offset
                                     + Int(index) / 2]
                    sizes.append(Int(index % 2 == 0
                        ? byte >> 4 : byte & 0x0F))
                case 8:
                    sizes.append(Int(try reader.u8()))
                case 16:
                    sizes.append(Int(try reader.u16()))
                default:
                    throw Failure(message: "stz2 字段大小不支持")
                }
            }
            return sizes
        }
        throw Failure(message: "缺少样本大小表（stsz）")
    }

    private static func sampleOffsets(
        _ trak: Box, in bytes: [UInt8], sizes: [Int]
    ) throws -> [Int] {
        var chunkOffsets: [Int] = []
        if let stco = find("stco", under: trak, in: bytes) {
            var reader = Reader(bytes: bytes, range: stco.content)
            _ = try reader.u32()
            let count = try reader.u32()
            chunkOffsets = try (0..<count).map { _ in
                Int(try reader.u32())
            }
        } else if let co64 = find("co64", under: trak, in: bytes) {
            var reader = Reader(bytes: bytes, range: co64.content)
            _ = try reader.u32()
            let count = try reader.u32()
            chunkOffsets = try (0..<count).map { _ in
                Int(try reader.u64())
            }
        } else {
            throw Failure(message: "缺少 chunk 偏移表（stco）")
        }
        guard let stsc = find("stsc", under: trak, in: bytes)
        else {
            throw Failure(message: "缺少样本-chunk 表（stsc）")
        }
        var reader = Reader(bytes: bytes, range: stsc.content)
        _ = try reader.u32()
        let entryCount = try reader.u32()
        var segments: [(firstChunk: Int, perChunk: Int)] = []
        for _ in 0..<entryCount {
            let first = try reader.u32()
            let per = try reader.u32()
            _ = try reader.u32()
            segments.append((Int(first), Int(per)))
        }
        var offsets: [Int] = []
        var sample = 0
        for (chunkIndex, chunkOffset) in chunkOffsets.enumerated() {
            let chunkNumber = chunkIndex + 1
            let perChunk = segments.last {
                $0.firstChunk <= chunkNumber
            }?.perChunk ?? 0
            var cursor = chunkOffset
            for _ in 0..<perChunk {
                guard sample < sizes.count else { break }
                offsets.append(cursor)
                cursor += sizes[sample]
                sample += 1
            }
        }
        return offsets
    }

    // MARK: - Fragmented MP4

    private static func decryptMoof(
        _ moof: Box, bytes: inout [UInt8], key: [UInt8],
        tencByTrack: [UInt32: Tenc], fallback: Tenc?
    ) throws -> Int {
        var total = 0
        for traf in try children(of: moof, in: bytes)
        where traf.type == "traf" {
            guard let sencBox = find("senc", under: traf, in: bytes)
            else { continue }
            let kids = try children(of: traf, in: bytes)
            guard let tfhd = kids.first(where: { $0.type == "tfhd" })
            else { continue }
            var reader = Reader(bytes: bytes, range: tfhd.content)
            let versionFlags = try reader.u32()
            let flags = versionFlags & 0x00FF_FFFF
            let trackID = try reader.u32()
            var baseOffset: Int?
            if flags & 0x000001 != 0 {
                baseOffset = Int(try reader.u64())
            }
            if flags & 0x000002 != 0 { _ = try reader.u32() }
            if flags & 0x000008 != 0 { _ = try reader.u32() }
            var defaultSize: Int?
            if flags & 0x000010 != 0 {
                defaultSize = Int(try reader.u32())
            }
            let tenc = tencByTrack[trackID] ?? fallback
            let entries = try parseSenc(
                sencBox, in: bytes, ivSize: tenc?.ivSize ?? 8)
            var sampleIndex = 0
            for trun in kids where trun.type == "trun" {
                var tr = Reader(bytes: bytes, range: trun.content)
                let trunVF = try tr.u32()
                let trunFlags = trunVF & 0x00FF_FFFF
                let count = try tr.u32()
                var dataOffset: Int?
                if trunFlags & 0x000001 != 0 {
                    dataOffset = Int(Int32(bitPattern: try tr.u32()))
                }
                if trunFlags & 0x000004 != 0 { _ = try tr.u32() }
                let base = baseOffset ?? moof.start
                var cursor = base + (dataOffset ?? 0)
                for _ in 0..<count {
                    if trunFlags & 0x000100 != 0 { _ = try tr.u32() }
                    var size = defaultSize ?? 0
                    if trunFlags & 0x000200 != 0 {
                        size = Int(try tr.u32())
                    }
                    if trunFlags & 0x000400 != 0 { _ = try tr.u32() }
                    if trunFlags & 0x000800 != 0 { _ = try tr.u32() }
                    guard sampleIndex < entries.count else {
                        throw Failure(
                            message: "分片加密样本数不一致")
                    }
                    try decryptSample(
                        bytes: &bytes, offset: cursor, size: size,
                        entry: entries[sampleIndex],
                        tenc: tenc, key: key)
                    cursor += size
                    sampleIndex += 1
                    total += 1
                }
            }
        }
        return total
    }

    // MARK: - Box plumbing

    struct Box {
        var type: String
        var start: Int
        var size: Int
        var headerSize: Int
        var content: Range<Int> {
            (start + headerSize)..<(start + size)
        }
    }

    static func boxes(in bytes: [UInt8],
                      range: Range<Int>) throws -> [Box] {
        var out: [Box] = []
        var cursor = range.lowerBound
        while cursor + 8 <= range.upperBound {
            var reader = Reader(bytes: bytes,
                                range: cursor..<range.upperBound)
            var size = Int(try reader.u32())
            let type = try reader.fourCC()
            var header = 8
            if size == 1 {
                size = Int(try reader.u64())
                header = 16
            } else if size == 0 {
                size = range.upperBound - cursor
            }
            guard size >= header,
                  cursor + size <= range.upperBound else {
                throw Failure(message: "MP4 box 结构损坏（\(type)）")
            }
            out.append(Box(type: type, start: cursor,
                           size: size, headerSize: header))
            cursor += size
        }
        return out
    }

    private static func children(
        of box: Box, in bytes: [UInt8]
    ) throws -> [Box] {
        try boxes(in: bytes, range: box.content)
    }

    /// Depth-first search; sample entries (stsd children)
    /// and sinf nesting need the recursion, and unknown
    /// container boxes are skipped by trying to parse
    /// their content as boxes and giving up quietly.
    private static func find(
        _ type: String, under box: Box, in bytes: [UInt8]
    ) -> Box? {
        guard let kids = try? children(of: box, in: bytes)
        else { return nil }
        for kid in kids {
            if kid.type == type { return kid }
        }
        for kid in kids {
            // stsd: version/flags + entry_count precede the
            // sample entries.
            if kid.type == "stsd" {
                let inner = Box(
                    type: kid.type, start: kid.start + 8,
                    size: kid.size - 8, headerSize: kid.headerSize)
                if let found = find(type, under: inner, in: bytes) {
                    return found
                }
                continue
            }
            if let found = find(type, under: kid, in: bytes) {
                return found
            }
        }
        return nil
    }

    private static func trackID(
        of trak: Box, in bytes: [UInt8]
    ) -> UInt32? {
        guard let tkhd = find("tkhd", under: trak, in: bytes)
        else { return nil }
        var reader = Reader(bytes: bytes, range: tkhd.content)
        guard let vf = try? reader.u32() else { return nil }
        let version = vf >> 24
        do {
            if version == 1 {
                _ = try reader.u64()
                _ = try reader.u64()
            } else {
                _ = try reader.u32()
                _ = try reader.u32()
            }
            return try reader.u32()
        } catch {
            return nil
        }
    }

    private static func parseTenc(
        _ box: Box, in bytes: [UInt8]
    ) -> Tenc? {
        var reader = Reader(bytes: bytes, range: box.content)
        do {
            let vf = try reader.u32()
            let version = vf >> 24
            _ = try reader.u8() // reserved
            let pattern = try reader.u8()
            let isProtected = try reader.u8() != 0
            let ivSize = Int(try reader.u8())
            _ = try reader.readBytes(16) // KID
            var constantIV: [UInt8] = []
            if isProtected && ivSize == 0 {
                let size = Int(try reader.u8())
                constantIV = try reader.readBytes(size)
            }
            return Tenc(
                isProtected: isProtected, ivSize: ivSize,
                constantIV: constantIV,
                cryptBlocks: version > 0 ? Int(pattern >> 4) : 0,
                skipBlocks: version > 0 ? Int(pattern & 0x0F) : 0)
        } catch {
            return nil
        }
    }

    private static func parseSenc(
        _ box: Box, in bytes: [UInt8], ivSize: Int
    ) throws -> [SencEntry] {
        var reader = Reader(bytes: bytes, range: box.content)
        let vf = try reader.u32()
        let flags = vf & 0x00FF_FFFF
        let count = try reader.u32()
        var entries: [SencEntry] = []
        for _ in 0..<count {
            let iv = ivSize > 0 ? try reader.readBytes(ivSize) : []
            var subsamples: [(clear: Int, protected: Int)] = []
            if flags & 0x000002 != 0 {
                let subCount = try reader.u16()
                for _ in 0..<subCount {
                    let clear = Int(try reader.u16())
                    let protected = Int(try reader.u32())
                    subsamples.append((clear, protected))
                }
            }
            entries.append(SencEntry(iv: iv,
                                     subsamples: subsamples))
        }
        return entries
    }

    /// encv/enca -> frma original format; protection boxes
    /// become free so demuxers treat the file as plain.
    private static func neutralizeProtectionBoxes(
        _ bytes: inout [UInt8]
    ) {
        func rename(at offset: Int, to type: String) {
            let raw = Array(type.utf8)
            guard raw.count == 4,
                  offset + 8 <= bytes.count else { return }
            bytes.replaceSubrange(
                (offset + 4)..<(offset + 8), with: raw)
        }
        func walk(_ range: Range<Int>) {
            guard let level = try? boxes(in: bytes, range: range)
            else { return }
            for box in level {
                switch box.type {
                case "sinf", "senc", "saiz", "saio":
                    rename(at: box.start, to: "free")
                case "encv", "enca":
                    var original = box.type == "encv"
                        ? "hvc1" : "mp4a"
                    if let frma = find("frma", under: box,
                                       in: bytes),
                       frma.content.count >= 4 {
                        original = String(
                            decoding: bytes[frma.content]
                                .prefix(4), as: UTF8.self)
                    }
                    rename(at: box.start, to: original)
                    walk(box.content)
                case "stsd":
                    if box.content.count > 8 {
                        let inner = (box.content.lowerBound + 8)..<box.content.upperBound
                        walk(inner)
                    }
                default:
                    // Only recurse into known containers to
                    // avoid interpreting sample data (mdat)
                    // as boxes.
                    if ["moov", "trak", "mdia", "minf", "stbl",
                        "moof", "traf", "edts", "dinf"]
                        .contains(box.type) {
                        walk(box.content)
                    }
                }
            }
        }
        walk(0..<bytes.count)
    }

    struct Reader {
        var bytes: [UInt8]
        var range: Range<Int>
        var offset: Int
        init(bytes: [UInt8], range: Range<Int>) {
            self.bytes = bytes
            self.range = range
            self.offset = range.lowerBound
        }
        mutating func readBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0,
                  offset + count <= range.upperBound else {
                throw Failure(message: "MP4 数据截断")
            }
            defer { offset += count }
            return Array(bytes[offset..<(offset + count)])
        }
        mutating func u8() throws -> UInt8 {
            try readBytes(1)[0]
        }
        mutating func u16() throws -> UInt16 {
            let b = try readBytes(2)
            return UInt16(b[0]) << 8 | UInt16(b[1])
        }
        mutating func u24() throws -> UInt32 {
            let b = try readBytes(3)
            return UInt32(b[0]) << 16 | UInt32(b[1]) << 8
                | UInt32(b[2])
        }
        mutating func u32() throws -> UInt32 {
            let b = try readBytes(4)
            return UInt32(b[0]) << 24 | UInt32(b[1]) << 16
                | UInt32(b[2]) << 8 | UInt32(b[3])
        }
        mutating func u64() throws -> UInt64 {
            let hi = try u32()
            let lo = try u32()
            return UInt64(hi) << 32 | UInt64(lo)
        }
        mutating func fourCC() throws -> String {
            String(decoding: try readBytes(4), as: UTF8.self)
        }
    }
}
