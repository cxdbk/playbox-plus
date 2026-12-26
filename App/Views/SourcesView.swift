import SwiftUI
import UniformTypeIdentifiers

/// v1.8.31 视频源 tab: aggregate search across enabled
/// MacCMS sources, detail + episode playback, source
/// management (enable / reorder / add / configure presets).
struct SourcesView: View {
    @ObservedObject private var store = VideoSourceStore.shared
    @State private var keyword = ""
    @State private var results: [SourceVideo] = []
    @State private var errors: [String] = []
    @State private var searching = false
    @State private var searched = false
    @State private var toast: PBToast?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    searchBar
                    if searching {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("聚合搜索中…")
                                .foregroundStyle(.secondary)
                        }
                        .pbCard()
                        .accessibilityIdentifier("sources-searching")
                    }
                    ForEach(errors, id: \.self) { error in
                        Label(error,
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .pbCard()
                    }
                    if searched && !searching && results.isEmpty
                        && errors.isEmpty {
                        Text("没有搜到，换个关键词或检查源是否启用。")
                            .foregroundStyle(.secondary)
                            .pbCard()
                    }
                    ForEach(results) { video in
                        NavigationLink {
                            SourceDetailView(video: video)
                        } label: {
                            resultRow(video)
                        }
                        .buttonStyle(.pbPlain)
                        .accessibilityIdentifier(
                            "source-result-\(video.vodID)")
                    }
                    if !searched {
                        Text("在已启用的源里聚合搜索。红果短剧已内置开源 SDK（匿名免登录）；另预置实测可搜的公开采集源，也可以添加任意 MacCMS 自定义源。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .pbCard()
                    }
                }
                .padding(16)
                .padding(.bottom, PBLayout.tabClearance)
                .pbContentWidth(PBLayout.wide)
            }
            .pbToast($toast)
            .pbGlassBackground()
            .navigationTitle("视频源")
            .pbGlassBar(.navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        SourceManageView()
                    } label: {
                        Label("源管理", systemImage: "server.rack")
                    }
                    .accessibilityIdentifier("sources-manage")
                }
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            TextField("搜片名，聚合所有已启用源", text: $keyword)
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

    private func resultRow(_ video: SourceVideo) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: URL(string: video.poster)) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "film")
                    .foregroundStyle(.secondary)
            }
            .frame(width: 54, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.headline)
                    .lineLimit(2)
                Text([video.sourceName, video.typeName,
                      video.year, video.area, video.remarks]
                    .filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(video.sourceKind == HongguoSource.kind
                     ? "红果短剧 · 点开选集播放"
                     : "\(video.lines.count) 条线路 · "
                       + "\(video.lines.first?.episodes.count ?? 0) 集")
                    .font(.caption2)
                    .foregroundStyle(PBTheme.accent)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .foregroundStyle(.secondary)
        }
        .pbCard()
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

struct SourceDetailView: View {
    @State private var video: SourceVideo
    @State private var playing: Episode?
    @State private var toast: PBToast?
    @State private var downloading: String?
    @State private var loadingDetail = false
    @State private var resolving: String?

    init(video: SourceVideo) {
        _video = State(initialValue: video)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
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
                }
                .pbCard()
                ForEach(video.lines) { line in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(line.name).font(.headline)
                        LazyVGrid(
                            columns: [GridItem(
                                .adaptive(minimum: 96), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(line.episodes) { episode in
                                Button {
                                    play(episode)
                                } label: {
                                    Label(episode.name,
                                          systemImage: "play.fill")
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.pbBordered())
                                .accessibilityIdentifier(
                                    "source-episode-\(episode.name)")
                                .contextMenu {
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
                        Text("解析播放地址中：\(resolving)（加密集需先解密）")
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
        .navigationTitle(video.title)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playing) { episode in
            if let url = URL(string: episode.url) {
                PlayerView(url: url,
                           title: "\(video.title) \(episode.name)")
            }
        }
        .task {
            // Hongguo rows arrive without episodes; load
            // series detail + episode list on open.
            guard video.sourceKind == HongguoSource.kind,
                  video.lines.isEmpty, !loadingDetail
            else { return }
            loadingDetail = true
            do {
                video = try await HongguoSource
                    .loadDetail(video)
            } catch {
                toast = .warn(error.localizedDescription)
            }
            loadingDetail = false
        }
    }

    private func play(_ episode: Episode) {
        if episode.url.hasPrefix(HongguoSource.episodeScheme) {
            let episodeID = String(
                episode.url.dropFirst(
                    HongguoSource.episodeScheme.count))
            resolving = episode.name
            Task {
                do {
                    let url = try await HongguoSource
                        .resolvePlayableURL(
                            episodeID: episodeID,
                            title: video.title,
                            episodeName: episode.name)
                    playing = Episode(
                        name: episode.name,
                        url: url.absoluteString)
                } catch {
                    toast = .warn(error.localizedDescription)
                }
                resolving = nil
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
        if episode.url.hasPrefix(HongguoSource.episodeScheme) {
            guard downloading == nil else { return }
            let episodeID = String(
                episode.url.dropFirst(
                    HongguoSource.episodeScheme.count))
            downloading = episode.name
            Task {
                do {
                    let dest = try await HongguoSource
                        .downloadEpisode(
                            episodeID: episodeID,
                            title: video.title,
                            episodeName: episode.name)
                    toast = .ok(
                        "已下载到本地：\(dest.lastPathComponent)")
                } catch {
                    toast = .warn(
                        "下载失败：\(error.localizedDescription)")
                }
                downloading = nil
            }
            return
        }
        guard let url = URL(string: episode.url),
              downloading == nil else { return }
        downloading = episode.name
        Task {
            do {
                let (temp, _) = try await URLSession.shared
                    .download(from: url)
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
                try FileManager.default.moveItem(at: temp,
                                                 to: dest)
                toast = .ok("已下载到本地：\(dest.lastPathComponent)")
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

    var body: some View {
        List {
            Section {
                ForEach($store.sources) { $source in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(source.name).font(.headline)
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
                                .disabled(source.apiBase.isEmpty)
                                .accessibilityIdentifier(
                                    "source-toggle-\(source.name)")
                        }
                        if !source.note.isEmpty {
                            Text(source.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if source.kind == HongguoSource.kind {
                            Text("内置 SDK，无需填地址；首次搜索自动注册匿名设备")
                                .font(.caption2)
                                .foregroundStyle(PBTheme.accent)
                                .accessibilityIdentifier(
                                    "source-api-\(source.name)")
                        } else {
                            TextField(
                                source.kind == "html"
                                    ? "站点地址，如 https://example.com"
                                    : "采集接口地址，如 https://example.com/api.php/provide/vod/",
                                text: $source.apiBase)
                                .font(.caption)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .accessibilityIdentifier(
                                    "source-api-\(source.name)")
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onMove { store.move(from: $0, to: $1) }
                .onDelete { store.delete(at: $0) }
            } header: {
                Text("视频源（拖动排序，左滑删除）")
            } footer: {
                Text("红果短剧已内置 openhongguo 开源 SDK（默认启用，匿名免登录）。另预置 8 个实测可搜的公开采集源（默认启用 4 个），支持 MacCMS 采集接口与 TVBox 配置导入；ONE/INSAV 仍是私有签名槽位。")
            }
            Section("导入源配置") {
                TextField("配置 JSON 地址，如 https://example.com/source.json",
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
            Section("添加自定义源") {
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
        .pbToast($toast)
        .scrollContentBackground(.hidden)
        .pbGlassBackground()
        .navigationTitle("源管理")
        .toolbar { EditButton() }
    }
}

extension SourceManageView {
    func importConfig() {
        guard let url = URL(string: importURL) else {
            toast = .warn("配置地址无效"); return
        }
        importing = true
        Task {
            do {
                let (data, _) = try await URLSession.shared
                    .data(from: url)
                let imported = try SourceConfigImport
                    .parse(data: data)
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
                Section("当前字幕") {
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
                                  filename: url.lastPathComponent) {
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
                if store.load(data: data, filename: filename) {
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
