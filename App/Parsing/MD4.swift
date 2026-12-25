import Foundation

/// Pure-Swift MD4 (RFC 1320).
///
/// CryptoKit does not provide MD4, but the eD2k file hash is MD4-based:
/// a file is split into 9,728,000-byte chunks, each chunk is MD4-hashed, and
/// for multi-chunk files the file hash is MD4 of the concatenated chunk
/// hashes. This implementation exists so downloaded chunks can be verified
/// once an ed2k engine is linked. MD4 is used here purely for protocol
/// compatibility, never for security purposes.
enum MD4 {
    static func hash(_ data: Data) -> Data {
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) &* 8

        // Padding: 0x80, zeros, then 64-bit little-endian bit length.
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for i in 0..<8 {
            message.append(UInt8((bitLength >> UInt64(8 * i)) & 0xFF))
        }

        var a: UInt32 = 0x67452301
        var b: UInt32 = 0xEFCDAB89
        var c: UInt32 = 0x98BADCFE
        var d: UInt32 = 0x10325476

        func f(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (~x & z) }
        func g(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { (x & y) | (x & z) | (y & z) }
        func h(_ x: UInt32, _ y: UInt32, _ z: UInt32) -> UInt32 { x ^ y ^ z }
        func rotl(_ x: UInt32, _ s: UInt32) -> UInt32 { (x << s) | (x >> (32 - s)) }

        for blockStart in stride(from: 0, to: message.count, by: 64) {
            var x = [UInt32](repeating: 0, count: 16)
            for i in 0..<16 {
                let j = blockStart + i * 4
                x[i] = UInt32(message[j])
                    | UInt32(message[j + 1]) << 8
                    | UInt32(message[j + 2]) << 16
                    | UInt32(message[j + 3]) << 24
            }
            let aa = a, bb = b, cc = c, dd = d

            // Round 1
            let s1: [UInt32] = [3, 7, 11, 19]
            for i in 0..<16 {
                let s = s1[i % 4]
                switch i % 4 {
                case 0: a = rotl(a &+ f(b, c, d) &+ x[i], s)
                case 1: d = rotl(d &+ f(a, b, c) &+ x[i], s)
                case 2: c = rotl(c &+ f(d, a, b) &+ x[i], s)
                default: b = rotl(b &+ f(c, d, a) &+ x[i], s)
                }
            }
            // Round 2
            let s2: [UInt32] = [3, 5, 9, 13]
            let order2 = [0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15]
            for (i, k) in order2.enumerated() {
                let s = s2[i % 4]
                switch i % 4 {
                case 0: a = rotl(a &+ g(b, c, d) &+ x[k] &+ 0x5A827999, s)
                case 1: d = rotl(d &+ g(a, b, c) &+ x[k] &+ 0x5A827999, s)
                case 2: c = rotl(c &+ g(d, a, b) &+ x[k] &+ 0x5A827999, s)
                default: b = rotl(b &+ g(c, d, a) &+ x[k] &+ 0x5A827999, s)
                }
            }
            // Round 3
            let s3: [UInt32] = [3, 9, 11, 15]
            let order3 = [0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15]
            for (i, k) in order3.enumerated() {
                let s = s3[i % 4]
                switch i % 4 {
                case 0: a = rotl(a &+ h(b, c, d) &+ x[k] &+ 0x6ED9EBA1, s)
                case 1: d = rotl(d &+ h(a, b, c) &+ x[k] &+ 0x6ED9EBA1, s)
                case 2: c = rotl(c &+ h(d, a, b) &+ x[k] &+ 0x6ED9EBA1, s)
                default: b = rotl(b &+ h(c, d, a) &+ x[k] &+ 0x6ED9EBA1, s)
                }
            }

            a = a &+ aa; b = b &+ bb; c = c &+ cc; d = d &+ dd
        }

        var digest = Data()
        for value in [a, b, c, d] {
            for i in 0..<4 {
                digest.append(UInt8((value >> UInt32(8 * i)) & 0xFF))
            }
        }
        return digest
    }

    static func hexDigest(_ data: Data) -> String {
        hash(data).map { String(format: "%02x", $0) }.joined()
    }

    /// eD2k file hash for in-memory data (single or multi chunk).
    /// Note the historical quirk: when the file size is an exact multiple of
    /// the chunk size, some clients append the MD4 of an empty chunk. The
    /// `includeEmptyTrailingChunk` flag selects that variant; link hashes in
    /// the wild were produced both ways, so verification should try both.
    static func ed2kFileHash(_ data: Data, includeEmptyTrailingChunk: Bool = false) -> String {
        let chunk = Int(Ed2kLink.chunkSize)
        if data.count <= chunk && !includeEmptyTrailingChunk {
            return hexDigest(data)
        }
        let bytes = [UInt8](data)
        var chunkHashes = Data()
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            chunkHashes.append(hash(Data(bytes[offset..<end])))
            offset = end
        }
        if includeEmptyTrailingChunk && data.count % chunk == 0 {
            chunkHashes.append(hash(Data()))
        }
        return hexDigest(chunkHashes)
    }
}
