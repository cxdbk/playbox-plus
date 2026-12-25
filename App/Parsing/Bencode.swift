import Foundation

/// A bencoded value (BEP 3). Dictionary entries keep their original order and
/// raw byte ranges so callers can hash the exact `info` dictionary bytes to
/// compute a torrent's infohash.
enum BencodeValue {
    case integer(Int64)
    case bytes(Data)
    case list([BencodeValue])
    case dictionary([(key: Data, value: BencodeValue)])

    var asInt: Int64? {
        if case .integer(let v) = self { return v }
        return nil
    }

    var asData: Data? {
        if case .bytes(let d) = self { return d }
        return nil
    }

    var asString: String? {
        asData.flatMap { String(data: $0, encoding: .utf8) }
    }

    var asList: [BencodeValue]? {
        if case .list(let l) = self { return l }
        return nil
    }

    func value(forKey key: String) -> BencodeValue? {
        guard case .dictionary(let entries) = self else { return nil }
        let keyData = Data(key.utf8)
        return entries.first(where: { $0.key == keyData })?.value
    }
}

enum BencodeError: LocalizedError, Equatable {
    case unexpectedEnd
    case invalidToken(UInt8)
    case invalidInteger
    case invalidStringLength
    case trailingBytes

    var errorDescription: String? {
        switch self {
        case .unexpectedEnd: return "bencode 数据不完整"
        case .invalidToken(let byte): return "bencode 出现非法字节 \(byte)"
        case .invalidInteger: return "bencode 整数格式不正确"
        case .invalidStringLength: return "bencode 字符串长度不正确"
        case .trailingBytes: return "bencode 数据末尾有多余字节"
        }
    }
}

struct BencodeParser {
    private let data: Data
    private var index: Int

    init(data: Data) {
        self.data = data
        self.index = data.startIndex
    }

    /// Parses one value and returns it together with the exact byte range it
    /// occupied, which is what infohash computation needs for the `info` dict.
    mutating func parseValueWithRange() throws -> (value: BencodeValue, range: Range<Int>) {
        let start = index
        let value = try parseValue()
        return (value, start..<index)
    }

    mutating func parseTopLevel() throws -> BencodeValue {
        let value = try parseValue()
        guard index == data.endIndex else { throw BencodeError.trailingBytes }
        return value
    }

    private mutating func parseValue() throws -> BencodeValue {
        guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
        switch data[index] {
        case UInt8(ascii: "i"):
            return .integer(try parseInteger())
        case UInt8(ascii: "l"):
            index += 1
            var items: [BencodeValue] = []
            while try peek() != UInt8(ascii: "e") {
                items.append(try parseValue())
            }
            index += 1
            return .list(items)
        case UInt8(ascii: "d"):
            index += 1
            var entries: [(key: Data, value: BencodeValue)] = []
            while try peek() != UInt8(ascii: "e") {
                guard case .bytes(let key) = try parseValue() else {
                    throw BencodeError.invalidToken(data[index])
                }
                let value = try parseValue()
                entries.append((key: key, value: value))
            }
            index += 1
            return .dictionary(entries)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .bytes(try parseByteString())
        default:
            throw BencodeError.invalidToken(data[index])
        }
    }

    private func peek() throws -> UInt8 {
        guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
        return data[index]
    }

    private mutating func parseInteger() throws -> Int64 {
        // i<digits>e ; leading zeros and "-0" are invalid per BEP 3.
        index += 1 // consume 'i'
        let start = index
        while index < data.endIndex, data[index] != UInt8(ascii: "e") {
            index += 1
        }
        guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
        let text = String(decoding: data[start..<index], as: UTF8.self)
        index += 1 // consume 'e'
        guard let value = Int64(text),
              !(text.count > 1 && text.hasPrefix("0")),
              !(text.count > 2 && text.hasPrefix("-0")),
              text != "-0"
        else { throw BencodeError.invalidInteger }
        return value
    }

    private mutating func parseByteString() throws -> Data {
        let start = index
        while index < data.endIndex, data[index] != UInt8(ascii: ":") {
            guard data[index] >= UInt8(ascii: "0"), data[index] <= UInt8(ascii: "9") else {
                throw BencodeError.invalidStringLength
            }
            index += 1
        }
        guard index < data.endIndex else { throw BencodeError.unexpectedEnd }
        let lengthText = String(decoding: data[start..<index], as: UTF8.self)
        // length <= data.count also rejects forged huge prefixes
        // before `index + length` can overflow.
        guard let length = Int(lengthText), length >= 0,
              length <= data.count else {
            throw BencodeError.invalidStringLength
        }
        index += 1 // consume ':'
        let end = index + length
        guard end <= data.endIndex else { throw BencodeError.unexpectedEnd }
        let bytes = data[index..<end]
        index = end
        return Data(bytes)
    }
}
