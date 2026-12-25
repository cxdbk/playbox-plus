import Foundation

/// ed2k engine backed by the clean-room Swift protocol layer in
/// `App/Engine/Ed2k/Ed2kEngine.swift`: server login + source lookup by
/// file hash, direct peer block transfer, MD4 chunk verification and
/// resume state. Kad DHT, LowID callback, source exchange and AICH are
/// not implemented yet — see docs/ENGINE_INTEGRATION.md.
final class Ed2kEngineAdapter: DownloadEngine {
    let kind: TaskKind = .ed2k
    let displayName = "ed2k / eDonkey2000"
    var isAvailable: Bool { true }
    var unavailableReason: String? { nil }

    var onProgress: ((EngineProgress) -> Void)?
    var onError: ((UUID, String) -> Void)?

    private let lock = NSLock()
    private var downloads: [UUID: Ed2kDownload] = [:]

    func start(task: DownloadTask, downloadDirectory: URL) async throws {
        let download = try download(for: task, directory: downloadDirectory)
        download.start()
    }

    func pause(taskID: UUID) async throws {
        download(taskID: taskID)?.pause()
    }

    func resume(taskID: UUID) async throws {
        download(taskID: taskID)?.start()
    }

    func remove(taskID: UUID, deleteFiles: Bool) async throws {
        lock.lock()
        let download = downloads.removeValue(forKey: taskID)
        lock.unlock()
        download?.remove(deleteFiles: deleteFiles)
    }

    /// Local HTTP URL for playing this ed2k file while it downloads.
    /// Starts the download first if it is not running yet.
    func streamURL(task: DownloadTask, downloadDirectory: URL) throws -> URL {
        let download = try download(for: task, directory: downloadDirectory)
        download.prioritizeRange(offset: 0, length: 8 * 1024 * 1024)
        download.start()
        return try StreamServer.shared.url(for: download)
    }

    private func download(taskID: UUID) -> Ed2kDownload? {
        lock.lock()
        defer { lock.unlock() }
        return downloads[taskID]
    }

    private func download(for task: DownloadTask, directory: URL) throws -> Ed2kDownload {
        if let existing = download(taskID: task.id) { return existing }
        let link = try Ed2kLinkParser.parse(task.source)
        let download = try Ed2kDownload(task: task, link: link, downloadDirectory: directory)
        download.onProgress = { [weak self] progress in self?.onProgress?(progress) }
        download.onError = { [weak self] message in self?.onError?(task.id, message) }
        lock.lock()
        downloads[task.id] = download
        lock.unlock()
        return download
    }
}
