import SwiftUI

/// 任务 tab: cloud （光鸭/115) and local tasks in sections with source
/// badges, progress/speed/status, pause/resume, swipe-to-delete, and
/// navigation into task detail (playback there).
struct TaskListView: View {
    @EnvironmentObject private var store: TaskStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var toast: PBToast?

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
                        store.requestedTab = 1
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
                Text(live.isCloudTask ? "云端进度 \(Int(live.progress * 100))%"
                                      : "已下载 \(Int(live.progress * 100))%")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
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
