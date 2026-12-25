import XCTest
@testable import PlayBoxPlus

final class NetworkEnvironmentTests: XCTestCase {
    func testVPNCompatModeDecision() {
        // Auto follows detection.
        XCTAssertTrue(VPNCompatMode.effective(mode: .auto, vpnDetected: true))
        XCTAssertFalse(VPNCompatMode.effective(mode: .auto, vpnDetected: false))
        // Manual settings win over detection.
        XCTAssertTrue(VPNCompatMode.effective(mode: .on, vpnDetected: false))
        XCTAssertFalse(VPNCompatMode.effective(mode: .off, vpnDetected: true))
    }

    func testVPNInterfaceNames() {
        for name in ["utun0", "utun3", "ipsec0", "ppp0", "tun0", "tap1", "wg0"] {
            XCTAssertTrue(NetworkEnvironment.isVPNInterfaceName(name), name)
        }
        for name in ["en0", "en1", "pdp_ip0", "awdl0", "llw0", "lo0", "bridge0"] {
            XCTAssertFalse(NetworkEnvironment.isVPNInterfaceName(name), name)
        }
    }

    func testUploadLimitBridgeValues() {
        XCTAssertEqual(UploadLimitMode.auto.bridgeValue, -1)
        XCTAssertEqual(UploadLimitMode.kb512.bridgeValue, 512 * 1024)
        XCTAssertEqual(UploadLimitMode.mb1.bridgeValue, 1024 * 1024)
        XCTAssertEqual(UploadLimitMode.unlimited.bridgeValue, 0)
        XCTAssertEqual(VPNCompatMode.on.label, "VPN 兼容")
        XCTAssertEqual(VPNCompatMode.off.label, "直连优先")
    }

    func testPathDescriptionMentionsMode() {
        let vpn = NetworkEnvironment(
            mode: .auto,
            vpnInterfaces: [VPNInterface(name: "utun3", ipv4: "10.8.0.2")],
            vpnCompatActive: true)
        XCTAssertTrue(vpn.pathDescription.contains("VPN 兼容模式"))
        XCTAssertTrue(vpn.pathDescription.contains("utun3"))
        XCTAssertEqual(vpn.tunnelIPv4, "10.8.0.2")

        let direct = NetworkEnvironment(
            mode: .auto, vpnInterfaces: [], vpnCompatActive: false)
        XCTAssertTrue(direct.pathDescription.contains("未检测到 VPN"))
        XCTAssertNil(direct.tunnelIPv4)
    }
}
