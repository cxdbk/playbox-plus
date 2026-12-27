import SwiftUI
import CommonCrypto
import UniformTypeIdentifiers

/// 视频源 tab (v1.8.39): left-top source picker,
/// category row, poster grid (九宫格) with paging,
/// search, detail + episode playback. Collection APIs
/// are user-added (MacCMS / TVBox import); no preset
/// resource stations.
struct SourcesView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    @State private var keyword = ""
    @State private var results: [SourceVideo] = []
    @State private var errors: [String] = []
    @State private var searching = false
    @State private var searched = false
    @State private var toast: PBToast?
    @State private var showPicker = false
    @State private var showManage = false
    @State private var categories: [SourceCategory] = []
    @State private var categoryID = ""
    @State private var page = 1
    @State private var pageCount = 1
    @State private var loadingList = false
    @State private var navPath: [SourceVideo] = []
    /// JSON mirror of navPath in scene storage, restored
    /// after process death (see NavigationRestoration).
    @SceneStorage("pb-nav-sources-v1")
    private var storedNavPath = ""
    @State private var longPressedAt: Date?

    var body: some View {
        NavigationStack(path: $navPath) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    searchBar
                    if store.currentSource == nil {
                        emptyGuide
                    } else {
                        categoryRow
                        if loadingList && results.isEmpty {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("加载中…")
                                    .foregroundStyle(.secondary)
                            }
                            .pbCard()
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
                    }
                }
                .padding(16)
                .padding(.bottom, PBLayout.tabClearance)
                .pbContentWidth(PBLayout.wide)
            }
            .refreshable { await reload() }
            .pbToast($toast)
            .pbGlassBackground()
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
                        showPicker = true
                    } label: {
                        Label(store.currentSource?.name
                              ?? "选择源",
                              systemImage: "server.rack")
                            .lineLimit(1)
                            .contentShape(Rectangle())
                    }
                    .simultaneousGesture(
                        LongPressGesture(
                            minimumDuration: 0.45)
                            .onEnded { _ in
                                longPressedAt = Date()
                                PBHaptics.tap()
                                showManage = true
                            })
                    .accessibilityIdentifier(
                        "sources-select")
                    .accessibilityHint(
                        "点按快捷选源，长按进入源管理")
                }
            }
            .sheet(isPresented: $showPicker) {
                SourcePickerView()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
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
            .task(id: store.currentSource?.id) {
                await reload()
            }
            .navigationDestination(
                for: SourceVideo.self) { video in
                SourceDetailView(video: video)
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
            .pbRestoreNavPath($navPath, stored: $storedNavPath)
        }
    }

    private var emptyGuide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("还没有视频源").font(.headline)
            Text("点左上角「选择源」添加采集接口（苹果CMS 格式，如 https://example.com/api.php/provide/vod/），或导入 TVBox/影视仓配置。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                showPicker = true
            } label: {
                Label("选择源", systemImage: "plus.circle")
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
                NavigationLink(value: video) {
                    posterCell(video)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier(
                    "source-result-\(video.vodID)")
                .onAppear {
                    if video.id == results.last?.id {
                        Task { await loadList(reset: false) }
                    }
                }
            }
        }
        .accessibilityIdentifier("sources-grid")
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

    private func reload() async {
        guard let source = store.currentSource else {
            categories = []
            results = []
            return
        }
        categories = await store.categories(for: source)
        if !categories.contains(where: { $0.id == categoryID }) {
            categoryID = categories.first?.id ?? ""
        }
        searched = false
        await loadList(reset: true)
    }

    private func loadList(reset: Bool) async {
        guard let source = store.currentSource,
              !loadingList, !searched else { return }
        if reset {
            page = 1
            pageCount = 1
        } else {
            guard page < pageCount else { return }
            page += 1
        }
        loadingList = true
        do {
            let outcome = try await store.list(
                source: source, categoryID: categoryID,
                page: page)
            results = reset ? outcome.videos
                : results + outcome.videos
            pageCount = outcome.pageCount
            errors = []
        } catch {
            errors = ["\(source.name)：\(error.localizedDescription)"]
            if reset { results = [] }
        }
        loadingList = false
    }

    private func runSearch() {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty, !searching else { return }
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

/// Left-top source picker: switch / add / import / manage.
struct SourcePickerView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var newAPI = ""
    @State private var importURL = ""
    @State private var importing = false
    @State private var toast: PBToast?
    @State private var showCustomAdd = false

    var body: some View {
        NavigationStack {
            List {
                customAddSection
                Section("选择源（共 \(store.sources.count) 个）") {
                    if store.sources.isEmpty {
                        Text("暂无源，在下面添加采集接口或导入配置。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(store.sources.enumerated()),
                            id: \.element.id) { index, source in
                        Button {
                            store.selectedID = source.id
                            if !source.enabled {
                                if let index = store.sources
                                    .firstIndex(where: {
                                        $0.id == source.id
                                    }) {
                                    store.sources[index]
                                        .enabled = true
                                }
                            }
                            dismiss()
                        } label: {
                            HStack {
                                Text("\(index + 1)")
                                    .font(.caption.bold()
                                        .monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 26)
                                VStack(alignment: .leading,
                                       spacing: 2) {
                                    Text(source.name)
                                    Text(VideoSourceStore.isTokenKind(source.kind)
                                         && !VideoSourceStore.isConfigured(source)
                                         ? "待填 token 与接口域名（源管理）"
                                         : source.apiBase.isEmpty
                                         ? "待配置"
                                         : source.apiBase)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if store.currentSource?.id
                                    == source.id {
                                    Image(systemName:
                                        "checkmark.circle.fill")
                                        .foregroundStyle(
                                            PBTheme.accent)
                                }
                            }
                        }
                        .accessibilityIdentifier(
                            "source-pick-\(source.name)")
                    }
                }
                Section {
                    NavigationLink {
                        SourceManageView()
                    } label: {
                        Label("源管理（排序/删除/开关）",
                              systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("sources-manage")
                }
            }
            .pbToast($toast)
            .scrollContentBackground(.hidden)
            .pbGlassBackground()
            .navigationTitle("选择源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("sources-picker-done")
                }
            }
        }
    }

    /// 自定义添加模块置顶 (v1.8.56): collapsed row so
    /// the quick source list stays one-thumb scrollable;
    /// expands to add-by-address + config import.
    @ViewBuilder
    private var customAddSection: some View {
        Section {
            Button {
                withAnimation { showCustomAdd.toggle() }
            } label: {
                HStack {
                    Label("自定义添加",
                          systemImage: "plus.circle.fill")
                    Spacer()
                    Image(systemName: showCustomAdd
                          ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("source-custom-add")
            if showCustomAdd {
                TextField("源名称", text: $newName)
                    .accessibilityIdentifier("source-new-name")
                TextField("采集接口地址，如 https://example.com/api.php/provide/vod/",
                          text: $newAPI)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("source-new-api")
                Button {
                    store.add(name: newName, apiBase: newAPI)
                    store.selectedID = store.sources.last?.id
                    newName = ""
                    newAPI = ""
                    dismiss()
                } label: {
                    Label("添加并使用", systemImage: "plus.circle")
                }
                .disabled(newAPI.trimmingCharacters(
                    in: .whitespaces).isEmpty)
                .accessibilityIdentifier("source-add-button")
                TextField("TVBox/影视仓配置地址（支持MD5加密配置）",
                          text: $importURL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("source-import-url")
                Button {
                    importConfig()
                } label: {
                    if importing {
                        HStack {
                            ProgressView()
                            Text("导入中…")
                        }
                    } else {
                        Label("导入配置", systemImage:
                            "square.and.arrow.down")
                    }
                }
                .disabled(importing || importURL.isEmpty)
                .accessibilityIdentifier("source-import-button")
            }
        }
    }

    private func importConfig() {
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
                    toast = .warn("配置里没有可用采集源")
                    importing = false; return
                }
                store.sources.append(contentsOf: imported)
                store.selectedID = imported.first?.id
                toast = .ok("已导入 \(imported.count) 个源")
                importURL = ""
                dismiss()
            } catch {
                toast = .warn(
                    "导入失败：\(error.localizedDescription)")
            }
            importing = false
        }
    }
}

struct SourceDetailView: View {
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var video: SourceVideo
    @State private var playing: Episode?
    @State private var toast: PBToast?
    @State private var downloading: String?
    @State private var loadingDetail = false
    @State private var resolving: String?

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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    Color.clear
                        .frame(width: 104, height: 140)
                        .overlay { PosterImage(video: video) }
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
                    favoriteButton
                    }
                    Spacer(minLength: 0)
                }
                .pbCard()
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
                                        download(episode)
                                    } label: {
                                        Label("下载到本地",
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
        .task { await loadTokenDetail() }
        .navigationTitle(video.title)
        .navigationBarTitleDisplayMode(.inline)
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
            if next.url.hasPrefix("htmlpage://") {
                return try await HTMLSourceClient
                    .resolveStream(page: String(
                        next.url.dropFirst(11)))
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
        guard VideoSourceStore.isTokenKind(video.sourceKind)
                || video.sourceKind == "huangguo",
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
    }

    private func play(_ episode: Episode) {
        if episode.url.hasPrefix("tokendetail://") {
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
        } else if episode.url.hasPrefix("htmlpage://") {
            let page = String(episode.url.dropFirst(11))
            toast = .ok("正在解析播放地址…")
            Task {
                do {
                    let stream = try await HTMLSourceClient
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
                let dest = downloads.appendingPathComponent(
                    "\(video.title)-\(episode.name).\(ext)")
                try? FileManager.default.removeItem(at: dest)
                // Through the download queue (v1.8.66): waits
                // its turn, 任务 tab shows speed/size/ETA.
                try await DownloadQueue.shared.perform(
                    title: dest.lastPathComponent, totalBytes: 0
                ) { report, control in
                    try await CloudFileDownloader.download(
                        request: URLRequest(url: url),
                        to: dest, expectedSize: 0,
                        control: control, progress: report)
                }
                toast = .ok("已下载到本地：\(dest.lastPathComponent)")
            } catch is CancellationError {
                // Deleted from the queue: already toasted.
            } catch {
                toast = .warn("下载失败：\(error.localizedDescription)")
            }
            downloading = nil
        }
    }
}

struct SourceManageView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    @State private var newName = ""
    @State private var newAPI = ""
    @State private var importURL = ""
    @State private var importing = false
    @State private var toast: PBToast?
    @State private var tokenInputs: [UUID: String] = [:]

    var body: some View {
        List {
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
            }
            Section {
                ForEach($store.sources) { $source in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(((store.sources.firstIndex(where: { $0.id == source.id }) ?? 0) + 1)). \(source.name)")
                                .font(.headline)
                            if source.preset
                                && source.apiBase.isEmpty {
                                Text("待配置")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.orange.opacity(0.2),
                                                in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                            Spacer()
                            Toggle("", isOn: $source.enabled)
                                .labelsHidden()
                                .disabled(!VideoSourceStore.isConfigured(source))
                                .accessibilityIdentifier(
                                    "source-toggle-\(source.name)")
                        }
                        if !source.note.isEmpty {
                            Text(source.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        TextField(
                                VideoSourceStore.isTokenKind(source.kind)
                                    ? "接口域名，如 https://example.com"
                                    : source.kind == "html"
                                    ? "站点地址，如 https://example.com"
                                    : "采集接口地址，如 https://example.com/api.php/provide/vod/",
                                text: $source.apiBase)
                                .font(.caption)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            .accessibilityIdentifier(
                                "source-api-\(source.name)")
                        if VideoSourceStore.isTokenKind(source.kind) {
                            let saved = VideoSourceStore
                                .manualToken(kind: source.kind) != nil
                            HStack(spacing: 8) {
                                SecureField(
                                    saved ? "token 已保存（粘贴新 token 可替换）"
                                          : "粘贴 token（存钥匙串）",
                                    text: Binding(
                                        get: { tokenInputs[source.id] ?? "" },
                                        set: { tokenInputs[source.id] = $0 }))
                                    .font(.caption)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                    .accessibilityIdentifier(
                                        "source-token-\(source.name)")
                                Button("保存") {
                                    let raw = tokenInputs[source.id] ?? ""
                                    guard !raw.trimmingCharacters(
                                        in: .whitespaces).isEmpty
                                    else {
                                        toast = .warn("先粘贴 token")
                                        return
                                    }
                                    store.setManualToken(raw, for: source)
                                    tokenInputs[source.id] = ""
                                    toast = .ok(source.apiBase.isEmpty
                                        ? "token 已存钥匙串，再填接口域名即可启用"
                                        : "\(source.name) 已配置并启用")
                                }
                                .accessibilityIdentifier(
                                    "source-token-save-\(source.name)")
                                if saved {
                                    Button("清除") {
                                        store.clearManualToken(for: source)
                                        toast = .ok("token 已清除")
                                    }
                                    .accessibilityIdentifier(
                                        "source-token-clear-\(source.name)")
                                }
                            }
                            Text(VideoSourceStore.isConfigured(source)
                                 ? "已配置：列表/搜索/详情/播放走该 token"
                                 : "未配置：填接口域名并粘贴 token 后启用")
                                .font(.caption2)
                                .foregroundStyle(
                                    VideoSourceStore.isConfigured(source)
                                    ? .green : .orange)
                                .accessibilityIdentifier(
                                    "source-token-status-\(source.name)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onMove { store.move(from: $0, to: $1) }
                .onDelete { store.delete(at: $0) }
            } header: {
                Text("视频源（共 \(store.sources.count) 个，拖动排序，左滑删除）")
            } footer: {
                Text("支持苹果CMS采集接口与 TVBox/影视仓配置导入，不预置资源站。ONE/TXVlog 在此填接口域名并粘贴 token（只存钥匙串）。")
            }
        }
        .pbToast($toast)
        .scrollContentBackground(.hidden)
        .pbGlassBackground()
        .navigationTitle("源管理")
        .toolbar { EditButton() }
    }
}

extension SourceManageView {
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
                store.sources.append(contentsOf: imported)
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
    @ObservedObject private var store = SubtitleStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var keyword: String
    @State private var results: [OnlineSubtitle] = []
    @State private var searching = false
    @State private var message: String?
    @State private var apiKey = KeychainStore.get(
        "opensubtitles-api-key") ?? ""

    init(videoTitle: String) {
        self.videoTitle = videoTitle
        _keyword = State(initialValue: videoTitle)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("当前字幕（本视频播完自动删除）") {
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
                        importing = true
                    } label: {
                        Label("导入字幕文件（srt/ass/vtt）",
                              systemImage: "folder")
                    }
                    .accessibilityIdentifier("subtitle-import")
                }
                Section("显示") {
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
                    // Live preview in the chosen style.
                    ZStack {
                        Color.black.opacity(0.85)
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
                    }
                    .frame(height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("subtitle-preview")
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
            .navigationTitle("字幕")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .accessibilityIdentifier("subtitle-done")
                }
            }
            .fileImporter(
                isPresented: $importing,
                allowedContentTypes: [
                    UTType(filenameExtension: "srt") ?? .data,
                    UTType(filenameExtension: "ass") ?? .data,
                    UTType(filenameExtension: "vtt") ?? .data,
                    .data,
                ]
            ) { result in
                switch result {
                case .success(let url):
                    let scoped = url
                        .startAccessingSecurityScopedResource()
                    defer {
                        if scoped {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    if let data = try? Data(contentsOf: url),
                       store.load(data: data,
                                  filename: url.lastPathComponent,
                                  owner: videoTitle) {
                        message = "已加载 \(url.lastPathComponent)"
                    } else {
                        message = "字幕解析失败，换个文件试试"
                    }
                case .failure(let error):
                    message = error.localizedDescription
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
    @State private var image: UIImage?

    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        return cache
    }()

    static func referer(for video: SourceVideo) -> String? {
        switch video.sourceKind {
        case "huangguo": return "https://huangguoai.io/"
        case "jable": return "https://jable.tv/"
        default:
            switch video.sourceName {
            case "SupJav": return "https://supjav.blog/"
            case "Perverzija":
                return "https://tube.perverzija.com/"
            default: return nil
            }
        }
    }

    private var posterURL: URL? {
        var text = video.poster.trimmingCharacters(
            in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "&amp;", with: "&")
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("//") { text = "https:" + text }
        if text.hasPrefix("/"),
           let referer = Self.referer(for: video) {
            text = referer.dropLast() + text
        }
        return URL(string: text)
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
        .task(id: video.poster) {
            guard let url = posterURL else { return }
            let key = url.absoluteString as NSString
            if let cached = Self.cache.object(forKey: key) {
                image = cached
                return
            }
            if let loaded = await Self.load(
                url, referer: Self.referer(for: video)) {
                Self.cache.setObject(loaded, forKey: key)
                image = loaded
            }
        }
    }

    private static func load(_ url: URL,
                             referer: String?) async
        -> UIImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 "
            + "like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent")
        request.setValue("image/*",
                         forHTTPHeaderField: "Accept")
        if let referer {
            request.setValue(referer,
                             forHTTPHeaderField: "Referer")
        }
        guard let (data, response) = try? await URLSession
            .shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode
                ?? 200 == 200
        else { return nil }
        return await Task.detached(priority: .utility) {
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
