import Foundation

/// Cloud offline-download integration （光鸭 / 115): submit a link to the
/// provider's server cache, persist the association on the task record
/// (provider + cloud task id only, no credentials), poll progress at
/// a polite interval, and play/download finished cloud files.
///
/// Rationale: local P2P often gets no peers for a magnet, while the
/// same link is already cached server-side at 光鸭/115 and finishes
/// in seconds. Local download stays as the fallback.
extension TaskStore {

    // MARK: - Submit

    /// Creates a cloud task record and submits the link. On submit
    /// failure the record stays (status failed) so the user can retry
    /// from the task detail; the error is rethrown for the caller UI.
    @discardableResult
    func submitToCloud(provider: CloudProvider,
                       link: String,
                       title: String,
                       kind: TaskKind,
                       infoHash: String? = nil,
                       totalSize: Int64? = nil,
                       trackers: [String] = [],
                       files: [TaskFile] = []) async throws -> DownloadTask {
        var task = DownloadTask(
            kind: kind,
            title: title,
            source: link,
            infoHash: infoHash,
            totalSize: totalSize,
            trackers: trackers,
            files: files,
            status: .queued
        )
        task.cloudProviderRaw = provider.rawValue
        task.cloudStatusText = "正在提交到\(provider.label)云端…"
        insertTask(task)
        do {
            try await performCloudSubmit(taskID: task.id)
        } catch {
            update(task.id) {
                $0.status = .failed
                $0.cloudStatusText = "提交失败"
                $0.lastError = error.localizedDescription
            }
            throw error
        }
        startCloudPolling()
        return self.task(id: task.id) ?? task
    }

    /// Retry submitting an existing cloud task that has no cloud id yet
    /// (or whose submit previously failed).
    func resubmitCloud(_ task: DownloadTask) async {
        update(task.id) {
            $0.status = .queued
            $0.lastError = nil
            $0.cloudStatusText = "正在重新提交…"
        }
        do {
            try await performCloudSubmit(taskID: task.id)
            startCloudPolling()
        } catch {
            update(task.id) {
                $0.status = .failed
                $0.cloudStatusText = "提交失败"
                $0.lastError = error.localizedDescription
            }
        }
    }

    private func performCloudSubmit(taskID: UUID) async throws {
        guard let task = task(id: taskID), let provider = task.cloudProvider else {
            throw CloudStoreError.unknownTask
        }
        let result: (taskID: String, name: String)
        switch provider {
        case .guangya:
            result = try await GuangYaClient.shared.submitOffline(
                url: task.source, preferredName: task.title)
        case .pan115:
            result = try await Pan115Client.shared.submitOffline(
                url: task.source, preferredName: task.title)
        }
        update(taskID) {
            $0.cloudTaskID = result.taskID
            if !result.name.isEmpty { $0.title = result.name }
            $0.status = .downloading
            $0.cloudStatusText = "已提交，云端下载中"
            $0.lastError = nil
        }
        if let updated = self.task(id: taskID) {
            await refreshCloudTask(updated)
        }
    }

    // MARK: - Polling

    /// Polls unfinished cloud tasks every 6 seconds while the app is
    /// alive. Restarting the app resumes polling from persisted
    /// associations. Paused cloud tasks are skipped (local pause only).
    func startCloudPolling() {
        guard cloudPollTask == nil else { return }
        cloudPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let pending = self.tasks.filter {
                    $0.isCloudTask && $0.cloudTaskID != nil
                        && $0.status != .completed && $0.status != .paused
                        && $0.status != .failed
                }
                for task in pending {
                    await self.refreshCloudTask(task)
                }
                try? await Task.sleep(nanoseconds: 6_000_000_000)
            }
        }
    }

    /// Returns false when nothing could be refreshed (not logged
    /// in / no cloud id / no snapshot) so manual-refresh callers
    /// can say so instead of appearing to ignore the tap.
    @discardableResult
    func refreshCloudTask(_ task: DownloadTask) async -> Bool {
        guard let provider = task.cloudProvider,
              let cloudTaskID = task.cloudTaskID else { return false }
        do {
            let snapshot: CloudTaskSnapshot?
            switch provider {
            case .guangya:
                guard GuangYaClient.shared.isLoggedIn else { return false }
                if let info = try await GuangYaClient.shared.offlineTask(taskID: cloudTaskID) {
                    snapshot = CloudTaskSnapshot(
                        cloudTaskID: info.taskID,
                        name: info.fileName,
                        totalSize: info.totalSize,
                        progress: info.status == 2 ? 1 : Double(min(max(info.progress, 0), 100)) / 100,
                        status: info.status == 2 ? .completed
                            : (info.status == 5 ? .failed : .downloading),
                        statusText: info.statusLabel,
                        resultFileID: info.fileID.isEmpty ? nil : info.fileID,
                        resultIsDir: info.isDir)
                } else {
                    snapshot = nil
                }
            case .pan115:
                guard Pan115Client.shared.isLoggedIn else { return false }
                snapshot = try await Pan115Client.shared.offlineTask(taskID: cloudTaskID)
            }
            guard let snapshot else { return false }
            update(task.id) {
                if !snapshot.cloudTaskID.isEmpty {
                    $0.cloudTaskID = snapshot.cloudTaskID
                }
                $0.progress = snapshot.progress
                $0.status = snapshot.status
                $0.cloudStatusText = snapshot.statusText
                if snapshot.totalSize > 0 { $0.totalSize = snapshot.totalSize }
                if !snapshot.name.isEmpty { $0.title = snapshot.name }
                if let resultID = snapshot.resultFileID {
                    $0.cloudResultFileID = resultID
                    $0.cloudResultIsDir = snapshot.resultIsDir
                }
                if snapshot.status != .failed { $0.lastError = nil }
            }
            return true
        } catch {
            // Keep the task; next poll cycle retries. No tight loop:
            // the poller interval is 6s and submit is never auto-retried
            // (115 may require a captcha on repeated submits).
            update(task.id) { $0.lastError = error.localizedDescription }
            return false
        }
    }

    // MARK: - Result files / play / download

    /// Files inside a finished cloud task (folders flattened, depth ≤ 3).
    func cloudFiles(for task: DownloadTask) async throws -> [CloudFileItem] {
        guard let provider = task.cloudProvider else {
            throw CloudStoreError.unknownTask
        }
        switch provider {
        case .guangya:
            let client = GuangYaClient.shared
            if let resultID = task.cloudResultFileID {
                if task.cloudResultIsDir == true {
                    return try await flattenGuangYa(client: client, parentID: resultID, depth: 0)
                }
                return [CloudFileItem(fileID: resultID, name: task.title,
                                      size: task.totalSize ?? 0, isDir: false)]
            }
            // Fall back to matching by name in the cloud root.
            let root = try await client.listFiles(parentID: "")
            return root.filter { !$0.isDir && $0.name == task.title }
                .map { CloudFileItem(fileID: $0.fileID, name: $0.name, size: $0.size, isDir: false) }
        case .pan115:
            return try await Pan115Client.shared.resultFiles(for: task)
        }
    }

    private func flattenGuangYa(client: GuangYaClient,
                                parentID: String, depth: Int) async throws -> [CloudFileItem] {
        let items = try await client.listFiles(parentID: parentID)
        var result: [CloudFileItem] = []
        for item in items {
            if item.isDir, depth < 3 {
                result += try await flattenGuangYa(
                    client: client, parentID: item.fileID, depth: depth + 1)
            } else if !item.isDir {
                result.append(CloudFileItem(
                    fileID: item.fileID, name: item.name, size: item.size, isDir: false))
            }
        }
        return result
    }

    /// Direct play URL plus headers the player must send. 115 direct
    /// links are bound to the User-Agent used to request them, so the
    /// same UA is handed to AVPlayer / the downloader.
    func cloudPlayURL(for task: DownloadTask,
                      file: CloudFileItem) async throws -> (url: URL, headers: [String: String]) {
        switch task.cloudProvider {
        case .guangya:
            return (try await GuangYaClient.shared.downloadURL(fileID: file.fileID), [:])
        case .pan115:
            return try await Pan115Client.shared.downloadURL(file: file)
        case nil:
            throw CloudStoreError.unknownTask
        }
    }

    @discardableResult
    func downloadCloudFileToLocal(
        task: DownloadTask, file: CloudFileItem,
        control: DownloadControl? = nil,
        progress: @escaping @Sendable (DownloadProgressInfo) -> Void = { _ in }
    ) async throws -> URL {
        switch task.cloudProvider {
        case .guangya:
            return try await GuangYaClient.shared.downloadToLocal(
                file: GuangYaClient.CloudFile(
                    fileID: file.fileID, name: file.name, size: file.size, isDir: false),
                downloadsDirectory: downloadsDirectory,
                control: control, progress: progress)
        case .pan115:
            return try await Pan115Client.shared.downloadToLocal(
                file: file, downloadsDirectory: downloadsDirectory,
                control: control, progress: progress)
        case nil:
            throw CloudStoreError.unknownTask
        }
    }

    /// Whether the provider account is logged in (for parse-page gating).
    func isCloudLoggedIn(_ provider: CloudProvider) -> Bool {
        switch provider {
        case .guangya: return GuangYaClient.shared.isLoggedIn
        case .pan115: return Pan115Client.shared.isLoggedIn
        }
    }
}

enum CloudStoreError: LocalizedError {
    case unknownTask

    var errorDescription: String? { "云任务不存在或来源未知" }
}
