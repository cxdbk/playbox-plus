import Foundation
import os

/// Breadcrumbs for CI crash triage (run #30: app died mid-test
/// with no log artifact). Visible in Console / crash reports.
enum PBLog {
    static let logger = Logger(subsystem: "com.blmay.playboxplus", category: "lifecycle")
    static func info(_ message: String) { logger.info("\(message, privacy: .public)") }
}

/// Owns the task list, persists it as JSON in Documents, and routes
/// start/pause/remove to the right engine. Engine failures (including
/// "engine not linked") are stored on the task and shown in the UI.
@MainActor
final class TaskStore: ObservableObject {
    @Published private(set) var tasks: [DownloadTask] = []
    /// Latest live engine stats (rate/peers/seeds) per task, not persisted.
    @Published private(set) var liveStats: [UUID: EngineProgress] = [:]
    /// Latest connection diagnostics per task (DHT/trackers/peers), v1.2.
    @Published private(set) var diagnostics: [UUID: EngineDiagnostics] = [:]
    /// Link handed over from another app / the home tab, consumed by the 首页 parse section.
    @Published var pendingParseText: String?
    /// .torrent data handed over for preview in the 首页 parse section (name, data).
    @Published var pendingTorrent: (name: String, data: Data)?
    /// 文件导入结果提示（成功导入源数/失败原因），
    /// 首页解析区消费后以 toast+错误卡可见呈现，
    /// 不再静默没反应。
    @Published var pendingImportMessage: String?
    /// Tab the UI should switch to (0 home, 1 parse, 2 tasks, 3 me).
    @Published var requestedTab: Int?
    /// Magnet/ed2k found on the clipboard when the app
    /// returned to the foreground (ClipboardMagnet);
    /// consumed by 首页's parse section, which fills
    /// the box only when it is empty.
    @Published var pendingClipboardLink: String?
    /// Mirror of 首页 parse-box occupancy (text or a
    /// torrent preview), updated by the parse section
    /// so the clipboard check can defer without
    /// reading the pasteboard. Plain var: it changes
    /// per keystroke and nothing renders from it.
    var parseBoxOccupied = false
    /// Clipboard changed while the parse box was
    /// occupied: re-check when the box is cleared.
    var clipboardCheckDeferred = false

    private let engines = EngineRegistry.shared
    /// Background poller for unfinished cloud tasks (see TaskStore+Cloud).
    var cloudPollTask: Task<Void, Never>?
    private let fileManager = FileManager.default

    var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var downloadsDirectory: URL {
        documentsDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Downloads is the sandbox Documents/Downloads (not a
    /// mounted folder). A plain file sitting at that path
    /// (copied in via the Files app, stray payload), or a
    /// directory whose permissions/protection class went
    /// stale across re-signs, made every finished
    /// download fail to land with NSCocoaErrorDomain 513
    /// at 100%. DownloadLanding.prepareDestinationDirectory
    /// probes real writability and repairs the directory
    /// (blocker/old folder moved aside, contents moved
    /// back, nothing deleted); it repeats pre-flight
    /// before each transfer and after a 513 landing.
    /// Doing it at launch keeps 本地文件/engines consistent.
    func ensureDownloadsDirectory() {
        DownloadLanding.prepareDestinationDirectory(
            downloadsDirectory)
        // Pre-build the download staging directory
        // at launch: didFinishDownloadingTo's first
        // line moves the daemon tmp into it and must
        // never create directories in the callback.
        DownloadLanding.prepareStagingDirectory()
    }

    private var storeURL: URL {
        documentsDirectory.appendingPathComponent("tasks.json")
    }

    /// Any --uitest-* launch: fully isolated from persisted
    /// tasks, real engines and network polling. CI tests share
    /// one app container, so a downloading task left by the
    /// magnet test was restarted by bootstrap() 1.5s into
    /// every later test launch, creating a libtorrent session
    /// mid-test (run #30: testTabsAndPlayer crashed,
    /// testLocalFilesDelete app not running, cloud-play
    /// kernel menu never appeared).
    static let isUITest = ProcessInfo.processInfo.arguments
        .contains { $0.hasPrefix("--uitest") }

    private var bootstrapped = false
    private var lastProgressSave = Date.distantPast

    init() {
        // Launch path stays light (CI runs #28/#29: relaunch
        // hung with "Unable to monitor event loop" — init wired
        // engine callbacks, which created the libtorrent bridge,
        // and immediately restarted every downloading task,
        // creating the lt::session + DHT restore synchronously
        // on the main actor before the first frame). Init only
        // loads persisted tasks; engine wiring, cloud polling
        // and resumable-task restart happen in bootstrap(),
        // after the UI is up.
        // Downloads-dir probe/repair (file moves) is
        // deferred to bootstrap(): it ran in init,
        // before the first frame, on every launch.
        PBLog.info("TaskStore init uitest=\(Self.isUITest)")
        guard !Self.isUITest else { return }
        load()
        // Safe mode (previous launch died <6s): no
        // auto bootstrap; user actions bootstrap on
        // demand. Normal launch: 3.5s, clear of the
        // other deferred jobs.
        if !PBLaunchGuard.safeMode {
            Task { @MainActor [weak self] in
                try? await Task.sleep(
                    nanoseconds: 3_500_000_000)
                PBLaunchGuard.stage("bootstrap")
                self?.bootstrap()
            }
        }
    }

    /// Engine wiring + cloud polling + restart of tasks left
    /// downloading. Idempotent; also called synchronously from
    /// user-initiated engine actions so a tap in the first
    /// seconds never races the delayed bootstrap.
    func bootstrap() {
        guard !Self.isUITest, !bootstrapped else { return }
        PBLog.info("bootstrap: engine wiring + resumable restart")
        bootstrapped = true
        ensureDownloadsDirectory()
        startCloudPolling()
        if let bitTorrent = engines.bitTorrent as? LibtorrentEngineAdapter {
            bitTorrent.onProgress = { [weak self] progress in
                Task { @MainActor in self?.applyProgress(progress) }
            }
            bitTorrent.onMetadata = { [weak self] metadata in
                Task { @MainActor in self?.applyMetadata(metadata) }
            }
            bitTorrent.onDiagnostics = { [weak self] snapshot in
                Task { @MainActor in
                    self?.diagnostics[snapshot.taskID] = snapshot
                }
            }
        }
        if let ed2k = engines.ed2k as? Ed2kEngineAdapter {
            ed2k.onProgress = { [weak self] progress in
                Task { @MainActor in self?.applyProgress(progress) }
            }
            ed2k.onError = { [weak self] taskID, message in
                Task { @MainActor in
                    self?.update(taskID) { $0.lastError = message }
                }
            }
        }
        NetworkMonitor.shared.onChange = { [weak self] in
            Task { @MainActor in self?.handleNetworkChange() }
        }
        // Tasks left in "downloading" from a previous run have no
        // engine session after relaunch; restart them (engine
        // start itself now runs off the main thread).
        let resumable = tasks.filter {
            $0.status == .downloading && !$0.isCloudTask && $0.kind != .http
        }
        if !resumable.isEmpty {
            Task { [weak self] in
                for task in resumable { await self?.start(task) }
            }
        }
    }

    // MARK: - Adding tasks

    /// Parses a pasted magnet/ed2k link and adds it as a task.
    /// Returns the created task, or throws a parse error for the UI to show.
    @discardableResult
    func addLink(_ raw: String, selectedFileIndexes: [Int]? = nil, autoStart: Bool = true) throws -> DownloadTask {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let task: DownloadTask
        if trimmed.lowercased().hasPrefix("magnet:") {
            task = .from(magnet: try MagnetLinkParser.parse(trimmed), raw: trimmed)
        } else if trimmed.lowercased().hasPrefix("ed2k://") {
            let link = try Ed2kLinkParser.parse(trimmed)
            guard link.kind == .file else {
                throw Ed2kParseError.malformed("只支持添加 ed2k 文件链接")
            }
            task = .from(ed2k: link, raw: trimmed)
        } else {
            throw LinkInputError.unrecognized
        }
        // Same infohash already tracked locally: reuse that task
        // instead of adding a duplicate handle for the same torrent.
        if let hash = task.infoHash,
           let existing = tasks.first(where: {
               !$0.isCloudTask && $0.infoHash == hash
           }) {
            if autoStart { Task { await start(existing) } }
            return existing
        }
        var stored = task
        stored.selectedFileIndexes =
            (selectedFileIndexes?.isEmpty == true) ? nil : selectedFileIndexes
        tasks.insert(stored, at: 0)
        save()
        if autoStart { Task { await start(stored) } }
        return stored
    }

    /// Parses a .torrent file the user picked, copies it into Documents so
    /// the engine can reopen it later, and adds the task.
    @discardableResult
    func addTorrentFile(at url: URL) throws -> DownloadTask {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try addTorrent(data: data, fileName: url.lastPathComponent)
    }

    /// Adds a task from already-read .torrent data (parse preview flow),
    /// copying it into Documents so the engine can reopen it later.
    @discardableResult
    func addTorrent(data: Data, fileName: String,
                    selectedFileIndexes: [Int]? = nil,
                    autoStart: Bool = true) throws -> DownloadTask {
        let metainfo = try TorrentFileParser.parse(data)
        let torrentsDir = downloadsDirectory.appendingPathComponent("Torrents", isDirectory: true)
        try fileManager.createDirectory(at: torrentsDir, withIntermediateDirectories: true)
        let storedName = "\(metainfo.infoHashV1).torrent"
        try data.write(to: torrentsDir.appendingPathComponent(storedName), options: .atomic)
        if let existing = tasks.first(where: {
            !$0.isCloudTask && $0.infoHash == metainfo.infoHashV1
        }) {
            if autoStart { Task { await start(existing) } }
            return existing
        }
        var task = DownloadTask.from(torrent: metainfo, fileName: storedName)
        task.selectedFileIndexes =
            (selectedFileIndexes?.isEmpty == true) ? nil : selectedFileIndexes
        tasks.insert(task, at: 0)
        save()
        if autoStart { Task { await start(task) } }
        return task
    }

    /// Updates which torrent files to download and pushes the choice to
    /// the BitTorrent engine (nil = all files).
    func setSelectedFiles(taskID: UUID, indexes: [Int]?) {
        // Empty selection = all files; "download nothing" would stall
        // the task at 0% with no explanation.
        let normalized = (indexes?.isEmpty == true) ? nil : indexes
        update(taskID) { $0.selectedFileIndexes = normalized }
        if let adapter = engines.bitTorrent as? LibtorrentEngineAdapter {
            adapter.applyFileSelection(taskID: taskID, indexes: normalized)
        }
    }

    func task(id: UUID) -> DownloadTask? { tasks.first(where: { $0.id == id }) }

    /// Inserts a task at the head of the list. Used by the cloud
    /// extension (separate file), which cannot mutate the
    /// `private(set)` tasks array directly.
    func insertTask(_ task: DownloadTask) {
        tasks.insert(task, at: 0)
        save()
    }

    // MARK: - Engine actions

    func start(_ task: DownloadTask) async {
        if Self.isUITest {
            update(task.id) { $0.status = .downloading; $0.lastError = nil }
            return
        }
        bootstrap()
        if task.isCloudTask {
            await refreshCloudTask(task)
            return
        }
        guard task.kind != .http else {
            update(task.id) { $0.lastError = "HTTP 链接请用光鸭/115 云下载" }
            return
        }
        let engine = engines.engine(for: task.kind)
        do {
            try await engine.start(task: task, downloadDirectory: downloadsDirectory)
            update(task.id) { $0.status = .downloading; $0.lastError = nil }
        } catch {
            update(task.id) {
                $0.status = engine.isAvailable ? .failed : .waitingEngine
                $0.lastError = error.localizedDescription
            }
        }
    }

    func pause(_ task: DownloadTask) async {
        if Self.isUITest {
            update(task.id) { $0.status = .paused }
            return
        }
        // Cloud offline tasks run server-side; pausing locally only
        // stops polling, it does not cancel the cloud task.
        if task.isCloudTask {
            update(task.id) { $0.status = .paused }
            return
        }
        do {
            try await engines.engine(for: task.kind).pause(taskID: task.id)
            update(task.id) { $0.status = .paused }
        } catch {
            update(task.id) { $0.lastError = error.localizedDescription }
        }
    }

    /// "重新找源": force tracker + DHT re-announce for a local
    /// magnet/torrent task, starting it first if needed, and refresh
    /// the diagnostics timestamp so the UI shows the attempt.
    func reannounce(_ task: DownloadTask) async {
        if Self.isUITest {
            var snapshot = diagnostics[task.id]
                ?? EngineDiagnostics(taskID: task.id)
            snapshot.updatedAt = Date()
            snapshot.lastEvent = "已手动重新找源：重新向 Tracker 和 DHT 询问"
            diagnostics[task.id] = snapshot
            update(task.id) { $0.status = .downloading; $0.lastError = nil }
            return
        }
        guard !task.isCloudTask,
              task.kind == .magnet || task.kind == .torrentFile,
              let adapter = engines.bitTorrent as? LibtorrentEngineAdapter
        else { return }
        if !adapter.reannounce(taskID: task.id) {
            await start(task)
            _ = adapter.reannounce(taskID: task.id)
        } else {
            update(task.id) { $0.status = .downloading; $0.lastError = nil }
        }
        var snapshot = diagnostics[task.id]
            ?? EngineDiagnostics(taskID: task.id)
        snapshot.updatedAt = Date()
        snapshot.lastEvent = "已手动重新找源：重新向 Tracker 和 DHT 询问"
        diagnostics[task.id] = snapshot
    }

    private func handleNetworkChange() {
        guard let adapter = engines.bitTorrent as? LibtorrentEngineAdapter
        else { return }
        _ = adapter.refreshNetworkProfile()
        for task in tasks where task.status == .downloading
            && !task.isCloudTask
            && (task.kind == .magnet || task.kind == .torrentFile) {
            _ = adapter.reannounce(taskID: task.id)
        }
    }

    /// Re-announce every downloading local magnet/torrent task
    /// ("立即重新找源" in 我的 after a settings change).
    /// Returns how many tasks were re-announced so the caller can
    /// tell the user something actually happened (or that there was
    /// nothing to re-announce) instead of silently doing nothing.
    @discardableResult
    func reannounceAllLocal() -> Int {
        guard let adapter = engines.bitTorrent as? LibtorrentEngineAdapter
        else { return 0 }
        _ = adapter.refreshNetworkProfile()
        var count = 0
        for task in tasks where task.status == .downloading
            && !task.isCloudTask
            && (task.kind == .magnet || task.kind == .torrentFile) {
            _ = adapter.reannounce(taskID: task.id)
            count += 1
        }
        return count
    }

    /// One-tap fix from the 0-peer hint: force VPN-compatible
    /// mode, apply it live, and re-announce this task.
    func enableVPNCompatAndReannounce(_ task: DownloadTask) async {
        VPNCompatMode.stored = .on
        if let adapter = engines.bitTorrent as? LibtorrentEngineAdapter {
            _ = adapter.refreshNetworkProfile()
        }
        await reannounce(task)
    }

    func remove(_ task: DownloadTask, deleteFiles: Bool) async {
        if !task.isCloudTask && task.kind != .http {
            try? await engines.engine(for: task.kind)
                .remove(taskID: task.id, deleteFiles: deleteFiles)
        }
        // Removing a cloud task only removes the local record; the
        // file stays in the cloud drive.
        tasks.removeAll { $0.id == task.id }
        diagnostics[task.id] = nil
        liveStats[task.id] = nil
        pendingProgress[task.id] = nil
        progressThrottles[task.id] = nil
        save()
    }

    /// Progress publish coalescing (see
    /// ProgressPublishThrottle): a tick mutates two
    /// @Published collections (liveStats + tasks), so
    /// every tick re-renders every observer. Ticks
    /// inside the window are kept pending and flushed
    /// trailing-edge; completion, status changes and
    /// file-list changes publish immediately.
    private var progressThrottles: [UUID: ProgressPublishThrottle] = [:]
    private var pendingProgress: [UUID: EngineProgress] = [:]
    private var progressFlushScheduled: Set<UUID> = []

    func applyProgress(_ progress: EngineProgress) {
        let task = tasks.first { $0.id == progress.taskID }
        let important = progress.fractionComplete >= 1
            || (task != nil && task!.status != .paused
                && task!.status != progress.state)
            || (!progress.files.isEmpty
                && progress.files.count != task?.files.count)
            || (task?.totalSize == nil
                && (progress.totalSize ?? 0) > 0)
        var throttle = progressThrottles[progress.taskID]
            ?? ProgressPublishThrottle(interval: 0.4)
        guard throttle.shouldPublish(
            now: Date(), isImportant: important) else {
            progressThrottles[progress.taskID] = throttle
            pendingProgress[progress.taskID] = progress
            scheduleProgressFlush(
                progress.taskID,
                delay: throttle.flushDelay(now: Date()))
            return
        }
        progressThrottles[progress.taskID] = throttle
        pendingProgress[progress.taskID] = nil
        applyProgressNow(progress)
    }

    private func scheduleProgressFlush(
        _ id: UUID, delay: TimeInterval) {
        guard !progressFlushScheduled.contains(id)
        else { return }
        progressFlushScheduled.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(
                max(delay, 0.01) * 1_000_000_000))
            guard let self else { return }
            self.progressFlushScheduled.remove(id)
            guard let pending = self.pendingProgress[id]
            else { return }
            self.pendingProgress[id] = nil
            self.applyProgress(pending)
        }
    }

    private func applyProgressNow(_ progress: EngineProgress) {
        liveStats[progress.taskID] = progress
        // Progress ticks arrive ~1/s per task; persisting JSON
        // atomically on the main actor every tick is needless
        // launch/runtime jank. Persist at most every 5s here;
        // status-changing actions still save immediately.
        let shouldPersist = Date().timeIntervalSince(lastProgressSave) > 5
        if shouldPersist { lastProgressSave = Date() }
        update(progress.taskID, persist: shouldPersist) {
            $0.progress = progress.fractionComplete
            if let totalSize = progress.totalSize, totalSize > 0 {
                $0.totalSize = totalSize
            }
            if !progress.files.isEmpty {
                $0.files = Self.mergedFiles(existing: $0.files, reported: progress.files)
            }
            // Don't let a stale progress tick resurrect a paused task.
            if $0.status != .paused {
                $0.status = progress.fractionComplete >= 1 ? .completed : progress.state
            }
            if progress.fractionComplete > 0 { $0.lastError = nil }
        }
    }

    func applyMetadata(_ metadata: EngineMetadata) {
        update(metadata.taskID) {
            if metadata.totalSize > 0 { $0.totalSize = metadata.totalSize }
            if !metadata.files.isEmpty {
                $0.files = Self.mergedFiles(existing: $0.files, reported: metadata.files)
            }
        }
    }

    private static func mergedFiles(existing: [TaskFile],
                                    reported: [EngineFileInfo]) -> [TaskFile] {
        reported.map { info in
            var file = existing.first(where: { ($0.index ?? -1) == info.index })
                ?? TaskFile(index: info.index, path: info.path, length: info.length)
            file.index = info.index
            file.path = info.path
            file.length = info.length
            file.downloadedBytes = info.downloadedBytes
            return file
        }
    }

    /// Starts (if needed) and returns a local HTTP URL that AVPlayer can
    /// stream while the file is still downloading.
    func streamURL(for task: DownloadTask, file: TaskFile) async throws -> URL {
        await start(task)
        switch task.kind {
        case .magnet, .torrentFile:
            guard let adapter = engines.bitTorrent as? LibtorrentEngineAdapter else {
                throw EngineError.unsupportedTaskKind
            }
            return try adapter.streamURL(task: task, file: file)
        case .http:
            throw EngineError.unsupportedTaskKind
        case .ed2k:
            guard let adapter = engines.ed2k as? Ed2kEngineAdapter else {
                throw EngineError.unsupportedTaskKind
            }
            return try adapter.streamURL(task: task, downloadDirectory: downloadsDirectory)
        }
    }

    // MARK: - Local files

    /// Downloaded media files only (v1.8.20): payloads of
    /// local tasks that have not finished are excluded — the
    /// engine pre-creates them in Downloads, so scanning the
    /// folder listed half-downloaded / streamed files as if
    /// they were downloaded videos (user: 本地页实际是播放
    /// 记录). Cloud-downloaded and Files-app imports are not
    /// task payloads and stay listed.
    func localMediaFiles() -> [URL] {
        let unfinished = Set(tasks.filter {
            !$0.isCloudTask && $0.status != .completed
        }.flatMap { task in
            task.files.flatMap { file -> [String] in
                [file.localRelativePath.map {
                    documentsDirectory.appendingPathComponent($0)
                        .standardizedFileURL.path
                },
                 downloadsDirectory.appendingPathComponent(file.path)
                    .standardizedFileURL.path].compactMap { $0 }
            }
        })
        guard let enumerator = fileManager.enumerator(
            at: downloadsDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        // Same set as mounted folders: a narrower
        // list here made finished ts/flv/wmv/rmvb/
        // webm downloads land in Downloads yet never
        // appear in 本地文件 (下载完存不回本地).
        let mediaExtensions =
            MountedFolderStore.mediaExtensions
        // 云解析异常后缀存量自愈: a landed
        // "movie.mp4ltx" never listed (extension
        // ltx); rename it to movie.mp4 on scan so
        // 已下载点开即播. Normal names untouched.
        var renamed: [URL: URL] = [:]
        if let scan = fileManager.enumerator(
            at: downloadsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]) {
            for case let url as URL in scan {
                let fixed = CloudFileDownloader
                    .normalizedMediaFileName(
                        url.lastPathComponent)
                guard fixed != url.lastPathComponent
                else { continue }
                let dest = FileImportCoordinator
                    .uniqueDestination(
                        for: fixed,
                        in: url.deletingLastPathComponent())
                if (try? fileManager.moveItem(
                    at: url, to: dest)) != nil {
                    renamed[url.standardizedFileURL]
                        = dest
                    AppLog.log(
                        "local file suffix fixed: "
                        + url.lastPathComponent
                        + " -> " + dest.lastPathComponent,
                        category: "files")
                }
            }
        }
        return enumerator.compactMap { item in
            guard let raw = item as? URL else {
                return nil
            }
            let url = renamed[raw.standardizedFileURL]
                ?? raw
            guard
                  mediaExtensions.contains(url.pathExtension.lowercased()),
                  !unfinished.contains(url.standardizedFileURL.path)
            else { return nil }
            return url
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Delete local media files (v1.8): removes the payload,
    /// clears resume-position records, and resets any task file
    /// pointing at it (downloadedBytes/status) so the task list
    /// does not claim a deleted file is still complete.
    /// Returns total bytes freed.
    @discardableResult
    func deleteLocalFiles(_ urls: [URL]) -> Int64 {
        var freed: Int64 = 0
        let deletedPaths = Set(urls.map { $0.standardizedFileURL.path })
        for url in urls {
            let size = Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            if (try? fileManager.removeItem(at: url)) != nil {
                freed += size
            }
            UserDefaults.standard.removeObject(
                forKey: "playbox.resume." + url.absoluteString)
        }
        PlayHistory.remove(urls: urls)
        var changed = false
        for index in tasks.indices where !tasks[index].isCloudTask {
            var taskTouched = false
            for fileIndex in tasks[index].files.indices {
                let file = tasks[index].files[fileIndex]
                let candidates = [
                    file.localRelativePath.map {
                        documentsDirectory.appendingPathComponent($0)
                            .standardizedFileURL.path
                    },
                    downloadsDirectory.appendingPathComponent(file.path)
                        .standardizedFileURL.path,
                ].compactMap { $0 }
                if candidates.contains(where: deletedPaths.contains) {
                    tasks[index].files[fileIndex].downloadedBytes = 0
                    taskTouched = true
                }
            }
            if taskTouched {
                changed = true
                if tasks[index].status == .completed {
                    tasks[index].status = .paused
                    tasks[index].progress = 0
                }
            }
        }
        if changed { save() }
        return freed
    }

    // MARK: - Storage / cleanup

    /// Total bytes under Documents/Downloads (downloaded files + .torrent copies).
    func downloadsSize() -> Int64 {
        Self.directorySize(at: downloadsDirectory)
    }

    /// Recursive size walk, nonisolated so callers can
    /// run it off the main actor: with many/large
    /// downloads the enumeration + per-file stat used
    /// to hitch the 我的 tab on every appearance.
    nonisolated static func directorySize(
        at directory: URL
    ) -> Int64 {
        guard let enumerator = FileManager.default
            .enumerator(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles])
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    @discardableResult
    func clearCompletedTasks() -> Int {
        let before = tasks.count
        tasks.removeAll { $0.status == .completed }
        save()
        return before - tasks.count
    }

    /// Deletes downloaded payload files (keeps task records and .torrent
    /// copies so tasks can be restarted). Callers should pause first.
    /// Returns bytes freed, for caller feedback.
    @discardableResult
    func clearDownloadedFiles() -> Int64 {
        let freed = downloadsSize()
        let torrentsDir = downloadsDirectory.appendingPathComponent("Torrents", isDirectory: true)
        let items = (try? fileManager.contentsOfDirectory(
            at: downloadsDirectory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.standardizedFileURL != torrentsDir.standardizedFileURL {
            try? fileManager.removeItem(at: item)
        }
        for index in tasks.indices where tasks[index].status == .completed && !tasks[index].isCloudTask {
            tasks[index].status = .paused
            tasks[index].progress = 0
            for fileIndex in tasks[index].files.indices {
                tasks[index].files[fileIndex].downloadedBytes = 0
            }
        }
        save()
        return freed
    }

    // MARK: - Persistence

    func update(_ id: UUID, persist: Bool = true,
                mutate: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[index])
        if persist { save() }
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([DownloadTask].self, from: data)
        else { return }
        tasks = decoded
    }

    func save() {
        guard !Self.isUITest else { return }
        guard let data = try? JSONEncoder().encode(tasks) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}

enum LinkInputError: LocalizedError {
    case unrecognized

    var errorDescription: String? {
        "无法识别的链接：请粘贴 magnet: 或 ed2k:// 链接"
    }
}
