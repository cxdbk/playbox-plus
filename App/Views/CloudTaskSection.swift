import SwiftUI

/// Task-detail cloud section.
/// - Cloud task: status/progress, refresh, result files with
///   play/download, retry when submit failed.
/// - Local task: "改用云下载" entry carrying the original link over,
///   highlighted when local speed is stuck at zero.
struct CloudTaskSection: View {
    let task: DownloadTask
    /// Presentation state lives in TaskDetailView (List level).
    /// v1.7.1 fix: sheet/fullScreenCover/toast modifiers attached
    /// to the Section itself never presented (CI run #25:
    /// tapping 改用光鸭云下载 set the message but no login sheet
    /// appeared) — Section is not a rendered view, so its
    /// presentation modifiers are dropped inside a List. The
    /// parent owns the bindings and attaches the modifiers to
    /// the List; `loginDone` carries the login-success signal
    /// back here so the pending submit still fires.
    @Binding var loginProvider: CloudProvider?
    @Binding var playItem: CloudPlayItem?
    @Binding var toast: PBToast?
    @Binding var loginDone: CloudProvider?
    @EnvironmentObject private var store: TaskStore
    @State private var files: [CloudFileItem] = []
    /// Which action is running; drives per-button spinner labels.
    /// (v1.5.0 bug: refresh/resubmit never set busy at all, so taps
    /// looked ignored.)
    @State private var busyAction: String?
    private var busy: Bool { busyAction != nil }
    @State private var message: String?
    @State private var pendingProvider: CloudProvider?
    /// In-flight cloud-play URL fetch; cancellable so a stalled
    /// signed-URL request can never wedge the page (v1.5.2).
    @State private var playTask: Task<Void, Never>?
    @State private var downloadProgress: Double?

    private var current: DownloadTask {
        store.task(id: task.id) ?? task
    }

    var body: some View {
        Section {
            if current.isCloudTask {
                cloudTaskContent
            } else {
                localTaskContent
            }
            if busy {
                HStack { ProgressView(); Text("处理中…") }
            }
            if playTask != nil {
                Button("取消获取播放地址", role: .cancel) {
                    playTask?.cancel()
                }
                .accessibilityIdentifier("cloud-play-cancel")
            }
            if let downloadProgress {
                ProgressView(value: downloadProgress) {
                    Text("下载到本地 \(Int(downloadProgress * 100))%")
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            // Lifecycle modifiers hang off the header Text (a real
            // rendered view), not the Section — see the binding
            // note above for why Section modifiers are dropped.
            Text(current.isCloudTask
                 ? "\(current.cloudProvider?.label ?? "云")云下载"
                 : "云下载（推荐）")
                .task(id: current.status) {
                    if current.isCloudTask,
                       current.status == .completed, files.isEmpty {
                        await loadFiles()
                    }
                }
                .onChange(of: loginDone) { done in
                    guard done != nil else { return }
                    loginDone = nil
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
                runBusy("resubmit") {
                    await store.resubmitCloud(current)
                    let after = store.task(id: current.id)
                    message = after?.status == .failed
                        ? (after?.lastError ?? "重新提交失败")
                        : "已重新提交到云端"
                }
            } label: {
                PBActionLabel(title: "重新提交到云端",
                              systemImage: "arrow.clockwise.circle.fill",
                              busyTitle: "正在重新提交…",
                              isBusy: busyAction == "resubmit")
            }
            .disabled(busy)
            .accessibilityIdentifier("cloud-resubmit")
        } else if current.status != .completed {
            Button {
                runBusy("refresh") {
                    let refreshed = await store.refreshCloudTask(current)
                    message = refreshed
                        ? "已刷新：\(store.task(id: current.id)?.cloudStatusText ?? "状态无变化")"
                        : "没刷到状态：可能未登录或云端暂无回复，稍后再试"
                }
            } label: {
                PBActionLabel(title: "刷新云端状态",
                              systemImage: "arrow.clockwise",
                              busyTitle: "正在刷新…",
                              isBusy: busyAction == "refresh")
            }
            .disabled(busy)
            .accessibilityIdentifier("cloud-refresh")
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
                    if file.isMedia {
                        Button {
                            play(file)
                        } label: {
                            PBActionLabel(title: "云端播放",
                                          systemImage: "play.circle.fill",
                                          busyTitle: "正在获取播放地址…",
                                          isBusy: busyAction == "play-\(file.id)")
                                .accessibilityIdentifier(
                                    "cloud-play-\(file.id)")
                        }
                        .buttonStyle(.pbBordered())
                                        }
                    Button {
                        download(file)
                    } label: {
                        PBActionLabel(title: "下载到本地",
                                      systemImage: "arrow.down.circle",
                                      busyTitle: "下载中…",
                                      isBusy: busyAction == "download-\(file.id)")
                    }
                    .buttonStyle(.pbBordered())
                }
                .disabled(busy)
            }
        }
        if current.status == .completed {
            Button {
                Task { await loadFiles() }
            } label: {
                PBActionLabel(title: "刷新云端文件",
                              systemImage: "arrow.clockwise",
                              busyTitle: "正在刷新…",
                              isBusy: busyAction == "files")
            }
            .disabled(busy)
            .accessibilityIdentifier("cloud-refresh-files")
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
                PBActionLabel(title: "改用\(provider.label)云下载",
                              systemImage: provider.systemImage,
                              busyTitle: "正在提交到\(provider.label)…",
                              isBusy: busyAction == "submit-\(provider.rawValue)")
            }
            .disabled(busy)
            .accessibilityIdentifier(provider == .guangya
                                     ? "cloud-switch-guangya"
                                     : "cloud-switch-pan115")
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
            message = "还没登录\(provider.label)，登录后会自动提交这个任务"
            pendingProvider = provider
            loginProvider = provider
        }
    }

    private func runBusy(_ name: String,
                         _ action: @escaping () async -> Void) {
        guard busyAction == nil else { return }
        busyAction = name
        message = nil
        Task {
            await action()
            busyAction = nil
        }
    }

    private func submit(to provider: CloudProvider) {
        busyAction = "submit-\(provider.rawValue)"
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
            busyAction = nil
        }
    }

    private func loadFiles() async {
        busyAction = "files"
        defer { busyAction = nil }
        do {
            files = try await store.cloudFiles(for: current)
            if !files.isEmpty {
                message = "云端文件 \(files.count) 个"
            } else {
                message = "云端已完成，但没定位到结果文件，请到\(current.cloudProvider?.label ?? "云盘") App 里查看"
            }
        } catch {
            message = error.localizedDescription
        }
    }

    /// Fetch the signed play URL with a hard 15s deadline and a
    /// cancel button. Before v1.5.2 this awaited two sequential
    /// 30s-timeout requests with only a small spinner: on a
    /// stalled connection the page looked frozen for a minute.
    private func play(_ file: CloudFileItem) {
        guard playTask == nil else { return }
        busyAction = "play-\(file.id)"
        message = "正在获取播放地址…"
        let task = current
        playTask = Task {
            defer {
                busyAction = nil
                playTask = nil
            }
            do {
                let result = try await withThrowingTaskGroup(
                    of: (url: URL, headers: [String: String]).self
                ) { group in
                    group.addTask {
                        try await store.cloudPlayURL(for: task,
                                                     file: file)
                    }
                    group.addTask {
                        try await Task.sleep(
                            nanoseconds: 15_000_000_000)
                        throw CloudPlayTimeout()
                    }
                    let first = try await group.next()!
                    group.cancelAll()
                    return first
                }
                guard !Task.isCancelled else { return }
                message = nil
                playItem = CloudPlayItem(url: result.url,
                                         headers: result.headers,
                                         title: file.name)
            } catch is CancellationError {
                message = "已取消获取播放地址"
            } catch is CloudPlayTimeout {
                message = "获取播放地址超时（15 秒），请检查网络后重试"
                toast = .warn("获取播放地址超时，请重试")
            } catch {
                message = error.localizedDescription
                toast = .warn("云端播放失败：\(error.localizedDescription)")
            }
        }
    }

    private func download(_ file: CloudFileItem) {
        busyAction = "download-\(file.id)"
        message = nil
        downloadProgress = 0
        Task {
            do {
                let saved = try await store.downloadCloudFileToLocal(
                    task: current, file: file
                ) { fraction in
                    Task { @MainActor in
                        downloadProgress = fraction
                    }
                }
                message = "已下载到本地：\(saved.lastPathComponent)"
                toast = .ok("已下载到本地")
            } catch {
                message = error.localizedDescription
                toast = .warn("下载失败：\(error.localizedDescription)")
            }
            downloadProgress = nil
            busyAction = nil
        }
    }
}

private struct CloudPlayTimeout: Error {}

struct CloudPlayItem: Identifiable {
    let url: URL
    var headers: [String: String] = [:]
    var title: String = ""
    var id: String { url.absoluteString }
}
