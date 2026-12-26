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

/// Downloads a direct URL reporting progress, instead of
/// URLSession.download(for:) which gave the UI nothing until
/// done (a 276 MB cloud file looked frozen). Throws on
/// non-2xx; partial file removed on failure/cancel.
enum CloudFileDownloader {
    static func download(
        request: URLRequest, to destination: URL,
        expectedSize: Int64,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void
    ) async throws {
        let delegate = DownloadDelegate(
            destination: destination, expectedSize: expectedSize,
            progress: progress)
        let session = URLSession(configuration: .default,
                                 delegate: delegate,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (cont: CheckedContinuation<Void, Error>) in
                delegate.continuation = cont
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class DownloadDelegate: NSObject,
        URLSessionDownloadDelegate, @unchecked Sendable {
        let destination: URL
        let expectedSize: Int64
        let progress: @Sendable (DownloadProgressInfo) -> Void
        var continuation: CheckedContinuation<Void, Error>?
        private var finished = false

        init(destination: URL, expectedSize: Int64,
             progress: @escaping @Sendable (DownloadProgressInfo) -> Void) {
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
                finish(.failure(NSError(
                    domain: "CloudFileDownloader",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey:
                        "下载失败：HTTP \(http.statusCode)（直链可能已过期）"])))
                return
            }
            do {
                try FileManager.default.moveItem(
                    at: location, to: destination)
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
            if let error { finish(.failure(error)) }
        }

        private func finish(_ result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}
