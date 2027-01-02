import SwiftUI
import UIKit
import CommonCrypto
import UniformTypeIdentifiers

/// 视频源 tab (v1.8.39): left-top source picker,
/// category row, poster grid (九宫格) with paging,
/// search, detail + episode playback. Collection APIs
/// are user-added (MacCMS / TVBox import); no preset
/// resource stations.
struct SourcesView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @EnvironmentObject private var taskStore: TaskStore
    /// JavDB 列表番号旁取链进行中的条目 (v1.8.119).
    @State private var fetchingMagnetID: String?
    @State private var keyword = ""
    /// 搜索记录 (user 2026-12-31): persisted keywords,
    /// newest first, tap to re-search.
    @AppStorage("pb-sources-search-history-v1")
    private var searchHistoryJSON = ""
    private var searchHistory: [String] {
        (try? JSONDecoder().decode(
            [String].self,
            from: Data(searchHistoryJSON.utf8))) ?? []
    }
    /// Source key the current search results belong
    /// to; reload() for the same source must not wipe
    /// them when returning from a detail page.
    @State private var searchedSourceKey = ""
    @State private var results: [SourceVideo] = []
    @State private var errors: [String] = []
    @State private var searching = false
    @State private var searched = false
    @State private var toast: PBToast?
    @State private var showSourcePopup = false
    @State private var showManage = false
    /// Persisted mirror of showManage （源管理 sheet):
    /// 切别的软件复制再回来（进程被回收/场景丢弃）后
    /// 重新打开源管理，而不是落回视频源根页。See
    /// PBPresentedRestore in NavigationRestoration.
    @SceneStorage("pb-sheet-sources-manage-v1")
    private var storedShowManage = false
    /// 主观视角片单 (top entry, v1.8.110): pushed via
    /// isPresented (navPath is typed [SourceVideo]),
    /// restored after background reclaim like the
    /// 源管理 sheet. 我的 keeps its entry too.
    @State private var showPOVList = false
    @SceneStorage("pb-nav-sources-pov-v1")
    private var storedShowPOVList = false
    @State private var categories: [SourceCategory] = []
    @State private var categoryID = ""
    @State private var page = 1
    @State private var pageCount = 1
    @State private var loadingList = false
    /// Load generation: a source switch / admin hot
    /// update cancels the .task mid-flight; the stale
    /// load must not show "cancelled" nor block the
    /// fresh load via loadingList (LTX 无内容 report).
    @State private var loadGeneration = 0
    @State private var navPath: [SourceVideo] = []
    /// JSON mirror of navPath in scene storage, restored
    /// after process death (see NavigationRestoration).
    @SceneStorage("pb-nav-sources-v1")
    private var storedNavPath = ""
    /// Category level context ("sourceID|categoryID"),
    /// restored in reload() so popping back from a
    /// restored detail lands on the same category list.
    @SceneStorage("pb-nav-sources-category-v1")
    private var storedCategory = ""
    @State private var longPressedAt: Date?

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    povListEntry
                    searchBar
                    searchHistoryRow
                    if store.currentSource == nil {
                        emptyGuide
                    } else {
                        categoryRow
                        if loadingList && results.isEmpty {
                            skeletonGrid
                                .accessibilityIdentifier(
                                    "sources-loading")
                        }
                        ForEach(errors, id: \.self) { error in
                            Label(error, systemImage:
                                "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .pbCard()
                        }
                        if !loadingList && results.isEmpty {
                            Text(searched
                                 ? "没有搜到，换个关键词试试。"
                                 : "这个分类暂时没有内容，下拉刷新试试。")
                                .foregroundStyle(.secondary)
                                .pbCard()
                        }
                        posterGrid
                            .overlay { listLoadingMask }
                    }
                }
                .padding(16)
                .padding(.bottom, PBLayout.tabClearance)
                .pbContentWidth(PBLayout.wide)
            }
            .refreshable {
                if searched {
                    searched = false
                    runSearch()
                } else {
                    await reload()
                }
            }
            .pbToast($toast)
            .pbGlassBackground()
            .overlay(alignment: .topLeading) {
                if showSourcePopup {
                    sourcePopupOverlay
                }
            }
            .navigationTitle("视频源")
            .pbGlassBar(.navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // Tap: quick source list. Long-press:
                    // straight into source management
                    // (v1.8.56 device request).
                    // Real Button for the tap (the old
                    // LongPress.exclusively(before: Tap)
                    // gesture on a toolbar Label swallowed
                    // taps on device — only long-press
                    // fired). Long-press rides alongside;
                    // its timestamp suppresses the button
                    // action that fires on release.
                    Button {
                        if let at = longPressedAt,
                           Date().timeIntervalSince(at) < 1 {
                            longPressedAt = nil
                            return
                        }
                        withAnimation(.easeOut(duration: 0.18)) {
                            showSourcePopup.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "server.rack")
                            Text(store.currentSource?.name
                                 ?? "选择源")
                                .lineLimit(1)
                            Image(systemName: showSourcePopup
                                  ? "chevron.up"
                                  : "chevron.down")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .simultaneousGesture(
                        LongPressGesture(
                            minimumDuration: 0.45)
                            .onEnded { _ in
                                longPressedAt = Date()
                                PBHaptics.tap()
                                showSourcePopup = false
                                showManage = true
                            })
                    .accessibilityIdentifier(
                        "sources-select")
                    .accessibilityHint(
                        "点按快捷选源，长按进入源管理")
                }
            }
            .sheet(isPresented: $showManage) {
                NavigationStack {
                    SourceManageView()
                        .toolbar {
                            ToolbarItem(
                                placement: .topBarTrailing) {
                                Button("完成") {
                                    showManage = false
                                }
                                .accessibilityIdentifier(
                                    "sources-manage-done")
                            }
                        }
                }
            }
            // id+地址+类型:后台热更新改了当前源地址时
            // id 不变,也要重新拉分类/列表。
            .task(id: store.currentSource.map {
                "\($0.id)|\($0.apiBase)|\($0.kind)"
            }) {
                await reload()
            }
            .navigationDestination(
                for: SourceVideo.self) { video in
                SourceDetailView(video: video)
            }
            .navigationDestination(
                isPresented: $showPOVList) {
                POVListView()
            }
            .onReceive(NotificationCenter.default
                .publisher(for: .pbPopToRoot)) { note in
                // Dock tap on the already-selected tab
                // pops back to the grid (device report:
                // tapping the dock in detail did nothing).
                // Clearing the stored path too, so the
                // popped detail does not resurrect on
                // relaunch (onChange write-through also
                // does this; explicit here for the
                // already-at-root case).
                if note.object as? Int == 4 {
                    navPath = []
                    if !PBNavRestore.isUITest {
                        storedNavPath = ""
                    }
                }
            }
            .pbRestoreNavPath(
                $navPath, stored: $storedNavPath,
                storageKey: PBNavRestore.sourcesKey) {
                PBNavRestore.sanitizedSourcePath($0)
            }
            .pbRestorePresented(
                $showManage, stored: $storedShowManage,
                storageKey: PBNavRestore.sourcesManageKey)
            .pbRestorePresented(
                $showPOVList,
                stored: $storedShowPOVList,
                storageKey: PBNavRestore.sourcesPOVKey)
        }
    }

    /// 主观视角片单 entry at the very top of 视频源
    /// (primary entry; 我的 keeps a secondary one).
    /// Split out of body for the type-checker, same
    /// as MeView's povSection.
    private var povListEntry: some View {
        Button {
            showPOVList = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("主观视角片单")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("离线片单 · 番号旁可复制ed2k")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .pbCard()
        .accessibilityIdentifier("sources-pov-list")
    }

    /// 左上角点按小弹窗：按钮下方浮出源图标+名称
    /// 列表（可滑动，约露 6 行），当前源右侧对勾，
    /// 点选即切并关闭，不开大窗口；点弹窗外关闭。
    /// 自定义添加只在长按进的源管理里，这里不放。
    private var sourcePopupOverlay: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture { closeSourcePopup() }
                .accessibilityIdentifier(
                    "sources-picker-backdrop")
            sourcePopup
                .padding(.leading, 12)
                .padding(.top, 6)
                .transition(.scale(scale: 0.92,
                                   anchor: .topLeading)
                    .combined(with: .opacity))
        }
    }

    private var sourcePopup: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("选择源")
                    .font(.subheadline.bold())
                Spacer()
                Text("\(store.sources.count) 个")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            Divider().padding(.horizontal, 14)
            if store.sources.isEmpty {
                Text("暂无源，长按左上角进源管理添加。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.sources) { source in
                            sourcePopupRow(source)
                        }
                    }
                }
                .frame(height: min(
                    CGFloat(store.sources.count), 6) * 52)
            }
        }
        .frame(width: 300)
        .pbGlassSurface(cornerRadius: 20)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sources-picker-popup")
    }

    private func sourcePopupRow(
        _ source: VideoSource) -> some View {
        let isCurrent = store.currentSource?.id == source.id
        let configured = VideoSourceStore.isConfigured(source)
        return Button {
            store.selectedID = source.id
            if !source.enabled, !source.apiBase.isEmpty,
               let index = store.sources.firstIndex(
                   where: { $0.id == source.id }) {
                store.sources[index].enabled = true
            }
            PBHaptics.tap()
            closeSourcePopup()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: Self.sourceIcon(source))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(PBTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(PBTheme.accent.opacity(0.14),
                                in: RoundedRectangle(
                                    cornerRadius: 9))
                VStack(alignment: .leading, spacing: 1) {
                    Text(source.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if !configured {
                        Text("待配置（长按进源管理）")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    } else if !source.enabled {
                        Text("已关闭，点选启用")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.subheadline.bold())
                        .foregroundStyle(PBTheme.accent)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 52)
            .background(isCurrent
                        ? PBTheme.accent.opacity(0.10)
                        : Color.clear)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("source-pick-\(source.name)")
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    private func closeSourcePopup() {
        withAnimation(.easeOut(duration: 0.18)) {
            showSourcePopup = false
        }
    }

    private static func sourceIcon(
        _ source: VideoSource) -> String {
        switch source.kind {
        case "html": return "globe"
        case "huangguo": return "play.rectangle.fill"
        case "jable": return "play.tv.fill"
        case "ltx": return "number.square.fill"
        case "javdb": return "magnet"
        case "one", "txapi": return "key.fill"
        case "publicarchive": return "building.columns.fill"
        case "nasalibrary": return "globe.americas.fill"
        default: return "server.rack"
        }
    }

    private var emptyGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("还没有视频源").font(.headline)
            Text("长按左上角源按钮进源管理，添加采集接口（苹果CMS 格式，如 https://example.com/api.php/provide/vod/），或导入 TVBox/影视仓配置。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                showManage = true
            } label: {
                Label("添加源（源管理）", systemImage: "plus.circle")
            }
            .buttonStyle(.pbProminent())
            .accessibilityIdentifier("sources-add-guide")
        }
        .pbCard()
    }

    private var categoryRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryChip(id: "", name: "全部")
                ForEach(categories) { category in
                    categoryChip(id: category.id,
                                 name: category.name)
                }
            }
        }
        .accessibilityIdentifier("sources-categories")
    }

    private func categoryChip(id: String,
                              name: String) -> some View {
        Button {
            guard categoryID != id else { return }
            categoryID = id
            if let source = store.currentSource {
                persistCategory(for: source)
            }
            searched = false
            Task { await loadList(reset: true) }
        } label: {
            Text(name)
                .font(.subheadline.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
        }
        .buttonStyle(.pbBordered())
        .opacity(categoryID == id ? 1 : 0.55)
        .accessibilityIdentifier("sources-category-\(id.isEmpty ? "all" : id)")
        .accessibilityAddTraits(
            categoryID == id ? [.isSelected] : [])
    }

    private var posterGrid: some View {
        // Fixed 3-column grid: adaptive columns + intrinsic
        // image sizing made cells overlap on device.
        LazyVGrid(
            columns: Array(repeating: GridItem(
                .flexible(), spacing: 12), count: 3),
            spacing: 14
        ) {
            ForEach(results) { video in
                VStack(alignment: .leading, spacing: 4) {
                    NavigationLink(value: video) {
                        posterCell(video)
                    }
                    .buttonStyle(.pbPlain)
                    .accessibilityIdentifier(
                        "source-result-\(video.vodID)")
                    .contextMenu {
                        posterContextMenu(video)
                    }
                    if video.sourceKind == "javdb" {
                        javdbCodeRow(video)
                    }
                }
                .onAppear {
                    if video.id == results.last?.id {
                        Task { await loadList(reset: false) }
                    }
                }
            }
        }
        .accessibilityIdentifier("sources-grid")
    }

    /// First-load placeholder shaped like the poster
    /// grid, so the layout does not jump when covers
    /// land (a lone 加载中 card used to collapse the
    /// whole list height).
    private var skeletonGrid: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(
                .flexible(), spacing: 12), count: 3),
            spacing: 14
        ) {
            ForEach(0..<9, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    Color.white.opacity(0.07)
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 12))
                    Color.white.opacity(0.07)
                        .frame(height: 14)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 4))
                    Color.white.opacity(0.05)
                        .frame(width: 60, height: 10)
                        .clipShape(RoundedRectangle(
                            cornerRadius: 4))
                }
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityLabel("加载中")
    }

    /// Category switch / search keeps the old grid on
    /// screen (no blank flash) but visibly busy and
    /// non-interactive, so a tap cannot open a stale
    /// item from the previous category.
    @ViewBuilder
    private var listLoadingMask: some View {
        if (loadingList || searching) && !results.isEmpty {
            ZStack(alignment: .top) {
                Color.black.opacity(0.28)
                HStack(spacing: 8) {
                    ProgressView()
                    Text("加载中…")
                        .font(.subheadline.bold())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 18)
            }
            .accessibilityIdentifier("sources-loading-mask")
        }
    }

    private func posterCell(_ video: SourceVideo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Color.clear pins the cell; image fills via
            // overlay and clips. AsyncImage+scaledToFill
            // sized to intrinsic pixels and overflowed into
            // neighbours (device report). Square cell is the
            // compromise for vertical （黄果/采集） and
            // landscape (Jable/SupJav) posters: fill-crop,
            // never stretch, never overflow.
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    PosterImage(video: video)
                }
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if !video.remarks.isEmpty {
                        Text(video.remarks)
                            .font(.caption2.bold())
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.55),
                                        in: Capsule())
                            .foregroundStyle(.white)
                            .padding(6)
                    }
                }
            Text(video.title)
                .font(.subheadline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity,
                       minHeight: 36, alignment: .topLeading)
            Text([video.typeName, video.year]
                .filter { !$0.isEmpty }
                .joined(separator: " \u{00B7} "))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(height: 14)
        }
        .frame(maxWidth: .infinity)
        .clipped()
    }

    /// Long-press a poster: favorite / copy without
    /// opening the detail page first.
    @ViewBuilder
    private func posterContextMenu(
        _ video: SourceVideo
    ) -> some View {
        let item = FavoriteItem.source(video)
        let favorited = favorites.contains(item)
        Button {
            let now = favorites.toggle(item)
            if now { PBHaptics.success() }
            toast = .ok(now ? "已收藏到「我的收藏」"
                            : "已取消收藏")
        } label: {
            Label(favorited ? "取消收藏" : "收藏",
                  systemImage: favorited
                      ? "star.slash" : "star")
        }
        if let code = CodeMagnetClient.normalizedCode(
            from: video.intro)
            ?? CodeMagnetClient.normalizedCode(
                from: video.title) {
            Button {
                UIPasteboard.general.string = code
                PBHaptics.success()
                toast = .ok("已复制番号 \(code)")
            } label: {
                Label("复制番号", systemImage: "doc.on.doc")
            }
        }
        Button {
            UIPasteboard.general.string = video.title
            PBHaptics.success()
            toast = .ok("已复制标题")
        } label: {
            Label("复制标题", systemImage: "textformat")
        }
        Button {
            navPath.append(video)
        } label: {
            Label("打开详情", systemImage: "info.circle")
        }
    }

    /// JavDB 番号 + 取链 (v1.8.119): one tap fetches
    /// the magnet list via the backend proxy (direct
    /// rotation fallback), copies the first magnet and
    /// fills 首页's parse box, staying on the list.
    private func javdbCodeRow(
        _ video: SourceVideo) -> some View {
        HStack(spacing: 6) {
            Text(video.intro.isEmpty
                 ? video.title : video.intro)
                .font(.caption2.bold().monospaced())
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                fetchJavDBMagnet(video)
            } label: {
                if fetchingMagnetID == video.vodID {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("取链", systemImage: "magnet")
                        .font(.caption2.bold())
                }
            }
            .buttonStyle(.pbBordered())
            .disabled(fetchingMagnetID != nil)
            .accessibilityIdentifier(
                "javdb-fetch-magnet-\(video.vodID)")
            .accessibilityLabel("取磁链")
        }
        .frame(height: 26)
    }

    private func fetchJavDBMagnet(_ video: SourceVideo) {
        guard fetchingMagnetID == nil else { return }
        fetchingMagnetID = video.vodID
        PBHaptics.tap()
        Task {
            do {
                // LTX ed2k first by 番号, then
                // JavDB/backend routes; detail
                // page only when no 番号 parses.
                let episodes: [Episode]
                if let code = CodeMagnetClient
                    .normalizedCode(from: video.intro)
                    ?? CodeMagnetClient
                        .normalizedCode(
                            from: video.title) {
                    episodes = try await
                        MagnetFetchPriority
                            .episodes(code: code)
                } else {
                    episodes = try await
                        VideoSourceStore.shared
                            .detail(for: video)
                            .lines
                            .flatMap({ $0.episodes })
                }
                if let magnet = MagnetFetchPriority
                    .bestLink(in: episodes) {
                    let link = MagnetLinkEpisodes
                        .rawLink(magnet.url)
                    UIPasteboard.general.string = link
                    taskStore.pendingParseText = link
                    PBHaptics.success()
                    toast = .ok(POVMagnet
                        .copiedMessage(for: link))
                } else {
                    toast = .warn(
                        "还没取到磁链，可能需要到源管理"
                        + "过验证/登录后再试")
                }
            } catch is CancellationError {
                // Superseded by a newer 取链 tap.
            } catch {
                PBHaptics.warning()
                toast = .warn(error.localizedDescription)
            }
            fetchingMagnetID = nil
        }
    }

    @ViewBuilder
    private var searchHistoryRow: some View {
        if !searchHistory.isEmpty {
            ScrollView(.horizontal,
                       showsIndicators: false) {
                HStack(spacing: 8) {
                    Label("搜索记录",
                          systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(searchHistory, id: \.self) {
                        word in
                        Button(word) {
                            keyword = word
                            runSearch()
                        }
                        .buttonStyle(.pbBordered())
                        .accessibilityIdentifier(
                            "sources-history-\(word)")
                    }
                    Button("清除") {
                        searchHistoryJSON = ""
                    }
                    .font(.caption)
                    .accessibilityIdentifier(
                        "sources-history-clear")
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            TextField("搜片名", text: $keyword)
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit { runSearch() }
                .accessibilityIdentifier("sources-search-input")
            Button {
                runSearch()
            } label: {
                if searching {
                    ProgressView()
                } else {
                    Label("搜索", systemImage: "magnifyingglass")
                }
            }
            .buttonStyle(.pbProminent())
            .disabled(searching
                      || keyword.trimmingCharacters(
                          in: .whitespaces).isEmpty)
            .accessibilityIdentifier("sources-search-button")
        }
        .pbCard()
    }

    /// Restore the persisted category for this source
    /// (durable mirror first, scene value fallback).
    /// A stored category for a different source never
    /// applies.
    private func applyStoredCategory(
        for source: VideoSource) {
        guard !PBNavRestore.isUITest else { return }
        let candidate = PBNavRestore.restoreCandidate(
            sceneValue: storedCategory,
            storageKey: PBNavRestore.sourcesCategoryKey)
        if let restored = PBNavRestore
            .decodeSourcesCategory(
                candidate, sourceID: source.id) {
            categoryID = restored
        }
    }

    private func persistCategory(for source: VideoSource) {
        guard !PBNavRestore.isUITest else { return }
        let value = PBNavRestore.encodeSourcesCategory(
            sourceID: source.id, categoryID: categoryID)
        storedCategory = value
        PBNavRestore.setDurableValue(
            value,
            forKey: PBNavRestore.sourcesCategoryKey)
    }

    private func reload() async {
        // 详情页返回保留搜索结果：同一源的 reload
        // (.task 在 pop 后重跑) 不清搜索结果；
        // 换源/下拉刷新走 category/loadList 路径。
        if searched, !results.isEmpty,
           searchedSourceKey == (store.currentSource.map {
               "\($0.id)|\($0.apiBase)|\($0.kind)"
           } ?? "") {
            return
        }
        guard let source = store.currentSource else {
            categories = []
            results = []
            return
        }
        applyStoredCategory(for: source)
        loadGeneration += 1
        let generation = loadGeneration
        let fetched = await store.categories(
            for: source)
        // A newer reload (source switch / hot update)
        // superseded this one while fetching.
        guard generation == loadGeneration,
              store.currentSource?.id == source.id
        else { return }
        categories = fetched
        if categories.isEmpty {
            // Fetch failed (or source offers none): show
            // 全部 for now but keep the stored category,
            // so a transient failure does not erase the
            // level the user was on.
            categoryID = ""
        } else {
            if !categories.contains(
                where: { $0.id == categoryID }) {
                // Stored category no longer offered by
                // this source: truncate to its first.
                categoryID = categories.first?.id ?? ""
            }
            persistCategory(for: source)
        }
        searched = false
        await loadList(reset: true)
    }

    private func loadList(reset: Bool,
                          isRetry: Bool = false) async {
        guard let source = store.currentSource,
              !searched else { return }
        if reset {
            page = 1
            pageCount = 1
        } else {
            guard !loadingList, page < pageCount
            else { return }
            page += 1
        }
        loadGeneration += 1
        let generation = loadGeneration
        let category = categoryID
        let requestedPage = page
        loadingList = true
        do {
            let outcome = try await store.list(
                source: source, categoryID: category,
                page: requestedPage)
            guard generation == loadGeneration else {
                return
            }
            results = reset ? outcome.videos
                : results + outcome.videos
            pageCount = outcome.pageCount
            errors = []
        } catch {
            guard generation == loadGeneration else {
                return
            }
            if Self.isCancellation(error) {
                // Superseded by a source switch: the
                // fresh .task reloads; never surface
                // "cancelled" as a source error. If
                // nothing superseded us (task cancelled
                // by view churn), retry once detached.
                loadingList = false
                if !isRetry,
                   store.currentSource?.id == source.id,
                   results.isEmpty {
                    Task {
                        await loadList(
                            reset: true, isRetry: true)
                    }
                }
                return
            }
            errors = ["\(source.name)：\(error.localizedDescription)"]
            if reset { results = [] }
        }
        if generation == loadGeneration {
            loadingList = false
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain
            && ns.code == NSURLErrorCancelled
    }

    private func runSearch() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !searching else { return }
        var history = searchHistory
            .filter { $0 != kw }
        history.insert(kw, at: 0)
        if let data = try? JSONEncoder().encode(
            Array(history.prefix(12))) {
            searchHistoryJSON =
                String(decoding: data, as: UTF8.self)
        }
        searchedSourceKey = store.currentSource.map {
            "\($0.id)|\($0.apiBase)|\($0.kind)"
        } ?? ""
        searching = true
        searched = true
        Task {
            let outcome = await store.search(kw)
            results = outcome.results
            errors = outcome.errors
            searching = false
            if outcome.results.isEmpty && outcome.errors.isEmpty {
                toast = .warn("没有搜到结果")
            }
        }
    }
}

/// Magnet fetch priority (user 2026-12-31:
/// 磁链优先 LTX): POVMagnet.fetchLink races the
/// LTX native ed2k (user's own verified session)
/// against magnetsByCode (JavDB backend-proxy
/// detail vs backend JavBus/Sukebei) in parallel
/// with a ~10s LTX-priority grace window, merges
/// same-番号 calls, caches successes, and lets
/// the latest tap cancel the previous fetch.
/// This wrapper only shapes the winning link as
/// an episode — it must not re-run magnetsByCode
/// on failure (the old gated fallback repeated
/// the whole race serially). No verification /
/// login / paywall bypass: a gated LTX page with
/// no magnet anywhere still surfaces as gated.
/// Single user-tapped title only.
enum MagnetFetchPriority {
    @MainActor
    static func episodes(code: String)
        async throws -> [Episode] {
        do {
            let link = try await POVMagnet
                .fetchLink(code: code)
            let isEd2k = POVMagnet.isEd2kLink(link)
            AppLog.log(
                "magnet priority code=\(code) "
                + "kind="
                + (isEd2k ? "ed2k" : "magnet"),
                category: "sources")
            return [MagnetLinkEpisodes.episode(
                name: isEd2k ? "ed2k · LTX" : "磁链",
                link: link)]
        } catch {
            if !(error is CancellationError) {
                AppLog.log(
                    "magnet priority code=\(code) "
                    + "failed: "
                    + error.localizedDescription,
                    category: "sources",
                    level: .warning)
            }
            throw error
        }
    }

    /// First complete download link, ed2k before
    /// magnet regardless of list order.
    static func bestLink(
        in episodes: [Episode]) -> Episode? {
        let complete = episodes.filter {
            MagnetLinkEpisodes
                .isCompleteDownloadLink($0.url)
                && MagnetLinkEpisodes
                    .isDownloadLink($0.url)
        }
        return complete.first {
            POVMagnet.isEd2kLink(
                MagnetLinkEpisodes.rawLink($0.url))
        } ?? complete.first
    }
}

struct SourceDetailView: View {
    @EnvironmentObject private var taskStore: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var video: SourceVideo
    @State private var playing: Episode?
    @State private var toast: PBToast?
    @State private var downloading: String?
    @State private var loadingDetail = false
    @State private var resolving: String?
    /// Magnet/ed2k episode awaiting 光鸭/115/本地 choice.
    @State private var cloudChoice: Episode?
    @State private var loginProvider: CloudProvider?
    @SceneStorage("pb-sheet-cloud-login-v1")
    private var storedLoginProvider = ""
    @State private var pendingCloud:
        (provider: CloudProvider, episode: Episode)?
    @State private var submittingCloud = false
    /// JaponX 详情复制磁链进行中 (by 番号 lookup).
    @State private var fetchingMagnet = false
    /// 磁链源详情「播放」取链进行中.
    @State private var fetchingPlay = false
    /// 自动取链还没完就点了播放：取完自动弹选择.
    @State private var pendingPlayChoice = false
    /// 跨源在线播放（磁链源详情按番号搜流源）。
    @State private var onlineEpisode: Episode?
    @State private var onlineSourceName = ""
    @State private var searchingOnline = false
    @State private var onlineSearched = false

    init(video: SourceVideo) {
        _video = State(initialValue: video)
    }

    /// 收藏整部剧集 (poster + lines snapshot); single
    /// episodes favorite from their context menu.
    private var favoriteButton: some View {
        let item = FavoriteItem.source(video)
        let favorited = favorites.contains(item)
        return Button {
            let now = favorites.toggle(item)
            if now { PBHaptics.success() }
            toast = .ok(now ? "已收藏到「我的收藏」"
                            : "已取消收藏")
        } label: {
            Label(favorited ? "已收藏" : "收藏",
                  systemImage: favorited
                      ? "star.fill" : "star")
                .padding(.vertical, 2)
        }
        .buttonStyle(.pbBordered())
        .accessibilityIdentifier("source-favorite")
        .accessibilityAddTraits(favorited ? .isSelected : [])
    }

    /// JaponX 复制磁链 (user request 2026-12-29):
    /// same by-番号 magnet lookup as the other
    /// sources (JavDB backend proxy first); failure
    /// is reported plainly, never faked.
    private var japonxMagnetButton: some View {
        Button {
            copyJaponXMagnet()
        } label: {
            if fetchingMagnet {
                ProgressView().controlSize(.small)
            } else {
                Label("复制磁链", systemImage: "magnet")
                    .padding(.vertical, 2)
            }
        }
        .buttonStyle(.pbBordered())
        .disabled(fetchingMagnet)
        .accessibilityIdentifier("japonx-copy-magnet")
        .accessibilityLabel("复制磁链")
    }

    /// JavDB/LTX detail? Kind is the normal path,
    /// but a favorite snapshot saved before
    /// sourceKind existed (or a renamed source)
    /// must not lose the play button: placeholder
    /// episodes and the source name also count.
    private var isMagnetPlaySource: Bool {
        if video.sourceKind == "javdb"
            || video.sourceKind == "ltx" {
            return true
        }
        let placeholder = video.lines
            .flatMap({ $0.episodes })
            .contains {
                $0.url.hasPrefix("javdbpage://")
                    || $0.url.hasPrefix("javdbdetail://")
                    || $0.url.hasPrefix("ltxdetail://")
            }
        if placeholder { return true }
        let name = video.sourceName.lowercased()
        return name.contains("javdb")
            || name.contains("ltx")
    }

    /// JavDB/LTX 详情播放按钮：常驻可见，不依赖
    /// 取链成功才显示 (2026-12-30 真机报「JavDB
    /// 没有播放按钮」: the old button sat small
    /// beside 收藏 in the header and its label
    /// was REPLACED by a bare spinner for the
    /// whole auto 取链 on entry, so while JavDB
    /// 取链 hung/failed there was no visible
    /// 播放 at all). Now a full-width prominent
    /// row under the header card, label always
    /// 播放 (spinner rides beside it, never
    /// instead of it), tappable while the auto
    /// fetch runs (tap queues the choice).
    private var magnetPlayButton: some View {
        Button {
            playMagnet()
        } label: {
            HStack(spacing: 8) {
                if fetchingPlay || loadingDetail {
                    ProgressView().controlSize(.small)
                }
                Label(
                    fetchingPlay
                        ? "取链中…（LTX ed2k 优先）"
                        : "播放（取链云播/本地）",
                    systemImage: "play.fill")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.pbProminent())
        .disabled(fetchingPlay)
        .accessibilityIdentifier("source-play-magnet")
        .accessibilityLabel("播放")
    }

    /// 番号 for LTX-first magnet fetch: JavDB
    /// carries it in intro, LTX in vodID, JaponX
    /// at the title head. JavDB vodIDs are opaque
    /// hashes and must never be read as 番号.
    private var magnetCode: String? {
        if let code = CodeMagnetClient
            .normalizedCode(from: video.intro) {
            return code
        }
        if video.sourceKind == "ltx",
           let code = CodeMagnetClient
               .normalizedCode(from: video.vodID) {
            return code
        }
        return CodeMagnetClient
            .normalizedCode(from: video.title)
            ?? JaponXClient.code(fromTitle: video.title)
    }

    /// Real stream the detail 播放 button plays
    /// (1080p-capped quality priority), nil for
    /// magnet-only sources.
    private var bestStreamEpisode: Episode? {
        PlaybackQuality.bestEpisode(lines: video.lines)
    }

    /// Stream-source detail 播放 button (user
    /// 2026-12-31: 要真播放，不是只取磁链）:
    /// full-width prominent, plays the best
    /// ≤1080p stream the source provides
    /// (JaponX free / Jable / 黄果 / 采集源2 …)
    /// through the same resolve path as tapping
    /// the episode in the grid. While detail
    /// lines load it stays visible disabled
    /// instead of appearing only after load.
    private var streamPlayButton: some View {
        Button {
            if let episode = bestStreamEpisode {
                play(episode)
            } else if !loadingDetail {
                // Resident button, no lines yet
                // (detail load failed / favorite
                // snapshot without episodes): tap
                // retries the detail load instead
                // of the button vanishing.
                Task {
                    await loadTokenDetail()
                    if bestStreamEpisode == nil,
                       !loadingDetail {
                        toast = .warn(
                            "暂无可播放线路，"
                            + "请稍后重试")
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if loadingDetail
                    && bestStreamEpisode == nil {
                    ProgressView().controlSize(.small)
                }
                Label(streamPlayLabel,
                      systemImage: "play.fill")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.pbProminent())
        // Disabled only while lines are actually
        // loading; with no episode and no load in
        // flight it stays tappable as a retry.
        .disabled(loadingDetail
                  && bestStreamEpisode == nil)
        .accessibilityIdentifier("source-play-stream")
        .accessibilityLabel("播放")
    }

    private var streamPlayLabel: String {
        guard let episode = bestStreamEpisode
        else {
            return loadingDetail
                ? "播放（加载线路中…）"
                : "播放（暂无线路，点按重试）"
        }
        if PlaybackQuality.height(
            fromLabel: episode.name) != nil {
            return "播放 · \(episode.name)"
        }
        return "播放"
    }

    /// 真在线播放（2026-12-31 用户：视频源要
    /// 有在线播放，不是只有取链）：JavDB/LTX
    /// 本身无流，按番号并行搜已启用流源
    /// （Jable/JaponX免费/采集源2），精确匹配
    /// 才展示，点按解析成 http 流进播放器；
    /// 没命中如实显示，取链按钮仍在下方。
    private var onlinePlayButton: some View {
        Button {
            if let onlineEpisode {
                playing = onlineEpisode
            } else if !searchingOnline {
                Task { await searchOnlineStream(force: true) }
            }
        } label: {
            HStack(spacing: 8) {
                if searchingOnline {
                    ProgressView().controlSize(.small)
                }
                Label(
                    onlineEpisode != nil
                        ? "在线播放 · \(onlineSourceName)"
                        : searchingOnline
                            ? "在线播放（搜流源中…）"
                            : onlineSearched
                                ? "在线播放（流源没这部，点按重试）"
                                : "在线播放",
                    systemImage: "play.tv.fill")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.pbProminent())
        .disabled(searchingOnline)
        .accessibilityIdentifier("source-play-online")
        .accessibilityLabel("在线播放")
    }

    private func searchOnlineStream(
        force: Bool = false) async {
        guard let code = magnetCode
                ?? (video.title.isEmpty
                    ? nil : video.title),
              onlineEpisode == nil,
              force || !onlineSearched,
              !searchingOnline else { return }
        searchingOnline = true
        defer {
            searchingOnline = false
            onlineSearched = true
        }
        let wanted = CodeMagnetClient.codeKey(code)
        let streamSources = VideoSourceStore.shared
            .sources.filter {
                $0.enabled
                    && ["jable", "japonx", "maccms",
                        "huangguo", "publicarchive",
                        "peertube", "wikimedia",
                        "nasalibrary"]
                        .contains($0.kind)
                    && $0.id != video.sourceID
            }
        AppLog.log(
            "online play search code=\(code) "
            + "sources=\(streamSources.map(\.name))",
            category: "sources")
        // Sequential by priority (Jable first):
        // each search is one user-tapped title.
        for source in streamSources.sorted(by: {
            $0.kind == "jable" && $1.kind != "jable"
        }) {
            do {
                let hits = try await SourceClients
                    .search(source: source, keyword: code)
                guard let hit = hits.first(where: {
                    CodeMagnetClient.codeKey(
                        $0.title + " " + $0.intro)
                        .contains(wanted)
                    || $0.title.localizedCaseInsensitiveContains(
                        video.title)
                    || video.title.localizedCaseInsensitiveContains(
                        $0.title)
                }) else { continue }
                var detailed = hit
                if PlaybackQuality.bestEpisode(
                    lines: detailed.lines) == nil {
                    detailed = try await VideoSourceStore
                        .shared.detail(for: hit)
                }
                guard let episode = PlaybackQuality
                    .bestEpisode(lines: detailed.lines)
                else { continue }
                let streamURL: URL
                if episode.url.hasPrefix("http") {
                    guard let u = URL(string: episode.url)
                    else { continue }
                    streamURL = u
                } else if episode.url
                    .hasPrefix("htmlpage://") {
                    streamURL = try await JableClient
                        .resolveStream(page: String(
                            episode.url.dropFirst(11)))
                } else if episode.url
                    .hasPrefix("japonx://") {
                    streamURL = try await JaponXClient
                        .resolve(source: source,
                                 placeholder: episode.url)
                } else {
                    continue
                }
                onlineEpisode = Episode(
                    name: episode.name,
                    url: streamURL.absoluteString)
                onlineSourceName = source.name
                AppLog.log(
                    "online play hit code=\(code) "
                    + "source=\(source.name)",
                    category: "sources")
                return
            } catch {
                AppLog.log(
                    "online play miss code=\(code) "
                    + "source=\(source.name): "
                    + error.localizedDescription,
                    category: "sources",
                    level: .warning)
            }
        }
    }

    private func playMagnet() {
        guard !fetchingPlay else { return }
        let existing = MagnetFetchPriority.bestLink(
            in: video.lines.flatMap({ $0.episodes }))
        // Already holding LTX ed2k: play it, no
        // refetch (each LTX copy can count
        // against the account's daily quota).
        if let existing {
            // 已有完整磁链/ed2k 直接弹云播选择，
            // 不再忽略重跑整轮取链（2026-12-31
            // 详情已取到3条点播放却报失败）。
            cloudChoice = existing
            return
        }
        fetchingPlay = true
        PBHaptics.tap()
        if loadingDetail {
            pendingPlayChoice = true
            return
        }
        // LTX ed2k vs JavDB/backend routes in
        // parallel (MagnetFetchPriority). An
        // already-fetched magnet is only the
        // fallback when the race finds nothing —
        // auto detail load on entry may have
        // filled lines with a JavDB magnet before
        // the user tapped 播放. On failure do NOT
        // re-run resolveMagnetDetail: the race
        // already ran those routes (merged with
        // any in-flight detail load), and the old
        // serial re-run was a duplicate full fetch.
        // Single user-tapped title.
        if let code = magnetCode {
            Task {
                do {
                    let magnets = try await
                        MagnetFetchPriority
                            .episodes(code: code)
                    if let magnet = MagnetFetchPriority
                        .bestLink(in: magnets) {
                        video.lines = [PlayLine(
                            name: "磁链（LTX优先）",
                            episodes: magnets)]
                        fetchingPlay = false
                        cloudChoice = magnet
                        return
                    }
                    throw POVMagnet.notFoundError(
                        code: code)
                } catch is CancellationError {
                    // Superseded by a newer 取链 tap.
                    fetchingPlay = false
                } catch {
                    AppLog.log(
                        "play magnet priority failed "
                        + "code=\(code): "
                        + error.localizedDescription,
                        category: "sources",
                        level: .warning)
                    fetchingPlay = false
                    if let existing {
                        toast = .warn(
                            "LTX 没取到 ed2k，"
                            + "先用已取到的磁链")
                        cloudChoice = existing
                    } else {
                        toast = .warn(
                            error.localizedDescription)
                    }
                }
            }
            return
        }
        if let existing {
            fetchingPlay = false
            cloudChoice = existing
            return
        }
        resolveMagnetDetail(openChoice: true) {
            fetchingPlay = false
        }
    }

    private func copyJaponXMagnet() {
        guard !fetchingMagnet else { return }
        guard let code = JaponXClient
            .code(fromTitle: video.title)
        else {
            toast = .warn(
                "这条没解析到番号，取不了磁链")
            return
        }
        fetchingMagnet = true
        PBHaptics.tap()
        Task {
            do {
                // LTX ed2k first, then other
                // routes (MagnetFetchPriority).
                let magnets = try await
                    MagnetFetchPriority
                        .episodes(code: code)
                if let magnet = MagnetFetchPriority
                    .bestLink(in: magnets) {
                    let link = MagnetLinkEpisodes
                        .rawLink(magnet.url)
                    UIPasteboard.general.string = link
                    taskStore.pendingParseText = link
                    PBHaptics.success()
                    toast = .ok(POVMagnet
                        .copiedMessage(for: link))
                } else {
                    toast = .warn(
                        "没取到 \(code) 的磁链")
                }
            } catch is CancellationError {
                // Superseded by a newer 取链 tap.
            } catch {
                PBHaptics.warning()
                toast = .warn(
                    "没取到 \(code) 的磁链："
                    + error.localizedDescription)
            }
            fetchingMagnet = false
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    Color.clear
                        .frame(width: 104, height: 140)
                        .overlay {
                            // LTX: list shows the cover,
                            // detail shows the preview
                            // shot (device request).
                            PosterImage(
                                video: video,
                                previewFirst:
                                    video.sourceKind
                                        == "ltx")
                        }
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(
                            cornerRadius: 12))
                        .clipped()
                        .accessibilityIdentifier(
                            "source-detail-poster")
                    VStack(alignment: .leading, spacing: 6) {
                    Text(video.title).font(.title3.bold())
                    Text([video.sourceName, video.typeName,
                          video.year, video.area, video.remarks]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !video.intro.isEmpty {
                        Text(video.intro)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                    }
                    HStack(spacing: 8) {
                        favoriteButton
                        if video.sourceKind == "japonx" {
                            japonxMagnetButton
                        }
                    }
                    }
                    Spacer(minLength: 0)
                }
                .pbCard()
                // Play button is resident on every
                // detail page: magnet sources get
                // the 取链 button, everything else
                // the stream button — including
                // while lines load and after a
                // failed/empty detail load (tap
                // retries), never absent.
                if isMagnetPlaySource {
                    onlinePlayButton
                    magnetPlayButton
                } else {
                    streamPlayButton
                    // 不能播的详情页也按片名/番号
                    // 跨源找在线播放链 (2026-12-31)
                    if bestStreamEpisode == nil {
                        onlinePlayButton
                    }
                }
                ForEach(video.lines) { line in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(line.name).font(.headline)
                        LazyVGrid(
                            columns: [GridItem(
                                .adaptive(minimum: 132), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(line.episodes) { episode in
                                Button {
                                    play(episode)
                                } label: {
                                    Label(episode.name,
                                          systemImage: "play.fill")
                                        .lineLimit(2)
                                        .minimumScaleFactor(0.75)
                                        .multilineTextAlignment(
                                            .center)
                                        .frame(maxWidth: .infinity,
                                               minHeight: 30)
                                }
                                .buttonStyle(.pbBordered())
                                .accessibilityIdentifier(
                                    "source-episode-\(episode.name)")
                                .contextMenu {
                                    Button {
                                        let item = FavoriteItem
                                            .source(video,
                                                    episode: episode)
                                        let now = favorites
                                            .toggle(item)
                                        if now {
                                            PBHaptics.success()
                                        }
                                        toast = .ok(now
                                            ? "已收藏本集"
                                            : "已取消收藏本集")
                                    } label: {
                                        let favorited = favorites
                                            .contains(FavoriteItem
                                                .source(
                                                    video,
                                                    episode:
                                                        episode))
                                        Label(favorited
                                              ? "取消收藏本集"
                                              : "收藏本集",
                                              systemImage: favorited
                                                  ? "star.slash"
                                                  : "star")
                                    }
                                    Button {
                                        if MagnetLinkEpisodes
                                            .isDownloadLink(
                                                episode.url) {
                                            cloudChoice = episode
                                        } else {
                                            download(episode)
                                        }
                                    } label: {
                                        Label("下载",
                                              systemImage:
                                                "arrow.down.circle")
                                    }
                                }
                            }
                        }
                        if let downloading {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("下载中：\(downloading)")
                                    .font(.caption)
                            }
                        }
                    }
                    .pbCard()
                }
                if loadingDetail {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("加载选集中…")
                            .foregroundStyle(.secondary)
                    }
                    .pbCard()
                    .accessibilityIdentifier("source-detail-loading")
                } else if video.lines.isEmpty {
                    Text("该条目没有可播放线路（源未返回播放地址）。")
                        .foregroundStyle(.secondary)
                        .pbCard()
                }
                if let resolving {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("解析播放地址中：\(resolving)")
                            .font(.caption)
                    }
                    .pbCard()
                    .accessibilityIdentifier("source-resolving")
                }
            }
            .padding(16)
            .padding(.bottom, PBLayout.tabClearance)
            .pbContentWidth(PBLayout.wide)
        }
        .pbToast($toast)
        .pbGlassBackground()
        .task {
            await loadTokenDetail()
            await searchOnlineStream()
        }
        .navigationTitle(video.title)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "播放方式",
            isPresented: Binding(
                get: { cloudChoice != nil },
                set: { if !$0 { cloudChoice = nil } }),
            titleVisibility: .visible) {
            if let episode = cloudChoice {
                ForEach(CloudProvider.allCases) { provider in
                    Button("\(provider.label)云播（推荐）") {
                        cloudChoice = nil
                        submitOrLogin(provider,
                                      episode: episode)
                    }
                    .accessibilityIdentifier(
                        "source-cloud-\(provider.rawValue)")
                }
                Button("本地下载播放") {
                    cloudChoice = nil
                    startLocalDownload(episode)
                }
                .accessibilityIdentifier("source-cloud-local")
                Button("复制并填到首页解析框") {
                    cloudChoice = nil
                    copyToParseBox(episode)
                    toast = .ok(
                        "磁链已复制，已填到首页解析框")
                }
                .accessibilityIdentifier("source-copy-parse")
                Button("取消", role: .cancel) {
                    cloudChoice = nil
                }
            }
        } message: {
            Text("云播先走云端离线（光鸭/115 有缓存时秒好，"
                 + "提交后到任务页点开播），本地 P2P 兜底。")
        }
        .pbRestorePresentedItem(
            $loginProvider,
            stored: $storedLoginProvider,
            storageKey: PBNavRestore.cloudLoginKey)
        .sheet(item: $loginProvider) { provider in
            CloudLoginSheet(provider: provider) {
                if let pending = pendingCloud {
                    pendingCloud = nil
                    submitCloud(pending.provider,
                                episode: pending.episode)
                }
            }
        }
        .fullScreenCover(item: $playing) { episode in
            if let url = URL(string: episode.url) {
                makePlayer(episode: episode, url: url)
            }
        }
    }

    /// Build the player outside the ViewBuilder: assignments to
    /// `player.episodes` / `player.resolveEpisode` are not valid
    /// ViewBuilder expressions (CI run #86: 'buildExpression' is
    /// unavailable at those lines).
    private func makePlayer(episode: Episode,
                            url: URL) -> PlayerView {
        let video = self.video
        let line = video.lines.first {
            $0.episodes.contains(episode)
        } ?? video.lines.first
        var player = PlayerView(
            url: url,
            headers: Self.playbackHeaders(for: video),
            title: "\(video.title) \(episode.name)")
        player.episodes = line?.episodes ?? []
        player.resolveEpisode = { next in
            if next.url.hasPrefix("tokendetail://") {
                let detailed = try await VideoSourceStore
                    .shared.detail(for: video)
                guard let stream = detailed.lines
                    .flatMap({ $0.episodes })
                    .first(where: {
                        $0.url.hasPrefix("http")
                    }),
                      let streamURL = URL(
                        string: stream.url)
                else {
                    throw NSError(
                        domain: "Source", code: -1,
                        userInfo: [NSLocalizedDescriptionKey:
                                      "没拿到播放地址"])
                }
                return streamURL
            }
            if next.url.hasPrefix("huangguo://") {
                guard let source = VideoSourceStore
                    .shared.sources.first(where: {
                        $0.id == video.sourceID
                    }) else {
                    throw NSError(
                        domain: "Source", code: -1,
                        userInfo: [NSLocalizedDescriptionKey:
                                      "黄果源不存在"])
                }
                return try await HuangguoClient
                    .resolve(source: source,
                             placeholder: next.url)
            }
            if next.url.hasPrefix("japonx://") {
                guard let source = VideoSourceStore
                    .shared.sources.first(where: {
                        $0.id == video.sourceID
                    }) else {
                    throw NSError(
                        domain: "Source", code: -1,
                        userInfo: [NSLocalizedDescriptionKey:
                                      "JaponX 源不存在"])
                }
                return try await JaponXClient
                    .resolve(source: source,
                             placeholder: next.url)
            }
            if next.url.hasPrefix("htmlpage://") {
                let page = String(
                    next.url.dropFirst(11))
                // Jable: raced + cached resolve.
                if video.sourceKind == "jable" {
                    return try await JableClient
                        .resolveStream(page: page)
                }
                return try await HTMLSourceClient
                    .resolveStream(page: page)
            }
            guard let nextURL = URL(string: next.url)
            else {
                throw NSError(
                    domain: "Source", code: -1,
                    userInfo: [NSLocalizedDescriptionKey:
                                  "播放地址无效"])
            }
            return nextURL
        }
        return player
    }

    /// Streams from html/jable/huangguo sources 403 in the
    /// player without the site Referer + browser UA (the
    /// resolve step had them, playback did not).
    static func playbackHeaders(
        for video: SourceVideo) -> [String: String] {
        var headers = [
            "User-Agent":
                "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
                + "like Mac OS X) AppleWebKit/605.1.15",
        ]
        if let referer = PosterImage.referer(for: video) {
            headers["Referer"] = referer
        }
        return headers
    }

    private func loadTokenDetail() async {
        // Jable: warm the resolved-stream cache so
        // tapping 播放 starts immediately.
        if video.sourceKind == "jable",
           let episode = video.lines
               .flatMap({ $0.episodes })
               .first(where: {
                   $0.url.hasPrefix("htmlpage://")
               }) {
            JableClient.prefetchStream(
                page: String(
                    episode.url.dropFirst(11)))
        }
        let needsMagnetDetail = isMagnetPlaySource
            && video.lines.flatMap({ $0.episodes })
                .contains {
                    $0.url.hasPrefix("javdbpage://")
                        || $0.url.hasPrefix("ltxdetail://")
                        || $0.url.hasPrefix("javdbdetail://")
                }
        guard VideoSourceStore.isTokenKind(video.sourceKind)
                || video.sourceKind == "huangguo"
                || video.sourceKind == "japonx"
                || needsMagnetDetail,
              !video.lines.contains(where: {
                  $0.episodes.contains {
                      $0.url.hasPrefix("http")
                  }
              }) else { return }
        loadingDetail = true
        do {
            video = try await VideoSourceStore.shared
                .detail(for: video)
            // Favorited before lines arrived: refresh the
            // snapshot so the favorite opens with episodes.
            favorites.refresh(FavoriteItem.source(video))
        } catch {
            toast = .warn(error.localizedDescription)
        }
        loadingDetail = false
        if pendingPlayChoice {
            pendingPlayChoice = false
            fetchingPlay = false
            // Tapped 播放 while the auto fetch
            // ran: run the play routes now (LTX
            // ed2k first, existing magnet only as
            // fallback) instead of making the
            // user tap again or popping whatever
            // magnet auto-load happened to get.
            playMagnet()
        }
    }

    private func play(_ episode: Episode) {
        if MagnetLinkEpisodes.isDownloadLink(episode.url) {
            // Magnet/ed2k: cloud/local choice, never the
            // player.
            cloudChoice = episode
        } else if episode.url.hasPrefix("javdbpage://")
            || episode.url.hasPrefix("ltxdetail://")
            || episode.url.hasPrefix("javdbdetail://") {
            resolveMagnetDetail()
        } else if episode.url.hasPrefix("tokendetail://") {
            toast = .ok("正在用 token 解析播放地址…")
            Task {
                do {
                    let detailed = try await VideoSourceStore
                        .shared.detail(for: video)
                    video = detailed
                    guard let stream = detailed.lines
                        .flatMap({ $0.episodes })
                        .first(where: {
                            $0.url.hasPrefix("http")
                        }) else {
                        toast = .warn("没拿到播放地址")
                        return
                    }
                    playing = stream
                } catch {
                    toast = .warn(error.localizedDescription)
                }
            }
        } else if episode.url.hasPrefix("huangguo://") {
            guard let source = VideoSourceStore.shared
                .sources.first(where: {
                    $0.id == video.sourceID
                }) else {
                toast = .warn("黄果源不存在")
                return
            }
            toast = .ok("正在解析黄果播放地址…")
            Task {
                do {
                    let stream = try await HuangguoClient
                        .resolve(source: source,
                                 placeholder: episode.url)
                    playing = Episode(
                        name: episode.name,
                        url: stream.absoluteString)
                } catch {
                    toast = .warn(
                        error.localizedDescription)
                }
            }
        } else if episode.url.hasPrefix("japonx://") {
            guard let source = VideoSourceStore.shared
                .sources.first(where: {
                    $0.id == video.sourceID
                }) else {
                toast = .warn("JaponX 源不存在")
                return
            }
            toast = .ok("正在解析 JaponX 播放地址…")
            Task {
                do {
                    let stream = try await JaponXClient
                        .resolve(source: source,
                                 placeholder: episode.url)
                    playing = Episode(
                        name: episode.name,
                        url: stream.absoluteString)
                } catch {
                    toast = .warn(
                        error.localizedDescription)
                }
            }
        } else if episode.url.hasPrefix("htmlpage://") {
            let page = String(episode.url.dropFirst(11))
            // Jable detail prefetch usually warmed
            // the cache: start instantly, no toast.
            if video.sourceKind == "jable",
               let cached = JableClient
                   .cachedStream(page: page) {
                playing = Episode(
                    name: episode.name,
                    url: cached.absoluteString)
                return
            }
            toast = .ok("正在解析播放地址…")
            let isJable = video.sourceKind == "jable"
            Task {
                do {
                    let stream = isJable
                        ? try await JableClient
                            .resolveStream(page: page)
                        : try await HTMLSourceClient
                            .resolveStream(page: page)
                    playing = Episode(name: episode.name,
                                      url: stream.absoluteString)
                } catch {
                    toast = .warn(error.localizedDescription)
                }
            }
        } else {
            playing = episode
        }
    }

    /// Placeholder episode （取磁链）/ 播放按钮：
    /// fetch the real magnet list via detail.
    /// openChoice (播放按钮） pops the 云播/本地播
    /// choice with the best magnet; otherwise the
    /// first magnet is copied + pre-filled into
    /// 首页's parse box, staying on this page.
    private func resolveMagnetDetail(
        openChoice: Bool = false,
        completion: @escaping () -> Void = {}) {
        guard !loadingDetail else {
            completion()
            return
        }
        loadingDetail = true
        Task {
            do {
                video = try await VideoSourceStore.shared
                    .detail(for: video)
                favorites.refresh(
                    FavoriteItem.source(video))
                if let magnet = MagnetFetchPriority
                    .bestLink(in: video.lines
                        .flatMap({ $0.episodes })) {
                    if openChoice {
                        cloudChoice = magnet
                    } else {
                        copyToParseBox(magnet)
                        toast = .ok(POVMagnet
                            .copiedMessage(
                                for: MagnetLinkEpisodes
                                    .rawLink(
                                        magnet.url)))
                    }
                } else {
                    toast = .warn(
                        "还没取到磁链（JavDB 与备用源"
                        + "都没返回），换个节点再试")
                }
            } catch {
                toast = .warn(error.localizedDescription)
            }
            loadingDetail = false
            completion()
        }
    }

    /// Copy a fetched magnet and pre-fill 首页's parse
    /// box without leaving this detail page.
    private func copyToParseBox(_ episode: Episode) {
        let link = MagnetLinkEpisodes.rawLink(episode.url)
        UIPasteboard.general.string = link
        taskStore.pendingParseText = link
    }

    private func submitOrLogin(_ provider: CloudProvider,
                               episode: Episode) {
        if taskStore.isCloudLoggedIn(provider) {
            submitCloud(provider, episode: episode)
        } else {
            toast = .warn(
                "还没登录\(provider.label)，登录后会自动提交")
            pendingCloud = (provider, episode)
            loginProvider = provider
        }
    }

    private func submitCloud(_ provider: CloudProvider,
                             episode: Episode) {
        let link = MagnetLinkEpisodes.rawLink(episode.url)
        var kind: TaskKind = .http
        var infoHash: String?
        var totalSize: Int64?
        var trackers: [String] = []
        if link.lowercased().hasPrefix("magnet:"),
           let magnet = try? MagnetLinkParser.parse(link) {
            kind = .magnet
            infoHash = magnet.primaryInfoHash
            totalSize = magnet.exactLength
            trackers = magnet.trackers
        } else if link.lowercased().hasPrefix("ed2k://"),
                  let ed2k = try? Ed2kLinkParser.parse(link) {
            kind = .ed2k
            infoHash = ed2k.fileHash
            totalSize = ed2k.fileSize
        }
        submittingCloud = true
        toast = .ok("正在提交到\(provider.label)云端…")
        Task {
            do {
                _ = try await taskStore.submitToCloud(
                    provider: provider, link: link,
                    title: "\(video.title) \(episode.name)",
                    kind: kind, infoHash: infoHash,
                    totalSize: totalSize, trackers: trackers)
                PBHaptics.success()
                toast = .ok("已提交\(provider.label)云下载")
                taskStore.requestedTab = 2
            } catch {
                PBHaptics.warning()
                toast = .warn(
                    "提交失败：\(error.localizedDescription)")
            }
            submittingCloud = false
        }
    }

    private func startLocalDownload(_ episode: Episode) {
        let link = MagnetLinkEpisodes.rawLink(episode.url)
        guard link.lowercased().hasPrefix("magnet:")
                || link.lowercased().hasPrefix("ed2k://")
        else {
            toast = .warn("该链接本地下载不支持，请用云下载")
            return
        }
        do {
            _ = try taskStore.addLink(link)
            PBHaptics.success()
            toast = .ok("已加入本地下载")
            taskStore.requestedTab = 2
        } catch {
            toast = .warn(
                "本地下载失败：\(error.localizedDescription)")
        }
    }

    private func download(_ episode: Episode) {
        guard let url = URL(string: episode.url),
              downloading == nil else { return }
        downloading = episode.name
        Task {
            do {
                let downloads = FileManager.default.urls(
                    for: .documentDirectory,
                    in: .userDomainMask)[0]
                    .appendingPathComponent("Downloads",
                                            isDirectory: true)
                try FileManager.default.createDirectory(
                    at: downloads,
                    withIntermediateDirectories: true)
                let ext = url.pathExtension.isEmpty
                    ? "mp4" : url.pathExtension
                // Title/episode names can contain "/" or ":",
                // which would turn the destination into a
                // nested/invalid path and fail landing at
                // 100%. No pre-delete either: the old file
                // stays until the new one has landed
                // (DownloadLanding replaces / uniquifies).
                let safeName = CloudFileDownloader
                    .safeFileName(
                        "\(video.title)-\(episode.name)"
                        + ".\(ext)")
                let dest = downloads
                    .appendingPathComponent(safeName)
                // Through the download queue (v1.8.66): waits
                // its turn, 任务 tab shows speed/size/ETA.
                let landed = try await DownloadQueue.shared
                    .perform(
                        title: dest.lastPathComponent,
                        totalBytes: 0
                    ) { report, control in
                        try await CloudFileDownloader
                            .download(
                                request: URLRequest(url: url),
                                to: dest, expectedSize: 0,
                                control: control,
                                progress: report)
                    }
                toast = .ok(
                    "已下载到本地：\(landed.lastPathComponent)")
            } catch is CancellationError {
                // Deleted from the queue: already toasted.
            } catch {
                toast = .warn("下载失败：\(error.localizedDescription)")
            }
            downloading = nil
        }
    }
}

/// Local config file picker (json/txt) presented from
/// the topmost VC — fileImporter inside keep-alive
/// stacks may silently not present (same as folder).
final class ConfigFilePickerPresenter: NSObject,
    UIDocumentPickerDelegate {
    static let shared = ConfigFilePickerPresenter()
    enum Result {
        case picked(URL)
        case cancelled
        case failed(String)
    }
    private var completion: ((Result) -> Void)?
    func present(completion: @escaping (Result) -> Void) {
        guard self.completion == nil else {
            completion(.failed("文件选择器已打开，请先完成选择。"))
            return
        }
        self.completion = completion
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.json, .text],
            asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .formSheet
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        guard let top,
              !(top is UIDocumentPickerViewController) else {
            self.completion = nil
            completion(.failed(
                "文件选择器没能打开，请回到本页再点一次。"))
            return
        }
        top.present(picker, animated: true)
    }
    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        let done = completion; completion = nil
        if let url = urls.first {
            done?(.picked(url))
        } else {
            done?(.failed("没选到文件，请再点一次。"))
        }
    }
    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        let done = completion; completion = nil
        done?(.cancelled)
    }
}

struct SourceManageView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    // SceneStorage for the half-typed custom-add fields:
    // copying a name/address from another app and coming
    // back (even after process death, scene kept) keeps
    // what was typed, matching the sheet restore above.
    // importURL stays @State — it can carry a ;pk; key —
    // and token inputs stay @State/Keychain-only.
    @SceneStorage("pb-source-manage-new-name")
    private var newName = ""
    @SceneStorage("pb-source-manage-new-api")
    private var newAPI = ""
    @State private var importURL = ""
    @State private var importing = false
    @State private var toast: PBToast?
    @State private var tokenInputs: [UUID: String] = [:]
    @State private var verifySource: VideoSource?
    @State private var configSource: VideoSource?
    @State private var verifyRefresh = 0

    // Sections split out of body (CI #139): one giant
    // List expression timed out the type checker.
    var body: some View {
        List {
            customAddSection
            importSection
            sourcesSection
        }
        .pbToast($toast)
        .pbGlassList()
        .sheet(item: $verifySource) { source in
            SiteVerificationView(source: source) {
                verifyRefresh += 1
            }
        }
        .sheet(item: $configSource) { source in
            CatPawConfigCenterView(source: source)
        }
        .navigationTitle("源管理")
        .toolbar { EditButton() }
    }

    @ViewBuilder
    private var customAddSection: some View {
        Section("自定义添加") {
            TextField("源名称", text: $newName)
                .accessibilityIdentifier("source-new-name")
            TextField("采集接口地址", text: $newAPI)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("source-new-api")
            Button {
                store.add(name: newName, apiBase: newAPI)
                newName = ""
                newAPI = ""
                toast = .ok("已添加并启用")
            } label: {
                Label("添加源", systemImage: "plus.circle")
            }
            .disabled(newAPI.trimmingCharacters(
                in: .whitespaces).isEmpty)
            .accessibilityIdentifier("source-add-button")
        }
    }

    @ViewBuilder
    private var importSection: some View {
        Section("导入源配置") {
            TextField("配置地址，支持MD5加密配置（;pk;密钥）",
                      text: $importURL)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("source-import-url")
            Button {
                importConfig()
            } label: {
                if importing {
                    HStack { ProgressView(); Text("导入中…") }
                } else {
                    Label("导入", systemImage: "square.and.arrow.down")
                }
            }
            .disabled(importing || importURL.isEmpty)
            .accessibilityIdentifier("source-import-button")
            Button {
                importConfigFile()
            } label: {
                Label("从文件导入（本地配置）",
                      systemImage: "folder")
            }
            .disabled(importing)
            .accessibilityIdentifier("source-import-file")
        }
    }

    // CI #142: line 1357 (javdbRow) timed out the type
    // checker again — @ViewBuilder funcs on this struct
    // still merge into one huge expression with the
    // section. Each row is now its own small View struct
    // below, and every computed string / colour is a
    // plain non-View helper, so no single expression
    // carries the whole list.
    @ViewBuilder
    private var sourcesSection: some View {
        Section {
            ForEach($store.sources) { $source in
                SourceManageRow(
                    source: $source,
                    title: sourceTitle(source),
                    apiPlaceholder: apiPlaceholder(source),
                    tokenInput: tokenBinding(source.id),
                    toast: $toast,
                    verifyRefresh: $verifyRefresh,
                    onVerify: { verifySource = source },
                    onConfig: { configSource = source })
            }
            .onMove { store.move(from: $0, to: $1) }
            .onDelete { store.delete(at: $0) }
        } header: {
            Text(sourcesHeader)
        } footer: {
            Text("支持苹果CMS采集接口与 TVBox/影视仓配置导入，不预置资源站。ONE/TXVlog 在此填接口域名并粘贴 token（只存钥匙串）。")
        }
    }

    private var sourcesHeader: String {
        "视频源（共 \(store.sources.count) 个，拖动排序，左滑删除）"
    }

    private func sourceTitle(_ source: VideoSource) -> String {
        let index = store.sources.firstIndex {
            $0.id == source.id
        } ?? 0
        return "\(index + 1). \(source.name)"
    }

    private func apiPlaceholder(
        _ source: VideoSource) -> String {
        if VideoSourceStore.isTokenKind(source.kind) {
            return "接口域名，如 https://example.com"
        }
        if source.kind == "html" || source.kind == "ltx"
            || source.kind == "javdb" {
            return "站点地址，如 https://example.com"
        }
        return "采集接口地址，如 https://example.com/api.php/provide/vod/"
    }

    private func tokenBinding(
        _ id: UUID) -> Binding<String> {
        Binding(get: { tokenInputs[id] ?? "" },
                set: { tokenInputs[id] = $0 })
    }
}

/// One 源管理 row. Separate struct (CI #142) so the
/// type checker sees a small body, not the whole list.
private struct SourceManageRow: View {
    @Binding var source: VideoSource
    let title: String
    let apiPlaceholder: String
    @Binding var tokenInput: String
    @Binding var toast: PBToast?
    @Binding var verifyRefresh: Int
    let onVerify: () -> Void
    let onConfig: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerRow
            if !source.note.isEmpty {
                Text(source.note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            apiField
            SourceTokenRow(source: source,
                           tokenInput: $tokenInput,
                           toast: $toast)
            JavDBDomainRow(source: source,
                           toast: $toast,
                           verifyRefresh: $verifyRefresh)
            SourceVerifyRow(source: source,
                            verifyRefresh: verifyRefresh,
                            onVerify: onVerify)
            if source.kind == "js" {
                Button {
                    onConfig()
                } label: {
                    Label("配置中心（扫码配置/网盘登录）",
                          systemImage: "qrcode")
                        .font(.caption)
                }
                .accessibilityIdentifier(
                    "source-config-center-\(source.name)")
            }
        }
        .padding(.vertical, 4)
    }

    private var headerRow: some View {
        HStack {
            Text(title)
                .font(.headline)
            if source.preset && source.apiBase.isEmpty {
                pendingBadge
            }
            Spacer()
            Toggle("", isOn: $source.enabled)
                .labelsHidden()
                .disabled(source.apiBase.isEmpty)
                .accessibilityIdentifier(
                    "source-toggle-\(source.name)")
        }
    }

    private var pendingBadge: some View {
        Text("待配置")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.orange.opacity(0.2),
                        in: Capsule())
            .foregroundStyle(.orange)
    }

    private var apiField: some View {
        TextField(apiPlaceholder, text: $source.apiBase)
            .font(.caption)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityIdentifier(
                "source-api-\(source.name)")
    }
}

/// ONE/TXVlog token entry (钥匙串 only, never echoed).
private struct SourceTokenRow: View {
    let source: VideoSource
    @Binding var tokenInput: String
    @Binding var toast: PBToast?
    @ObservedObject private var store =
        VideoSourceStore.shared

    var body: some View {
        if VideoSourceStore.isTokenKind(source.kind) {
            VStack(alignment: .leading, spacing: 6) {
                fieldRow
                statusText
            }
        }
    }

    private var hasSavedToken: Bool {
        VideoSourceStore.manualToken(
            kind: source.kind) != nil
    }

    private var fieldPlaceholder: String {
        hasSavedToken
            ? "token 已保存（粘贴新 token 可替换）"
            : "粘贴 token（存钥匙串）"
    }

    private var fieldRow: some View {
        HStack(spacing: 8) {
            SecureField(fieldPlaceholder,
                        text: $tokenInput)
                .font(.caption)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier(
                    "source-token-\(source.name)")
            Button("保存") { saveToken() }
                .accessibilityIdentifier(
                    "source-token-save-\(source.name)")
            if hasSavedToken {
                Button("清除") {
                    store.clearManualToken(for: source)
                    toast = .ok("token 已清除")
                }
                .accessibilityIdentifier(
                    "source-token-clear-\(source.name)")
            }
        }
    }

    private var statusText: some View {
        let configured =
            VideoSourceStore.isConfigured(source)
        let text = configured
            ? "已配置：列表/搜索/详情/播放走该 token"
            : "未配置：填接口域名并粘贴 token 后启用"
        let color: Color = configured ? .green : .orange
        return Text(text)
            .font(.caption2)
            .foregroundStyle(color)
            .accessibilityIdentifier(
                "source-token-status-\(source.name)")
    }

    private func saveToken() {
        let raw = tokenInput
        let trimmed = raw.trimmingCharacters(
            in: .whitespaces)
        guard !trimmed.isEmpty else {
            toast = .warn("先粘贴 token")
            return
        }
        store.setManualToken(raw, for: source)
        tokenInput = ""
        if source.apiBase.isEmpty {
            toast = .ok(
                "token 已存钥匙串，再填接口域名即可启用")
        } else {
            toast = .ok("\(source.name) 已配置并启用")
        }
    }
}

/// JavDB custom-domain entry. This was the CI #142
/// type-check timeout (SourcesView.swift:1357): the
/// status line was one .map { } ?? concatenation
/// expression inside a @ViewBuilder func. It is now a
/// small struct; the status string is built with plain
/// statements in a non-View computed property.
private struct JavDBDomainRow: View {
    let source: VideoSource
    @Binding var toast: PBToast?
    @Binding var verifyRefresh: Int
    @State private var domainInput = ""

    var body: some View {
        if source.kind == "javdb" {
            VStack(alignment: .leading, spacing: 6) {
                fieldRow
                Text(statusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(
                        "source-javdb-domain-status")
            }
            .onAppear {
                domainInput =
                    JavDBClient.customDomain ?? ""
            }
        }
    }

    private var statusMessage: String {
        var text: String
        if let custom = JavDBClient.customDomain {
            text = "当前优先域名：\(custom)（自定义）；"
            text += "被封/403 时自动轮换内置备用域名。"
            text += "若显示版权地区禁止，是节点地区被封："
            text += "换节点地区，或换一个能打开的域名填这里。"
        } else {
            text = "未填自定义域名：默认 javdb.com，"
            text += "地区封锁/403 时自动轮换内置备用域名"
            text += "（javdb36.com 等）。若仍显示版权地区"
            text += "禁止，请换节点地区，或填一个能打开的"
            text += "JavDB 域名到上面（优先使用）。"
        }
        return text
    }

    private var fieldRow: some View {
        HStack(spacing: 8) {
            TextField(
                "JavDB 自定义域名，如 javdb36.com（优先使用）",
                text: $domainInput)
                .font(.caption)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier(
                    "source-javdb-domain")
            Button("保存") { saveDomain() }
                .accessibilityIdentifier(
                    "source-javdb-domain-save")
            if JavDBClient.customDomain != nil {
                Button("清除") {
                    JavDBClient.customDomain = nil
                    domainInput = ""
                    verifyRefresh += 1
                    toast = .ok("JavDB 自定义域名已清除")
                }
                .accessibilityIdentifier(
                    "source-javdb-domain-clear")
            }
        }
    }

    private func saveDomain() {
        let raw = domainInput.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if raw.isEmpty {
            JavDBClient.customDomain = nil
            toast = .ok("JavDB 自定义域名已清除，"
                        + "用内置备用域名轮换")
        } else if let host =
                    JavDBClient.normalizedHost(raw) {
            JavDBClient.customDomain = host
            domainInput = host
            toast = .ok("JavDB 自定义域名已保存：\(host)"
                        + "（优先使用，过验证也打开它）")
        } else {
            toast = .warn("域名格式不对，填如 javdb36.com")
            return
        }
        verifyRefresh += 1
    }
}

/// 过验证 entry for gated sources (ltx / javdb /
/// jable); JaponX gets a 登录 entry instead — its
/// VIP items need the user's own account session
/// (2026-12-29), saved to the Keychain the same way.
private struct SourceVerifyRow: View {
    let source: VideoSource
    let verifyRefresh: Int
    let onVerify: () -> Void

    var body: some View {
        if isVerifiable {
            HStack(spacing: 8) {
                Button(action: onVerify) {
                    Label(isLoginSource
                          ? "登录" : "过验证",
                          systemImage: isLoginSource
                            ? "person.crop.circle"
                            : "shield.lefthalf.filled")
                }
                .buttonStyle(.pbBordered())
                .accessibilityIdentifier(
                    "source-verify-\(source.name)")
                statusText
            }
        }
    }

    private var isLoginSource: Bool {
        source.kind == "japonx"
    }

    private var isVerifiable: Bool {
        source.kind == "ltx" || source.kind == "javdb"
            || source.kind == "jable" || isLoginSource
    }

    private var host: String {
        // JavDB 过验证 opens the effective
        // (custom-first) domain, so cookie status
        // checks that host too.
        let url: URL?
        if source.kind == "javdb" {
            url = JavDBClient.effectiveBaseURL(
                source: source)
        } else {
            url = SourceClients.baseURL(source.apiBase)
        }
        return url?.host ?? ""
    }

    private var hasSavedCookie: Bool {
        // JaponX: anonymous session cookies are
        // absorbed by page fetches, so only the
        // login-saved marker proves a login save.
        verifyRefresh >= 0
            && (isLoginSource
                ? SiteCookieStore.hasLoginSaved(
                    host: host)
                : SiteCookieStore.hasSaved(host: host))
    }

    private var statusText: some View {
        let saved = hasSavedCookie
        let text: String
        if isLoginSource {
            text = saved
                ? "登录 cookie 已保存（钥匙串），"
                    + "VIP 按账号权限播；过期重新登录"
                : "未登录，VIP 片点登录用自己账号登录"
        } else {
            text = saved
                ? "验证 cookie 已保存（钥匙串）"
                : "未保存验证 cookie，被拦截时点过验证"
        }
        let color: Color = saved ? .green : .orange
        return Text(text)
            .font(.caption2)
            .foregroundStyle(color)
            .accessibilityIdentifier(
                "source-verify-status-\(source.name)")
    }
}

extension SourceManageView {
    func importConfigFile() {
        ConfigFilePickerPresenter.shared.present { result in
            switch result {
            case .cancelled:
                break
            case .failed(let message):
                toast = .warn(message)
            case .picked(let url):
                importing = true
                Task {
                    defer { importing = false }
                    let scoped = url
                        .startAccessingSecurityScopedResource()
                    defer {
                        if scoped {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    do {
                        let data = try Data(contentsOf: url)
                        let imported = try SourceConfigImport
                            .parse(data: data,
                                   sourceURL: url.lastPathComponent)
                        guard !imported.isEmpty else {
                            toast = .warn("配置里没有可用源")
                            return
                        }
                        store.addImported(imported)
                        toast = .ok(
                            "已从文件导入 \(imported.count) 个源")
                    } catch {
                        toast = .warn(
                            "导入失败：\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    func importConfig() {
        let fetchText = importURL.split(separator: ";")
            .first.map(String.init) ?? importURL
        guard let url = URL(string: fetchText) else {
            toast = .warn("配置地址无效"); return
        }
        importing = true
        Task {
            do {
                let (data, _) = try await URLSession.shared
                    .data(from: url)
                let imported = try SourceConfigImport
                    .parse(data: data, sourceURL: importURL)
                guard !imported.isEmpty else {
                    toast = .warn("配置里没有可用源")
                    importing = false; return
                }
                store.addImported(imported)
                toast = .ok("已导入 \(imported.count) 个源")
                importURL = ""
            } catch {
                toast = .warn("导入失败：\(error.localizedDescription)")
            }
            importing = false
        }
    }
}

/// Player subtitle panel: import / online search / settings.
struct SubtitleSheetView: View {
    var videoTitle: String
    /// Embedded (in-file) subtitle tracks from the
    /// playing kernel. They used to be selectable only
    /// from the 更多设置 panel, so the 字幕 button
    /// opened a sheet with no track choice at all —
    /// first screen was font/display settings.
    var embeddedTracks: [PlayerTrack] = []
    var onSelectEmbedded: ((Int) -> Void)?
    /// Opens PlayerView's on-picture position panel
    /// (this sheet then dismisses itself): the sheet
    /// covers the bottom of the picture on iPhone, so
    /// position is fine-tuned there with the sample
    /// subtitle visible on the video.
    var onAdjustPosition: (() -> Void)?
    @ObservedObject private var store = SubtitleStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var keyword: String
    @State private var results: [OnlineSubtitle] = []
    @State private var searching = false
    @State private var message: String?
    @State private var apiKey = KeychainStore.get(
        "opensubtitles-api-key") ?? ""
    @State private var selectedEmbeddedID: Int?

    init(videoTitle: String,
         embeddedTracks: [PlayerTrack] = [],
         onSelectEmbedded: ((Int) -> Void)? = nil,
         onAdjustPosition: (() -> Void)? = nil) {
        self.videoTitle = videoTitle
        self.embeddedTracks = embeddedTracks
        self.onSelectEmbedded = onSelectEmbedded
        self.onAdjustPosition = onAdjustPosition
        _keyword = State(initialValue: videoTitle)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("内嵌字幕") {
                    if embeddedTracks.isEmpty {
                        Text("无内嵌字幕")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier(
                                "subtitle-embedded-empty")
                    } else {
                        Button {
                            selectedEmbeddedID = -1
                            onSelectEmbedded?(-1)
                        } label: {
                            Label(
                                "关闭内嵌字幕",
                                systemImage:
                                    selectedEmbeddedID == -1
                                    ? "checkmark"
                                    : "captions.bubble")
                        }
                        .accessibilityIdentifier(
                            "subtitle-embedded-off")
                        ForEach(embeddedTracks) { track in
                            Button {
                                selectedEmbeddedID = track.id
                                onSelectEmbedded?(track.id)
                            } label: {
                                Label(
                                    track.name,
                                    systemImage:
                                        selectedEmbeddedID
                                        == track.id
                                        ? "checkmark"
                                        : "captions.bubble")
                            }
                            .accessibilityIdentifier(
                                "subtitle-embedded-\(track.id)")
                        }
                    }
                }
                Section("当前外挂字幕（本视频播完自动删除）") {
                    if let name = store.loadedName {
                        Label("\(name)（\(store.cues.count) 条）",
                              systemImage: "captions.bubble.fill")
                            .accessibilityIdentifier(
                                "subtitle-loaded")
                        Button(role: .destructive) {
                            store.clear()
                        } label: {
                            Label("移除字幕", systemImage: "trash")
                        }
                    } else {
                        Text("未加载外挂字幕")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        // UIKit 选择器 asCopy，不用
                        // fileImporter（回调会被吞）。
                        DocumentPickerPresenter.shared.present(
                            types: [
                                UTType(filenameExtension: "srt")
                                    ?? .data,
                                UTType(filenameExtension: "ass")
                                    ?? .data,
                                UTType(filenameExtension: "vtt")
                                    ?? .text,
                            ]) { result in
                            switch result {
                            case .picked(let urls):
                                guard let url = urls.first
                                else { return }
                                do {
                                    let data = try FileImportReader
                                        .readData(at: url)
                                    if store.load(
                                        data: data,
                                        filename: url
                                            .lastPathComponent,
                                        owner: videoTitle) {
                                        message = "已加载 "
                                            + url.lastPathComponent
                                    } else {
                                        message = "字幕解析失败，"
                                            + "换个文件试试"
                                    }
                                } catch {
                                    message = "导入字幕失败："
                                        + error
                                            .localizedDescription
                                }
                            case .cancelled:
                                break
                            case .failed(let failure):
                                message = failure
                            case .refusedGrant:
                                message = result
                                    .refusedGrantMessage
                            }
                        }
                    } label: {
                        Label("导入字幕文件（srt/ass/vtt）",
                              systemImage: "folder")
                    }
                    .accessibilityIdentifier("subtitle-import")
                }
                Section("在线字幕") {
                    TextField("片名关键词", text: $keyword)
                        .accessibilityIdentifier(
                            "subtitle-search-input")
                    Button {
                        search()
                    } label: {
                        if searching {
                            HStack {
                                ProgressView()
                                Text("搜索中…")
                            }
                        } else {
                            Label("搜索在线字幕（迅雷/SubtitleCat/OpenSubtitles）",
                                  systemImage: "magnifyingglass")
                        }
                    }
                    .disabled(searching || keyword.isEmpty)
                    .accessibilityIdentifier(
                        "subtitle-search-button")
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier(
                                "subtitle-message")
                    }
                    ForEach(results) { item in
                        Button {
                            load(item)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).lineLimit(2)
                                Text("\(item.source) · \(item.language)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier(
                            "subtitle-result-\(item.name)")
                    }
                }
                Section("字幕显示（字体/位置）") {
                    Toggle("显示字幕", isOn: $store.enabled)
                        .accessibilityIdentifier("subtitle-enabled")
                    HStack {
                        Text("字号 \(Int(store.fontSize))")
                        Slider(value: $store.fontSize,
                               in: 12...32, step: 1)
                            .accessibilityIdentifier(
                                "subtitle-size")
                    }
                    HStack {
                        Text(String(
                            format: "延迟 %+.1fs", store.delay))
                        Slider(value: $store.delay,
                               in: -10...10, step: 0.5)
                            .accessibilityIdentifier(
                                "subtitle-delay")
                    }
                    Picker("字体", selection: $store.fontStyle) {
                        ForEach(SubtitleFontStyle.allCases) {
                            Text($0.label).tag($0)
                        }
                    }
                    .accessibilityIdentifier("subtitle-font")
                    Picker("背景",
                           selection: $store.backgroundStyle) {
                        ForEach(
                            SubtitleBackgroundStyle.allCases) {
                            Text($0.label).tag($0)
                        }
                    }
                    .accessibilityIdentifier("subtitle-bg")
                    if store.backgroundStyle != .none {
                        HStack {
                            Text("背景不透明度")
                            Slider(
                                value: $store.backgroundOpacity,
                                in: 0.1...0.9, step: 0.05)
                                .accessibilityIdentifier(
                                    "subtitle-bg-opacity")
                        }
                    }
                    HStack {
                        Text(String(
                            format: "描边 %.1f",
                            store.outlineWidth))
                        Slider(value: $store.outlineWidth,
                               in: 0...4, step: 0.5)
                            .accessibilityIdentifier(
                                "subtitle-outline")
                    }
                    HStack {
                        Text(String(
                            format: "阴影 %.0f",
                            store.shadowRadius))
                        Slider(value: $store.shadowRadius,
                               in: 0...8, step: 1)
                            .accessibilityIdentifier(
                                "subtitle-shadow")
                    }
                    // Position: fractions of the player
                    // size, applied live by the shared
                    // overlay on every kernel and mirrored
                    // in the preview below.
                    HStack {
                        Text(SubtitlePosition
                            .horizontalLabel(store.offsetX))
                        Slider(
                            value: $store.offsetX,
                            in: SubtitlePosition
                                .horizontalRange,
                            step: 0.01)
                            .accessibilityIdentifier(
                                "subtitle-offset-x")
                    }
                    HStack {
                        Text(SubtitlePosition
                            .verticalLabel(store.offsetY))
                        Slider(
                            value: $store.offsetY,
                            in: SubtitlePosition
                                .verticalRange,
                            step: 0.01)
                            .accessibilityIdentifier(
                                "subtitle-offset-y")
                    }
                    if let onAdjustPosition {
                        Button {
                            onAdjustPosition()
                            dismiss()
                        } label: {
                            Label("在画面上调节位置（示例字幕实时跟随）",
                                  systemImage:
                                    "rectangle.on.rectangle")
                        }
                        .accessibilityIdentifier(
                            "subtitle-adjust-on-video")
                    }
                    Button {
                        store.resetPosition()
                    } label: {
                        Label("重置字幕位置（默认底部）",
                              systemImage:
                                "arrow.counterclockwise")
                    }
                    .disabled(store.isPositionDefault)
                    .accessibilityIdentifier(
                        "subtitle-position-reset")
                    // Live preview in the chosen style and
                    // position: same fractional offset as
                    // the player overlay, scaled to this
                    // stage (default = bottom-centre).
                    GeometryReader { geo in
                      let previewOffset = SubtitlePosition
                        .pixelOffset(
                            horizontal: store.offsetX,
                            vertical: store.offsetY,
                            in: geo.size,
                            // Stage's own bottom padding
                            // below: slider bottom end is
                            // 贴底 here exactly as on the
                            // picture.
                            bottomInset: 12)
                      ZStack(alignment: .bottom) {
                        Color.black.opacity(0.85)
                        // Centre guide, so horizontal
                        // shift is visible at a glance.
                        Rectangle()
                            .fill(.white.opacity(0.18))
                            .frame(width: 1)
                            .frame(maxWidth: .infinity,
                                   alignment: .center)
                        Text("字幕预览 Preview")
                            .font(store.fontStyle.font(
                                size: store.fontSize))
                            .foregroundStyle(.white)
                            .shadow(
                                color: store.outlineWidth > 0
                                    ? .black : .clear,
                                radius: 0,
                                x: store.outlineWidth, y: 0)
                            .shadow(
                                color: store.shadowRadius > 0
                                    ? .black : .clear,
                                radius: store.shadowRadius, y: 1)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                store.backgroundStyle == .none
                                    ? Color.clear
                                    : Color.black.opacity(
                                        store.backgroundOpacity),
                                in: RoundedRectangle(
                                    cornerRadius: 8))
                            .padding(.bottom, 12)
                            .offset(x: previewOffset.width,
                                    y: previewOffset.height)
                      }
                    }
                    .frame(height: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("subtitle-preview")
                }
                Section("OpenSubtitles API Key") {
                    SecureField("自填 Key，存钥匙串", text: $apiKey)
                        .accessibilityIdentifier(
                            "subtitle-apikey")
                    Button("保存 Key") {
                        KeychainStore.set(
                            apiKey.isEmpty ? nil : apiKey,
                            forKey: "opensubtitles-api-key")
                        message = "Key 已保存到钥匙串"
                    }
                    .accessibilityIdentifier("subtitle-save-key")
                }
            }
            .pbGlassList()
            .navigationTitle("字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("subtitle-done")
                }
            }
        }
    }

    private func search() {
        searching = true
        message = nil
        Task {
            var found: [OnlineSubtitle] = []
            var notes: [String] = []
            do {
                found += try await OnlineSubtitles
                    .searchXunlei(name: keyword)
            } catch {
                notes.append("迅雷：\(error.localizedDescription)")
            }
            do {
                found += try await OnlineSubtitles
                    .searchSubtitleCat(name: keyword)
            } catch {
                notes.append("SubtitleCat：\(error.localizedDescription)")
            }
            do {
                found += try await OnlineSubtitles
                    .searchOpenSubtitles(name: keyword)
            } catch {
                notes.append(error.localizedDescription)
            }
            results = found
            searching = false
            if found.isEmpty {
                message = notes.isEmpty
                    ? "没搜到字幕" : notes.joined(separator: "；")
            }
        }
    }

    private func load(_ item: OnlineSubtitle) {
        searching = true
        Task {
            do {
                let data = try await OnlineSubtitles
                    .download(item)
                let ext = (item.url as NSString)
                    .pathExtension.lowercased()
                let filename = item.name.contains(".")
                    ? item.name
                    : "\(item.name).\(ext.isEmpty ? "srt" : ext)"
                if store.load(data: data, filename: filename,
                              owner: videoTitle) {
                    message = "已挂载：\(item.name)"
                    dismiss()
                } else {
                    message = "下载到了但解析失败（可能是压缩包）"
                }
            } catch {
                message = "下载失败：\(error.localizedDescription)"
            }
            searching = false
        }
    }
}


/// Poster loader (v1.8.55): Huangguo covers are AES-CBC
/// encrypted binary (verified live 2026-12-26: decrypted
/// bytes are JPEG; protocol documented by open-source
/// huangguo-web), so AsyncImage showed blanks. Fetch with
/// site Referer/UA, decrypt when the payload is not already
/// an image, cache decoded thumbnails.
struct PosterImage: View {
    let video: SourceVideo
    /// LTX detail page: show the preview shot
    /// (posterFallback) ahead of the cover. List
    /// cells leave this off and, for LTX, never fall
    /// back to the preview — the grid is covers only
    /// (device request: 列表封面图，详情预览图）.
    var previewFirst = false
    @State private var image: UIImage?

    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        // 420px thumbnails: bound decoded memory, not
        // just count (a grid of large covers otherwise
        // holds hundreds of MB until memory pressure).
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    /// One load attempt. `original` is the cover URL
    /// the cell asked for (cache key + log identity);
    /// a proxy attempt fetches `url` (the backend
    /// /api/javdb/cover endpoint) instead.
    private struct Candidate: Sendable {
        let url: URL
        let referer: String?
        let viaProxy: Bool
        let original: URL
    }

    /// JavDB covers live on *.jdbstatic.com and the
    /// CDN 403s the app's direct requests on some
    /// nodes (device report: JavDB 封面加载不出来）.
    /// For javdb/ltx those covers retry through the
    /// backend cover proxy after direct attempts fail.
    static func isJDBStatic(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased()
        else { return false }
        return host == "jdbstatic.com"
            || host.hasSuffix(".jdbstatic.com")
    }

    private static func proxyURL(
        for original: URL) -> URL? {
        var comps = URLComponents(
            string: AdminBackend.baseURLString
                + "/api/javdb/cover")
        comps?.queryItems = [URLQueryItem(
            name: "url", value: original.absoluteString)]
        return comps?.url
    }

    /// Failure logs are deduped per cover+stage: a
    /// grid re-render must not flood the log with the
    /// same 403 for every cell.
    private static let logLock = NSLock()
    private static var loggedKeys = Set<String>()
    private static func logOnce(
        _ key: String, _ message: String,
        level: AppLogLevel = .warning) {
        logLock.lock()
        if loggedKeys.count > 500 { loggedKeys.removeAll() }
        let inserted = loggedKeys.insert(key).inserted
        logLock.unlock()
        if inserted {
            AppLog.log(message, category: "sources",
                       level: level)
        }
    }

    static func referer(for video: SourceVideo) -> String? {
        switch video.sourceKind {
        case "huangguo": return "https://huangguoai.io/"
        case "jable": return "https://jable.tv/"
        case "japonx": return "https://japonx.net/"
        case "ltx": return "https://ltxlib.dpdns.org/"
        case "javdb": return "https://javdb.com/"
        default:
            switch video.sourceName {
            case "SupJav": return "https://supjav.blog/"
            default: return nil
            }
        }
    }

    private static func url(from raw: String,
                            video: SourceVideo) -> URL? {
        var text = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("//") { text = "https:" + text }
        if text.hasPrefix("/"),
           let referer = referer(for: video) {
            text = referer.dropLast() + text
        }
        return URL(string: text)
    }

    /// Image URLs in display order. LTX: cover only
    /// in lists, preview-then-cover in detail. Other
    /// sources keep cover-then-fallback everywhere.
    static func imageURLs(video: SourceVideo,
                          previewFirst: Bool) -> [URL] {
        let cover = url(from: video.poster, video: video)
        let preview = url(from: video.posterFallback,
                          video: video)
        let ordered: [URL?]
        if video.sourceKind == "ltx" {
            ordered = previewFirst
                ? [preview, cover] : [cover]
        } else {
            ordered = [cover, preview]
        }
        var seen = Set<String>()
        return ordered.compactMap { $0 }.filter {
            seen.insert($0.absoluteString).inserted
        }
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable().scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.06)
                    Image(systemName: "film")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .task(id: video.poster + video.posterFallback
              + (previewFirst ? "|preview" : "|cover")) {
            // Cache hit first (120Hz scroll): building
            // the candidate chain for an already-decoded
            // cover is wasted main-actor work per cell.
            for url in Self.imageURLs(
                video: video,
                previewFirst: previewFirst) {
                if let cached = Self.cache.object(
                    forKey: url.absoluteString as NSString) {
                    image = cached
                    return
                }
            }
            // Cover host unreachable / hotlink-blocked
            // on some nodes (LTX device report): try
            // the source referer, the cover owner's
            // referer, then no referer, per image.
            // javdb/ltx jdbstatic covers additionally
            // retry through the backend cover proxy
            // (/api/javdb/cover) after direct attempts
            // fail — the CDN 403s direct app requests
            // on the user's node (device report).
            let proxyEligible = video.sourceKind == "ltx"
                || video.sourceKind == "javdb"
            var candidates: [Candidate] = []
            for url in Self.imageURLs(
                video: video,
                previewFirst: previewFirst) {
                // jdbstatic direct is known 403 on the
                // user's node (2026-12-31 log: 3 direct
                // attempts then proxy, seconds lost per
                // cover): proxy first, direct only as
                // fallback if the proxy fails.
                if proxyEligible, Self.isJDBStatic(url),
                   let proxy = Self.proxyURL(for: url) {
                    candidates.append(Candidate(
                        url: proxy, referer: nil,
                        viaProxy: true, original: url))
                }
                candidates.append(Candidate(
                    url: url,
                    referer: Self.referer(for: video),
                    viaProxy: false, original: url))
                if proxyEligible {
                    candidates.append(Candidate(
                        url: url,
                        referer: "https://javdb.com/",
                        viaProxy: false, original: url))
                    candidates.append(Candidate(
                        url: url, referer: nil,
                        viaProxy: false, original: url))
                    // proxy already queued first above
                } else {
                    candidates.append(Candidate(
                        url: url, referer: nil,
                        viaProxy: false, original: url))
                }
            }
            // Shared gate: identical covers in flight
            // merge into one load, at most 6 cover loads
            // run at once across grids, and a cover that
            // just failed is not retried (full candidate
            // chain incl. the proxy) on every scroll
            // pass — see CoverLoadGate.
            let gateKey = "poster|" + video.poster + "|"
                + video.posterFallback
                + (previewFirst ? "|preview" : "|cover")
            let loaded = await CoverLoadGate.shared.load(
                key: gateKey
            ) {
                await Self.loadFirst(
                    candidates: candidates, video: video)
            }
            if let loaded {
                image = loaded
            }
        }
    }

    /// One full candidate-chain attempt. Returns the
    /// decoded cover (and caches it under the original
    /// URL), or nil when every candidate failed — the
    /// gate negative-caches that nil briefly.
    private static func loadFirst(
        candidates: [Candidate],
        video: SourceVideo
    ) async -> UIImage? {
            let proxyEligible = video.sourceKind == "ltx"
                || video.sourceKind == "javdb"
            var directFailures: [String: [String]] = [:]
            for candidate in candidates {
                let key = candidate.original
                    .absoluteString as NSString
                if let cached = Self.cache
                    .object(forKey: key) {
                    return cached
                }
                let original = candidate.original
                    .absoluteString
                if candidate.viaProxy,
                   let failures = directFailures[original],
                   !failures.isEmpty {
                    Self.logOnce(
                        "direct|\(original)",
                        "poster cover direct failed "
                        + "source=\(video.sourceKind) "
                        + "url=\(original) "
                        + "attempts=\(failures.count) "
                        + "last=\(failures.last ?? "") "
                        + "-> backend proxy")
                }
                let result = await Self.load(candidate)
                if let loaded = result.image {
                    if candidate.viaProxy {
                        Self.logOnce(
                            "proxy-ok|\(original)",
                            "poster cover via backend "
                            + "proxy ok "
                            + "source=\(video.sourceKind) "
                            + "url=\(original)",
                            level: .info)
                    }
                    Self.cache.setObject(
                        loaded, forKey: key,
                        cost: CoverLoadGate.cost(of: loaded))
                    return loaded
                }
                let failure = result.failure ?? "unknown"
                if candidate.viaProxy {
                    Self.logOnce(
                        "proxy|\(original)",
                        "poster cover proxy failed "
                        + "source=\(video.sourceKind) "
                        + "url=\(original) "
                        + "error=\(failure)")
                } else if proxyEligible,
                          Self.isJDBStatic(
                            candidate.original) {
                    directFailures[original, default: []]
                        .append(failure)
                }
            }
            return nil
    }

    /// Returns the decoded thumbnail, or a short
    /// failure reason for the cover log (http_403,
    /// http_502:upstream_403 from the backend proxy,
    /// network:…, decode_failed_bytes=…).
    private static func load(_ candidate: Candidate)
        async -> (image: UIImage?, failure: String?) {
        var request = URLRequest(url: candidate.url)
        // Direct jdbstatic attempts fail fast so the
        // proxy retry is not stuck behind three 15s
        // timeouts; the proxy itself rotates Referers
        // server-side and needs the longer budget.
        request.timeoutInterval = candidate.viaProxy
            ? 25
            : (isJDBStatic(candidate.original) ? 8 : 15)
        request.setValue(
            SiteCookieStore.browserUA,
            forHTTPHeaderField: "User-Agent")
        request.setValue(
            "image/avif,image/webp,image/*,*/*;q=0.8",
            forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8",
                         forHTTPHeaderField:
                            "Accept-Language")
        // Site cookies go to the site only, never to
        // the backend proxy.
        if !candidate.viaProxy,
           let host = candidate.url.host,
           let cookie = SiteCookieStore
               .savedHeader(host: host) {
            request.setValue(cookie,
                             forHTTPHeaderField: "Cookie")
        }
        if let referer = candidate.referer {
            request.setValue(referer,
                             forHTTPHeaderField: "Referer")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession
                .shared.data(for: request)
        } catch {
            return (nil, "network:"
                + error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?
            .statusCode ?? 200
        guard status == 200 else {
            // Backend proxy failures carry a category
            // (upstream_403 / not_image / …); surface
            // it in the log instead of a bare 502.
            var reason = "http_\(status)"
            if candidate.viaProxy,
               let obj = try? JSONSerialization
                   .jsonObject(with: data)
                   as? [String: Any],
               let category = obj["category"]
                   as? String {
                reason += ":\(category)"
                if let upstream = obj["upstream_status"]
                    as? Int, upstream != 0 {
                    reason += "(\(upstream))"
                }
            }
            return (nil, reason)
        }
        let decoded = await Task.detached(
            priority: .utility) { () -> UIImage? in
            let plain = isImage(data)
                ? data : (decryptCover(data) ?? data)
            guard let source = CGImageSourceCreateWithData(
                plain as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways:
                    true,
                kCGImageSourceThumbnailMaxPixelSize: 420,
                kCGImageSourceCreateThumbnailWithTransform:
                    true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary)
            else { return nil }
            return UIImage(cgImage: cg)
        }.value
        guard let decoded else {
            return (nil,
                    "decode_failed_bytes=\(data.count)")
        }
        return (decoded, nil)
    }

    private static func isImage(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(4))
        return head.starts(with: [0xFF, 0xD8])
            || head.starts(with: [0x89, 0x50])
            || head.starts(with: [0x47, 0x49])
            || head.starts(with: [0x52, 0x49])
    }

    /// Huangguo cover AES-128-CBC (key/IV documented by
    /// huangguo-web, verified against live cover bytes).
    private static func decryptCover(_ data: Data) -> Data? {
        let key = Array("f5d965df75336270".utf8)
        let iv = Array("97b60394abc2fbe1".utf8)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    key, key.count, iv,
                    inBuf.baseAddress, data.count,
                    outBuf.baseAddress, outBuf.count, &moved)
            }
        }
        guard status == kCCSuccess, moved > 0 else {
            return nil
        }
        return out.prefix(moved)
    }
}
