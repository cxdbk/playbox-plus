import Foundation
#if canImport(UIKit)
import UIKit
#endif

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
/// 1.8.241: FOREGROUND (.default) URLSession again, as in
/// the pre-1.8.72 builds that downloaded fine. The 1.8.72
/// background session hands the finished file over from
/// nsurlsessiond: tmp lives OUTSIDE the sandbox
/// (/var/mobile/Library/Caches/com.apple.nsurlsessiond/
/// Downloads/*/CFNetworkDownload_*.tmp) and on device this
/// process could not even stat/read it (tmpReadable=false,
/// tmpSize=-1, every move/copy/stream NSCocoa 513 EPERM),
/// so downloads died at 100% no matter how landing was
/// hardened (staging first-move, dir repair, fallbacks).
/// A .default session downloads in-process: tmp is inside
/// the app container and moveItem into staging/Downloads
/// is an ordinary same-sandbox rename. Progress, cancel
/// and pause/resume (cancel(byProducingResumeData:) +
/// downloadTask(withResumeData:)) are unchanged. Trade-off:
/// no daemon continuation if the app is killed; a
/// beginBackgroundTask grace assertion covers short
/// backgrounding, and suspension simply pauses the
/// transfer until foreground. Background-session code
/// below is LEGACY-ONLY: reconnecting downloads started
/// by <=1.8.240 so their files can still land / their
/// pending records get pruned. New downloads never create
/// a background session or a pending record.
enum CloudFileDownloader {
    /// Configuration for every NEW download. Internal
    /// (not private) so tests can pin that it is a
    /// foreground configuration: identifier must stay
    /// nil — a background identifier is exactly the
    /// 513 regression.
    static func makeForegroundConfiguration()
        -> URLSessionConfiguration {
        .default
    }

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
    /// 云解析异常后缀自动重命名 (2026-12-31):
    /// "movie.mp4ltx" / "movie.mp4.ltx" /
    /// "movie.mp4_ltx" -> "movie.mp4" so the
    /// landed file lists and plays on tap.
    /// Normal names untouched: a real media
    /// extension at the very end, or a second
    /// known extension (.srt/.mkv...), stays.
    static func normalizedMediaFileName(
        _ name: String
    ) -> String {
        let media = ["mp4", "mkv", "mov", "m4v",
                     "avi", "ts", "webm", "flv",
                     "wmv", "mpg", "mpeg", "rmvb",
                     "mp3", "m4a", "flac", "aac",
                     "ogg", "wav"]
        let knownTail = Set(media + [
            "srt", "ass", "vtt", "jpg", "png",
            "nfo", "txt", "torrent", "part",
            "download", "tmp", "crdownload"])
        let lower = name.lowercased()
        for ext in media {
            let marker = "." + ext
            guard let range = lower.range(
                of: marker) else { continue }
            let tail = String(
                lower[range.upperBound...])
            if tail.isEmpty { return name }
            let tailCore = tail.trimmingCharacters(
                in: CharacterSet(
                    charactersIn: "._- "))
            if tailCore.isEmpty
                || knownTail.contains(tailCore) {
                return name
            }
            // Junk glued after the media extension
            // (ltx etc.): cut it off. Word-like tail
            // (letters/digits, incl. CJK) with no dot
            // of its own: a legit dotted release name
            // whose real extension comes later
            // ("movie.mp4.1080p.mkv") has dots in the
            // tail and stays untouched, as does a
            // tail that is itself a known extension
            // (handled above).
            let tailHasDot = tail.dropFirst()
                .contains(".")
            if !tailHasDot,
               tailCore.count <= 16,
               tailCore.allSatisfy({
                   $0.isLetter || $0.isNumber
               }) {
                return String(
                    name[..<range.upperBound])
            }
            return name
        }
        return name
    }

    static func safeFileName(_ name: String) -> String {
        var cleaned = normalizedMediaFileName(name)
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
        // Pre-flight the destination folder BEFORE the
        // transfer: a Downloads directory that exists
        // but is not writable (protection class, stale
        // permissions from a re-sign/container move)
        // used to be discovered only at 100%, when the
        // CFNetworkDownload tmp file's lifetime is
        // already ending. Probe + repair it now; if it
        // still refuses, the transfer proceeds anyway
        // and landing fallbacks keep the file.
        let parent = destination
            .deletingLastPathComponent()
        DownloadLanding.prepareStagingDirectory()
        if !DownloadLanding
            .prepareDestinationDirectory(parent) {
            AppLog.log(
                "download destination not writable "
                + "pre-flight: \(parent.path) "
                + "(landing fallback will be used)",
                category: "download", level: .warning)
        }
        let runner = DownloadRunner(
            request: request, destination: destination,
            expectedSize: expectedSize, control: control,
            progress: progress)
        return try await runner.run()
    }

    // MARK: Legacy background relaunch (<=1.8.240 only)

    /// App was relaunched by the system to deliver
    /// background download events for a download started
    /// by an old build: reconnect the session so its
    /// delegate moves finished files into place, and keep
    /// the completion handler for
    /// urlSessionDidFinishEvents. New downloads are
    /// foreground and never reach here.
    static func handleBackgroundEvents(
        identifier: String,
        completion: @escaping () -> Void) {
        lock.lock()
        backgroundCompletion[identifier] = completion
        lock.unlock()
        reconnect(identifier: identifier,
                  pruneIfEmpty: false)
    }

    /// On normal launch, reconnect any persisted legacy
    /// sessions so finished files still land at their
    /// destination; records whose session has no tasks
    /// left (cancelled / already delivered) are pruned
    /// instead of reconnecting forever.
    static func reconnectPending() {
        for identifier in pending().keys {
            reconnect(identifier: identifier,
                      pruneIfEmpty: true)
        }
    }

    private static func reconnect(identifier: String,
                                  pruneIfEmpty: Bool) {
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
            isLegacyBackground: true,
            progress: { _ in })
        // Background relaunch: staging must exist
        // before any didFinishDownloadingTo fires.
        DownloadLanding.prepareStagingDirectory()
        // LEGACY ONLY: the one remaining background
        // configuration, to reconnect a session an old
        // build created. Never use for new downloads.
        let config = URLSessionConfiguration
            .background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let session = URLSession(configuration: config,
                                 delegate: delegate,
                                 delegateQueue: nil)
        delegate.session = session
        // Existing tasks deliver their events to the new
        // delegate; nothing to start here. On a plain
        // launch reconnect, a session with no tasks left
        // will never deliver anything: prune its pending
        // record and release the identifier.
        session.getAllTasks { tasks in
            guard pruneIfEmpty, tasks.isEmpty else {
                return
            }
            AppLog.log(
                "legacy background download pruned "
                + "(no tasks): \(identifier)",
                category: "download", level: .warning)
            clearPending(identifier: identifier)
            releaseSession(identifier: identifier)
            session.finishTasksAndInvalidate()
        }
    }

    private static var documentsDirectory: URL? {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first
    }

    /// Resolve a legacy pending record's destination:
    /// "relative:" records re-root in the current
    /// container, and records that stored the absolute
    /// path are repaired — anything after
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
/// Each attempt is its own FOREGROUND (.default)
/// session so pause can tear the session down cleanly
/// and the finished tmp file stays inside the sandbox
/// (see CloudFileDownloader: background-session tmp
/// was unreadable on device, 513 EPERM at 100%).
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
    /// True between pauseTask's cancel and its
    /// resume-data callback. run() must not start the
    /// next attempt before the callback lands, or a
    /// fast resume tap restarts from byte 0.
    private var expectingResumeData = false
    private var resumeDataWaiter:
        CheckedContinuation<Void, Never>?
    private var resumeDataWaitGeneration = 0
    /// Task pauseTask already cancelled: a second
    /// pause for the same task (register replay +
    /// attempt check) must not produce a second
    /// resume-data callback racing the next attempt.
    private var pauseRequestedFor: URLSessionDownloadTask?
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
                await waitForResumeData()
                if control?.state == .paused {
                    await waitForStateChange()
                }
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
        // Foreground session: no background identifier,
        // no pending record, no claim — tmp lands in
        // the app container where moveItem works.
        // Identifier is only a log/delegate tag now.
        let identifier = "pb-dl-" + UUID().uuidString
        let delegate = DownloadDelegate(
            identifier: identifier, destination: destination,
            expectedSize: expectedSize,
            isLegacyBackground: false,
            progress: progress)
        let session = URLSession(
            configuration: CloudFileDownloader
                .makeForegroundConfiguration(),
            delegate: delegate, delegateQueue: nil)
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
        // Short backgrounding (switch app / lock screen
        // near the end) gets a grace assertion instead
        // of instant suspension; expiry does not cancel
        // the task — suspension pauses it and foreground
        // resumes it. App kill still loses the transfer
        // (the background-session trade-off, see above).
        let grace = await DownloadBackgroundGrace.begin(
            name: "PlayBoxDownload")
        AppLog.log(
            "download foreground session start: "
            + "dest=\(destination.path) "
            + "expected=\(expectedSize) "
            + "resumed=\(data != nil)",
            category: "download")
        defer {
            grace.end()
            session.finishTasksAndInvalidate()
            lock.lock()
            if self.task === task { self.task = nil }
            if self.session === session { self.session = nil }
            lock.unlock()
        }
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
    }

    private func pauseTask() {
        lock.lock()
        let current = task
        if let current, pauseRequestedFor !== current {
            pauseRequestedFor = current
            expectingResumeData = true
        } else {
            lock.unlock()
            return
        }
        lock.unlock()
        guard let current else { return }
        current.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            if let data { self.resumeData = data }
            self.expectingResumeData = false
            let waiter = self.resumeDataWaiter
            self.resumeDataWaiter = nil
            self.lock.unlock()
            waiter?.resume()
        })
    }

    /// Wait until the pause callback has delivered
    /// (or failed to deliver) resume data, so the next
    /// attempt resumes from the paused offset instead
    /// of restarting. Cancel wakes this via wake().
    private func waitForResumeData() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if !expectingResumeData {
                lock.unlock()
                cont.resume()
                return
            }
            resumeDataWaiter = cont
            resumeDataWaitGeneration += 1
            let generation = resumeDataWaitGeneration
            lock.unlock()
            // The callback normally lands in
            // milliseconds; never hang the queue if a
            // finished task swallows it.
            DispatchQueue.global().asyncAfter(
                deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                guard self.resumeDataWaitGeneration
                        == generation,
                      let waiter = self.resumeDataWaiter
                else {
                    self.lock.unlock()
                    return
                }
                self.resumeDataWaiter = nil
                self.expectingResumeData = false
                self.lock.unlock()
                waiter.resume()
            }
        }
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
        // Cancel while waiting for resume data must
        // not hang the loop; resume alone must not
        // skip the wait (data not landed yet), so only
        // the cancelled state releases that waiter.
        var dataWaiter: CheckedContinuation<Void, Never>?
        if control?.state == .cancelled {
            dataWaiter = resumeDataWaiter
            resumeDataWaiter = nil
        }
        lock.unlock()
        waiter?.resume()
        dataWaiter?.resume()
    }
}

/// beginBackgroundTask grace for a foreground
/// download: switching apps / locking the screen
/// near the end gets the system's short assertion
/// window to finish + land instead of instant
/// suspension. Expiry only ends the assertion (the
/// task is NOT cancelled; suspension pauses it and
/// foreground resumes it). No-op without UIKit.
final class DownloadBackgroundGrace: @unchecked Sendable {
    private let lock = NSLock()
    #if canImport(UIKit)
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    static func begin(name: String) async
        -> DownloadBackgroundGrace {
        let grace = DownloadBackgroundGrace()
        #if canImport(UIKit)
        await MainActor.run {
            grace.lock.lock()
            grace.taskID = UIApplication.shared
                .beginBackgroundTask(withName: name) {
                    grace.end()
                }
            grace.lock.unlock()
        }
        #endif
        return grace
    }

    func end() {
        #if canImport(UIKit)
        lock.lock()
        let id = taskID
        taskID = .invalid
        lock.unlock()
        guard id != .invalid else { return }
        // The expiration handler runs on the main
        // queue and must end the task before it
        // returns; only hop queues off-main.
        if Thread.isMainThread {
            UIApplication.shared.endBackgroundTask(id)
        } else {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        #endif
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
/// (legacy records re-rooted
/// in resolvedDestination), a same-named folder sitting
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
    /// Serialises prepare/repair: a pre-flight probe
    /// and a landing repair must not rename the same
    /// directory under each other. Lock order is
    /// landLock -> dirLock, never the reverse
    /// (prepare never lands).
    private static let dirLock = NSLock()

    /// Pre-built staging directory (Application
    /// Support/PlayBoxStaging, same volume as
    /// Documents/Downloads so the final rename is
    /// instant). Created + protection-relaxed at
    /// launch and before every transfer
    /// (prepareStagingDirectory), NEVER inside
    /// didFinishDownloadingTo: the daemon tmp file
    /// is only accessible during that callback, and
    /// 1.8.239 still landed 513 with createDirectory
    /// / existence checks / destination-name races
    /// running before the move.
    static var stagingDirectory: URL {
        let fm = FileManager.default
        let root = fm.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask).first
            ?? fm.temporaryDirectory
        return root.appendingPathComponent(
            "PlayBoxStaging", isDirectory: true)
    }

    /// Launch / pre-transfer: create the staging
    /// directory, relax its protection class to
    /// completeUntilFirstUserAuthentication (a
    /// background download finishing on a locked
    /// device must still move into it), and probe
    /// real writability with repair. Returns
    /// writability; landing fallbacks remain.
    @discardableResult
    static func prepareStagingDirectory(
        _ dir: URL = stagingDirectory) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication])
        try? fm.setAttributes(
            [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path)
        return prepareDestinationDirectory(dir)
    }

    /// Outcome of the first move in
    /// didFinishDownloadingTo. On failure the
    /// caller logs firstMoveError (with underlying
    /// errno) AFTER the attempt and falls back to
    /// land() on the daemon tmp, still inside the
    /// callback.
    struct StageResult {
        var staged: URL?
        var firstMoveError: Error?
    }

    /// FIRST action in didFinishDownloadingTo —
    /// before HTTP-status handling, any lock, log
    /// write, stat, existence check or directory
    /// creation: one moveItem of the daemon tmp
    /// into the pre-built staging directory under
    /// a unique UUID name (no name race, no
    /// destination-folder wall, no probe). Verify /
    /// rename / logging all run afterwards on the
    /// staged sandbox file, whose lifetime is ours.
    static func stageSynchronously(
        tmp: URL, destination: URL,
        stagingDirectory: URL = stagingDirectory)
        -> StageResult {
        let ext = destination.pathExtension
        let name = "stage-" + UUID().uuidString
            + (ext.isEmpty ? "" : ".\(ext)")
        let target = stagingDirectory
            .appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(
                at: tmp, to: target)
            return StageResult(
                staged: target, firstMoveError: nil)
        } catch {
            return StageResult(
                staged: nil, firstMoveError: error)
        }
    }

    static func land(tmp: URL, destination: URL,
                     expectedSize: Int64 = 0) throws -> URL {
        landLock.lock()
        defer { landLock.unlock() }
        let tmpSize = (try? FileManager.default
            .attributesOfItem(atPath: tmp.path))?[.size]
            as? NSNumber
        // Diagnostics that distinguish the 513 causes
        // the old log could not: tmp/destination
        // protection class, whether protected data is
        // available (device locked since reboot vs
        // unlocked once), and free space. Without
        // these every device failure looked identical.
        let parentDir = destination
            .deletingLastPathComponent()
        let freeBytes = (try? parentDir.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        AppLog.log(
            "download landing start: "
            + "dest=\(destination.path) "
            + "tmp=\(tmp.path) "
            + "tmpSize=\(tmpSize?.int64Value ?? -1) "
            + "expected=\(expectedSize) "
            + "tmpReadable="
            + "\(FileManager.default.isReadableFile(atPath: tmp.path)) "
            + "tmpProtection=\(protectionClass(of: tmp)) "
            + "dirProtection=\(protectionClass(of: parentDir)) "
            + "protectedData=\(protectedDataAvailable) "
            + "freeBytes=\(freeBytes ?? -1)",
            category: "download")
        // The CFNetworkDownload tmp file can carry a
        // stricter protection class than the app's own
        // files; moving it preserves that class, and a
        // Complete-class file cannot be moved/read
        // while the device is locked (background
        // download finishing on a locked phone ->
        // 513 at 100%). Relax it to the class the
        // landed file gets anyway, best effort.
        try? FileManager.default.setAttributes(
            [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication],
            ofItemAtPath: tmp.path)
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
            // Permission wall (513) at the intended
            // destination: the Downloads directory
            // itself may be the broken part (stale
            // permissions / protection class surviving
            // re-signs). The candidate list below never
            // fixed the directory, so every download
            // hit the same wall and the file hid in
            // Caches. Repair the directory (rename
            // aside, recreate, move contents back) and
            // retry the real destination once. Only on
            // 513: other failures (disk full mid-copy)
            // must not re-run an expensive copy.
            if ((primaryError as NSError).code
                == NSFileWriteNoPermissionError
                || !FileManager.default
                    .isWritableFile(atPath: parent.path)),
               FileManager.default.isReadableFile(
                atPath: tmp.path),
               prepareDestinationDirectory(parent) {
                do {
                    let landed = try land(
                        tmp: tmp, at: destination)
                    AppLog.log(
                        "download landing recovered after "
                        + "directory repair: "
                        + landed.path,
                        category: "download",
                        level: .warning)
                    return landed
                } catch {
                    AppLog.log(
                        "download landing retry after "
                        + "repair failed: "
                        + errorDescription(error),
                        category: "download",
                        level: .warning)
                }
            }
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
            // Short name in the container tmp dir next:
            // it is the least protection-walled writable
            // place in the sandbox (a locked-device
            // background finish can still land there),
            // ahead of Application Support/Caches which
            // share Documents' protection behaviour.
            candidates.append(
                FileManager.default.temporaryDirectory
                    .appendingPathComponent(
                        "PlayBoxDownloads",
                        isDirectory: true)
                    .appendingPathComponent(shortName))
            candidates += fallbackDirectories(
                excluding: parent).map {
                $0.appendingPathComponent(
                    destination.lastPathComponent)
            }
            // Last resort: short ASCII name in Caches
            // (bypasses long/special filename walls);
            // the queue row keeps the display name.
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
                    AppLog.log(
                        "download landing candidate failed: "
                        + "target=\(target.path) "
                        + "error="
                        + errorDescription(error),
                        category: "download",
                        level: .warning)
                }
            }
            let primary = primaryError as NSError
            AppLog.log(
                "download landing exhausted: "
                + "dest=\(destination.path) "
                + "tmp=\(tmp.path) "
                + "error="
                + errorDescription(primaryError),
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
            dirs.append(fm.temporaryDirectory
                .appendingPathComponent(
                    "PlayBoxDownloads", isDirectory: true))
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
        // Container tmp is a landing candidate in its
        // own right (short name, earlier in the list),
        // not a same-name fallback here.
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
        // Size the landed file must match. A copy that
        // silently truncated (disk pressure, interrupted
        // stream) used to count as landed and the tmp
        // source was then deleted — a corrupt "complete"
        // download. Verify before the tmp is dropped;
        // mismatch throws so the next candidate runs
        // while the source still exists.
        let tmpSize = (try? fm.attributesOfItem(
            atPath: tmp.path))?[.size] as? NSNumber
        func verifyLanded(_ target: URL) throws {
            guard let expected = tmpSize?.int64Value,
                  expected > 0 else { return }
            let landed = (try? fm.attributesOfItem(
                atPath: target.path))?[.size] as? NSNumber
            guard landed?.int64Value == expected else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteUnknownError,
                    userInfo: [NSLocalizedDescriptionKey:
                        "保存的文件大小不完整"
                        + "（\(landed?.int64Value ?? -1)"
                        + "/\(expected)）"])
            }
        }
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
            try verifyLanded(target)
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
                try verifyLanded(target)
            } catch {
                try? fm.removeItem(at: target)
                try streamCopy(from: tmp, to: target)
                try verifyLanded(target)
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
        // Keep the directory itself at the protection
        // class background downloads can write after
        // first unlock; a Complete-class Downloads
        // (created/restored under a stricter class)
        // refuses every landing while the phone is
        // locked, with isWritableFile still true.
        try? fm.setAttributes(
            [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path)
        guard fm.isWritableFile(atPath: dir.path),
              probeWritable(dir) else {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey:
                    "下载文件夹不可写"])
        }
    }

    /// Real write probe: access(W_OK) says yes for
    /// protection-walled directories that then refuse
    /// createFile/moveItem with 513. Writing and
    /// deleting a tiny hidden file is the only check
    /// that matches what landing will do.
    private static func probeWritable(_ dir: URL) -> Bool {
        let probe = dir.appendingPathComponent(
            ".pb-write-probe-\(UUID().uuidString)")
        let ok = FileManager.default.createFile(
            atPath: probe.path, contents: Data([1]))
        if ok {
            try? FileManager.default.removeItem(at: probe)
        }
        return ok
    }

    /// Ensure `dir` exists and is really writable,
    /// repairing it if not. Called at app launch
    /// (TaskStore.ensureDownloadsDirectory), before
    /// each transfer (pre-flight), and once after a
    /// 513 landing failure. Returns writability;
    /// never throws — landing fallbacks remain.
    @discardableResult
    static func prepareDestinationDirectory(
        _ dir: URL) -> Bool {
        dirLock.lock()
        defer { dirLock.unlock() }
        do {
            try ensureWritableDirectory(dir)
            return true
        } catch {
            AppLog.log(
                "download dir not writable: \(dir.path) "
                + errorDescription(error)
                + " protectedData="
                + "\(protectedDataAvailable)",
                category: "download", level: .warning)
        }
        guard repairDirectory(dir) else { return false }
        do {
            try ensureWritableDirectory(dir)
            AppLog.log(
                "download dir repaired: \(dir.path)",
                category: "download", level: .warning)
            return true
        } catch {
            AppLog.log(
                "download dir still not writable after "
                + "repair: \(dir.path) "
                + errorDescription(error),
                category: "download", level: .warning)
            return false
        }
    }

    /// Rename a broken sandbox directory aside,
    /// recreate it fresh (default permissions +
    /// protection class), and move its contents
    /// back. Contents are preserved: anything that
    /// cannot move back (name collision, still
    /// walled) stays in the aside folder, logged —
    /// never deleted. Sandbox directories only:
    /// renaming a mounted/security-scoped folder
    /// would destroy the user's grant, so anything
    /// outside the app container is refused.
    private static func repairDirectory(_ dir: URL)
        -> Bool {
        let fm = FileManager.default
        guard isSandboxDirectory(dir) else {
            AppLog.log(
                "download dir repair refused "
                + "(outside sandbox): \(dir.path)",
                category: "download", level: .warning)
            return false
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path,
                            isDirectory: &isDir),
              isDir.boolValue else {
            // Nothing to repair: ensureWritableDirectory
            // already creates a missing directory (and
            // moves a blocking plain file aside); its
            // failure here is the parent, not this dir.
            return false
        }
        // Read-only permissions on our own sandbox
        // directory: restoring owner write is the
        // whole repair, no rename dance needed
        // (rename-aside proved unreliable in CI).
        try? fm.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: dir.path)
        if fm.isWritableFile(atPath: dir.path),
           probeWritable(dir) {
            return true
        }
        let parent = dir.deletingLastPathComponent()
        var aside = parent.appendingPathComponent(
            dir.lastPathComponent + "-旧文件夹-"
            + "\(Int(Date().timeIntervalSince1970))",
            isDirectory: true)
        if fm.fileExists(atPath: aside.path) {
            aside = parent.appendingPathComponent(
                dir.lastPathComponent + "-旧文件夹-"
                + String(UUID().uuidString.prefix(8)),
                isDirectory: true)
        }
        do {
            try fm.moveItem(at: dir, to: aside)
        } catch {
            AppLog.log(
                "download dir repair rename failed: "
                + errorDescription(error),
                category: "download", level: .warning)
            return false
        }
        do {
            try fm.createDirectory(
                at: dir, withIntermediateDirectories: true)
        } catch {
            // Put the original back rather than leave
            // Downloads missing entirely.
            try? fm.moveItem(at: aside, to: dir)
            AppLog.log(
                "download dir repair recreate failed: "
                + errorDescription(error),
                category: "download", level: .warning)
            return false
        }
        // The aside folder carries the broken
        // permissions that caused the repair: without
        // write on it, moving children out fails and
        // everything is left behind. We own it (it is
        // in our sandbox), so restore owner access
        // before moving contents back.
        try? fm.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: aside.path)
        try? fm.setAttributes(
            [.protectionKey:
                FileProtectionType
                    .completeUntilFirstUserAuthentication],
            ofItemAtPath: aside.path)
        var movedBack = 0
        var leftBehind = 0
        for name in (try? fm.contentsOfDirectory(
            atPath: aside.path)) ?? [] {
            let source = aside.appendingPathComponent(name)
            let target = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: target.path) {
                leftBehind += 1
                continue
            }
            do {
                try fm.moveItem(at: source, to: target)
                movedBack += 1
            } catch {
                leftBehind += 1
            }
        }
        if leftBehind == 0 {
            try? fm.removeItem(at: aside)
        }
        AppLog.log(
            "download dir repair: \(dir.lastPathComponent) "
            + "movedBack=\(movedBack) "
            + "leftBehind=\(leftBehind)"
            + (leftBehind > 0
               ? " aside=\(aside.lastPathComponent)"
               : ""),
            category: "download", level: .warning)
        return true
    }

    /// Strict child of a container root (Documents /
    /// Application Support / Caches / tmp), symlinks
    /// resolved: a Downloads symlink pointing at a
    /// mounted folder resolves outside and is refused.
    private static func isSandboxDirectory(_ dir: URL)
        -> Bool {
        let fm = FileManager.default
        let path = dir.resolvingSymlinksInPath()
            .standardizedFileURL.path
        var roots: [URL] = [fm.temporaryDirectory]
        for searchPath in [FileManager.SearchPathDirectory
                .documentDirectory,
            .applicationSupportDirectory,
            .cachesDirectory] {
            if let root = fm.urls(
                for: searchPath,
                in: .userDomainMask).first {
                roots.append(root)
            }
        }
        return roots.contains { root in
            let rootPath = root.resolvingSymlinksInPath()
                .standardizedFileURL.path
            return path.hasPrefix(rootPath + "/")
        }
    }

    /// Protection class raw value for diagnostics
    /// ("none" when the item has none / is missing).
    private static func protectionClass(of url: URL)
        -> String {
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        let value = attrs?[.protectionKey]
            as? FileProtectionType
        return value?.rawValue ?? "none"
    }

    private static var protectedDataAvailable: Bool {
        #if canImport(UIKit)
        return UIApplication.shared
            .isProtectedDataAvailable
        #else
        return true
        #endif
    }

    /// Domain/code plus the underlying POSIX errno:
    /// NSCocoaErrorDomain 513 alone cannot tell
    /// EACCES (permission) from EPERM (protection /
    /// sandbox) from EROFS, which is why repeated
    /// landing fixes kept guessing.
    static func errorDescription(_ error: Error) -> String {
        let nsError = error as NSError
        var text = "\(nsError.domain)#\(nsError.code)"
        if let underlying = nsError.userInfo[
            NSUnderlyingErrorKey] as? NSError {
            text += " underlying="
                + "\(underlying.domain)#\(underlying.code)"
            if underlying.domain == NSPOSIXErrorDomain {
                text += " errno=\(underlying.code)"
            }
        }
        text += " " + nsError.localizedDescription
        return text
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
    /// True only for a reconnected <=1.8.240
    /// background session: those own a pending record
    /// to clear and a background-events completion
    /// handler. Foreground downloads have neither.
    let isLegacyBackground: Bool
    let progress: @Sendable (DownloadProgressInfo) -> Void
    var continuation: CheckedContinuation<URL, Error>?
    weak var session: URLSession?
    private var finished = false
    private let lock = NSLock()

    init(identifier: String, destination: URL,
         expectedSize: Int64,
         isLegacyBackground: Bool,
         progress: @escaping @Sendable (DownloadProgressInfo) -> Void) {
        self.identifier = identifier
        self.destination = destination
        self.expectedSize = expectedSize
        self.isLegacyBackground = isLegacyBackground
        self.progress = progress
    }

    private func clearLegacyPending() {
        guard isLegacyBackground else { return }
        CloudFileDownloader.clearPending(
            identifier: identifier)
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
        // FIRST LINE: move the daemon tmp into the
        // pre-built staging directory under a unique
        // name. Nothing before this — no HTTP check,
        // lock, log write, stat, existence check or
        // directory creation (1.8.239: HTTP check +
        // log + createDirectory + name races ran
        // first and landing still 513'd at 100%).
        // The tmp is only accessible during this
        // callback; verify/rename/log afterwards on
        // the staged sandbox file.
        let stage = DownloadLanding.stageSynchronously(
            tmp: location, destination: destination)
        if let http = downloadTask.response
            as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            if let staged = stage.staged {
                try? FileManager.default
                    .removeItem(at: staged)
            }
            AppLog.log(
                "download HTTP \(http.statusCode): "
                + "dest=\(destination.path)",
                category: "download", level: .warning)
            clearLegacyPending()
            finish(.failure(NSError(
                domain: "CloudFileDownloader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey:
                    "下载失败：HTTP \(http.statusCode)（直链可能已过期）"])))
            return
        }
        do {
            let landed: URL
            if let staged = stage.staged {
                let stagedSize = (try? FileManager.default
                    .attributesOfItem(
                        atPath: staged.path))?[.size]
                    as? NSNumber
                AppLog.log(
                    "download staged first-move ok: "
                    + "tmp=\(location.path) staged="
                    + staged.path
                    + " size=\(stagedSize?.int64Value ?? -1)"
                    + " expected=\(expectedSize)",
                    category: "download")
                if expectedSize > 0,
                   let size = stagedSize?.int64Value,
                   size != expectedSize {
                    AppLog.log(
                        "download staged size mismatch: "
                        + "\(size)/\(expectedSize) "
                        + "(keeping file, landing "
                        + "verifies against staged size)",
                        category: "download",
                        level: .warning)
                }
                do {
                    landed = try DownloadLanding.land(
                        tmp: staged,
                        destination: destination,
                        expectedSize: expectedSize)
                } catch {
                    // File already safe in our sandbox;
                    // keeping the staged path beats
                    // reporting a finished download as
                    // failed and losing track of it.
                    guard FileManager.default
                        .fileExists(atPath: staged.path)
                    else { throw error }
                    AppLog.log(
                        "download kept at staged "
                        + "path: \(staged.path) "
                        + "error="
                        + DownloadLanding
                            .errorDescription(error),
                        category: "download",
                        level: .warning)
                    landed = staged
                }
            } else {
                // First move refused: record the
                // underlying errno (513 alone cannot
                // tell EACCES from EPERM), then run
                // the full fallback landing on the
                // daemon tmp, still in this callback.
                AppLog.log(
                    "download staging first-move failed: "
                    + "tmp=\(location.path) "
                    + "staging="
                    + DownloadLanding.stagingDirectory.path
                    + " error="
                    + (stage.firstMoveError.map {
                        DownloadLanding
                            .errorDescription($0)
                    } ?? "unknown"),
                    category: "download", level: .warning)
                landed = try DownloadLanding.land(
                    tmp: location,
                    destination: destination,
                    expectedSize: expectedSize)
            }
            if landed.standardizedFileURL
                != destination.standardizedFileURL {
                AppLog.log(
                    "download landed at fallback path: "
                    + landed.lastPathComponent,
                    category: "download", level: .warning)
            }
            clearLegacyPending()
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
            AppLog.log(
                "download landing failed: "
                + "dest=\(destination.path) "
                + "tmp=\(location.path) "
                + "error="
                + DownloadLanding.errorDescription(error),
                category: "download", level: .warning)
            clearLegacyPending()
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let error else { return }
        // A real failure clears a legacy pending record
        // so relaunch does not reconnect a dead session
        // forever; foreground downloads have no record
        // (pause resume data lives in the runner).
        let nsError = error as NSError
        if nsError.code != NSURLErrorCancelled {
            AppLog.log(
                "download failed: dest=\(destination.path) "
                + "error=\(nsError.domain)#\(nsError.code) "
                + nsError.localizedDescription,
                category: "download", level: .warning)
            clearLegacyPending()
        }
        finish(.failure(Self.chineseError(error)))
    }

    func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession) {
        // Legacy background sessions only; a foreground
        // session never calls this.
        guard isLegacyBackground else { return }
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
