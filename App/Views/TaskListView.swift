import SwiftUI

/// 任务 tab: cloud （光鸭/115) and local tasks in sections with source
/// badges, progress/speed/status, pause/resume, swipe-to-delete, and
/// navigation into task detail (playback there).
struct TaskListView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var queue = DownloadQueue.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var toast: PBToast?

    var body: some View {
        NavigationStack {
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
                                    queueRow(item)
                                        .listRowBackground(
                                            PBTheme.rowFill)
                                }
                                .onDelete { offsets in
                                    for index in offsets {
                                        queue.delete(
                                            queue.items[index].id)
                                    }
                                    PBHaptics.warning()
                                    toast = .ok("已删除下载")
                                }
                                if queue.items.contains(where: {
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
                                        PBTheme.rowFill)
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
                                    HStack(spacing: 8) {
                                        NavigationLink(value: task.id) {
                                            TaskRow(task: task)
                                        }
                                        TaskActionButton(task: task) { toast = $0 }
                                    }
                                    .listRowBackground(PBTheme.rowFill)
                                }
                                .onDelete { offsets in
                                    deleteTasks(cloudTasks, at: offsets)
                                }
                            }
                        }
                        if !localTasks.isEmpty {
                            Section("本地下载") {
                                ForEach(localTasks) { task in
                                    HStack(spacing: 8) {
                                        NavigationLink(value: task.id) {
                                            TaskRow(task: task)
                                        }
                                        TaskActionButton(task: task) { toast = $0 }
                                    }
                                    .listRowBackground(PBTheme.rowFill)
                                }
                                .onDelete { offsets in
                                    deleteTasks(localTasks, at: offsets)
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: PBLayout.tabClearance)
                    }
            .listRowBackground(PBTheme.rowFill)
            .listRowSeparatorTint(Color.white.opacity(0.12))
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
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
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

extension TaskListView {
    fileprivate func queueRow(
        _ item: DownloadQueue.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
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
            // Pause/resume/delete (v1.8.72): row buttons,
            // not only swipe, so they are discoverable.
            HStack(spacing: 16) {
                if item.status == .downloading
                    || item.status == .waiting {
                    Button {
                        queue.pause(item.id)
                        PBHaptics.tap()
                    } label: {
                        Label("暂停", systemImage: "pause.circle")
                    }
                    .accessibilityIdentifier(
                        "queue-pause-\(item.title)")
                }
                if item.status == .paused {
                    Button {
                        queue.resume(item.id)
                        PBHaptics.tap()
                    } label: {
                        Label("继续", systemImage: "play.circle")
                    }
                    .accessibilityIdentifier(
                        "queue-resume-\(item.title)")
                }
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
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue-item-\(item.title)")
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

struct TaskRow: View {
    @EnvironmentObject private var store: TaskStore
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
                    .background(live.isCloudTask ? PBTheme.accent : PBTheme.rowFill)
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


/// Pause/resume button that lives OUTSIDE the row's NavigationLink.
/// In v1.5.0 it was nested inside the link label, where List row
/// navigation frequently swallowed the tap entirely.
struct TaskActionButton: View {
    @EnvironmentObject private var store: TaskStore
    let task: DownloadTask
    var onToast: (PBToast) -> Void = { _ in }
    @State private var busy = false

    private var live: DownloadTask { store.task(id: task.id) ?? task }

    var body: some View {
        if live.status == .downloading {
            Button {
                run { await store.pause(live) }
                    done: {
                        store.task(id: live.id)?.status == .paused
                            ? .ok("已暂停")
                            : .warn(store.task(id: live.id)?.lastError
                                    ?? "暂停失败，请重试")
                    }
            } label: {
                icon("pause.circle.fill")
            }
            .disabled(busy)
            .accessibilityLabel("暂停")
            .accessibilityIdentifier("task-row-pause")
        } else if live.status == .paused || live.status == .failed
                    || live.status == .waitingEngine {
            Button {
                run { await store.start(live) }
                    done: {
                        let after = store.task(id: live.id)
                        return after?.status == .downloading
                            ? .ok("已开始下载")
                            : .warn(after?.lastError ?? "启动失败，请重试")
                    }
            } label: {
                icon("play.circle.fill")
                    .foregroundStyle(PBTheme.accent)
            }
            .disabled(busy)
            .accessibilityLabel("开始下载")
            .accessibilityIdentifier("task-row-start")
        }
    }

    @ViewBuilder
    private func icon(_ name: String) -> some View {
        if busy {
            ProgressView().controlSize(.small)
                .frame(width: 30, height: 30)
        } else {
            Image(systemName: name)
                .font(.title3)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
    }

    private func run(_ action: @escaping () async -> Void,
                     done: @escaping () -> PBToast) {
        guard !busy else { return }
        busy = true
        Task {
            await action()
            busy = false
            onToast(done())
        }
    }
}
