import Foundation

/// Parsed representation of a `magnet:` URI (BEP 9 / BEP 52).
///
/// Only the parameters this app needs are surfaced; unknown parameters are
/// preserved in `extraParameters` so nothing is silently dropped.
struct MagnetLink: Equatable {
    /// BitTorrent v1 infohash, lowercase hex (40 chars), if present.
    var infoHashV1: String?
    /// BitTorrent v2 infohash, lowercase hex (64 chars, SHA-256), if present.
    /// The `1220` multihash prefix from `urn:btmh:` is stripped.
    var infoHashV2: String?
    /// `dn` display name.
    var displayName: String?
    /// `tr` tracker URLs, in order, de-duplicated.
    var trackers: [String] = []
    /// `xl` exact length in bytes, if present.
    var exactLength: Int64?
    /// `kt` keywords.
    var keywords: [String] = []
    /// `ws` web seed URLs (BEP 19): plain HTTP(S) servers that can
    /// serve the torrent data even when no peer is reachable.
    var webSeeds: [String] = []
    /// `as` / `xs` acceptable / exact source URLs (e.g. a .torrent URL).
    var exactSources: [String] = []
    /// Any other parameters, key -> values.
    var extraParameters: [String: [String]] = [:]

    /// Best available hash for identifying the torrent.
    var primaryInfoHash: String? { infoHashV1 ?? infoHashV2 }
}

enum MagnetParseError: LocalizedError, Equatable {
    case notMagnetURI
    case missingInfoHash
    case invalidInfoHash(String)

    var errorDescription: String? {
        switch self {
        case .notMagnetURI:
            return "不是有效的 magnet: 链接"
        case .missingInfoHash:
            return "磁力链接缺少 xt=urn:btih / urn:btmh 参数"
        case .invalidInfoHash(let value):
            return "infohash 格式不正确：\(value)"
        }
    }
}

enum MagnetLinkParser {
    static func parse(_ raw: String) throws -> MagnetLink {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("magnet:?") else {
            throw MagnetParseError.notMagnetURI
        }
        let query = String(trimmed.dropFirst("magnet:?".count))
        var link = MagnetLink()

        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = percentDecode(String(parts[0])).lowercased()
            let value = percentDecode(String(parts[1]))

            switch key {
            case "xt":
                try applyExactTopic(value, to: &link)
            case "dn":
                link.displayName = value
            case "tr":
                if !link.trackers.contains(value) { link.trackers.append(value) }
            case "xl":
                link.exactLength = Int64(value)
            case "kt":
                link.keywords.append(contentsOf: value.split(separator: "+").map(String.init))
            case "ws":
                if !link.webSeeds.contains(value) { link.webSeeds.append(value) }
            case "as", "xs":
                if !link.exactSources.contains(value) { link.exactSources.append(value) }
            default:
                link.extraParameters[key, default: []].append(value)
            }
        }

        guard link.primaryInfoHash != nil else {
            throw MagnetParseError.missingInfoHash
        }
        return link
    }

    private static func applyExactTopic(_ value: String, to link: inout MagnetLink) throws {
        let lower = value.lowercased()
        if lower.hasPrefix("urn:btih:") {
            let hash = String(value.dropFirst("urn:btih:".count))
            link.infoHashV1 = try normalizeV1Hash(hash)
        } else if lower.hasPrefix("urn:btmh:") {
            var hash = String(value.dropFirst("urn:btmh:".count)).lowercased()
            // BEP 52 multihash: 0x12 = sha2-256, 0x20 = 32 bytes.
            if hash.hasPrefix("1220") { hash = String(hash.dropFirst(4)) }
            guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else {
                throw MagnetParseError.invalidInfoHash(value)
            }
            link.infoHashV2 = hash
        } else {
            link.extraParameters["xt", default: []].append(value)
        }
    }

    /// v1 infohash is either 40 hex chars or 32 base32 chars (RFC 4648, no padding).
    static func normalizeV1Hash(_ hash: String) throws -> String {
        let cleaned = hash.trimmingCharacters(in: .whitespaces)
        if cleaned.count == 40, cleaned.allSatisfy({ $0.isHexDigit }) {
            return cleaned.lowercased()
        }
        if cleaned.count == 32, let data = base32Decode(cleaned), data.count == 20 {
            return data.map { String(format: "%02x", $0) }.joined()
        }
        throw MagnetParseError.invalidInfoHash(hash)
    }

    static func base32Decode(_ string: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var table: [Character: UInt8] = [:]
        for (i, c) in alphabet.enumerated() { table[c] = UInt8(i) }
        var buffer: UInt32 = 0
        var bits = 0
        var out = Data()
        for ch in string.uppercased() {
            guard let value = table[ch] else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> UInt32(bits)) & 0xFF))
            }
        }
        return out
    }

    static func percentDecode(_ string: String) -> String {
        // Magnet links encode spaces as '+' in dn/kt in the wild; URLComponents
        // would not decode them, so handle '+' before percent-decoding.
        let plusDecoded = string.replacingOccurrences(of: "+", with: " ")
        return plusDecoded.removingPercentEncoding ?? plusDecoded
    }
}
