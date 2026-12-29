import Foundation

/// Where a task is downloading: on-device P2P, or a cloud drive's
/// offline-download cache （光鸭 / 115), which is instant when the
/// server already has the content cached.
enum CloudProvider: String, Codable, CaseIterable, Identifiable {
    case guangya
    case pan115

    var id: String { rawValue }

    var label: String {
        switch self {
        case .guangya: return "光鸭"
        case .pan115: return "115"
        }
    }

    var systemImage: String {
        switch self {
        case .guangya: return "cloud.fill"
        case .pan115: return "externaldrive.fill.badge.checkmark"
        }
    }
}

/// One file inside a finished cloud task, unified across providers.
/// `fileID` is the provider's identifier (GuangYa fileId, 115 pickcode);
/// it is an association id, not a credential.
struct CloudFileItem: Identifiable, Equatable {
    var id: String { fileID }
    let fileID: String
    let name: String
    let size: Int64
    let isDir: Bool

    var isAVPlayerPlayable: Bool {
        ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    var isMedia: Bool {
        ["mp4", "m4v", "mov", "mkv", "avi", "rmvb", "rm", "flv", "wmv", "ts", "m2ts", "webm", "mpg", "mpeg", "vob", "asf", "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    /// Default file for one-tap cloud-task playback:
    /// the largest media file. Result lists routinely
    /// put a sample/trailer or a small extra first, so
    /// "first media" played the wrong file. Ties break
    /// by name so the choice is deterministic.
    static func largestMedia(
        in files: [CloudFileItem]) -> CloudFileItem? {
        files
            .filter { $0.isMedia && !$0.isDir }
            .max {
                if $0.size != $1.size {
                    return $0.size < $1.size
                }
                return $0.name > $1.name
            }
    }
}

/// Snapshot of a cloud offline task as reported by the provider.
struct CloudTaskSnapshot {
    let cloudTaskID: String
    let name: String
    let totalSize: Int64
    /// 0...1
    let progress: Double
    let status: TaskStatus
    let statusText: String
    /// Provider file/folder id of the result, when finished.
    let resultFileID: String?
    let resultIsDir: Bool
}

enum CloudLinkBuilder {
    /// Builds a magnet link from parsed .torrent metainfo so cloud
    /// offline download (which takes links, not .torrent files) can
    /// be submitted: infohash + display name + trackers + size.
    static func magnet(from meta: TorrentMetainfo) -> String {
        var parts = ["magnet:?xt=urn:btih:\(meta.infoHashV1)"]
        if let name = meta.name.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) {
            parts.append("dn=\(name)")
        }
        parts.append("xl=\(meta.totalLength)")
        for tracker in meta.trackers {
            if let encoded = tracker.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) {
                parts.append("tr=\(encoded)")
            }
        }
        return parts.joined(separator: "&")
    }
}


/// Byte-level download progress (v1.8.66 download queue:
/// fraction alone cannot show size/speed/ETA).
struct DownloadProgressInfo: Sendable {
    var downloadedBytes: Int64
    var totalBytes: Int64
    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(Double(downloadedBytes) / Double(totalBytes), 1)
    }
}

/// Pause/resume/cancel handle for one queued download
/// (v1.8.72). The queue flips state; the downloader
/// registers handlers that cancel the live task keeping
/// resume data (pause), restart from it (resume), or
/// cancel outright (delete). State is remembered so a
/// pause tapped before the transfer starts still applies.
final class DownloadControl: @unchecked Sendable {
    enum State { case running, paused, cancelled }
    private let lock = NSLock()
    private var _state: State = .running
    private var onPause: (@Sendable () -> Void)?
    private var onResume: (@Sendable () -> Void)?
    private var onCancel: (@Sendable () -> Void)?

    var state: State {
        lock.lock(); defer { lock.unlock() }
        return _state
    }
    func pause() {
        lock.lock()
        guard _state == .running else { lock.unlock(); return }
        _state = .paused
        let handler = onPause
        lock.unlock()
        handler?()
    }
    func resume() {
        lock.lock()
        guard _state == .paused else { lock.unlock(); return }
        _state = .running
        let handler = onResume
        lock.unlock()
        handler?()
    }
    func cancel() {
        lock.lock()
        guard _state != .cancelled else { lock.unlock(); return }
        _state = .cancelled
        let handler = onCancel
        lock.unlock()
        handler?()
    }
    func register(onPause: @escaping @Sendable () -> Void,
                  onResume: @escaping @Sendable () -> Void,
                  onCancel: @escaping @Sendable () -> Void) {
        lock.lock()
        self.onPause = onPause
        self.onResume = onResume
        self.onCancel = onCancel
        let current = _state
        lock.unlock()
        if current == .paused { onPause() }
        if current == .cancelled { onCancel() }
    }
}

/// Downloads a direct URL reporting progress, instead of
/// URLSession.download(for:) which gave the UI nothing until
/// done (a 276 MB cloud file looked frozen). Throws on
/// non-2xx; partial file removed on failure/cancel.
///
/// v1.8.72: background URLSession so downloads continue
/// when the app is backgrounded (and finish even if the
/// system kills the app: the destination is persisted and
/// the session reconnected on relaunch), plus pause via
/// resume data driven by DownloadControl.
enum CloudFileDownloader {
    private static let pendingKey = "pb-bg-downloads"
    private static var backgroundCompletion:
        [String: () -> Void] = [:]
    /// Identifiers with a live session in this process
    /// (runner-owned or reconnected). Creating a second
    /// URLSession with the same background identifier makes
    /// BOTH delegates receive didFinishDownloadingTo for
    /// the same CFNetworkDownload tmp file: the first moves
    /// it into place, the second then fails opening it
    /// ("couldn't be opened because you don't have
    /// permission to view it") and the queue reports a
    /// 100% download as failed even though the file landed
    /// (真机 8.2GB). One session per identifier, ever.
    private static var liveIdentifiers: Set<String> = []
    private static let lock = NSLock()

    /// Claim the right to own the session for `identifier`.
    /// False when another session already owns it here.
    static func claimSession(identifier: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if liveIdentifiers.contains(identifier) {
            return false
        }
        liveIdentifiers.insert(identifier)
        return true
    }

    static func releaseSession(identifier: String) {
        lock.lock()
        liveIdentifiers.remove(identifier)
        lock.unlock()
    }

    /// Filename safe to land in Documents/Downloads:
    /// path separators and ':' would nest/invalidate
    /// the destination, a leading dot hides the file
    /// from the local list, and >255 UTF-8 bytes makes
    /// moveItem fail ENAMETOOLONG at 100% (long cloud
    /// release names hit all three). Extension kept.
    static func safeFileName(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
            .trimmingCharacters(
                in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        if cleaned.isEmpty { cleaned = "download" }
        let rawExt = (cleaned as NSString).pathExtension
        // A dot in a long release name can make the
        // "extension" hundreds of bytes; only a short
        // suffix is a real extension worth keeping.
        let ext = rawExt.utf8.count <= 16 ? rawExt : ""
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var base = ext.isEmpty
            ? cleaned
            : (cleaned as NSString)
                .deletingPathExtension
        if ext.isEmpty {
            base = base.replacingOccurrences(
                of: ".", with: "_")
        }
        let budget = 200 - suffix.utf8.count
        while base.utf8.count > budget, !base.isEmpty {
            base.removeLast()
        }
        if base.isEmpty { base = "download" }
        return base + suffix
    }

    /// Returns where the file actually landed (the
    /// landing fallback may uniquify / relocate);
    /// callers must not assume `destination`.
    @discardableResult
    static func download(
        request: URLRequest, to destination: URL,
        expectedSize: Int64,
        control: DownloadControl? = nil,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void
    ) async throws -> URL {
        let runner = DownloadRunner(
            request: request, destination: destination,
            expectedSize: expectedSize, control: control,
            progress: progress)
        return try await runner.run()
    }

    // MARK: Background relaunch

    /// App was relaunched by the system to deliver
    /// background download events: reconnect the session
    /// so its delegate moves finished files into place,
    /// and keep the completion handler for
    /// urlSessionDidFinishEvents.
    static func handleBackgroundEvents(
        identifier: String,
        completion: @escaping () -> Void) {
        lock.lock()
        backgroundCompletion[identifier] = completion
        lock.unlock()
        reconnect(identifier: identifier)
    }

    /// On normal launch, reconnect any persisted sessions
    /// (app killed while downloading) so finished files
    /// still land at their destination.
    static func reconnectPending() {
        for identifier in pending().keys {
            reconnect(identifier: identifier)
        }
    }

    private static func reconnect(identifier: String) {
        // reconnectPending() at launch and
        // handleBackgroundEvents() right after it both land
        // here; only the first may create the session.
        guard claimSession(identifier: identifier) else {
            return
        }
        guard let record = pending()[identifier],
              let destination = record["destination"]
                .map(resolvedDestination) else {
            releaseSession(identifier: identifier)
            return
        }
        let delegate = DownloadDelegate(
            identifier: identifier, destination: destination,
            expectedSize: Int64(record["expected"] ?? "") ?? 0,
            progress: { _ in })
        let config = URLSessionConfiguration
            .background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        let session = URLSession(configuration: config,
                                 delegate: delegate,
                                 delegateQueue: nil)
        delegate.session = session
        // Existing tasks deliver their events to the new
        // delegate; nothing to start here.
        session.getAllTasks { _ in }
    }

    /// Persist the destination relative to Documents when it
    /// lives there (every current caller: Documents/Downloads,
    /// the app sandbox — NOT a mounted folder). The absolute
    /// container path embeds the sandbox UUID, which changes
    /// on reinstall / sideload update; a background download
    /// reconnected after that tried to move its finished file
    /// into the OLD container and died with "no permission"
    /// at 100%, losing the file. Relative paths re-resolve
    /// against the current container on relaunch.
    static func registerPending(identifier: String,
                                destination: URL,
                                expectedSize: Int64) {
        lock.lock(); defer { lock.unlock() }
        var all = pendingLocked()
        all[identifier] = [
            "destination": storedDestination(destination),
            "expected": String(expectedSize),
        ]
        UserDefaults.standard.set(all, forKey: pendingKey)
    }

    private static var documentsDirectory: URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
    }

    private static func storedDestination(_ destination: URL) -> String {
        let path = destination.standardizedFileURL.path
        if let documents = documentsDirectory {
            let root = documents.standardizedFileURL.path
            if path.hasPrefix(root + "/") {
                return "relative:"
                    + String(path.dropFirst(root.count + 1))
            }
        }
        return path
    }

    /// Inverse of storedDestination. Also repairs legacy
    /// records that stored the absolute path: anything after
    /// "/Documents/" is re-rooted in the current container,
    /// so a stale-UUID path still lands in Downloads.
    private static func resolvedDestination(_ stored: String) -> URL {
        if stored.hasPrefix("relative:"),
           let documents = documentsDirectory {
            return documents.appendingPathComponent(
                String(stored.dropFirst("relative:".count)))
        }
        if let range = stored.range(of: "/Documents/"),
           let documents = documentsDirectory {
            return documents.appendingPathComponent(
                String(stored[range.upperBound...]))
        }
        return URL(fileURLWithPath: stored)
    }

    static func clearPending(identifier: String) {
        lock.lock(); defer { lock.unlock() }
        var all = pendingLocked()
        all[identifier] = nil
        UserDefaults.standard.set(all, forKey: pendingKey)
    }

    private static func pending()
        -> [String: [String: String]] {
        lock.lock(); defer { lock.unlock() }
        return pendingLocked()
    }

    private static func pendingLocked()
        -> [String: [String: String]] {
        UserDefaults.standard.dictionary(forKey: pendingKey)
            as? [String: [String: String]] ?? [:]
    }

    static func finishBackgroundEvents(identifier: String) {
        lock.lock()
        let completion = backgroundCompletion[identifier]
        backgroundCompletion[identifier] = nil
        lock.unlock()
        DispatchQueue.main.async { completion?() }
    }
}

/// One download's life: start (or resume from data),
/// pause into resume data, resume, cancel, finish.
/// Each attempt is its own background session so pause
/// can tear the session down cleanly.
private final class DownloadRunner: @unchecked Sendable {
    let request: URLRequest
    let destination: URL
    let expectedSize: Int64
    let control: DownloadControl?
    let progress: @Sendable (DownloadProgressInfo) -> Void
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var resumeData: Data?
    private var stateWaiter:
        CheckedContinuation<Void, Never>?

    init(request: URLRequest, destination: URL,
         expectedSize: Int64, control: DownloadControl?,
         progress: @escaping @Sendable (DownloadProgressInfo) -> Void) {
        self.request = request
        self.destination = destination
        self.expectedSize = expectedSize
        self.control = control
        self.progress = progress
    }

    func run() async throws -> URL {
        control?.register(
            onPause: { [weak self] in self?.pauseTask() },
            onResume: { [weak self] in self?.wake() },
            onCancel: { [weak self] in
                self?.task?.cancel()
                self?.wake()
            })
        while true {
            if control?.state == .cancelled {
                throw CancellationError()
            }
            if control?.state == .paused {
                await waitForStateChange()
                continue
            }
            do {
                return try await attempt()
            } catch {
                if control?.state == .cancelled {
                    throw CancellationError()
                }
                if control?.state == .paused {
                    // pauseTask cancelled the task keeping
                    // resume data; loop waits for resume.
                    continue
                }
                throw error
            }
        }
    }

    private func attempt() async throws -> URL {
        let identifier = "pb-dl-" + UUID().uuidString
        _ = CloudFileDownloader.claimSession(
            identifier: identifier)
        defer {
            CloudFileDownloader.releaseSession(
                identifier: identifier)
        }
        CloudFileDownloader.registerPending(
            identifier: identifier, destination: destination,
            expectedSize: expectedSize)
        let delegate = DownloadDelegate(
            identifier: identifier, destination: destination,
            expectedSize: expectedSize, progress: progress)
        let config = URLSessionConfiguration
            .background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let session = URLSession(configuration: config,
                                 delegate: delegate,
                                 delegateQueue: nil)
        delegate.session = session
        let task: URLSessionDownloadTask
        lock.lock()
        let data = resumeData
        resumeData = nil
        lock.unlock()
        if let data {
            task = session.downloadTask(withResumeData: data)
        } else {
            task = session.downloadTask(with: request)
        }
        lock.lock()
        self.session = session
        self.task = task
        lock.unlock()
        defer {
            session.finishTasksAndInvalidate()
            lock.lock()
            if self.task === task { self.task = nil }
            if self.session === session { self.session = nil }
            lock.unlock()
        }
        do {
            return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<URL, Error>) in
                delegate.continuation = cont
                task.resume()
                // Pause/delete tapped between register and
                // task creation must not be lost.
                if control?.state == .paused { pauseTask() }
                if control?.state == .cancelled { task.cancel() }
            }
            } onCancel: {
                task.cancel()
            }
        } catch {
            // Paused/cancelled attempts leave no live
            // background session behind to reconnect.
            if control?.state != .running {
                CloudFileDownloader.clearPending(
                    identifier: identifier)
            }
            throw error
        }
    }

    private func pauseTask() {
        lock.lock()
        let current = task
        lock.unlock()
        guard let current else { return }
        current.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            if let data { self.resumeData = data }
            self.lock.unlock()
        })
    }

    private func waitForStateChange() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if control?.state != .paused {
                lock.unlock()
                cont.resume()
                return
            }
            stateWaiter = cont
            lock.unlock()
        }
    }

    private func wake() {
        lock.lock()
        let waiter = stateWaiter
        stateWaiter = nil
        lock.unlock()
        waiter?.resume()
    }
}

/// Landing a finished CFNetworkDownload tmp file (真机:
/// 下载 100% 后移动到 Downloads 无权限失败、文件丢失).
/// Downloads is the sandbox Documents/Downloads, so no
/// bookmark is normally needed — but the old code swallowed
/// createDirectory/removeItem errors with try? and then let
/// moveItem fail raw (English error, tmp deleted by the
/// system when the delegate returns). Failure modes seen /
/// possible: stale absolute container path after reinstall
/// (fixed in registerPending), a same-named folder sitting
/// at the destination, a plain file blocking the Downloads
/// directory, destination parent not writable, device
/// locked / file-protection. This helper re-activates any
/// security scope on the destination, ensures the parent
/// directory exists and is writable, never deletes a
/// folder to make room, falls back move -> copy, and if the
/// intended destination still refuses, lands the file in
/// app-internal storage (Documents/Downloads re-resolved
/// fresh, then Application Support) so a 100% download is
/// never lost. Returns where the file actually landed.
enum DownloadLanding {
    /// Serializes landing across delegates: if two ever
    /// race for the same tmp file, the second runs after
    /// the first and sees the file already at destination
    /// instead of failing to open the moved tmp.
    private static let landLock = NSLock()

    static func land(tmp: URL, destination: URL,
                     expectedSize: Int64 = 0) throws -> URL {
        landLock.lock()
        defer { landLock.unlock() }
        let tmpSize = (try? FileManager.default
            .attributesOfItem(atPath: tmp.path))?[.size]
            as? NSNumber
        AppLog.log(
            "download landing start: "
            + "dest=\(destination.path) "
            + "tmpSize=\(tmpSize?.int64Value ?? -1) "
            + "expected=\(expectedSize) "
            + "tmpReadable="
            + "\(FileManager.default.isReadableFile(atPath: tmp.path))",
            category: "download")
        // Another delegate already landed this download:
        // tmp is gone/unreadable but the destination holds
        // the full file. That is success, not permission
        // failure.
        if !FileManager.default.isReadableFile(
            atPath: tmp.path),
           let landed = alreadyLanded(
               destination: destination,
               expectedSize: expectedSize) {
            return landed
        }
        // Re-activate security scope in case the destination
        // is (or becomes) a mounted/bookmarked folder; for
        // sandbox paths this returns false and is a no-op.
        let parent = destination.deletingLastPathComponent()
        let scopedParent = parent
            .startAccessingSecurityScopedResource()
        let scopedDest = destination
            .startAccessingSecurityScopedResource()
        defer {
            if scopedDest {
                destination.stopAccessingSecurityScopedResource()
            }
            if scopedParent {
                parent.stopAccessingSecurityScopedResource()
            }
        }
        do {
            return try land(tmp: tmp, at: destination)
        } catch let primaryError {
            // Intended destination refused: keep the file.
            // First a fresh name in the same folder (covers a
            // locked/protected same-name file), then app-
            // internal storage re-resolved from scratch.
            let ext = destination.pathExtension
            let shortName = "download-"
                + "\(Int(Date().timeIntervalSince1970))"
                + (ext.isEmpty ? "" : ".\(ext)")
            // Short ASCII name in the SAME folder
            // first: if the wall was the long/special
            // filename (513), the file stays visible
            // in the local list instead of hiding in
            // Caches where the system may purge it.
            var candidates = [uniqueURL(for: destination),
                              parent.appendingPathComponent(
                                shortName)]
            candidates += fallbackDirectories(
                excluding: parent).map {
                $0.appendingPathComponent(
                    destination.lastPathComponent)
            }
            // 1.8.170: all same-name candidates failed
            // 513 on device. Last resort: short ASCII
            // name in Caches (bypasses long/special
            // filename + protection-class walls); the
            // queue row keeps the display name.
            if let caches = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask).first {
                candidates.append(caches
                    .appendingPathComponent(
                        "PlayBoxDownloads",
                        isDirectory: true)
                    .appendingPathComponent(shortName))
            }
            // Only when tmp is gone (twin delegate
            // moved it) may a non-empty destination
            // count as landed. With tmp still readable
            // that check would report a pre-existing
            // old/partial file as this download and
            // discard the real tmp.
            if !FileManager.default.isReadableFile(
                atPath: tmp.path),
               let landed = alreadyLanded(
                destination: destination,
                expectedSize: expectedSize) {
                return landed
            }
            for target in candidates {
                do {
                    let landed = try land(tmp: tmp, at: target)
                    AppLog.log(
                        "download landing fell back: "
                        + "\(destination.lastPathComponent) -> "
                        + "\(landed.path) "
                        + "(\(primaryError.localizedDescription))",
                        category: "download", level: .warning)
                    return landed
                } catch {
                    let nsError = error as NSError
                    AppLog.log(
                        "download landing candidate failed: "
                        + "target=\(target.path) "
                        + "error=\(nsError.domain)"
                        + "#\(nsError.code) "
                        + nsError.localizedDescription,
                        category: "download",
                        level: .warning)
                }
            }
            let primary = primaryError as NSError
            AppLog.log(
                "download landing exhausted: "
                + "dest=\(destination.path) "
                + "tmp=\(tmp.path) "
                + "error=\(primary.domain)#\(primary.code)",
                category: "download", level: .warning)
            throw NSError(
                domain: "CloudFileDownloader", code: -2,
                userInfo: [NSLocalizedDescriptionKey:
                    "下载已完成，但保存文件失败："
                    + "无法写入下载文件夹"
                    + "（\(primary.domain) \(primary.code)："
                    + "\(primary.localizedDescription)）。"
                    + "请检查存储空间后重新下载"])
        }
    }

    /// Destination (or a uniquified sibling from an earlier
    /// fallback landing) already holds the complete file.
    private static func alreadyLanded(
        destination: URL, expectedSize: Int64) -> URL? {
        let fm = FileManager.default
        var candidates = [destination]
        let dir = destination.deletingLastPathComponent()
        let base = destination.deletingPathExtension()
            .lastPathComponent
        let ext = destination.pathExtension
        for n in 1...3 {
            candidates.append(dir.appendingPathComponent(
                ext.isEmpty ? "\(base)-\(n)"
                    : "\(base)-\(n).\(ext)"))
        }
        // Twin delegate may have landed at a fallback
        // (short name / Caches / support) while this
        // delegate sees tmpReadable=false: search
        // those dirs for a same-size recent file.
        if expectedSize > 0 {
            var dirs = [dir]
            dirs += fallbackDirectories(excluding: dir)
            if let caches = fm.urls(
                for: .cachesDirectory,
                in: .userDomainMask).first {
                dirs.append(caches.appendingPathComponent(
                    "PlayBoxDownloads", isDirectory: true))
            }
            for d in dirs {
                let names = (try? fm.contentsOfDirectory(
                    atPath: d.path)) ?? []
                for name in names {
                    let c = d.appendingPathComponent(name)
                    guard let a = try? fm
                        .attributesOfItem(atPath: c.path),
                        (a[.size] as? NSNumber)?
                            .int64Value == expectedSize,
                        let mod = a[.modificationDate]
                            as? Date,
                        Date().timeIntervalSince(mod) < 600
                    else { continue }
                    AppLog.log(
                        "download already landed fallback: "
                        + c.path, category: "download",
                        level: .warning)
                    return c
                }
            }
        }
        for candidate in candidates {
            guard let attrs = try? fm.attributesOfItem(
                atPath: candidate.path),
                  let size = attrs[.size] as? NSNumber
            else { continue }
            // Tmp already moved by the twin delegate:
            // a non-empty destination is the landed
            // file even if cloud-reported expectedSize
            // differs (jpg size mismatch made every
            // candidate retry against a gone tmp -> 513).
            if size.int64Value > 0 {
                AppLog.log(
                    "download already landed (twin?): "
                    + "\(candidate.path) "
                    + "size=\(size.int64Value) "
                    + "expected=\(expectedSize)",
                    category: "download",
                    level: .warning)
                return candidate
            }
        }
        return nil
    }

    private static func fallbackDirectories(
        excluding parent: URL) -> [URL] {
        let fm = FileManager.default
        var dirs: [URL] = []
        if let documents = fm.urls(
            for: .documentDirectory,
            in: .userDomainMask).first {
            dirs.append(documents.appendingPathComponent(
                "Downloads", isDirectory: true))
        }
        if let support = fm.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first {
            dirs.append(support.appendingPathComponent(
                "Downloads", isDirectory: true))
        }
        dirs.append(fm.temporaryDirectory
            .appendingPathComponent(
                "PlayBoxDownloads", isDirectory: true))
        let excluded = parent.standardizedFileURL.path
        return dirs.filter {
            $0.standardizedFileURL.path != excluded
        }
    }

    private static func land(tmp: URL, at destination: URL)
        throws -> URL {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try ensureWritableDirectory(parent)
        var target = destination
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: target.path,
                         isDirectory: &isDir) {
            if isDir.boolValue {
                // A folder (e.g. torrent payload) owns the
                // name: never delete it, land beside it.
                target = uniqueURL(for: destination)
            } else if (try? fm.removeItem(at: target)) == nil {
                target = uniqueURL(for: destination)
            }
        }
        do {
            try fm.moveItem(at: tmp, to: target)
        } catch {
            // Move can refuse across volumes / protection
            // classes where a copy still works. The tmp file
            // only lives until the delegate returns, so copy
            // synchronously here. Chunked stream copy is the
            // last resort (8GB files must not load into RAM);
            // it also stamps a protection class the app can
            // read while the device is locked after first
            // unlock, so playback never hits permission walls.
            // Any target existing now is a partial
            // left by the failed move (a pre-existing
            // file was removed/uniquified above);
            // copyItem/streamCopy both refuse an
            // existing target (513) and a leftover
            // partial could later pass alreadyLanded.
            try? fm.removeItem(at: target)
            do {
                try fm.copyItem(at: tmp, to: target)
            } catch {
                try? fm.removeItem(at: target)
                try streamCopy(from: tmp, to: target)
            }
            try? fm.removeItem(at: tmp)
        }
        try? fm.setAttributes(
            [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication],
            ofItemAtPath: target.path)
        return target
    }

    private static func streamCopy(from tmp: URL,
                                   to target: URL) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: target.path,
                            contents: nil) else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey:
                    "无法创建目标文件"])
        }
        do {
            let reader = try FileHandle(forReadingFrom: tmp)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: target)
            defer { try? writer.close() }
            while true {
                let chunk = try reader.read(
                    upToCount: 8 * 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try writer.write(contentsOf: chunk)
            }
            try writer.synchronize()
        } catch {
            // Never leave a partial/empty file that
            // alreadyLanded could mistake for success.
            try? fm.removeItem(at: target)
            throw error
        }
    }

    private static func ensureWritableDirectory(_ dir: URL)
        throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir.path,
                         isDirectory: &isDir),
           !isDir.boolValue {
            // A plain file blocks the directory (copied in
            // via Files app, half-finished payload…): move
            // it aside, preserving it, then create the dir.
            let aside = dir.deletingLastPathComponent()
                .appendingPathComponent(
                    dir.lastPathComponent + "-冲突文件-"
                    + "\(Int(Date().timeIntervalSince1970))")
            try fm.moveItem(at: dir, to: aside)
            AppLog.log(
                "download dir blocked by file, moved aside: "
                + aside.lastPathComponent,
                category: "download", level: .warning)
        }
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        guard fm.isWritableFile(atPath: dir.path) else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey:
                    "下载文件夹不可写"])
        }
    }

    private static func uniqueURL(for url: URL) -> URL {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension()
            .lastPathComponent
        let ext = url.pathExtension
        for n in 1...999 {
            let name = ext.isEmpty
                ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return dir.appendingPathComponent(
            "\(base)-\(UUID().uuidString.prefix(8))"
            + (ext.isEmpty ? "" : ".\(ext)"))
    }
}

private final class DownloadDelegate: NSObject,
    URLSessionDownloadDelegate, @unchecked Sendable {
    let identifier: String
    let destination: URL
    let expectedSize: Int64
    let progress: @Sendable (DownloadProgressInfo) -> Void
    var continuation: CheckedContinuation<URL, Error>?
    weak var session: URLSession?
    private var finished = false
    private let lock = NSLock()

    init(identifier: String, destination: URL,
         expectedSize: Int64,
         progress: @escaping @Sendable (DownloadProgressInfo) -> Void) {
        self.identifier = identifier
        self.destination = destination
        self.expectedSize = expectedSize
        self.progress = progress
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let total = expectedSize > 0 ? expectedSize
            : max(totalBytesExpectedToWrite, 0)
        progress(DownloadProgressInfo(
            downloadedBytes: totalBytesWritten,
            totalBytes: total))
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response
            as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            AppLog.log(
                "download HTTP \(http.statusCode): "
                + "dest=\(destination.path)",
                category: "download", level: .warning)
            CloudFileDownloader.clearPending(
                identifier: identifier)
            finish(.failure(NSError(
                domain: "CloudFileDownloader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "下载失败：HTTP \(http.statusCode)（直链可能已过期）"])))
            return
        }
        do {
            // Synchronous landing (with internal-storage
            // fallback) before returning: the system deletes
            // the CFNetworkDownload tmp file afterwards.
            let landed = try DownloadLanding.land(
                tmp: location, destination: destination,
                expectedSize: expectedSize)
            if landed.standardizedFileURL
                != destination.standardizedFileURL {
                AppLog.log(
                    "download landed at fallback path: "
                    + landed.lastPathComponent,
                    category: "download", level: .warning)
            }
            CloudFileDownloader.clearPending(
                identifier: identifier)
            progress(DownloadProgressInfo(
                downloadedBytes: max(expectedSize, 0),
                totalBytes: max(expectedSize, 0)))
            let landedSize = (try? FileManager.default
                .attributesOfItem(
                    atPath: landed.path))?[.size]
                as? NSNumber
            AppLog.log(
                "download landed: \(landed.path) "
                + "size=\(landedSize?.int64Value ?? -1) "
                + "expected=\(expectedSize)",
                category: "download")
            finish(.success(landed))
        } catch {
            let nsError = error as NSError
            AppLog.log(
                "download landing failed: "
                + "dest=\(destination.path) "
                + "tmp=\(location.path) "
                + "error=\(nsError.domain)#\(nsError.code) "
                + nsError.localizedDescription,
                category: "download", level: .warning)
            CloudFileDownloader.clearPending(
                identifier: identifier)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }
        // Pause/cancel keep the pending record only while
        // paused (resume data lives in the runner); a real
        // failure clears it so relaunch does not reconnect
        // a dead session forever.
        let nsError = error as NSError
        if nsError.code != NSURLErrorCancelled {
            AppLog.log(
                "download failed: dest=\(destination.path) "
                + "error=\(nsError.domain)#\(nsError.code) "
                + nsError.localizedDescription,
                category: "download", level: .warning)
            CloudFileDownloader.clearPending(
                identifier: identifier)
        }
        finish(.failure(Self.chineseError(error)))
    }

    func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession) {
        CloudFileDownloader.finishBackgroundEvents(
            identifier: identifier)
        CloudFileDownloader.releaseSession(
            identifier: identifier)
        session.finishTasksAndInvalidate()
    }

    /// Raw URLSession errors are English ("The operation
    /// couldn't be completed…"); the toast shows
    /// localizedDescription verbatim, so map the common
    /// codes to Chinese here.
    static func chineseError(_ error: Error) -> Error {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else {
            return error
        }
        let message: String
        switch nsError.code {
        case NSURLErrorCancelled:
            return CancellationError()
        case NSURLErrorTimedOut:
            message = "下载超时，请检查网络后重试"
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost:
            message = "网络连接已断开，请检查网络后重试"
        case NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed:
            message = "无法连接下载服务器，直链可能已过期"
        case NSURLErrorSecureConnectionFailed:
            message = "安全连接失败，请稍后重试"
        default:
            message = "下载失败（错误码 \(nsError.code)），请重试"
        }
        return NSError(
            domain: "CloudFileDownloader",
            code: nsError.code,
            userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}
