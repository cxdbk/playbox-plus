import SwiftUI

/// 首页: quick parse entry, recent tasks, local videos.
/// v1 intentionally has no built-in video sources (original PlayBox
/// sources are not replicated in this build).
struct HomeView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var mounts =
        MountedFolderStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var navPath: [HomeRoute] = []
    @SceneStorage("pb-nav-home-v1")
    private var storedNavPath = ""
    /// The drive's breadcrumb chain lives under its own
    /// key; Home clears it when the user pops out of
    /// the drive (intentional exit = sub-stack popped),
    /// but not on tab/shell switches or process death,
    /// where the chain must restore.
    @SceneStorage("pb-nav-guangya-v1")
    private var storedGuangyaPath = ""
    @State private var previousNavPath: [HomeRoute] = []
    @State private var continueItems: [PlayHistoryEntry] = []
    @State private var continuePlayItem: CloudPlayItem?

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    // 解析 merged into 首页: the ONE paste/import
                    // button group lives in ParseSectionView's
                    // input card (the old quickActions duplicate
                    // above it was removed — iPad screenshot
                    // 2026-12-27 showed both groups at once).
                    ParseSectionView()
                    continueSection
                    recentSection
                    localSection
                }
                .padding(.horizontal, sizeClass == .regular ? 24 : 16)
                .padding(.top, sizeClass == .regular ? 24 : 16)
                .padding(.bottom, (sizeClass == .regular ? 24 : 16)
                         + PBLayout.tabClearance)
                .pbContentWidth(PBLayout.wide)
            }
            .pbGlassBackground()
            .navigationTitle("PlayBox+")
        .pbGlassBar(.navigationBar)
            .navigationDestination(for: HomeRoute.self) { route in
                destination(route)
            }
            .onAppear {
                continueItems = PlayHistory.continueWatching()
            }
            .fullScreenCover(item: $continuePlayItem,
                             onDismiss: {
                continueItems = PlayHistory.continueWatching()
            }) { item in
                PlayerView(cloudItem: item)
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
            .pbRestoreNavPath(
                $navPath, stored: $storedNavPath,
                storageKey: PBNavRestore.homeKey) {
                PBNavRestore.sanitizedHomePath(
                    $0,
                    taskIDs: Set(store.tasks.map(\.id)),
                    mountedIDs: Set(mounts.folders.map(\.id)))
            }
            .onChange(of: navPath) { newPath in
                if previousNavPath.contains(.guangyaDrive),
                   !newPath.contains(.guangyaDrive),
                   !PBNavRestore.isUITest {
                    storedGuangyaPath = ""
                    PBNavRestore.setDurableValue(
                        "", forKey: PBNavRestore.guangyaKey)
                }
                previousNavPath = newPath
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

    /// 继续观看: unfinished history with a progress
    /// bar; tap resumes (the player seeks to the saved
    /// position itself). Hidden when nothing qualifies.
    @ViewBuilder
    private var continueSection: some View {
        if !continueItems.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("继续观看").font(.headline)
                    .accessibilityIdentifier("home-continue-title")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(continueItems) { entry in
                            continueCard(entry)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func continueCard(
        _ entry: PlayHistoryEntry
    ) -> some View {
        Button {
            guard let url = entry.url else { return }
            PBHaptics.tap()
            continuePlayItem = CloudPlayItem(
                url: url, title: entry.title)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: entry.isLocal
                          ? "film" : "cloud")
                        .foregroundStyle(PBTheme.accent)
                    Spacer()
                    Image(systemName: "play.circle.fill")
                        .foregroundStyle(PBTheme.accent)
                }
                Text(entry.title)
                    .font(.subheadline.bold())
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity,
                           minHeight: 36,
                           alignment: .topLeading)
                if let fraction = entry.progressFraction {
                    ProgressView(value: fraction)
                        .tint(PBTheme.accent)
                }
                Text(continueSubtitle(entry))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .pbCard()
            .frame(width: 232, alignment: .leading)
        }
        .buttonStyle(.pbPlain)
        .accessibilityIdentifier(
            "home-continue-\(entry.title)")
        .contextMenu {
            Button(role: .destructive) {
                PlayHistory.remove(
                    urlString: entry.urlString)
                continueItems =
                    PlayHistory.continueWatching()
            } label: {
                Label("移除记录", systemImage: "trash")
            }
        }
    }

    private func continueSubtitle(
        _ entry: PlayHistoryEntry
    ) -> String {
        func clock(_ seconds: Double) -> String {
            let total = Int(seconds)
            return "\(total / 60):"
                + String(format: "%02d", total % 60)
        }
        if let remaining = entry.remainingSeconds {
            return "看到 \(clock(entry.position))"
                + " · 还剩 \(clock(remaining))"
        }
        return "看到 \(clock(entry.position))"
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
