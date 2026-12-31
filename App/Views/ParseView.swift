import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Link-parse section embedded on 首页 (v1.8.58, was the 解析
/// tab): paste a magnet/ed2k/http link (auto-detected) or
/// import a .torrent file, preview name/size/hash/files/
/// trackers, pick files, then cloud/local download or stream.
struct ParseSectionView: View {
    /// 收藏磁链在线播放 sheet passes the link directly:
    /// pendingParseText is also consumed by 首页's resident
    /// ParseSectionView (TabView keeps it alive), so the
    /// sheet could open empty. Explicit text cannot race.
    var initialText: String = ""
    /// Sheet host dismisses itself when an action leaves
    /// for another tab （任务）; 首页 passes nil.
    var onLeave: (() -> Void)? = nil
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var text: String

    init(initialText: String = "",
         onLeave: (() -> Void)? = nil) {
        self.initialText = initialText
        self.onLeave = onLeave
        _text = State(initialValue: initialText)
    }
    @State private var torrentPreview: (name: String, data: Data, meta: TorrentMetainfo)?
    @State private var selectedIndexes: Set<Int> = []
    @State private var errorMessage: String?
    @State private var streamItem: StreamItem?
    @State private var preparingStream = false
    @State private var submittingProvider: CloudProvider?
    @State private var loginProvider: CloudProvider?
    @SceneStorage("pb-sheet-cloud-login-v1")
    private var storedLoginProvider = ""
    @State private var pendingProvider: CloudProvider?
    @State private var toast: PBToast?

    private func leave(to tab: Int) {
        onLeave?()
        store.requestedTab = tab
    }

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var magnet: MagnetLink? {
        guard trimmed.lowercased().hasPrefix("magnet:") else { return nil }
        return try? MagnetLinkParser.parse(trimmed)
    }

    private var ed2k: Ed2kLink? {
        guard trimmed.lowercased().hasPrefix("ed2k://") else { return nil }
        guard let link = try? Ed2kLinkParser.parse(trimmed), link.kind == .file else { return nil }
        return link
    }

    private var httpLink: String? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://"),
              URL(string: trimmed)?.host != nil else { return nil }
        return trimmed
    }

    private var hasPreview: Bool {
        magnet != nil || ed2k != nil || torrentPreview != nil || httpLink != nil
    }

    private var inputError: String? {
        guard !trimmed.isEmpty, torrentPreview == nil else { return nil }
        if trimmed.lowercased().hasPrefix("magnet:") {
            if magnet == nil { return "磁力链接解析失败：请检查链接是否完整（需包含 xt=urn:btih: 哈希）。" }
            return nil
        }
        if trimmed.lowercased().hasPrefix("ed2k://") {
            if ed2k == nil { return "ed2k 链接解析失败：只支持 ed2k 文件链接，请检查链接是否完整。" }
            return nil
        }
        if trimmed.lowercased().hasPrefix("http") {
            if httpLink == nil { return "HTTP 链接不完整，请检查后重试。" }
            return nil
        }
        return "无法识别：请粘贴 magnet:、ed2k:// 或 http(s) 链接，或导入 .torrent 文件。"
    }

    var body: some View {
        // Embedded in 首页's scroll view: no own NavigationStack,
        // title or background — just input + preview + actions.
        Group {
            if sizeClass == .regular {
                // iPad wide: two EQUAL columns filling the
                // content width, tops aligned, same height
                // (fixedSize vertical pins the row to the
                // taller column's ideal height and the
                // maxHeight:.infinity children stretch to
                // it — the empty-preview placeholder card
                // included). The old 460pt input cap left
                // the input in the left half with a lone
                // hint card floating top-right
                // (2026-12-27 iPad screenshot).
                HStack(alignment: .top, spacing: 16) {
                    inputSection
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .topLeading)
                    previewColumn
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .topLeading)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    inputSection
                    previewColumn
                }
            }
        }
        .pbToast($toast)
        .onAppear {
            syncOccupancy()
            consumePending()
            consumeImportMessage()
            consumeClipboard()
        }
        .onChange(of: store.pendingParseText) { _ in consumePending() }
        .onChange(of: store.pendingClipboardLink) { _ in
            consumeClipboard()
        }
        .onChange(of: torrentPreview?.name) { _ in
            syncOccupancy()
        }
        .onChange(of: store.pendingTorrent?.name) { _ in consumePending() }
        .onChange(of: store.pendingImportMessage) { _ in
            consumeImportMessage()
        }
        .pbRestorePresentedItem(
            $loginProvider, stored: $storedLoginProvider,
            storageKey: PBNavRestore.cloudLoginKey)
        .sheet(item: $loginProvider) { provider in
            CloudLoginSheet(provider: provider) {
                // Login done: resume the pending cloud submit with
                // the already-parsed link still on screen.
                if let pending = pendingProvider {
                    pendingProvider = nil
                    submitToCloud(pending)
                }
            }
        }
        .sheet(item: $streamItem) { item in
            NavigationStack {
                PlayerView(url: item.url)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { streamItem = nil }
                        }
                    }
            }
        }
    }

    /// Preview cards + actions + errors (right column on iPad,
    /// below the input on iPhone).
    @ViewBuilder
    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let inputError {
                Label(inputError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .pbCard()
            }
            if let magnet { magnetPreview(magnet) }
            if let ed2k { ed2kPreview(ed2k) }
            if let torrentPreview { torrentPreviewSection(torrentPreview.meta) }
            if let httpLink { httpPreview(httpLink) }
            if hasPreview { actionSection }
            if let errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .pbCard()
            }
            if !hasPreview && inputError == nil {
                // Equal-height placeholder on iPad: fills
                // the preview column so its card bottom
                // lines up with the input card instead of
                // a lone hint strip over blank space.
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("粘贴链接后，这里显示预览和下载选项。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity,
                       minHeight: sizeClass == .regular
                           ? 0 : 96,
                       maxHeight: sizeClass == .regular
                           ? .infinity : nil)
                .pbCard()
                .accessibilityIdentifier("parse-preview-empty")
            }
        }
        .frame(maxWidth: .infinity,
               maxHeight: sizeClass == .regular
                   ? .infinity : nil,
               alignment: .topLeading)
    }

    // MARK: - Sections

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("链接").font(.headline)
            TextEditor(text: $text)
                .accessibilityIdentifier("parse-input")
                .frame(minHeight: sizeClass == .regular ? 160 : 72,
                       maxHeight: sizeClass == .regular
                           ? .infinity : nil)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.callout.monospaced())
                .padding(8)
                .scrollContentBackground(.hidden)
                .pbGlassRow(cornerRadius: 16)
                .onChange(of: text) { _ in
                    if !trimmed.isEmpty { torrentPreview = nil }
                    errorMessage = nil
                    syncOccupancy()
                }
            HStack(spacing: 10) {
                Button {
                    if let pasted = UIPasteboard.general.string,
                       !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        text = pasted
                        toast = .ok("已粘贴，正在解析")
                    } else {
                        PBHaptics.warning()
                        errorMessage = "剪贴板里没有文本。"
                        toast = .warn("剪贴板里没有文本")
                    }
                } label: {
                    Label("粘贴链接解析", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pbProminent())
                .accessibilityIdentifier("parse-paste")

                Button {
                    // UIKit 选择器 asCopy（Audio Edit
                    // 验证过的做法），不用 fileImporter：
                    // 挂 keep-alive tab 栈里回调会被吞。
                    DocumentPickerPresenter.shared.present(
                        types: [
                            UTType(filenameExtension: "torrent")
                                ?? UTType(
                                    "com.blmay.playboxplus.torrent")
                                ?? .item
                        ]) { result in
                        switch result {
                        case .picked(let urls):
                            if let url = urls.first {
                                loadTorrent(at: url)
                            }
                        case .cancelled:
                            break
                        case .failed(let message):
                            errorMessage = message
                            toast = .warn(message)
                        case .refusedGrant:
                            let message = result
                                .refusedGrantMessage
                            errorMessage = message
                            toast = .warn(message)
                        }
                    }
                } label: {
                    Label("导入 .torrent", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.pbBordered())
                .accessibilityIdentifier("parse-import-torrent")

                if !text.isEmpty || torrentPreview != nil {
                    Button(role: .destructive) {
                        text = ""
                        torrentPreview = nil
                        selectedIndexes = []
                        errorMessage = nil
                        toast = .ok("已清空")
                    } label: {
                        Label("清空", systemImage: "trash")
                    }
                    .buttonStyle(.pbBordered(.red))
                    .accessibilityIdentifier("parse-clear")
                }
            }
        }
        // Card surface so the input column reads as one
        // block level with the preview cards beside it
        // (and full-width on iPhone).
        .frame(maxWidth: .infinity,
               maxHeight: sizeClass == .regular
                   ? .infinity : nil,
               alignment: .topLeading)
        .pbCard()
    }

    private func magnetPreview(_ magnet: MagnetLink) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("磁力链接", systemImage: "magnet")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", magnet.displayName ?? "（链接未带名称，下载后显示）",
                    valueIdentifier: "preview-name")
            infoRow("哈希", magnet.primaryInfoHash ?? "-")
            infoRow("大小", magnet.exactLength.map {
                PBFormat.bytes($0)
            } ?? "未知（元数据到达后显示）")
            infoRow("Tracker", "\(magnet.trackers.count) 个")
            if !magnet.webSeeds.isEmpty {
                infoRow("网页种子", "\(magnet.webSeeds.count) 个（可走 HTTPS 直接拿数据）")
            }
        }
        .pbCard()
    }

    private func ed2kPreview(_ ed2k: Ed2kLink) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("ed2k 文件链接", systemImage: "link")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", ed2k.fileName ?? "-", valueIdentifier: "preview-name")
            infoRow("大小", ed2k.fileSize.map {
                PBFormat.bytes($0)
            } ?? "-")
            infoRow("文件哈希", ed2k.fileHash ?? "-")
            if let chunks = ed2k.chunkCount {
                infoRow("分块", "\(chunks) 块")
            }
            if let name = ed2k.fileName, let size = ed2k.fileSize {
                fileSelectionRow(index: 0, path: name, length: size)
            }
        }
        .pbCard()
        .onAppear { if selectedIndexes.isEmpty { selectedIndexes = [0] } }
    }

    private func httpPreview(_ link: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("HTTP 链接", systemImage: "globe")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", URL(string: link)?.lastPathComponent ?? link,
                    valueIdentifier: "preview-name")
            Text("HTTP 链接走光鸭/115 云下载（离线缓存），本地下载不支持直链。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    private func torrentPreviewSection(_ meta: TorrentMetainfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("torrent 种子文件", systemImage: "doc.fill")
                .font(.headline)
                .foregroundStyle(PBTheme.accent)
            infoRow("名称", meta.name, valueIdentifier: "preview-name")
            infoRow("大小", PBFormat.bytes(meta.totalLength))
            infoRow("哈希", meta.infoHashV1)
            infoRow("Tracker", "\(meta.trackers.count) 个")
            HStack {
                Text("文件（\(meta.files.count)）").font(.subheadline.bold())
                Spacer()
                Button("全选") {
                    selectedIndexes = Set(meta.files.indices)
                    toast = .ok("已全选 \(meta.files.count) 个文件")
                }
                .accessibilityIdentifier("parse-select-all")
                .font(.subheadline)
                Button("全不选") {
                    selectedIndexes = []
                    toast = .warn("已全不选，勾选文件后才能本地下载")
                }
                .accessibilityIdentifier("parse-select-none")
                    .font(.subheadline)
            }
            ForEach(Array(meta.files.enumerated()), id: \.offset) { index, file in
                fileSelectionRow(index: index, path: file.path, length: file.length)
            }
            Text("已选 \(selectedIndexes.count) 个文件，未勾选的文件不会下载。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .pbCard()
    }

    /// The previewed link as a favorite (magnet / ed2k /
    /// http / imported torrent, the latter via its magnet).
    private var currentFavorite: FavoriteItem? {
        if let torrentPreview {
            return .link(
                CloudLinkBuilder.magnet(from: torrentPreview.meta),
                title: torrentPreview.meta.name,
                infoHash: torrentPreview.meta.infoHashV1,
                totalSize: torrentPreview.meta.totalLength)
        }
        if let magnet {
            return .link(trimmed,
                         title: magnet.displayName,
                         infoHash: magnet.primaryInfoHash,
                         totalSize: magnet.exactLength)
        }
        if let ed2k {
            return .link(trimmed,
                         title: ed2k.fileName,
                         infoHash: ed2k.fileHash,
                         totalSize: ed2k.fileSize)
        }
        if let httpLink {
            return .link(httpLink,
                         title: URL(string: httpLink)?
                             .lastPathComponent)
        }
        return nil
    }

    private var actionSection: some View {
        VStack(spacing: 10) {
            if let favorite = currentFavorite {
                let favorited = favorites.contains(favorite)
                Button {
                    let now = favorites.toggle(favorite)
                    if now { PBHaptics.success() }
                    toast = .ok(now
                                ? "已收藏到「我的收藏」"
                                : "已取消收藏")
                } label: {
                    Label(favorited ? "已收藏" : "收藏",
                          systemImage: favorited
                              ? "star.fill" : "star")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.pbBordered())
                .accessibilityIdentifier("parse-favorite")
                .accessibilityAddTraits(
                    favorited ? .isSelected : [])
            }

            // Cloud first: server cache hit = seconds, while local P2P
            // often gets no peers at all.
            ForEach(CloudProvider.allCases) { provider in
                Button {
                    submitOrLogin(provider)
                } label: {
                    PBActionLabel(title: "\(provider.label)云下载（推荐）",
                                  systemImage: provider.systemImage,
                                  busyTitle: "正在提交到\(provider.label)…",
                                  isBusy: submittingProvider == provider)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.pbProminent(provider == .guangya
                                           ? PBTheme.accent
                                           : PBTheme.accentSecondary))
                .disabled(submittingProvider != nil)
                .accessibilityIdentifier(provider == .guangya
                                         ? "cloud-guangya" : "cloud-pan115")
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    startDownload(stream: false)
                } label: {
                    Label("本地下载", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.pbBordered())
                .disabled(httpLink != nil
                          || (torrentPreview != nil && selectedIndexes.isEmpty))
                .accessibilityIdentifier("local-download")

                Button {
                    startDownload(stream: true)
                } label: {
                    PBActionLabel(title: "边下边播",
                                  systemImage: "play.circle.fill",
                                  busyTitle: "准备中…",
                                  isBusy: preparingStream)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.pbBordered())
                .disabled(httpLink != nil || preparingStream
                          || (torrentPreview != nil && selectedIndexes.isEmpty))
                .accessibilityIdentifier("local-stream")
            }
            if httpLink != nil {
                Text("HTTP 链接本地下载不支持，请用上方云下载。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if torrentPreview != nil && selectedIndexes.isEmpty {
                Text("还没勾选文件，勾选后本地下载可用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Cloud submit

    private func submitOrLogin(_ provider: CloudProvider) {
        if store.isCloudLoggedIn(provider) {
            submitToCloud(provider)
        } else {
            toast = .warn("还没登录\(provider.label)，登录后会自动提交")
            pendingProvider = provider
            loginProvider = provider
        }
    }

    private func submitToCloud(_ provider: CloudProvider) {
        let link: String
        let title: String
        let kind: TaskKind
        var infoHash: String?
        var totalSize: Int64?
        var trackers: [String] = []
        var files: [TaskFile] = []
        if let torrentPreview {
            link = CloudLinkBuilder.magnet(from: torrentPreview.meta)
            title = torrentPreview.meta.name
            kind = .magnet
            infoHash = torrentPreview.meta.infoHashV1
            totalSize = torrentPreview.meta.totalLength
            trackers = torrentPreview.meta.trackers
            files = torrentPreview.meta.files.enumerated().map {
                TaskFile(index: $0.offset, path: $0.element.path, length: $0.element.length)
            }
        } else if let magnet {
            link = trimmed
            title = magnet.displayName ?? magnet.primaryInfoHash ?? "未命名磁力任务"
            kind = .magnet
            infoHash = magnet.primaryInfoHash
            totalSize = magnet.exactLength
            trackers = magnet.trackers
        } else if let ed2k {
            link = trimmed
            title = ed2k.fileName ?? "未命名 ed2k 任务"
            kind = .ed2k
            infoHash = ed2k.fileHash
            totalSize = ed2k.fileSize
            if let name = ed2k.fileName, let size = ed2k.fileSize {
                files = [TaskFile(index: 0, path: name, length: size)]
            }
        } else if let httpLink {
            link = httpLink
            title = URL(string: httpLink)?.lastPathComponent ?? httpLink
            kind = .http
        } else {
            return
        }
        submittingProvider = provider
        errorMessage = nil
        Task {
            do {
                _ = try await store.submitToCloud(
                    provider: provider, link: link, title: title, kind: kind,
                    infoHash: infoHash, totalSize: totalSize,
                    trackers: trackers, files: files)
                PBHaptics.success()
                leave(to: 2)
            } catch {
                PBHaptics.warning()
                errorMessage = error.localizedDescription
                toast = .warn("提交失败：\(error.localizedDescription)")
            }
            submittingProvider = nil
        }
    }

    // MARK: - Rows

    private func infoRow(_ title: String, _ value: String,
                         valueIdentifier: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.callout)
                .textSelection(.enabled)
                .accessibilityIdentifier(valueIdentifier ?? "")
            Spacer()
        }
    }

    private func fileSelectionRow(index: Int, path: String, length: Int64) -> some View {
        Button {
            if selectedIndexes.contains(index) {
                selectedIndexes.remove(index)
            } else {
                selectedIndexes.insert(index)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selectedIndexes.contains(index)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedIndexes.contains(index)
                                     ? PBTheme.accent : .secondary)
                Image(systemName: isMedia(path) ? "film" : "doc")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(path).lineLimit(2).multilineTextAlignment(.leading)
                    Text(PBFormat.bytes(length))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.pbPlain)
    }

    private func isMedia(_ path: String) -> Bool {
        ["mp4", "m4v", "mov", "mkv", "avi", "mp3", "m4a", "aac", "flac", "wav"]
            .contains((path as NSString).pathExtension.lowercased())
    }

    // MARK: - Actions

    /// Keep the store's occupancy mirror current; a
    /// clipboard check deferred while typing runs as
    /// soon as the box is cleared.
    private func syncOccupancy() {
        store.parseBoxOccupied =
            !trimmed.isEmpty || torrentPreview != nil
        if !store.parseBoxOccupied,
           store.clipboardCheckDeferred {
            store.clipboardCheckDeferred = false
            ClipboardMagnet.checkOnForeground(store: store)
        }
    }

    /// Clipboard magnet found on foreground return:
    /// fill only an empty box — input in progress is
    /// never overwritten.
    private func consumeClipboard() {
        guard let link = store.pendingClipboardLink
        else { return }
        store.pendingClipboardLink = nil
        guard trimmed.isEmpty, torrentPreview == nil
        else {
            toast = .warn(
                "剪贴板里有磁链，未覆盖正在输入的内容")
            return
        }
        text = link
        errorMessage = nil
        toast = .ok("已从剪贴板填入磁链")
    }

    private func consumePending() {
        if let pending = store.pendingParseText {
            text = pending
            torrentPreview = nil
            store.pendingParseText = nil
        }
        if let pending = store.pendingTorrent {
            store.pendingTorrent = nil
            text = ""
            do {
                let meta = try TorrentFileParser.parse(pending.data)
                torrentPreview = (name: pending.name, data: pending.data, meta: meta)
                selectedIndexes = Set(meta.files.indices)
                errorMessage = nil
            } catch {
                errorMessage = "种子文件解析失败：\(error.localizedDescription)"
            }
        }
    }

    private func consumeImportMessage() {
        guard let message = store.pendingImportMessage
        else { return }
        store.pendingImportMessage = nil
        if message.hasPrefix("导入") {
            errorMessage = message
            toast = .warn(message)
        } else {
            toast = .ok(message)
        }
    }

    private func loadTorrent(at url: URL) {
        do {
            let data = try FileImportReader.readData(at: url)
            let meta = try TorrentFileParser.parse(data)
            text = ""
            torrentPreview = (name: url.lastPathComponent, data: data, meta: meta)
            selectedIndexes = Set(meta.files.indices)
            errorMessage = nil
        } catch {
            errorMessage = "导入「\(url.lastPathComponent)」失败："
                + error.localizedDescription
            toast = .warn(errorMessage ?? "")
            AppLog.log(
                "import torrent failed: "
                + error.localizedDescription,
                category: "import", level: .warning)
        }
    }

    private func startDownload(stream: Bool) {
        do {
            let task: DownloadTask
            if let torrentPreview {
                let allSelected = selectedIndexes.count == torrentPreview.meta.files.count
                task = try store.addTorrent(
                    data: torrentPreview.data,
                    fileName: torrentPreview.name,
                    selectedFileIndexes: allSelected ? nil : Array(selectedIndexes).sorted())
            } else {
                task = try store.addLink(trimmed)
            }
            errorMessage = nil
            if stream, let file = playableFile(in: task) {
                preparingStream = true
                Task {
                    defer { preparingStream = false }
                    do {
                        let url = try await store.streamURL(for: task, file: file)
                        streamItem = StreamItem(url: url)
                    } catch {
                        PBHaptics.warning()
                        errorMessage = "边下边播准备失败：\(error.localizedDescription)（任务已开始下载，可到任务页继续）"
                        leave(to: 2)
                    }
                }
            } else {
                leave(to: 2)
            }
        } catch {
            PBHaptics.warning()
            errorMessage = error.localizedDescription
            toast = .warn(error.localizedDescription)
        }
    }

    /// First selected media file (any kernel), for stream-while-downloading.
    private func playableFile(in task: DownloadTask) -> TaskFile? {
        let files = task.files.isEmpty
            ? (torrentPreview?.meta.files.enumerated().map {
                TaskFile(index: $0.offset, path: $0.element.path, length: $0.element.length)
            } ?? [])
            : task.files
        return files.first {
            $0.isMedia
                && (selectedIndexes.isEmpty || selectedIndexes.contains($0.index ?? -1))
        }
    }
}

private struct StreamItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
