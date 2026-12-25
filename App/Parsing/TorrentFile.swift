import CryptoKit
import Foundation

struct TorrentFileEntry: Equatable, Codable {
    var path: String
    var length: Int64
}

/// Parsed `.torrent` metainfo (BEP 3; v2/hybrid fields from BEP 52 are
/// detected but the file tree is not fully expanded yet).
struct TorrentMetainfo: Equatable {
    var name: String
    var announce: String?
    var trackers: [String] = []
    var pieceLength: Int64
    var pieceCount: Int
    var totalLength: Int64
    var files: [TorrentFileEntry]
    var isPrivate: Bool
    /// SHA-1 of the raw bencoded `info` dictionary, lowercase hex.
    var infoHashV1: String
    /// True when `info` declares `meta version` 2 (BEP 52).
    var isV2: Bool
    var comment: String?
    var createdBy: String?
}

enum TorrentParseError: LocalizedError, Equatable {
    case missingInfo
    case missingField(String)
    case invalidPieces

    var errorDescription: String? {
        switch self {
        case .missingInfo: return ".torrent 文件缺少 info 字典"
        case .missingField(let field): return ".torrent 文件缺少字段：\(field)"
        case .invalidPieces: return ".torrent 的 pieces 字段长度不是 20 的倍数"
        }
    }
}

enum TorrentFileParser {
    static func parse(_ data: Data) throws -> TorrentMetainfo {
        // We need the raw byte range of the `info` value, so parse the top
        // dictionary manually instead of using parseTopLevel().
        var parser = BencodeParser(data: data)
        let (root, _) = try parser.parseValueWithRange()
        guard case .dictionary = root else {
            throw TorrentParseError.missingInfo
        }

        // Capture the raw `info` byte range for the infohash.
        let infoRange = try findInfoRange(in: data)
        let infoBytes = data[infoRange]
        let infoHash = Insecure.SHA1.hash(data: infoBytes)
            .map { String(format: "%02x", $0) }.joined()

        guard let info = root.value(forKey: "info") else {
            throw TorrentParseError.missingInfo
        }
        guard let name = info.value(forKey: "name")?.asString else {
            throw TorrentParseError.missingField("info.name")
        }
        guard let pieceLength = info.value(forKey: "piece length")?.asInt else {
            throw TorrentParseError.missingField("info.piece length")
        }
        let pieces = info.value(forKey: "pieces")?.asData ?? Data()
        guard pieces.count % 20 == 0 else { throw TorrentParseError.invalidPieces }

        var files: [TorrentFileEntry] = []
        var total: Int64 = 0
        if let length = info.value(forKey: "length")?.asInt {
            // Single-file torrent.
            files = [TorrentFileEntry(path: name, length: length)]
            total = length
        } else if let fileList = info.value(forKey: "files")?.asList {
            for entry in fileList {
                guard let length = entry.value(forKey: "length")?.asInt,
                      let pathParts = entry.value(forKey: "path")?.asList
                else { continue }
                let path = ([name] + pathParts.compactMap(\.asString))
                    .joined(separator: "/")
                files.append(TorrentFileEntry(path: path, length: length))
                total += length
            }
        }

        var trackers: [String] = []
        if let announce = root.value(forKey: "announce")?.asString {
            trackers.append(announce)
        }
        if let tiers = root.value(forKey: "announce-list")?.asList {
            for tier in tiers {
                for tracker in tier.asList ?? [] {
                    if let url = tracker.asString, !trackers.contains(url) {
                        trackers.append(url)
                    }
                }
            }
        }

        return TorrentMetainfo(
            name: name,
            announce: root.value(forKey: "announce")?.asString,
            trackers: trackers,
            pieceLength: pieceLength,
            pieceCount: pieces.count / 20,
            totalLength: total,
            files: files,
            isPrivate: (info.value(forKey: "private")?.asInt ?? 0) != 0,
            infoHashV1: infoHash,
            isV2: (info.value(forKey: "meta version")?.asInt ?? 1) == 2,
            comment: root.value(forKey: "comment")?.asString,
            createdBy: root.value(forKey: "created by")?.asString
        )
    }

    /// Locates the byte range of the `info` value inside the top-level dict.
    /// A small dedicated scanner is used because `BencodeValue` intentionally
    /// does not retain ranges for nested values.
    private static func findInfoRange(in data: Data) throws -> Range<Int> {
        var scanner = InfoRangeScanner(data: data)
        return try scanner.scan()
    }
}

/// Minimal scanner that walks the top-level bencode dictionary and returns
/// the range of the value stored under key "info".
private struct InfoRangeScanner {
    let data: Data
    var index: Int

    init(data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    mutating func scan() throws -> Range<Int> {
        guard index < data.endIndex, data[index] == UInt8(ascii: "d") else {
            throw TorrentParseError.missingInfo
        }
        index += 1
        while index < data.endIndex, data[index] != UInt8(ascii: "e") {
            let key = try readByteString()
            let valueStart = index
            try skipValue()
            if key == Data("info".utf8) {
                return valueStart..<index
            }
        }
        throw TorrentParseError.missingInfo
    }

    private mutating func readByteString() throws -> Data {
        let start = index
        while index < data.endIndex, data[index] != UInt8(ascii: ":") { index += 1 }
        guard index < data.endIndex,
              let length = Int(String(decoding: data[start..<index], as: UTF8.self)),
              length >= 0, length <= data.count
        else { throw BencodeError.invalidStringLength }
        index += 1
        let end = index + length
        guard end <= data.endIndex else { throw BencodeError.unexpectedEnd }
        let bytes = Data(data[index..<end])
        index = end
        return bytes
    }

    private mutating func skipValue() throws {
        guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
        switch data[index] {
        case UInt8(ascii: "i"):
            while index < data.endIndex, data[index] != UInt8(ascii: "e") { index += 1 }
            guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
            index += 1
        case UInt8(ascii: "l"), UInt8(ascii: "d"):
            index += 1
            while index < data.endIndex, data[index] != UInt8(ascii: "e") {
                try skipValue()
            }
            guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
            index += 1
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            _ = try readByteString()
        default:
            throw BencodeError.invalidToken(data[index])
        }
    }
}
