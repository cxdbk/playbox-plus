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
    @State private var downloadProgress: Double?

    private var current: DownloadTask {
        store.task(id: task.id) ?? task
    }

    /// 云端已完成可取回本地 (v1.8.119): status may lag
    /// at 100% progress, so either signal counts —
    /// before, the only entry was a small row icon
    /// gated on .completed and users could not find
    /// 取回本地 at all.
    private var canRetrieve: Bool {
        current.status == .completed
            || current.progress >= 1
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
                       canRetrieve, files.isEmpty {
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
            // Play/download sit on the file title line's right,
            // same as the task list rows; non-media files keep
            // a dimmed play button so rows stay aligned.
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(file.name).lineLimit(2)
                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    play(file)
                } label: {
                    TaskTitleIcon(
                        name: "play.circle.fill",
                        enabled: file.isMedia,
                        busy: busyAction == "play-\(file.id)")
                }
                .buttonStyle(.borderless)
                .disabled(busy || !file.isMedia)
                .accessibilityLabel(file.isMedia ? "云端播放" : "暂不能播放")
                .accessibilityIdentifier("cloud-play-\(file.id)")
                Button {
                    download(file)
                } label: {
                    TaskTitleIcon(
                        name: "arrow.down.circle.fill",
                        enabled: true,
                        busy: busyAction == "download-\(file.id)")
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("取回本地")
                .accessibilityIdentifier("cloud-download-\(file.id)")
            }
            .padding(.vertical, 2)
        }
        if canRetrieve {
            Button {
                downloadAllToLocal()
            } label: {
                PBActionLabel(
                    title: files.isEmpty
                        ? "取回本地"
                        : "取回本地（全部 \(files.count) 个文件）",
                    systemImage: "arrow.down.circle.fill",
                    busyTitle: "正在取回本地…",
                    isBusy: busyAction == "download-all")
            }
            .buttonStyle(.pbProminent())
            .disabled(busy)
            .accessibilityIdentifier("cloud-retrieve-local")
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

    /// v1.8 slow-start fix: open the player *immediately* and
    /// fetch the signed URL inside it (loading stage + back to
    /// cancel). Before, the tap awaited the fetch on this page
    /// for seconds with only a small spinner, which read as
    /// "点视频要过好几秒、很卡".
    private func play(_ file: CloudFileItem) {
        let task = current
        let store = store
        playItem = CloudPlayItem(title: file.name) {
            try await withThrowingTaskGroup(
                of: (url: URL, headers: [String: String]).self
            ) { group in
                group.addTask {
                    try await store.cloudPlayURL(for: task, file: file)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                    throw CloudPlayTimeout()
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        }
    }

    /// 取回本地: load result files if needed, then
    /// queue every file into 下载队列 (same path as
    /// the task-list row button).
    private func downloadAllToLocal() {
        guard busyAction == nil else { return }
        busyAction = "download-all"
        message = nil
        PBHaptics.tap()
        let task = current
        let store = store
        Task {
            do {
                var targets = files.filter { !$0.isDir }
                if targets.isEmpty {
                    targets = try await store
                        .cloudFiles(for: task)
                        .filter { !$0.isDir }
                    files = targets
                }
                guard !targets.isEmpty else {
                    message = "云端没定位到结果文件，请点「刷新云端文件」或到云盘 App 查看"
                    busyAction = nil
                    return
                }
                for file in targets {
                    Task {
                        _ = try? await DownloadQueue.shared
                            .perform(
                                title: file.name,
                                totalBytes: file.size
                            ) { report, control in
                                try await store
                                    .downloadCloudFileToLocal(
                                        task: task,
                                        file: file,
                                        control: control,
                                        progress: report)
                            }
                    }
                }
                message = "已加入下载队列，下载完在「已下载文件」里"
                toast = .ok(targets.count == 1
                    ? "已加入下载队列"
                    : "已加入下载队列（\(targets.count) 个文件）")
            } catch {
                message = error.localizedDescription
                toast = .warn(
                    "取回失败：\(error.localizedDescription)")
            }
            busyAction = nil
        }
    }

    private func download(_ file: CloudFileItem) {
        busyAction = "download-\(file.id)"
        message = nil
        downloadProgress = 0
        Task {
            do {
                let saved = try await DownloadQueue.shared.perform(
                    title: file.name, totalBytes: file.size
                ) { report, control in
                    try await store.downloadCloudFileToLocal(
                        task: current, file: file,
                        control: control
                    ) { info in
                        report(info)
                        Task { @MainActor in
                            downloadProgress = info.fraction
                        }
                    }
                }
                message = "已下载到本地：\(saved.lastPathComponent)"
                toast = .ok("已下载到本地")
            } catch is CancellationError {
                // Deleted from the queue: already toasted.
            } catch {
                message = error.localizedDescription
                toast = .warn("下载失败：\(error.localizedDescription)")
            }
            downloadProgress = nil
            busyAction = nil
        }
    }
}

struct CloudPlayTimeout: LocalizedError {
    var errorDescription: String? {
        "获取播放地址超时（15 秒），请检查网络后重试"
    }
}

/// A cloud video handed to the player. Either the URL is already
/// known, or `resolve` fetches the signed URL while the player
/// shows its loading stage (v1.8 instant-open).
struct CloudPlayItem: Identifiable {
    let id = UUID()
    var url: URL?
    var headers: [String: String] = [:]
    var title: String = ""
    var resolve: (() async throws
        -> (url: URL, headers: [String: String]))?

    init(url: URL, headers: [String: String] = [:],
         title: String = "") {
        self.url = url
        self.headers = headers
        self.title = title
    }

    init(title: String,
         resolve: @escaping () async throws
            -> (url: URL, headers: [String: String])) {
        self.title = title
        self.resolve = resolve
    }
}
