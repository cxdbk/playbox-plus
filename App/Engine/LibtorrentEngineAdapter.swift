import Foundation

/// BitTorrent engine backed by libtorrent-rasterbar through the ObjC++
/// `LibtorrentBridge`, statically linked from
/// `Vendor/Libtorrent.xcframework` (built by
/// `scripts/build-libtorrent-ios.sh`).
final class LibtorrentEngineAdapter: DownloadEngine {
    let kind: TaskKind = .magnet
    let displayName = "BitTorrent (libtorrent)"

    var isAvailable: Bool { LibtorrentBridge.isLinked() }
    var unavailableReason: String? { LibtorrentBridge.unavailableReason() }

    /// Set by the store to receive progress once the engine is real.
    var onProgress: ((EngineProgress) -> Void)? {
        didSet { wireProgressHandler() }
    }

    /// Set by the store to receive magnet metadata (file list) arrival.
    var onMetadata: ((EngineMetadata) -> Void)? {
        didSet { wireMetadataHandler() }
    }

    /// Set by the store to receive connection diagnostics snapshots.
    var onDiagnostics: ((EngineDiagnostics) -> Void)? {
        didSet { wireDiagnosticsHandler() }
    }

    private static func fileInfos(from raw: Any?) -> [EngineFileInfo] {
        guard let list = raw as? [[String: Any]] else { return [] }
        return list.map {
            EngineFileInfo(
                index: ($0["index"] as? NSNumber)?.intValue ?? 0,
                path: $0["path"] as? String ?? "",
                length: ($0["length"] as? NSNumber)?.int64Value ?? 0,
                downloadedBytes: ($0["downloadedBytes"] as? NSNumber)?.int64Value ?? 0
            )
        }
    }

    private func wireMetadataHandler() {
        LibtorrentBridge.shared().metadataHandler = { [weak self] dict in
            guard let self,
                  let idString = dict["taskID"] as? String,
                  let taskID = UUID(uuidString: idString)
            else { return }
            self.onMetadata?(EngineMetadata(
                taskID: taskID,
                name: dict["name"] as? String ?? "",
                totalSize: (dict["totalSize"] as? NSNumber)?.int64Value ?? 0,
                files: Self.fileInfos(from: dict["files"])
            ))
        }
    }

    private func wireDiagnosticsHandler() {
        LibtorrentBridge.shared().diagnosticsHandler = { [weak self] dict in
            guard let self,
                  let idString = dict["taskID"] as? String,
                  let taskID = UUID(uuidString: idString)
            else { return }
            let trackers = (dict["trackerResults"] as? [[String: Any]] ?? []).map { row in
                TrackerDiagnostic(
                    url: row["url"] as? String ?? "",
                    ok: (row["ok"] as? NSNumber)?.boolValue,
                    peers: (row["peers"] as? NSNumber)?.intValue,
                    message: row["message"] as? String ?? "尚未收到回复",
                    updatedAt: (row["updatedAt"] as? NSNumber)
                        .map { Date(timeIntervalSince1970: $0.doubleValue) }
                )
            }
            let dhtNodes = (dict["dhtNodes"] as? NSNumber)?.intValue
            self.onDiagnostics?(EngineDiagnostics(
                taskID: taskID,
                updatedAt: (dict["updatedAt"] as? NSNumber)
                    .map { Date(timeIntervalSince1970: $0.doubleValue) } ?? Date(),
                dhtNodes: (dhtNodes ?? -1) >= 0 ? dhtNodes : nil,
                dhtBootstrapped: (dict["dhtBootstrapped"] as? NSNumber)?.boolValue ?? false,
                listenPorts: (dict["listenPorts"] as? [NSNumber] ?? []).map(\.intValue),
                externalIP: dict["externalIP"] as? String,
                portMapping: dict["portMapping"] as? String,
                trackerResults: trackers,
                lastPeerError: dict["lastPeerError"] as? String,
                lastEvent: dict["lastEvent"] as? String,
                vpnCompat: (dict["vpnCompat"] as? NSNumber)?.boolValue ?? false,
                vpnInterfaces: dict["vpnInterfaces"] as? [String] ?? [],
                networkPath: dict["networkPath"] as? String,
                networkType: NetworkMonitor.shared.snapshot().label,
                engineProfile: dict["engineProfile"] as? String
            ))
        }
    }

    private func wireProgressHandler() {
        LibtorrentBridge.shared().progressHandler = { [weak self] dict in
            guard let self,
                  let idString = dict["taskID"] as? String,
                  let taskID = UUID(uuidString: idString)
            else { return }
            self.onProgress?(EngineProgress(
                taskID: taskID,
                fractionComplete: (dict["fractionComplete"] as? NSNumber)?.doubleValue ?? 0,
                downloadedBytes: (dict["downloadedBytes"] as? NSNumber)?.int64Value ?? 0,
                downloadRate: (dict["downloadRate"] as? NSNumber)?.int64Value ?? 0,
                uploadRate: (dict["uploadRate"] as? NSNumber)?.int64Value ?? 0,
                peers: (dict["peers"] as? NSNumber)?.intValue ?? 0,
                seeds: (dict["seeds"] as? NSNumber)?.intValue ?? 0,
                connectingPeers: (dict["connectingPeers"] as? NSNumber)?.intValue ?? 0,
                state: .downloading,
                files: Self.fileInfos(from: dict["files"]),
                totalSize: (dict["totalSize"] as? NSNumber)?.int64Value
            ))
        }
    }

    /// Re-detect the network shape (VPN on/off, user setting) and
    /// push the matching profile into the bridge. Called before a
    /// task starts and on every manual re-announce, so toggling
    /// the VPN while the app runs takes effect without a restart.
    @discardableResult
    func refreshNetworkProfile() -> NetworkEnvironment {
        let env = NetworkEnvironment.current()
        if isAvailable {
            LibtorrentBridge.shared().applyNetworkProfile(
                withVPNCompat: env.vpnCompatActive,
                interfaceNames: env.interfaceNames,
                tunnelIPv4: env.tunnelIPv4,
                uploadRateLimit: env.uploadLimit.bridgeValue)
        }
        return env
    }

    func start(task: DownloadTask, downloadDirectory: URL) async throws {
        guard isAvailable else {
            throw EngineError.notLinked(
                engine: displayName,
                reason: unavailableReason ?? "未知原因"
            )
        }
        // Session creation (lt::session ctor + DHT state restore
        // + add torrent) is synchronous C++ work; running it on
        // the caller's actor (MainActor via TaskStore) blocked
        // launch when resumable tasks restarted (CI #28/#29
        // "Unable to monitor event loop"). Bridge methods are
        // mutex-guarded, so run them on a background queue.
        let env = NetworkEnvironment.current()
        let selected = (task.selectedFileIndexes?.isEmpty == true)
            ? nil : task.selectedFileIndexes
        try await Task.detached(priority: .userInitiated) {
            let bridge = LibtorrentBridge.shared()
            bridge.applyNetworkProfile(
                withVPNCompat: env.vpnCompatActive,
                interfaceNames: env.interfaceNames,
                tunnelIPv4: env.tunnelIPv4,
                uploadRateLimit: env.uploadLimit.bridgeValue)
            try bridge.startSession(
                withDownloadDirectory: downloadDirectory.path)
            bridge.setFilePriorities(
                forTaskID: task.id.uuidString,
                selectedIndexes: selected?.map { NSNumber(value: $0) })
            switch task.kind {
            case .magnet:
                try bridge.addMagnetURI(task.source,
                                        taskID: task.id.uuidString)
            case .torrentFile:
                let path = downloadDirectory
                    .appendingPathComponent("Torrents")
                    .appendingPathComponent(task.source).path
                try bridge.addTorrentFile(atPath: path,
                                          taskID: task.id.uuidString)
            case .ed2k, .http:
                throw EngineError.unsupportedTaskKind
            }
        }.value
    }

    func applyFileSelection(taskID: UUID, indexes: [Int]?) {
        guard isAvailable else { return }
        // Empty selection means "all files", never "download nothing".
        let normalized = (indexes?.isEmpty == true) ? nil : indexes
        LibtorrentBridge.shared().setFilePriorities(
            forTaskID: taskID.uuidString,
            selectedIndexes: normalized?.map { NSNumber(value: $0) })
    }

    /// Force tracker + DHT re-announce ("重新找源"). False when the
    /// task is not in the session yet (caller should start it first).
    @discardableResult
    func reannounce(taskID: UUID) -> Bool {
        guard isAvailable else { return false }
        // The user may have just toggled the VPN; pick up the new
        // profile before re-announcing so the retry uses the
        // right discovery path.
        refreshNetworkProfile()
        return LibtorrentBridge.shared()
            .forceReannounceTask(withID: taskID.uuidString)
    }

    func pause(taskID: UUID) async throws {
        guard isAvailable else {
            throw EngineError.notLinked(engine: displayName, reason: unavailableReason ?? "")
        }
        LibtorrentBridge.shared().pauseTask(withID: taskID.uuidString)
    }

    func resume(taskID: UUID) async throws {
        guard isAvailable else {
            throw EngineError.notLinked(engine: displayName, reason: unavailableReason ?? "")
        }
        LibtorrentBridge.shared().resumeTask(withID: taskID.uuidString)
    }

    func remove(taskID: UUID, deleteFiles: Bool) async throws {
        // Removal is a no-op when the engine was never linked; the store
        // still deletes the local task record.
        guard isAvailable else { return }
        LibtorrentBridge.shared().removeTask(withID: taskID.uuidString, deleteFiles: deleteFiles)
    }
}

extension LibtorrentEngineAdapter {
    /// Local HTTP URL for playing one file of this torrent while it
    /// downloads. The bridge switches that file to sequential download
    /// with head/tail piece priority; the HTTP server then waits on
    /// not-yet-downloaded piece ranges as AVPlayer reads/seeks.
    func streamURL(task: DownloadTask, file: TaskFile) throws -> URL {
        let index = file.index ?? 0
        let info = try LibtorrentBridge.shared()
            .prepareStreaming(forTaskID: task.id.uuidString, fileIndex: index)
        guard let path = info["filePath"] as? String,
              let size = (info["fileSize"] as? NSNumber)?.int64Value else {
            throw EngineError.notLinked(engine: displayName, reason: "流式播放准备失败")
        }
        let source = LibtorrentStreamSource(
            taskID: task.id, fileIndex: index,
            fileURL: URL(fileURLWithPath: path), fileSize: size,
            displayName: (file.path as NSString).lastPathComponent)
        return try StreamServer.shared.url(for: source)
    }
}

final class LibtorrentStreamSource: StreamSource {
    let taskID: UUID
    let fileIndex: Int
    let fileURL: URL
    let fileSize: Int64
    let displayName: String

    init(taskID: UUID, fileIndex: Int, fileURL: URL, fileSize: Int64, displayName: String) {
        self.taskID = taskID
        self.fileIndex = fileIndex
        self.fileURL = fileURL
        self.fileSize = fileSize
        self.displayName = displayName
    }

    func isRangeAvailable(offset: Int64, length: Int64) -> Bool {
        LibtorrentBridge.shared().isRangeAvailable(
            forTaskID: taskID.uuidString, fileIndex: fileIndex,
            offset: offset, length: length)
    }

    func prioritizeRange(offset: Int64, length: Int64) {
        LibtorrentBridge.shared().prioritizeRange(
            forTaskID: taskID.uuidString, fileIndex: fileIndex,
            offset: offset, length: length)
    }
}
