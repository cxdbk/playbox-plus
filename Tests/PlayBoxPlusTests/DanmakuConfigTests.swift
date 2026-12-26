import XCTest
import CommonCrypto
@testable import PlayBoxPlus

final class DanmakuConfigTests: XCTestCase {
    private func aesEncrypt(_ plain: Data, key: Data,
                            iv: Data?) -> Data {
        var out = Data(count: plain.count + kCCBlockSizeAES128)
        var moved = 0
        let options = CCOptions(
            kCCOptionPKCS7Padding
                | (iv == nil ? kCCOptionECBMode : 0))
        _ = out.withUnsafeMutableBytes { outBuf in
            plain.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        options,
                        keyBuf.baseAddress, key.count,
                        iv?.withUnsafeBytes { $0.baseAddress },
                        inBuf.baseAddress, plain.count,
                        outBuf.baseAddress, outBuf.count,
                        &moved)
                }
            }
        }
        return out.prefix(moved)
    }

    private func padEnd16(_ text: String) -> Data {
        Data(String((text + "0000000000000000")
            .prefix(16)).utf8)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    func testMD5ConfigCBC2423() throws {
        let config = #"{"sites":[{"name":"源A","type":1,"api":"https://a.example/api.php/provide/vod/"}]}"#
        let key = "mykey123"
        let iv = "1735689600000"
        let cipher = aesEncrypt(Data(config.utf8),
                                key: padEnd16(key),
                                iv: padEnd16(iv))
        var raw = Data("$#\(key)#$".utf8)
        raw.append(cipher)
        raw.append(Data(iv.utf8))
        let shell = hex(raw)
        XCTAssertTrue(shell.hasPrefix("2423"))
        let imported = try SourceConfigImport.parse(
            data: Data(shell.utf8))
        XCTAssertEqual(imported.map { $0.name }, ["源A"])
    }

    func testMD5ConfigECBPk() throws {
        let config = #"{"sites":[{"name":"源B","type":1,"api":"https://b.example/api.php/provide/vod/"}]}"#
        let cipher = aesEncrypt(Data(config.utf8),
                                key: padEnd16("secret"),
                                iv: nil)
        let imported = try SourceConfigImport.parse(
            data: Data(hex(cipher).utf8),
            sourceURL: "https://example.com/c.txt;pk;secret")
        XCTAssertEqual(imported.map { $0.name }, ["源B"])
    }

    func testDanmakuParseAndSplit() {
        let xml = """
        <i><d p="12.5,1,25,16777215,1700000000,0,abc,1">好看</d>\
        <d p="3,5,25,255,1700000000,0,abc,2">顶部</d></i>
        """
        let comments = DanmakuClient.parse(Data(xml.utf8))
        XCTAssertEqual(comments.count, 2)
        XCTAssertEqual(comments[0].text, "好看")
        XCTAssertEqual(comments[1].mode, 5)
        XCTAssertEqual(comments[1].color, 255)

        let json = #"{"comments":[{"cid":1,"p":"1.5,1,16711680,9","m":"红"}]}"#
        let parsed = DanmakuClient.parse(Data(json.utf8))
        XCTAssertEqual(parsed.first?.color, 16711680)

        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年 第3集").0, "庆余年")
        XCTAssertEqual(
            DanmakuStore.splitTitle("庆余年 第3集").1, 3)
        XCTAssertEqual(
            DanmakuStore.splitTitle("Show S01E12").1, 12)
    }

    func testAspectOnlyFitFill() {
        XCTAssertEqual(PlayerAspect.allCases.count, 2)
        XCTAssertEqual(PlayerAspect.fit.next, .fill)
        XCTAssertEqual(PlayerAspect.fill.next, .fit)
    }
}
