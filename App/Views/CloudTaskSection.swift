import SwiftUI

/// Task-detail cloud section.
/// - Cloud task: status/progress, refresh, result files with
///   play/download, retry when submit failed.
/// - Local task: "改用云下载" entry carrying the original link over,
///   highlighted when local speed is stuck at zero.
struct CloudTaskSection: View {
    let task: DownloadTask
    @EnvironmentObject private var store: TaskStore
    @State private var files: [CloudFileItem] = []
    @State private var busy = false
    @State private var message: String?
    @State private var playItem: CloudPlayItem?
    @State private var loginProvider: CloudProvider?
    @State private var pendingProvider: CloudProvider?

    private var current: DownloadTask {
        store.task(id: task.id) ?? task
    }

    var body: some View {
        Section(current.isCloudTask
                ? "\(current.cloudProvider?.label ?? "云")云下载"
                : "云下载（推荐）") {
            if current.isCloudTask {
                cloudTaskContent
            } else {
                localTaskContent
            }
            if busy {
                HStack { ProgressView(); Text("处理中…") }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: current.status) {
            if current.isCloudTask, current.status == .completed, files.isEmpty {
                await loadFiles()
            }
        }
        .sheet(item: $playItem) { item in
            NavigationStack {
                PlayerView(url: item.url, headers: item.headers, title: item.title)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { playItem = nil }
                        }
                    }
            }
        }
        .sheet(item: $loginProvider) { provider in
            CloudLoginSheet(provider: provider) {
                if let pending = pendingProvider {
                    pendingProvider = nil
                    submit(to: pending)
                }
            }
        }
    }

    // MARK: - Cloud task

    @ViewBuilder
    private var cloudTaskContent: some View {
        LabeledContent("来源", value: "\(current.cloudProvider?.label ?? "")云端")
        LabeledContent("云端状态",
                       value: current.cloudStatusText ?? current.status.label)
        if current.status == .downloading || current.progress > 0 {
            ProgressView(value: min(max(current.progress, 0), 1)) {
                Text("进度 \(Int(current.progress * 100))%")
            }
        }
        if current.status == .failed || current.cloudTaskID == nil {
            Button {
                Task { await store.resubmitCloud(current) }
            } label: {
                Label("重新提交到云端", systemImage: "arrow.clockwise.circle.fill")
            }
            .disabled(busy)
        } else if current.status != .completed {
            Button {
                Task { await store.refreshCloudTask(current) }
            } label: {
                Label("刷新云端状态", systemImage: "arrow.clockwise")
            }
            .disabled(busy)
            Text("云端任务在服务器上跑，关掉 App 也会继续；回到任务页会自动更新进度。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(files) { file in
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).lineLimit(2)
                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if file.isAVPlayerPlayable {
                        Button {
                            play(file)
                        } label: {
                            Label("云端播放", systemImage: "play.circle.fill")
                        }
                        .buttonStyle(.bordered)
                    } else if file.isMedia {
                        Text("需 VLCKit 播放，可先下载到本地")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button {
                        download(file)
                    } label: {
                        Label("下载到本地", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
                .disabled(busy)
            }
        }
        if current.status == .completed {
            Button("刷新云端文件") { Task { await loadFiles() } }
                .disabled(busy)
            Text("删除任务只删本地记录，云盘里的文件保留。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Local task: switch to cloud

    @ViewBuilder
    private var localTaskContent: some View {
        if isStuckAtZeroSpeed {
            Label("本地下载速度一直为 0：这个资源在公共网络上可能没人做种。改用云下载，服务器缓存命中时秒完成。",
                  systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        } else {
            Text("本地 P2P 没速度时，改用光鸭/115 云端离线下载：服务器已缓存的资源秒完成。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(CloudProvider.allCases) { provider in
            Button {
                submitOrLogin(provider)
            } label: {
                Label("改用\(provider.label)云下载", systemImage: provider.systemImage)
            }
            .disabled(busy)
        }
    }

    private var isStuckAtZeroSpeed: Bool {
        guard current.status == .downloading else { return false }
        guard let stats = store.liveStats[current.id] else { return false }
        return stats.downloadRate == 0
    }

    // MARK: - Actions

    /// Link to submit for this task; torrent-file tasks are rebuilt
    /// into a magnet from infohash + trackers + name.
    private var cloudLink: String {
        if current.kind == .torrentFile, let hash = current.infoHash {
            var parts = ["magnet:?xt=urn:btih:\(hash)"]
            if let name = current.title.addingPercentEncoding(
                withAllowedCharacters: .urlQueryAllowed) {
                parts.append("dn=\(name)")
            }
            if let size = current.totalSize { parts.append("xl=\(size)") }
            for tracker in current.trackers {
                if let encoded = tracker.addingPercentEncoding(
                    withAllowedCharacters: .urlQueryAllowed) {
                    parts.append("tr=\(encoded)")
                }
            }
            return parts.joined(separator: "&")
        }
        return current.source
    }

    private func submitOrLogin(_ provider: CloudProvider) {
        if store.isCloudLoggedIn(provider) {
            submit(to: provider)
        } else {
            pendingProvider = provider
            loginProvider = provider
        }
    }

    private func submit(to provider: CloudProvider) {
        busy = true
        message = nil
        Task {
            do {
                _ = try await store.submitToCloud(
                    provider: provider,
                    link: cloudLink,
                    title: current.title,
                    kind: current.kind == .torrentFile ? .magnet : current.kind,
                    infoHash: current.infoHash,
                    totalSize: current.totalSize,
                    trackers: current.trackers,
                    files: current.files)
                message = "已提交到\(provider.label)云端，到任务列表看进度"
                store.requestedTab = 2
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }

    private func loadFiles() async {
        busy = true
        defer { busy = false }
        do {
            files = try await store.cloudFiles(for: current)
            if files.isEmpty {
                message = "云端已完成，但没定位到结果文件，请到\(current.cloudProvider?.label ?? "云盘") App 里查看"
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func play(_ file: CloudFileItem) {
        busy = true
        message = nil
        Task {
            do {
                let result = try await store.cloudPlayURL(for: current, file: file)
                playItem = CloudPlayItem(url: result.url, headers: result.headers,
                                         title: file.name)
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }

    private func download(_ file: CloudFileItem) {
        busy = true
        message = nil
        Task {
            do {
                let saved = try await store.downloadCloudFileToLocal(
                    task: current, file: file)
                message = "已下载到本地：\(saved.lastPathComponent)"
            } catch {
                message = error.localizedDescription
            }
            busy = false
        }
    }
}

struct CloudPlayItem: Identifiable {
    let url: URL
    var headers: [String: String] = [:]
    var title: String = ""
    var id: String { url.absoluteString }
}
