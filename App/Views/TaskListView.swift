import SwiftUI

/// 任务 tab: cloud （光鸭/115) and local tasks in sections with source
/// badges, progress/speed/status, swipe-to-delete, and navigation
/// into task detail.
///
/// Each row's title line carries play + download buttons on the
/// right (outside the NavigationLink, so List navigation cannot
/// swallow the tap): play uses the existing entries (cloud result
/// file / local stream-while-downloading), download means
/// 下载到本地 for a finished cloud task and 继续/暂停 for a local
/// one. Multi-select mode （选择 in the toolbar) batch-deletes
/// queue items and tasks behind a confirmation; files are kept,
/// matching swipe-to-delete.
struct TaskListView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var queue = DownloadQueue.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var toast: PBToast?
    @State private var playItem: CloudPlayItem?
    @State private var selecting = false
    @State private var selectedTaskIDs: Set<UUID> = []
    @State private var selectedQueueIDs: Set<UUID> = []
    @State private var showBatchDeleteConfirm = false
    @State private var navPath: [UUID] = []
    @SceneStorage("pb-nav-tasks-v1")
    private var storedNavPath = ""

    private var totalCount: Int { store.tasks.count + queue.items.count }
    private var selectedCount: Int {
        selectedTaskIDs.count + selectedQueueIDs.count
    }
    private var allSelected: Bool {
        totalCount > 0 && selectedCount == totalCount
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            Group {
                if store.tasks.isEmpty && queue.items.isEmpty {
                    EmptyStateView(
                        title: "暂无任务",
                        systemImage: "arrow.down.circle",
                        message: "到「首页」粘贴 magnet:、ed2k:// 或 http 链接，或导入 .torrent 文件，推荐用光鸭/115 云下载。")
                } else {
                    List {
                        if !queue.items.isEmpty {
                            Section {
                                ForEach(queue.items) { item in
                                    queueRowView(item)
                                        .listRowBackground(
                                            themeStore.rowFill)
                                }
                                .onDelete { offsets in
                                    for index in offsets {
                                        queue.delete(
                                            queue.items[index].id)
                                    }
                                    PBHaptics.warning()
                                    toast = .ok("已删除下载")
                                }
                                .deleteDisabled(selecting)
                                if !selecting && queue.items.contains(where: {
                                    $0.status == .completed
                                        || $0.status == .failed
                                }) {
                                    Button("清除已完成") {
                                        queue.clearFinished()
                                        PBHaptics.tap()
                                    }
                                    .font(.subheadline)
                                    .accessibilityIdentifier(
                                        "queue-clear-finished")
                                    .listRowBackground(
                                        themeStore.rowFill)
                                }
                            } header: {
                                Text("下载队列")
                                    .accessibilityIdentifier(
                                        "download-queue-section")
                            }
                        }
                        let cloudTasks = store.tasks.filter(\.isCloudTask)
                        let localTasks = store.tasks.filter { !$0.isCloudTask }
                        if !cloudTasks.isEmpty {
                            Section("云下载") {
                                ForEach(cloudTasks) { task in
                                    taskRowView(task)
                                        .listRowBackground(themeStore.rowFill)
                                }
                                .onDelete { offsets in
                                    deleteTasks(cloudTasks, at: offsets)
                                }
                                .deleteDisabled(selecting)
                            }
                        }
                        if !localTasks.isEmpty {
                            Section("本地下载") {
                                ForEach(localTasks) { task in
                                    taskRowView(task)
                                        .listRowBackground(themeStore.rowFill)
                                }
                                .onDelete { offsets in
                                    deleteTasks(localTasks, at: offsets)
                                }
                                .deleteDisabled(selecting)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 0) {
                            if selecting { selectionBar }
                            Color.clear.frame(height: PBLayout.tabClearance)
                        }
                    }
            .listRowBackground(themeStore.rowFill)
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
                    // iPad: readable column, centered, not stretched.
                    .pbContentWidth(sizeClass == .regular
                                    ? PBLayout.column : .infinity)
                }
            }
            .pbToast($toast)
            .pbGlassBackground()
            .navigationTitle("任务")
        .pbGlassBar(.navigationBar)
            .navigationDestination(for: UUID.self) { id in
                if let task = store.task(id: id) {
                    TaskDetailView(task: task)
                }
            }
            .fullScreenCover(item: $playItem) { item in
                PlayerView(cloudItem: item)
            }
            .confirmationDialog(
                "删除所选任务？",
                isPresented: $showBatchDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除 \(selectedCount) 项", role: .destructive) {
                    performBatchDelete()
                }
                .accessibilityIdentifier("task-batch-delete-confirm")
                Button("取消", role: .cancel) {}
            } message: {
                Text("只删除任务记录，已下载到本地的文件和云盘里的文件都保留；下载队列里正在下载的会取消。")
            }
            .onChange(of: store.tasks.map(\.id)) { ids in
                selectedTaskIDs.formIntersection(ids)
                exitSelectingIfEmpty()
            }
            .onChange(of: queue.items.map(\.id)) { ids in
                selectedQueueIDs.formIntersection(ids)
                exitSelectingIfEmpty()
            }
            .onReceive(NotificationCenter.default
                .publisher(for: .pbPopToRoot)) { note in
                if note.object as? Int == 2 {
                    navPath = []
                    if !PBNavRestore.isUITest {
                        storedNavPath = ""
                    }
                }
            }
            // Restore the detail stack after process
            // death; drop ids whose task was deleted
            // meanwhile instead of landing on a blank page.
            .pbRestoreNavPath(
                $navPath, stored: $storedNavPath,
                storageKey: PBNavRestore.tasksKey) {
                PBNavRestore.sanitizedTaskPath(
                    $0, taskIDs: Set(store.tasks.map(\.id)))
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(selecting ? "完成" : "选择") {
                        selecting.toggle()
                        if !selecting {
                            selectedTaskIDs.removeAll()
                            selectedQueueIDs.removeAll()
                        }
                        PBHaptics.tap()
                    }
                    .accessibilityIdentifier("task-select-toggle")
                    .disabled(totalCount == 0)
                    if !selecting {
                        Button {
                            store.requestedTab = 0
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("新建解析任务")
                        .accessibilityIdentifier("task-add")
                    }
                }
            }
        }
    }

    // MARK: - Multi-select

    private var selectionBar: some View {
        HStack(spacing: 18) {
            Text("已选 \(selectedCount)")
                .font(.subheadline.bold())
                .accessibilityIdentifier("task-selected-count")
            Button(allSelected ? "取消全选" : "全选") {
                if allSelected {
                    selectedTaskIDs.removeAll()
                    selectedQueueIDs.removeAll()
                } else {
                    selectedTaskIDs = Set(store.tasks.map(\.id))
                    selectedQueueIDs = Set(queue.items.map(\.id))
                }
                PBHaptics.tap()
            }
            .font(.subheadline)
            .accessibilityIdentifier("task-select-all")
            .disabled(totalCount == 0)
            Spacer()
            Button(role: .destructive) {
                showBatchDeleteConfirm = true
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selectedCount == 0)
            .accessibilityIdentifier("task-batch-delete")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pbGlassBottomBar()
    }

    private func exitSelectingIfEmpty() {
        if selecting && totalCount == 0 {
            selecting = false
            selectedTaskIDs.removeAll()
            selectedQueueIDs.removeAll()
        }
    }

    private func performBatchDelete() {
        let queueIDs = selectedQueueIDs
        let tasks = store.tasks.filter { selectedTaskIDs.contains($0.id) }
        let count = queueIDs.count + tasks.count
        guard count > 0 else { return }
        selectedTaskIDs.removeAll()
        selectedQueueIDs.removeAll()
        selecting = false
        for id in queueIDs { queue.delete(id) }
        Task {
            for task in tasks {
                await store.remove(task, deleteFiles: false)
            }
            PBHaptics.success()
            toast = .ok("已删除 \(count) 项（文件保留）")
        }
    }

    @ViewBuilder
    private func checkmark(_ isSelected: Bool) -> some View {
        Image(systemName: isSelected
              ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(isSelected ? PBTheme.accent : .secondary)
            .padding(.top, 2)
    }

    /// One task row. In multi-select the whole row toggles the
    /// checkmark and navigation / title buttons are gone, so a
    /// tap can never open detail or start playback by accident.
    @ViewBuilder
    fileprivate func taskRowView(_ task: DownloadTask) -> some View {
        if selecting {
            HStack(alignment: .top, spacing: 10) {
                checkmark(selectedTaskIDs.contains(task.id))
                TaskRow(task: task)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                PBHaptics.tap()
                if selectedTaskIDs.contains(task.id) {
                    selectedTaskIDs.remove(task.id)
                } else {
                    selectedTaskIDs.insert(task.id)
                }
            }
            .accessibilityIdentifier("task-select-row-\(task.title)")
        } else {
            HStack(alignment: .top, spacing: 8) {
                NavigationLink(value: task.id) {
                    TaskRow(task: task)
                }
                TaskTitleButtons(task: task,
                                 onPlay: { playItem = $0 },
                                 onToast: { toast = $0 })
            }
        }
    }

    @ViewBuilder
    fileprivate func queueRowView(
        _ item: DownloadQueue.Item) -> some View {
        if selecting {
            HStack(alignment: .top, spacing: 10) {
                checkmark(selectedQueueIDs.contains(item.id))
                queueRow(item, selecting: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                PBHaptics.tap()
                if selectedQueueIDs.contains(item.id) {
                    selectedQueueIDs.remove(item.id)
                } else {
                    selectedQueueIDs.insert(item.id)
                }
            }
            .accessibilityIdentifier("queue-select-row-\(item.title)")
        } else {
            queueRow(item, selecting: false)
        }
    }
}

extension TaskListView {
    fileprivate func queueRow(
        _ item: DownloadQueue.Item, selecting: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(item.title)
                    .lineLimit(2)
                    .font(.headline)
                Spacer()
                Text(item.status.label)
                    .font(.caption2.bold())
                    .foregroundStyle(
                        item.status == .failed ? .red
                        : item.status == .completed
                        ? .green : PBTheme.accent)
                    .padding(.top, 3)
                if !selecting {
                    queuePlayButton(item)
                    queueDownloadButton(item)
                }
            }
            if item.status == .downloading
                || item.status == .waiting
                || item.fraction > 0 {
                ProgressView(
                    value: min(max(item.fraction, 0), 1))
                    .tint(PBTheme.accent)
            }
            HStack(spacing: 10) {
                Text(item.sizeText)
                if item.status == .downloading {
                    Text(item.speedText)
                        .foregroundStyle(PBTheme.accent)
                    Text(item.etaText)
                }
                Spacer()
                if item.totalBytes > 0 {
                    Text("\(Int(item.fraction * 100))%")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let error = item.errorText,
               item.status == .failed {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            if !selecting {
                // Pause/resume moved to the title line; delete
                // stays as a labelled row button so it is
                // discoverable without swiping (v1.8.72).
                HStack(spacing: 16) {
                    Button(role: .destructive) {
                        queue.delete(item.id)
                        PBHaptics.warning()
                        toast = .ok("已删除下载")
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .accessibilityIdentifier(
                        "queue-delete-\(item.title)")
                    Spacer()
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue-item-\(item.title)")
    }

    /// Queue items carry no file URL, so playback is only
    /// offered once the download finished and the file is
    /// actually in Downloads (GuangYa renames on collision
    /// with a "-guangya" suffix, check that too).
    private func queueLocalFile(_ item: DownloadQueue.Item) -> URL? {
        guard item.status == .completed else { return nil }
        let mediaExtensions = ["mp4", "m4v", "mov", "mkv", "avi",
                               "rmvb", "rm", "flv", "wmv", "ts",
                               "m2ts", "webm", "mpg", "mpeg", "vob",
                               "asf", "mp3", "m4a", "aac", "flac",
                               "wav", "ogg", "opus"]
        guard mediaExtensions.contains(
            (item.title as NSString).pathExtension.lowercased())
        else { return nil }
        let safeName = item.title
            .replacingOccurrences(of: "/", with: "_")
        let base = (safeName as NSString).deletingPathExtension
        let ext = (safeName as NSString).pathExtension
        let candidates = [
            safeName,
            ext.isEmpty ? "\(base)-guangya" : "\(base)-guangya.\(ext)",
        ]
        return candidates
            .map { store.downloadsDirectory.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    @ViewBuilder
    private func queuePlayButton(
        _ item: DownloadQueue.Item) -> some View {
        let file = queueLocalFile(item)
        Button {
            if let file {
                PBHaptics.tap()
                playItem = CloudPlayItem(url: file, title: item.title)
            }
        } label: {
            TaskTitleIcon(name: "play.circle.fill",
                          enabled: file != nil)
        }
        .buttonStyle(.borderless)
        .disabled(file == nil)
        .accessibilityLabel(file == nil ? "下载完成后可播放" : "播放")
        .accessibilityIdentifier("queue-play-\(item.title)")
    }

    @ViewBuilder
    private func queueDownloadButton(
        _ item: DownloadQueue.Item) -> some View {
        switch item.status {
        case .downloading, .waiting:
            Button {
                queue.pause(item.id)
                PBHaptics.tap()
            } label: {
                TaskTitleIcon(name: "pause.circle.fill", enabled: true)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("暂停下载")
            .accessibilityIdentifier("queue-pause-\(item.title)")
        case .paused:
            Button {
                queue.resume(item.id)
                PBHaptics.tap()
            } label: {
                TaskTitleIcon(name: "arrow.down.circle.fill",
                              enabled: true)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("继续下载")
            .accessibilityIdentifier("queue-resume-\(item.title)")
        case .completed:
            Button {} label: {
                TaskTitleIcon(name: "checkmark.circle.fill",
                              enabled: false)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .accessibilityLabel("已下载到本地")
            .accessibilityIdentifier("queue-downloaded-\(item.title)")
        case .failed:
            Button {} label: {
                TaskTitleIcon(name: "arrow.down.circle",
                              enabled: false)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .accessibilityLabel("下载失败")
            .accessibilityIdentifier("queue-download-\(item.title)")
        }
    }

    fileprivate func deleteTasks(_ tasks: [DownloadTask], at offsets: IndexSet) {
        PBHaptics.warning()
        toast = .ok("已删除任务（文件保留）")
        for index in offsets {
            let task = tasks[index]
            Task { await store.remove(task, deleteFiles: false) }
        }
    }
}

/// Title-line icon shared by task and queue rows: accent when
/// the action is available, dimmed when it is not yet.
struct TaskTitleIcon: View {
    let name: String
    let enabled: Bool
    var busy = false

    var body: some View {
        Group {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: name)
                    .font(.title3)
                    .foregroundStyle(enabled
                                     ? PBTheme.accent : .secondary)
                    .opacity(enabled ? 1 : 0.45)
            }
        }
        .frame(width: 32, height: 32)
        .contentShape(Rectangle())
    }
}

struct TaskRow: View {
    @EnvironmentObject private var store: TaskStore
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    let task: DownloadTask

    private var live: DownloadTask {
        store.task(id: task.id) ?? task
    }

    /// Size + realtime speed + ETA in the row itself
    /// (v1.8.66; previously only task detail had ETA).
    private var taskProgressLine: String {
        let percent = Int(live.progress * 100)
        var parts = [live.isCloudTask
                     ? "云端进度 \(percent)%"
                     : "已下载 \(percent)%"]
        if let stats = store.liveStats[live.id],
           live.status == .downloading {
            if let total = live.totalSize, total > 0 {
                let done = ByteCountFormatter.string(
                    fromByteCount: stats.downloadedBytes,
                    countStyle: .file)
                let all = ByteCountFormatter.string(
                    fromByteCount: total, countStyle: .file)
                parts.append("\(done) / \(all)")
            }
            if stats.downloadRate > 0 {
                parts.append(ByteCountFormatter.string(
                    fromByteCount: stats.downloadRate,
                    countStyle: .file) + "/s")
                if let total = live.totalSize,
                   total > stats.downloadedBytes {
                    let eta = Double(total - stats.downloadedBytes)
                        / Double(stats.downloadRate)
                    parts.append("剩余 "
                        + DownloadQueue.Item.durationText(eta))
                }
            }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(live.title)
                .lineLimit(2)
                .font(.headline)
            HStack(spacing: 8) {
                Text(live.sourceBadge)
                    .font(.caption2.bold())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(live.isCloudTask ? PBTheme.accent : themeStore.rowFill)
                    .foregroundStyle(live.isCloudTask ? .black : .secondary)
                    .clipShape(Capsule())
                Text(live.kind.label)
                Text(live.formattedSize)
                Text(live.isCloudTask ? (live.cloudStatusText ?? live.status.label)
                                      : live.status.label)
                    .foregroundStyle(live.status == .waitingEngine ? .orange : .secondary)
                    .lineLimit(1)
                if let stats = store.liveStats[live.id],
                   live.status == .downloading, stats.downloadRate > 0 {
                    Text("\(ByteCountFormatter.string(fromByteCount: stats.downloadRate, countStyle: .file))/s")
                        .foregroundStyle(PBTheme.accent)
                }
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if live.status == .downloading || live.progress > 0 {
                ProgressView(value: min(max(live.progress, 0), 1))
                    .tint(PBTheme.accent)
                Text(taskProgressLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(
                        "task-progress-\(live.title)")
            }
            if let error = live.lastError, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

/// Play + download buttons on the task title line, OUTSIDE the
/// row's NavigationLink (a button nested in the link label had
/// its tap swallowed by row navigation, v1.5.0).
///
/// Play: finished cloud task -> largest media result file, opened
/// instantly with the signed URL resolved inside the player
/// (same entry as task detail); local task -> largest selected
/// media file streamed while downloading (same entry as detail's
/// 在线播放）. Anything not playable yet shows a dimmed button.
/// Download: finished cloud task -> all result files into the
/// download queue; unfinished cloud task -> resubmit/continue,
/// dimmed while the server is still working; local task ->
/// start/continue, pause while downloading, checkmark when done.
struct TaskTitleButtons: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites =
        FavoritesStore.shared
    let task: DownloadTask
    var onPlay: (CloudPlayItem) -> Void = { _ in }
    var onToast: (PBToast) -> Void = { _ in }
    @State private var busy = false

    private var live: DownloadTask { store.task(id: task.id) ?? task }

    /// Largest media file the user selected (nil selection = all).
    private var playableFile: TaskFile? {
        let selected = live.selectedFileIndexes
        return live.files
            .filter { $0.isMedia }
            .filter { file in
                guard let selected else { return true }
                return file.index.map(selected.contains) ?? true
            }
            .max { $0.length < $1.length }
    }

    private var canPlay: Bool {
        if live.isCloudTask { return live.status == .completed }
        return live.kind != .http && playableFile != nil
    }

    var body: some View {
        HStack(spacing: 2) {
            favoriteButton
            playButton
            downloadButton
        }
        .padding(.top, 2)
    }

    /// 任务磁链收藏 (user 2026-12-31): magnet/ed2k/
    /// http tasks favorite their original link into
    /// 我的收藏, same snapshot as 解析预览.
    @ViewBuilder
    private var favoriteButton: some View {
        let link = live.source.trimmingCharacters(
            in: .whitespaces)
        if link.hasPrefix("magnet:")
            || link.hasPrefix("ed2k://")
            || link.hasPrefix("http") {
            let favorite = FavoriteItem.link(
                link, title: live.title,
                infoHash: live.infoHash,
                totalSize: live.totalSize)
            let favorited = favorites.contains(favorite)
            Button {
                let now = favorites.toggle(favorite)
                if now { PBHaptics.success() }
                onToast(.ok(now
                    ? "已收藏到「我的收藏」"
                    : "已取消收藏"))
            } label: {
                TaskTitleIcon(
                    name: favorited
                        ? "star.fill" : "star",
                    enabled: true)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(
                favorited ? "已收藏" : "收藏")
            .accessibilityIdentifier(
                "task-row-favorite-\(live.title)")
            .accessibilityAddTraits(
                favorited ? .isSelected : [])
        }
    }

    private var playButton: some View {
        Button {
            play()
        } label: {
            TaskTitleIcon(name: "play.circle.fill", enabled: canPlay)
        }
        .buttonStyle(.borderless)
        .disabled(!canPlay || busy)
        .accessibilityLabel(canPlay ? "播放" : "暂不能播放")
        .accessibilityIdentifier("task-row-play-\(live.title)")
    }

    @ViewBuilder
    private var downloadButton: some View {
        if live.isCloudTask {
            cloudDownloadButton
        } else if live.status == .downloading {
            Button {
                run { await store.pause(live) }
                    done: {
                        store.task(id: live.id)?.status == .paused
                            ? .ok("已暂停")
                            : .warn(store.task(id: live.id)?.lastError
                                    ?? "暂停失败，请重试")
                    }
            } label: {
                TaskTitleIcon(name: "pause.circle.fill",
                              enabled: true, busy: busy)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityLabel("暂停下载")
            .accessibilityIdentifier("task-row-pause")
        } else if live.status == .completed {
            Button {} label: {
                TaskTitleIcon(name: "checkmark.circle.fill",
                              enabled: false)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .accessibilityLabel("已下载到本地")
            .accessibilityIdentifier("task-row-downloaded-\(live.title)")
        } else if live.kind == .http {
            Button {} label: {
                TaskTitleIcon(name: "arrow.down.circle", enabled: false)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .accessibilityLabel("HTTP 链接请用云下载")
            .accessibilityIdentifier("task-row-download-\(live.title)")
        } else {
            // paused / failed / waitingEngine / queued: (re)start.
            Button {
                run { await store.start(live) }
                    done: {
                        let after = store.task(id: live.id)
                        return after?.status == .downloading
                            ? .ok("已开始下载")
                            : .warn(after?.lastError ?? "启动失败，请重试")
                    }
            } label: {
                TaskTitleIcon(name: "arrow.down.circle.fill",
                              enabled: true, busy: busy)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityLabel("继续下载")
            .accessibilityIdentifier("task-row-start")
        }
    }

    @ViewBuilder
    private var cloudDownloadButton: some View {
        if live.status == .completed || live.progress >= 1 {
            Button {
                downloadCloudFiles()
            } label: {
                TaskTitleIcon(name: "arrow.down.circle.fill",
                              enabled: true, busy: busy)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityLabel("取回本地")
            .accessibilityIdentifier("task-row-download-\(live.title)")
        } else if live.status == .failed || live.cloudTaskID == nil {
            Button {
                run { await store.resubmitCloud(live) }
                    done: {
                        let after = store.task(id: live.id)
                        return after?.status == .failed
                            ? .warn(after?.lastError ?? "重新提交失败")
                            : .ok("已重新提交到云端")
                    }
            } label: {
                TaskTitleIcon(name: "arrow.down.circle.fill",
                              enabled: true, busy: busy)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityLabel("重新提交云下载")
            .accessibilityIdentifier("task-row-download-\(live.title)")
        } else if live.status == .paused {
            Button {
                run { await store.start(live) }
                    done: {
                        let after = store.task(id: live.id)
                        return after?.status == .paused
                            ? .warn(after?.lastError ?? "继续失败，请重试")
                            : .ok("已继续云下载")
                    }
            } label: {
                TaskTitleIcon(name: "arrow.down.circle.fill",
                              enabled: true, busy: busy)
            }
            .buttonStyle(.borderless)
            .disabled(busy)
            .accessibilityLabel("继续云下载")
            .accessibilityIdentifier("task-row-download-\(live.title)")
        } else {
            // Server still working: nothing to download yet.
            Button {} label: {
                TaskTitleIcon(name: "arrow.down.circle", enabled: false)
            }
            .buttonStyle(.borderless)
            .disabled(true)
            .accessibilityLabel("云端下载中，完成后可下载到本地")
            .accessibilityIdentifier("task-row-download-\(live.title)")
        }
    }

    private func play() {
        PBHaptics.tap()
        let task = live
        let store = store
        if task.isCloudTask {
            // Instant-open like task detail: the player shows
            // its loading stage while the result file list and
            // signed URL resolve (15s deadline).
            onPlay(CloudPlayItem(title: task.title) {
                try await withThrowingTaskGroup(
                    of: (url: URL, headers: [String: String]).self
                ) { group in
                    group.addTask {
                        let files = try await store.cloudFiles(for: task)
                        guard let file = CloudFileItem
                            .largestMedia(in: files)
                        else {
                            throw TaskPlayError.noMediaFile
                        }
                        return try await store.cloudPlayURL(
                            for: task, file: file)
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 15_000_000_000)
                        throw CloudPlayTimeout()
                    }
                    let first = try await group.next()!
                    group.cancelAll()
                    return first
                }
            })
        } else if let file = playableFile {
            onPlay(CloudPlayItem(title: file.path) {
                (try await store.streamURL(for: task, file: file), [:])
            })
        }
    }

    /// Finished cloud task: queue every result file for local
    /// download. Busy only covers fetching the file list; the
    /// transfers themselves report in the 下载队列 section.
    private func downloadCloudFiles() {
        guard !busy else { return }
        busy = true
        PBHaptics.tap()
        let task = live
        let store = store
        Task {
            do {
                let files = try await store.cloudFiles(for: task)
                    .filter { !$0.isDir }
                busy = false
                guard !files.isEmpty else {
                    onToast(.warn("云端没定位到结果文件，请进任务详情查看"))
                    return
                }
                for file in files {
                    Task {
                        _ = try? await DownloadQueue.shared.perform(
                            title: file.name, totalBytes: file.size
                        ) { report, control in
                            try await store.downloadCloudFileToLocal(
                                task: task, file: file,
                                control: control, progress: report)
                        }
                    }
                }
                onToast(.ok(files.count == 1
                            ? "已加入下载队列"
                            : "已加入下载队列（\(files.count) 个文件）"))
            } catch {
                busy = false
                onToast(.warn("下载失败：\(error.localizedDescription)"))
            }
        }
    }

    private func run(_ action: @escaping () async -> Void,
                     done: @escaping () -> PBToast) {
        guard !busy else { return }
        busy = true
        PBHaptics.tap()
        Task {
            await action()
            busy = false
            onToast(done())
        }
    }
}

enum TaskPlayError: LocalizedError {
    case noMediaFile

    var errorDescription: String? {
        "云端结果里没有可播放的视频文件，请进任务详情查看文件列表"
    }
}
