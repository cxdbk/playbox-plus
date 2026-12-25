import SwiftUI

/// 任务 tab: cloud （光鸭/115) and local tasks in sections with source
/// badges, progress/speed/status, pause/resume, swipe-to-delete, and
/// navigation into task detail (playback there).
struct TaskListView: View {
    @EnvironmentObject private var store: TaskStore
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        NavigationStack {
            Group {
                if store.tasks.isEmpty {
                    EmptyStateView(
                        title: "暂无任务",
                        systemImage: "arrow.down.circle",
                        message: "到「解析」页粘贴 magnet:、ed2k:// 或 http 链接，或导入 .torrent 文件，推荐用光鸭/115 云下载。")
                } else {
                    List {
                        let cloudTasks = store.tasks.filter(\.isCloudTask)
                        let localTasks = store.tasks.filter { !$0.isCloudTask }
                        if !cloudTasks.isEmpty {
                            Section("云下载") {
                                ForEach(cloudTasks) { task in
                                    NavigationLink(value: task.id) {
                                        TaskRow(task: task)
                                    }
                                    .listRowBackground(PBTheme.card)
                                }
                                .onDelete { offsets in
                                    deleteTasks(cloudTasks, at: offsets)
                                }
                            }
                        }
                        if !localTasks.isEmpty {
                            Section("本地下载") {
                                ForEach(localTasks) { task in
                                    NavigationLink(value: task.id) {
                                        TaskRow(task: task)
                                    }
                                    .listRowBackground(PBTheme.card)
                                }
                                .onDelete { offsets in
                                    deleteTasks(localTasks, at: offsets)
                                }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                    // iPad: readable column, centered, not stretched.
                    .pbContentWidth(sizeClass == .regular
                                    ? PBLayout.column : .infinity)
                }
            }
            .background(PBTheme.background)
            .navigationTitle("任务")
            .navigationDestination(for: UUID.self) { id in
                if let task = store.task(id: id) {
                    TaskDetailView(task: task)
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        store.requestedTab = 1
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
    }
}

extension TaskListView {
    fileprivate func deleteTasks(_ tasks: [DownloadTask], at offsets: IndexSet) {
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
                    .background(live.isCloudTask ? PBTheme.accent : PBTheme.card)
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
                if live.status == .downloading {
                    Button {
                        Task { await store.pause(live) }
                    } label: {
                        Image(systemName: "pause.circle.fill")
                    }
                    .buttonStyle(.plain)
                } else if live.status == .paused || live.status == .failed
                            || live.status == .waitingEngine {
                    Button {
                        Task { await store.start(live) }
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(PBTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if live.status == .downloading || live.progress > 0 {
                ProgressView(value: min(max(live.progress, 0), 1))
                    .tint(PBTheme.accent)
                Text(live.isCloudTask ? "云端进度 \(Int(live.progress * 100))%"
                                      : "已下载 \(Int(live.progress * 100))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let error = live.lastError, live.status == .failed {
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
