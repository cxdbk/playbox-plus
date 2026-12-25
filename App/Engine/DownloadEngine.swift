import Foundation

/// Abstraction over a P2P download engine (BitTorrent or ed2k).
///
/// The app ships with parsing, task management and playback fully working.
/// Peer-to-peer transfer is done by real engines:
/// - BitTorrent: libtorrent-rasterbar, bridged through `LibtorrentBridge`
///   (see `docs/ENGINE_INTEGRATION.md` and `scripts/build-libtorrent-ios.sh`).
/// - ed2k: clean-room Swift protocol layer in `App/Engine/Ed2k/`
///   (server source lookup + direct peer transfer; no Kad/LowID yet).
protocol DownloadEngine: AnyObject {
    var kind: TaskKind { get }
    var displayName: String { get }
    var isAvailable: Bool { get }
    /// Human-readable reason when `isAvailable` is false.
    var unavailableReason: String? { get }

    func start(task: DownloadTask, downloadDirectory: URL) async throws
    func pause(taskID: UUID) async throws
    func resume(taskID: UUID) async throws
    func remove(taskID: UUID, deleteFiles: Bool) async throws
}

enum EngineError: LocalizedError {
    case notLinked(engine: String, reason: String)
    case unsupportedTaskKind

    var errorDescription: String? {
        switch self {
        case .notLinked(let engine, let reason):
            return "\(engine) 引擎尚未链接：\(reason)"
        case .unsupportedTaskKind:
            return "该引擎不支持这类任务"
        }
    }
}

/// Progress callback an engine implementation should invoke; the store
/// subscribes and persists updates.
struct EngineProgress {
    var taskID: UUID
    var fractionComplete: Double
    var downloadedBytes: Int64
    var downloadRate: Int64 // bytes/sec
    var uploadRate: Int64
    var peers: Int
    var seeds: Int
    /// Half-open / handshaking peer connections (connect attempts).
    var connectingPeers: Int = 0
    var state: TaskStatus
    /// Per-file progress once metadata is known (empty before that).
    var files: [EngineFileInfo] = []
    var totalSize: Int64?
}

/// One file inside a task, as reported by an engine.
struct EngineFileInfo {
    var index: Int
    var path: String
    var length: Int64
    var downloadedBytes: Int64
}

/// Torrent metadata arrival (magnet links only reveal their file list
/// after connecting to peers).
struct EngineMetadata {
    var taskID: UUID
    var name: String
    var totalSize: Int64
    var files: [EngineFileInfo]
}

final class EngineRegistry {
    static let shared = EngineRegistry()

    let bitTorrent: DownloadEngine
    let ed2k: DownloadEngine

    private init() {
        bitTorrent = LibtorrentEngineAdapter()
        ed2k = Ed2kEngineAdapter()
    }

    func engine(for kind: TaskKind) -> DownloadEngine {
        switch kind {
        case .magnet, .torrentFile: return bitTorrent
        case .ed2k, .http: return ed2k // http is cloud-only; never routed here
        }
    }
}

/// One tracker's latest announce result, for the connection
/// diagnostics section (v1.2). `ok == nil` means no reply yet.
struct TrackerDiagnostic: Identifiable, Equatable {
    var url: String
    var ok: Bool?
    var peers: Int?
    var message: String
    var updatedAt: Date?
    var id: String { url }
}

/// Why a local torrent has 0 peers, as reported by the engine:
/// DHT size, listen ports, per-tracker results, last peer error.
struct EngineDiagnostics: Equatable {
    var taskID: UUID
    var updatedAt: Date = Date()
    /// DHT routing-table nodes; nil = not reported yet.
    var dhtNodes: Int?
    var dhtBootstrapped: Bool = false
    var listenPorts: [Int] = []
    var externalIP: String?
    var portMapping: String?
    var trackerResults: [TrackerDiagnostic] = []
    var lastPeerError: String?
    var lastEvent: String?
    /// VPN-compatible network profile active (v1.3).
    var vpnCompat: Bool = false
    /// Detected tunnel interfaces, e.g. ["utun3"].
    var vpnInterfaces: [String] = []
    /// Which peer-discovery path is in use, in plain language.
    var networkPath: String?
    /// Bearer type (Wi-Fi / 蜂窝 …) at snapshot time.
    var networkType: String?
    /// Engine profile summary (connections, upload cap, …).
    var engineProfile: String?

    /// Trackers that answered successfully.
    var trackersOK: Int { trackerResults.filter { $0.ok == true }.count }
    /// Trackers that answered with an error.
    var trackersFailed: Int { trackerResults.filter { $0.ok == false }.count }
    /// Trackers still waiting for a first reply.
    var trackersWaiting: Int { trackerResults.filter { $0.ok == nil }.count }
}
