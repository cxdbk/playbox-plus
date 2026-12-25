import Foundation
import Combine
import Network
#if canImport(Darwin)
import Darwin
#endif

/// VPN compatibility mode for the local BitTorrent engine (v1.3).
///
/// Why this exists: under an iOS system VPN, UDP is often blocked or
/// heavily NAT-ed by the tunnel exit, so UDP trackers, DHT and uTP
/// peer connections all time out and a magnet sits at 0 peers even
/// though the same link downloads fine with the VPN off. The fix is
/// not "turn the VPN off" — it is to find peers over paths that
/// survive a tunnel: HTTPS/HTTP (TCP) trackers first, TCP peer
/// connections instead of uTP, web seeds, longer timeouts and more
/// retries. See `LibtorrentBridge` for the two settings profiles.
enum VPNCompatMode: String, CaseIterable, Identifiable {
    /// Detect a VPN interface automatically (default).
    case auto
    /// Always use the VPN-friendly profile.
    case on
    /// Never use it, even if a VPN interface is present.
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动"
        case .on: return "VPN 兼容"
        case .off: return "直连优先"
        }
    }

    private static let defaultsKey = "playbox.vpnCompatMode"

    static var stored: VPNCompatMode {
        get {
            UserDefaults.standard.string(forKey: defaultsKey)
                .flatMap(VPNCompatMode.init(rawValue:)) ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    /// Pure decision, unit-tested: manual on/off wins, auto follows
    /// interface detection.
    static func effective(mode: VPNCompatMode, vpnDetected: Bool) -> Bool {
        switch mode {
        case .auto: return vpnDetected
        case .on: return true
        case .off: return false
        }
    }
}

/// Upload rate cap for the local engine. Uploading at full uplink
/// speed strangles download ACKs on mobile/VPN links, so the
/// default is a profile-dependent cap, not unlimited.
enum UploadLimitMode: String, CaseIterable, Identifiable {
    /// Direct 1 MB/s, VPN 256 KB/s (recommended).
    case auto
    case kb512
    case mb1
    case unlimited

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动（推荐）"
        case .kb512: return "512 KB/s"
        case .mb1: return "1 MB/s"
        case .unlimited: return "不限"
        }
    }
    /// Bytes/sec for the bridge; -1 = profile default, 0 = unlimited.
    var bridgeValue: Int {
        switch self {
        case .auto: return -1
        case .kb512: return 512 * 1024
        case .mb1: return 1024 * 1024
        case .unlimited: return 0
        }
    }
    private static let defaultsKey = "playbox.uploadLimitMode"
    static var stored: UploadLimitMode {
        get {
            UserDefaults.standard.string(forKey: defaultsKey)
                .flatMap(UploadLimitMode.init(rawValue:)) ?? .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
}

/// Watches the system network path (Wi-Fi / cellular / VPN coming
/// and going) with NWPathMonitor. Tunnel interface names still come
/// from getifaddrs in `NetworkEnvironment.detectVPNInterfaces()`;
/// NWPath tells us the bearer type and, crucially, *when* it
/// changes so the engine profile can be re-evaluated live instead
/// of only at task start.
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()

    /// "Wi-Fi" / "蜂窝" / "有线" / "其他" / "无网络".
    @Published private(set) var pathLabel: String = "未知"
    @Published private(set) var isOnline: Bool = false
    /// Called on the main queue when bearer/VPN signature changes
    /// (not for the initial snapshot).
    var onChange: (() -> Void)?

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "playbox.network-monitor")
    private let lock = NSLock()
    private var snapshotLabel = "未知"
    private var snapshotOnline = false
    private var lastSignature: String?

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let label: String
            if path.status != .satisfied {
                label = "无网络"
            } else if path.usesInterfaceType(.wifi) {
                label = "Wi-Fi"
            } else if path.usesInterfaceType(.cellular) {
                label = "蜂窝"
            } else if path.usesInterfaceType(.wiredEthernet) {
                label = "有线"
            } else {
                label = "其他"
            }
            let online = path.status == .satisfied
            // Signature includes tunnel interfaces so VPN on/off
            // (same bearer) still counts as a change.
            let tunnels = NetworkEnvironment.detectVPNInterfaces()
                .map(\.name).joined(separator: ",")
            let signature = "\(label)|\(online)|\(tunnels)"
            self.lock.lock()
            self.snapshotLabel = label
            self.snapshotOnline = online
            let changed = self.lastSignature != nil
                && self.lastSignature != signature
            self.lastSignature = signature
            self.lock.unlock()
            DispatchQueue.main.async {
                self.pathLabel = label
                self.isOnline = online
                if changed { self.onChange?() }
            }
        }
        monitor.start(queue: queue)
    }

    func snapshot() -> (label: String, online: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (snapshotLabel, snapshotOnline)
    }
}

/// One network interface that looks like a VPN tunnel.
struct VPNInterface: Equatable {
    var name: String
    /// First IPv4 address on the interface, if any. Used to bind
    /// outgoing TCP peer connections to the tunnel address so they
    /// cannot leak around / fall off the tunnel route.
    var ipv4: String?
}

/// Snapshot of the current network shape, refreshed whenever a local
/// task starts or re-announces (the user may toggle the VPN while
/// the app is running).
struct NetworkEnvironment {
    var mode: VPNCompatMode
    var vpnInterfaces: [VPNInterface]
    /// Whether the VPN-friendly engine profile should be active.
    var vpnCompatActive: Bool
    /// Bearer type from NWPathMonitor: Wi-Fi / 蜂窝 / 有线 / 其他.
    var pathLabel: String = "未知"
    var uploadLimit: UploadLimitMode = .auto

    var interfaceNames: [String] { vpnInterfaces.map(\.name) }

    /// First tunnel IPv4 address, for outgoing-interface binding.
    var tunnelIPv4: String? { vpnInterfaces.compactMap(\.ipv4).first }

    /// Human-readable summary for the diagnostics section: which
    /// peer-discovery path the engine is currently using.
    var pathDescription: String {
        if vpnCompatActive {
            let where_ = vpnInterfaces.isEmpty
                ? "手动开启"
                : "检测到 VPN 接口 \(interfaceNames.joined(separator: ", "))"
            return "VPN 兼容模式（\(where_)）：优先 HTTPS/HTTP Tracker + TCP 连接 peer + 网页种子，"
                + "UDP Tracker/DHT/uTP 只作补充，超时放宽、重试加密。"
        }
        if !vpnInterfaces.isEmpty {
            return "检测到 VPN 接口 \(interfaceNames.joined(separator: ", "))，"
                + "但 VPN 兼容模式已手动关闭：走普通路径（UDP Tracker + DHT + uTP/TCP）。"
        }
        return "未检测到 VPN：普通路径（UDP Tracker + DHT + uTP/TCP 并行找源）。"
    }

    static func current() -> NetworkEnvironment {
        let interfaces = detectVPNInterfaces()
        let mode = VPNCompatMode.stored
        return NetworkEnvironment(
            mode: mode,
            vpnInterfaces: interfaces,
            vpnCompatActive: VPNCompatMode.effective(
                mode: mode, vpnDetected: !interfaces.isEmpty),
            pathLabel: NetworkMonitor.shared.snapshot().label,
            uploadLimit: UploadLimitMode.stored)
    }

    /// Interface-name prefixes iOS uses for tunnels: utun (most
    /// NetworkExtension VPNs incl. WireGuard/OpenVPN apps), ipsec
    /// (IKEv2), ppp (L2TP), plus tun/tap/wg for completeness.
    /// Note: iCloud Private Relay also creates a utun interface, so
    /// detection can false-positive; the VPN profile still downloads
    /// correctly on a direct connection (it just prefers TCP paths),
    /// and the user can switch the mode off in 我的 → 本地下载.
    static let vpnPrefixes = ["utun", "ipsec", "ppp", "tun", "tap", "wg"]

    static func isVPNInterfaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return vpnPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Enumerate up interfaces with a real address via getifaddrs.
    /// A tunnel interface without any IPv4/IPv6 address is not
    /// carrying traffic and is ignored.
    static func detectVPNInterfaces() -> [VPNInterface] {
        #if canImport(Darwin)
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var byName: [String: VPNInterface] = [:]
        var order: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            let name = String(cString: entry.pointee.ifa_name)
            guard isVPNInterfaceName(name) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            guard let addr = entry.pointee.ifa_addr else { continue }
            let family = Int32(addr.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            if byName[name] == nil {
                byName[name] = VPNInterface(name: name, ipv4: nil)
                order.append(name)
            }
            if family == AF_INET, byName[name]?.ipv4 == nil {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len),
                    &host, socklen_t(host.count),
                    nil, 0, NI_NUMERICHOST)
                if result == 0 {
                    byName[name]?.ipv4 = String(cString: host)
                }
            }
        }
        return order.compactMap { byName[$0] }
        #else
        return []
        #endif
    }
}
