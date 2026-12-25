import Foundation

/// Parsed representation of an `ed2k://` link.
///
/// File link grammar (eDonkey2000):
/// `ed2k://|file|<name>|<size>|<md4-hash>|[p=<part hashes>]|[h=<aich>]|[s=<source>]|/`
/// Server link grammar:
/// `ed2k://|server|<host>|<port>|/`
struct Ed2kLink: Equatable {
    enum Kind: Equatable {
        case file
        case server
        case serverList
        case nodesList
    }

    var kind: Kind
    /// File name (percent-decoded) for `.file` links.
    var fileName: String?
    /// File size in bytes for `.file` links.
    var fileSize: Int64?
    /// eD2k file hash: MD4-based, 32 lowercase hex chars.
    var fileHash: String?
    /// `p=` part hashes (one MD4 per 9,728,000-byte chunk), if present.
    var partHashes: [String] = []
    /// `h=` AICH root hash, if present.
    var aichHash: String?
    /// `s=` source URLs, if present.
    var sources: [String] = []
    /// Host for `.server` links.
    var serverHost: String?
    /// Port for `.server` links.
    var serverPort: Int?
    /// URL for `.serverList` / `.nodesList` links.
    var listURL: String?

    /// eD2k chunk size: 9500 KiB = 9,728,000 bytes.
    static let chunkSize: Int64 = 9_728_000

    /// Number of chunks the file is split into (last chunk may be short).
    var chunkCount: Int? {
        guard let size = fileSize, size > 0 else { return nil }
        return Int((size + Self.chunkSize - 1) / Self.chunkSize)
    }
}

enum Ed2kParseError: LocalizedError, Equatable {
    case notEd2kURI
    case malformed(String)
    case invalidHash(String)
    case invalidSize(String)

    var errorDescription: String? {
        switch self {
        case .notEd2kURI:
            return "不是有效的 ed2k:// 链接"
        case .malformed(let detail):
            return "ed2k 链接格式不正确：\(detail)"
        case .invalidHash(let value):
            return "ed2k 文件哈希不正确（应为 32 位十六进制）：\(value)"
        case .invalidSize(let value):
            return "ed2k 文件大小不正确：\(value)"
        }
    }
}

enum Ed2kLinkParser {
    static func parse(_ raw: String) throws -> Ed2kLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("ed2k://") else {
            throw Ed2kParseError.notEd2kURI
        }
        // Split on '|' keeping empty fields; drop the trailing "/" segment.
        var fields = trimmed.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        if fields.last == "/" { fields.removeLast() }
        // fields[0] == "ed2k://", fields[1] == link type
        guard fields.count >= 2 else {
            throw Ed2kParseError.malformed("缺少链接类型")
        }

        switch fields[1].lowercased() {
        case "file":
            return try parseFile(fields)
        case "server":
            return try parseServer(fields)
        case "serverlist":
            guard fields.count >= 3 else { throw Ed2kParseError.malformed("serverlist 缺少 URL") }
            return Ed2kLink(kind: .serverList, listURL: percentDecode(fields[2]))
        case "nodeslist":
            guard fields.count >= 3 else { throw Ed2kParseError.malformed("nodeslist 缺少 URL") }
            return Ed2kLink(kind: .nodesList, listURL: percentDecode(fields[2]))
        default:
            throw Ed2kParseError.malformed("未知链接类型 \(fields[1])")
        }
    }

    private static func parseFile(_ fields: [String]) throws -> Ed2kLink {
        // ed2k:// | file | name | size | hash | [options...]
        guard fields.count >= 5 else {
            throw Ed2kParseError.malformed("file 链接字段不足")
        }
        let name = percentDecode(fields[2])
        guard let size = Int64(fields[3]), size >= 0 else {
            throw Ed2kParseError.invalidSize(fields[3])
        }
        let hash = fields[4].lowercased()
        guard hash.count == 32, hash.allSatisfy({ $0.isHexDigit }) else {
            throw Ed2kParseError.invalidHash(fields[4])
        }
        var link = Ed2kLink(kind: .file, fileName: name, fileSize: size, fileHash: hash)

        for option in fields.dropFirst(5) where !option.isEmpty {
            if option.hasPrefix("p=") {
                link.partHashes = option.dropFirst(2)
                    .split(separator: ":")
                    .map { $0.lowercased() }
                    .filter { $0.count == 32 && $0.allSatisfy { $0.isHexDigit } }
            } else if option.hasPrefix("h=") {
                link.aichHash = String(option.dropFirst(2))
            } else if option.hasPrefix("s=") {
                link.sources.append(percentDecode(String(option.dropFirst(2))))
            }
            // Unknown options are ignored for forward compatibility.
        }
        return link
    }

    private static func parseServer(_ fields: [String]) throws -> Ed2kLink {
        guard fields.count >= 4, let port = Int(fields[3]), (1...65535).contains(port) else {
            throw Ed2kParseError.malformed("server 链接需要 host 和有效端口")
        }
        return Ed2kLink(kind: .server, serverHost: fields[2], serverPort: port)
    }

    static func percentDecode(_ string: String) -> String {
        string.removingPercentEncoding ?? string
    }
}
