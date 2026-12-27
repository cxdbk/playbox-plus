import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 首页: quick parse entry, recent tasks, local videos.
/// v1 intentionally has no built-in video sources (original PlayBox
/// sources are not replicated in this build).
struct HomeView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var mounts =
        MountedFolderStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showingTorrentImporter = false
    @State private var importError: String?
    @State private var toast: PBToast?
    @State private var navPath: [HomeRoute] = []
    @SceneStorage("pb-nav-home-v1")
    private var storedNavPath = ""

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    quickActions
                    // v1.8.58: 解析 merged into 首页 — paste above
                    // (or type/import here), preview + cloud/local
                    // download actions render right below.
                    ParseSectionView()
                    recentSection
                    localSection
                }
                .padding(.horizontal, sizeClass == .regular ? 24 : 16)
                .padding(.top, sizeClass == .regular ? 24 : 16)
                .padding(.bottom, (sizeClass == .regular ? 24 : 16)
                         + PBLayout.tabClearance)
                .pbContentWidth(PBLayout.wide)
            }
            .pbToast($toast)
            .pbGlassBackground()
            .navigationTitle("PlayBox+")
        .pbGlassBar(.navigationBar)
            .navigationDestination(for: HomeRoute.self) { route in
                destination(route)
            }
            .onReceive(NotificationCenter.default
                .publisher(for: .pbPopToRoot)) { note in
                if note.object as? Int == 0 {
                    navPath = []
                    if !PBNavRestore.isUITest {
                        storedNavPath = ""
                    }
                }
            }
            .pbRestoreNavPath($navPath, stored: $storedNavPath) {
                PBNavRestore.sanitizedHomePath(
                    $0,
                    taskIDs: Set(store.tasks.map(\.id)),
                    mountedIDs: Set(mounts.folders.map(\.id)))
            }
            .fileImporter(
                isPresented: $showingTorrentImporter,
                allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]
            ) { result in
                switch result {
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Data(contentsOf: url)
                        store.pendingTorrent = (name: url.lastPathComponent, data: data)
                    } catch {
                        importError = error.localizedDescription
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .alert("导入失败", isPresented: .constant(importError != nil)) {
                Button("好") { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
    }

    @ViewBuilder
    private func destination(_ route: HomeRoute) -> some View {
        switch route {
        case .task(let id):
            if let task = store.task(id: id) {
                TaskDetailView(task: task)
            } else {
                Text("任务已删除").foregroundStyle(.secondary)
            }
        case .favorites:
            FavoritesView(sourceRoute: { HomeRoute.source($0) })
        case .guangyaDrive:
            GuangYaDriveView()
        case .localFiles:
            LocalFilesView(
                mountedRoute: { HomeRoute.mountedFolder($0.id) })
        case .source(let video):
            SourceDetailView(video: video)
        case .mountedFolder(let id):
            if let folder = mounts.folders.first(
                where: { $0.id == id }) {
                MountedFolderDetailView(folder: folder)
            } else {
                Text("挂载已移除").foregroundStyle(.secondary)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("磁力 · ed2k · torrent 解析")
                .font(sizeClass == .regular ? .largeTitle.bold() : .title2.bold())
            Text("粘贴链接或导入种子，云下载优先，本地兜底。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private var quickActions: some View {
        // iPad: the two entries sit side by side instead of stacking
        // full-width bars across a wide canvas.
        let layout = sizeClass == .regular
            ? AnyLayout(HStackLayout(spacing: 12))
            : AnyLayout(VStackLayout(spacing: 10))
        return layout {
            Button {
                if let pasted = UIPasteboard.general.string,
                   !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    store.pendingParseText = pasted
                } else {
                    PBHaptics.warning()
                    toast = .warn("剪贴板里没有链接，先复制 magnet/ed2k 链接再点")
                }
            } label: {
                Label("粘贴链接解析", systemImage: "doc.on.clipboard")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.pbProminent())
            .accessibilityIdentifier("home-paste-parse")

            Button {
                showingTorrentImporter = true
            } label: {
                Label("导入 .torrent", systemImage: "doc.badge.plus")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.pbBordered())
            .accessibilityIdentifier("home-import-torrent")
        }
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近任务").font(.headline)
                Spacer()
                if !store.tasks.isEmpty {
                    Button("全部") { store.requestedTab = 2 }
                        .accessibilityIdentifier("home-all-tasks")
                        .font(.subheadline)
                }
            }
            if store.tasks.isEmpty {
                Text("暂无任务，解析链接后会出现在这里。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .pbCard()
            } else if sizeClass == .regular {
                // iPad: recent tasks as a multi-column card grid.
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 300), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(Array(store.tasks.prefix(8))) { task in
                        NavigationLink(value: HomeRoute.task(task.id)) {
                            TaskRow(task: task)
                                .pbCard()
                        }
                        .buttonStyle(.pbPlain)
                    }
                }
            } else {
                ForEach(Array(store.tasks.prefix(5))) { task in
                    NavigationLink(value: HomeRoute.task(task.id)) {
                        TaskRow(task: task)
                            .pbCard()
                    }
                    .buttonStyle(.pbPlain)
                }
            }
        }
    }

    private var localSection: some View {
        VStack(spacing: 10) {
            NavigationLink(value: HomeRoute.favorites) {
                HStack {
                    Image(systemName: "star.fill")
                        .foregroundStyle(PBTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("我的收藏")
                        Text(favorites.items.isEmpty
                             ? "收藏的磁链和视频源剧集都在这里"
                             : "\(favorites.items.count) 条收藏 · 磁链与剧集")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .pbCard()
            }
            .buttonStyle(.pbPlain)
            .accessibilityIdentifier("home-favorites")

            NavigationLink(value: HomeRoute.guangyaDrive) {
                HStack {
                    Image(systemName: "cloud.fill")
                        .foregroundStyle(PBTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("光鸭云盘")
                        Text("九宫格管理云端文件：重命名、删除、拖动、下载")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .pbCard()
            }
            .buttonStyle(.pbPlain)
            .accessibilityIdentifier("home-guangya-drive")

            NavigationLink(value: HomeRoute.localFiles) {
            HStack {
                Image(systemName: "film.stack")
                    .foregroundStyle(PBTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已下载文件")
                    Text("本地下载完成的文件 · 播放记录单独分区")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
                .pbCard()
            }
            .buttonStyle(.pbPlain)
            .accessibilityIdentifier("home-local-files")
        }
    }
}
