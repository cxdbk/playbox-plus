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
    private static let lock = NSLock()

    static func download(
        request: URLRequest, to destination: URL,
        expectedSize: Int64,
        control: DownloadControl? = nil,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void
    ) async throws {
        let runner = DownloadRunner(
            request: request, destination: destination,
            expectedSize: expectedSize, control: control,
            progress: progress)
        try await runner.run()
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
        guard let record = pending()[identifier],
              let destination = record["destination"]
                .map(URL.init(fileURLWithPath:)) else { return }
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

    static func registerPending(identifier: String,
                                destination: URL,
                                expectedSize: Int64) {
        lock.lock(); defer { lock.unlock() }
        var all = pendingLocked()
        all[identifier] = [
            "destination": destination.path,
            "expected": String(expectedSize),
        ]
        UserDefaults.standard.set(all, forKey: pendingKey)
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

    func run() async throws {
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
                try await attempt()
                return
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

    private func attempt() async throws {
        let identifier = "pb-dl-" + UUID().uuidString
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
            try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<Void, Error>) in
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

private final class DownloadDelegate: NSObject,
    URLSessionDownloadDelegate, @unchecked Sendable {
    let identifier: String
    let destination: URL
    let expectedSize: Int64
    let progress: @Sendable (DownloadProgressInfo) -> Void
    var continuation: CheckedContinuation<Void, Error>?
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
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(
                at: location, to: destination)
            CloudFileDownloader.clearPending(
                identifier: identifier)
            progress(DownloadProgressInfo(
                downloadedBytes: max(expectedSize, 0),
                totalBytes: max(expectedSize, 0)))
            finish(.success(()))
        } catch {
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
            CloudFileDownloader.clearPending(
                identifier: identifier)
        }
        finish(.failure(error))
    }

    func urlSessionDidFinishEvents(
        forBackgroundURLSession session: URLSession) {
        CloudFileDownloader.finishBackgroundEvents(
            identifier: identifier)
        session.finishTasksAndInvalidate()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}
