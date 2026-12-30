// 挂载文件夹 UI — SenPlayer 6.2.3 包内实证形状
// (~/SenPlayer6.2.3.ipa 二进制反汇编，2026-12-30):
//   Entry: 本地页右上 Menu「文件管理导入 /
//     挂载文件夹」(mountFolder, icon
//     square.grid.3x1.folder.badge.plus)，菜单
//     action 直接 showMountFolder = true，无延迟、
//     无二次确认 (closure 0x10002eb68 只写 @State)。
//   Pick: FilePhyView body 的 ZStack 根节点上
//     .fileImporter(isPresented: $showMountFolder,
//       allowedContentTypes: [.folder],
//       allowsMultipleSelection: false)
//     onCompletion: Result<[URL], Error>
//     (0x100030020, w4=0; .folder getter 唯一调用
//     点就在它前面)。不是 directory 类型 (包内无
//     UTType directory 引用，public directory
//     字符串与选择器无关)，不是单 URL 重载 (那
//     个重载包内用于 m3u/text 等)，无
//     UIDocumentPicker、无 directory URL、无
//     popover 锚点代码——iPad 上系统自己以
//     form sheet 呈现。
//   Result: handleMountFolder(_:) 取 urls.first，
//     startAccessing，查 isDirectory 与 .Trash，
//     plain bookmark (options []) 落库后
//     stopAccessing；文件夹卡片点进列视频播放。
//
// 与此前 silent-close 版的差异 (真机日志
// 2026-12-30 22:20: presenting types=public.folder
// presented, 6s silent-close 无 completion;
// 视频同为 iPad 分栏详情页内点「打开」关闭):
//  1. 宿主层级: 此前 fileImporter 挂在 ScrollView
//     内容里的 section VStack 上，祖先 ScrollView
//     节点还叠着 fullScreenCover/sheet/两个
//     confirmationDialog。SenPlayer 挂在页面根
//     ZStack。现在导入器移到 LocalFilesView 页面
//     根 ZStack (FolderMountImporter)，是该节点
//     唯一 presentation，ScrollView 在其内层。
//  2. 触发: 此前菜单 action 里 Task.sleep 350ms
//     再置 true。SenPlayer 直接置 true。现在
//     菜单 action 同步置 true (拷贝导入走 UIKit
//     presenter，仍保留等菜单收起的延迟)。
//  3. 参数本来就与 SenPlayer 一致 ([.folder] +
//     allowsMultipleSelection:false + [URL]
//     completion)，保持不动；directory 类型不用。
// Cancel vs 授权被拒: fileImporter 取消不回调
// onCompletion (iOS 16 无取消回调)，靠 binding
// true→false + completion 标志判别: 快速关闭=
// 用户取消不提示；导航后 (>=2s) 无 completion
// 关闭=silent-close，日志具名 + toast 判别办法，
// 绝不静默。若根宿主对齐后仍 silent-close，
// 剩余嫌疑只剩系统拒绝原地授权 (安装身份/
// 签名 appID，见 FolderMount.swift 头注)，
// 代码侧已与 SenPlayer 选择器逐项一致。
import SwiftUI
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    /// Dedicated to the folder fileImporter only,
    /// owned by the page root (LocalFilesView) so
    /// the importer host is the root ZStack, not
    /// this section inside the ScrollView. Never
    /// shared with copy-import or any other
    /// presentation — a reused Bool is how a stuck
    /// true silently kills the next presentation.
    @Binding var showFolderImporter: Bool
    @Binding var toast: PBToast?
    let mountedRoute: (MountedFolder) -> Route
    /// Copy-import landed files in Downloads: the
    /// host page reloads its 已下载文件 list.
    var onCopyImported: (() -> Void)?

    init(mountedRoute: @escaping (MountedFolder) -> Route,
         toast: Binding<PBToast?>,
         showFolderImporter: Binding<Bool>,
         onCopyImported: (() -> Void)? = nil) {
        self.mountedRoute = mountedRoute
        _toast = toast
        _showFolderImporter = showFolderImporter
        self.onCopyImported = onCopyImported
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if mounts.folders.isEmpty {
                Text("点右上角菜单「挂载文件夹」，进到目标文件夹后点右上角「打开」授权，原地播放不拷贝。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            } else {
                LazyVGrid(
                    columns: [GridItem(
                        .adaptive(minimum: 150),
                        spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(mounts.folders) { folder in
                        mountCard(folder)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
        }
    }

    private var header: some View {
        HStack {
            Text("挂载文件夹")
                .font(.headline)
                .accessibilityIdentifier("mounted-section")
            Spacer()
            // SenPlayer entry: top-right menu on the
            // local page. 文件管理导入 = copy-import
            // (proven UIKit picker, files land in
            // Downloads, explicitly not a mount);
            // 挂载文件夹 = the .folder fileImporter.
            Menu {
                Button {
                    PBHaptics.tap()
                    AppLog.log(
                        "mount menu: 文件管理导入 tapped",
                        category: "files")
                    // Let the menu finish dismissing
                    // before presenting the picker.
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 350_000_000)
                        copyImportVideos()
                    }
                } label: {
                    Label("文件管理导入",
                          systemImage:
                            "square.and.arrow.down")
                }
                .accessibilityIdentifier("copy-import-videos")
                Button {
                    PBHaptics.tap()
                    AppLog.log(
                        "mount menu: 挂载文件夹 tapped",
                        category: "files")
                    presentFolderImporter()
                } label: {
                    Label("挂载文件夹",
                          systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("mount-folder-pick")
            } label: {
                Label("添加", systemImage: "ellipsis.circle")
                    .font(.subheadline)
            }
            .accessibilityIdentifier("mount-folder-add")
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 6)
        // Remove confirmation hangs off the header
        // node; the fileImporter lives on the page
        // root ZStack (FolderMountImporter below),
        // never stacked with this dialog.
        .confirmationDialog(
            "移除挂载？",
            isPresented: $showRemoveConfirm,
            titleVisibility: .visible
        ) {
            Button("移除挂载", role: .destructive) {
                if let removeTarget {
                    mounts.remove(removeTarget)
                    PBHaptics.success()
                    toast = .ok("已移除挂载，文件夹和文件不受影响")
                }
                removeTarget = nil
            }
            .accessibilityIdentifier("mount-remove-confirm")
            Button("取消", role: .cancel) { removeTarget = nil }
        } message: {
            Text("将移除「\(removeTarget?.name ?? "")」的挂载授权，文件夹和里面的文件不会被删除，之后可重新挂载。")
        }
    }

    /// SenPlayer menu action shape: set the
    /// importer Bool synchronously in the menu
    /// action, no sleep/dispatch hop. A binding
    /// already true here means a previous
    /// presentation died without resetting it:
    /// log it, force it down, then present fresh
    /// on the next runloop instead of no-oping
    /// on true→true.
    private func presentFolderImporter() {
        AppLog.log(
            "mount fileImporter presenting "
            + "types=public.folder multi=false "
            + "host=page-root-zstack trigger=direct",
            category: "files")
        if showFolderImporter {
            AppLog.log(
                "mount fileImporter binding stuck true "
                + "on re-tap; resetting before present",
                category: "files", level: .warning)
            showFolderImporter = false
            DispatchQueue.main.async {
                showFolderImporter = true
            }
        } else {
            showFolderImporter = true
        }
    }

    /// Always-works local-video route when the
    /// in-place grant is refused: asCopy=true
    /// multi-select, files moved into Downloads.
    /// Explicitly 拷贝导入， never a mount.
    private func copyImportVideos() {
        AppLog.log("copy-import presenting", category: "files")
        DocumentPickerPresenter.shared.present(
            types: [.movie, .video, .audiovisualContent,
                    .audio, .data],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .cancelled:
                AppLog.log("copy-import cancelled",
                           category: "files")
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            case .picked(let urls):
                store.ensureDownloadsDirectory()
                var imported: [String] = []
                var skipped: [String] = []
                for url in urls {
                    guard MountedFolderStore.mediaExtensions
                        .contains(url.pathExtension.lowercased())
                    else {
                        skipped.append(url.lastPathComponent)
                        continue
                    }
                    let destination = FileImportCoordinator
                        .uniqueDestination(
                            for: url.lastPathComponent,
                            in: store.downloadsDirectory)
                    do {
                        try FileManager.default.moveItem(
                            at: url, to: destination)
                        imported.append(destination.lastPathComponent)
                    } catch {
                        skipped.append(url.lastPathComponent)
                        AppLog.log(
                            "copy-import move failed "
                            + url.lastPathComponent + ": "
                            + error.localizedDescription,
                            category: "files", level: .warning)
                    }
                }
                AppLog.log(
                    "copy-import done imported=\(imported.count) "
                    + "skipped=\(skipped.count) (not a mount)",
                    category: "files")
                if imported.isEmpty {
                    PBHaptics.warning()
                    toast = .warn("没导入：选中的不是可播放的视频文件。")
                } else {
                    PBHaptics.success()
                    onCopyImported?()
                    toast = .ok(
                        "已拷贝导入 \(imported.count) 个视频到下方"
                        + "「已下载文件」（占一份空间，不是挂载）"
                        + (skipped.isEmpty
                           ? ""
                           : "；跳过 \(skipped.count) 个非视频/失败文件"))
                }
            }
        }
    }

    /// SenPlayer-style folder card: tap to open the
    /// folder's video list, remove on the card
    /// corner (and in its context menu).
    private func mountCard(_ folder: MountedFolder) -> some View {
        let available = mounts.isAvailable(folder)
        let count = available
            ? mounts.cachedVideoCount(in: folder) : nil
        return ZStack(alignment: .topTrailing) {
            NavigationLink(value: mountedRoute(folder)) {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: available
                          ? "folder.fill"
                          : "folder.badge.questionmark")
                        .font(.system(size: 34))
                        .foregroundStyle(available
                                         ? PBTheme.accent
                                         : .secondary)
                    Text(folder.name)
                        .font(.subheadline.bold())
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(available
                         ? ((count.map { "\($0) 个视频" }
                             ?? "正在统计视频…")
                            + (folder.bookmark == nil
                               ? " · 本次会话，重启需重新挂载"
                               : ""))
                         : "授权失效，移除后重新挂载")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity,
                       minHeight: 104,
                       alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .disabled(!available)
            .accessibilityIdentifier("mount-row-\(folder.name)")

            Button {
                PBHaptics.tap()
                removeTarget = folder
                showRemoveConfirm = true
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityLabel("移除挂载")
            .accessibilityIdentifier("mount-remove-\(folder.name)")
        }
        .pbCard()
        .contextMenu {
            Button(role: .destructive) {
                removeTarget = folder
                showRemoveConfirm = true
            } label: {
                Label("移除挂载", systemImage: "minus.circle")
            }
        }
        .task(id: folder.id) {
            if available,
               mounts.cachedVideoCount(in: folder) == nil {
                await mounts.refreshVideos(in: folder)
            }
        }
    }
}

/// Folder fileImporter host, applied to the
/// LocalFilesView page-root ZStack — the
/// SenPlayer FilePhyView shape (importer on the
/// page root, not inside the scroll content,
/// and the only presentation on that node; the
/// page's cover/sheet/dialogs stay on the inner
/// ScrollView node). Owns the presented-at /
/// completion-fired discrimination state; the
/// isPresented Bool is the page's dedicated
/// mount Bool, set synchronously by the menu.
struct FolderMountImporter: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var toast: PBToast?
    @State private var importerPresentedAt: Date?
    @State private var importerCompletionFired = false
    @ObservedObject private var mounts = MountedFolderStore.shared

    init(isPresented: Binding<Bool>,
         toast: Binding<PBToast?>) {
        _isPresented = isPresented
        _toast = toast
    }

    func body(content: Content) -> some View {
        content
            // The one and only presentation on the
            // page-root ZStack. Single-select .folder, the
            // SenPlayer shape; onCompletion runs
            // mounts.add synchronously so the security
            // scope opens and the bookmark is minted in
            // the same call stack that got the grant.
            .fileImporter(
                isPresented: $isPresented,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                importerCompletionFired = true
                let seconds = importerOpenSeconds
                switch result {
                case .success(let urls):
                    // fileImporter always yields [URL], even
                    // with allowsMultipleSelection: false.
                    guard let url = urls.first else {
                        AppLog.log(
                            "mount fileImporter picked: empty"
                            + " openSeconds=\(seconds)",
                            category: "files", level: .warning)
                        PBHaptics.warning()
                        toast = .warn(
                            "没挂载上：没有选到文件夹。"
                            + MountedFolderStore.failureGuidance)
                        return
                    }
                    AppLog.log(
                        "mount fileImporter picked: "
                        + url.lastPathComponent
                        + " openSeconds=\(seconds)",
                        category: "files")
                    if let error = mounts.add(url: url) {
                        PBHaptics.warning()
                        toast = .warn(error)
                        return
                    }
                    PBHaptics.success()
                    let sessionOnly = mounts.folders.contains {
                        $0.name == url.lastPathComponent
                            && $0.bookmark == nil
                    }
                    toast = .ok(sessionOnly
                        ? "已挂载「\(url.lastPathComponent)」"
                            + "（本次会话有效，重启后需重新挂载）"
                        : "已挂载「\(url.lastPathComponent)」")
                case .failure(let error):
                    let nsError = error as NSError
                    AppLog.log(
                        "mount fileImporter failed: "
                        + "\(nsError.domain) \(nsError.code) "
                        + error.localizedDescription
                        + " openSeconds=\(seconds)",
                        category: "files", level: .warning)
                    PBHaptics.warning()
                    toast = .warn(
                        "没挂载上：\(error.localizedDescription)。"
                        + MountedFolderStore.failureGuidance)
                }
            }
            .onChange(of: isPresented) { presented in
                if presented {
                    importerPresentedAt = Date()
                    importerCompletionFired = false
                    AppLog.log(
                        "mount fileImporter presented "
                        + "(binding true)",
                        category: "files")
                } else {
                    handleImporterClosed()
                }
            }
    }

    private var importerOpenSeconds: Int {
        guard let importerPresentedAt else { return 0 }
        return Int(Date().timeIntervalSince(
            importerPresentedAt))
    }

    /// Binding went true→false. If onCompletion
    /// fired, it already handled the outcome. If
    /// not (checked after a grace beat, since the
    /// completion/binding order is unspecified),
    /// the picker closed with no selection: quick
    /// = user cancel, silent; after navigating
    /// (>=2s) = 点了「打开」仍关闭， grant refused
    /// or completion swallowed — log it under its
    /// own name and tell the user, never silent.
    private func handleImporterClosed() {
        let seconds = importerOpenSeconds
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 600_000_000)
            guard !importerCompletionFired else {
                AppLog.log(
                    "mount fileImporter closed after "
                    + "completion openSeconds=\(seconds)",
                    category: "files")
                return
            }
            if seconds >= 2 {
                AppLog.log(
                    "mount fileImporter silent-close "
                    + "(no completion after navigating; "
                    + "possible grant refusal) "
                    + "openSeconds=\(seconds)",
                    category: "files", level: .warning)
                PBHaptics.warning()
                toast = .warn(
                    "没挂载上：选择器关闭但系统没给原地授权"
                    + "（点了「打开」仍关闭）。"
                    + MountedFolderStore.failureGuidance)
            } else {
                AppLog.log(
                    "mount fileImporter cancelled-quick "
                    + "(likely user cancel) "
                    + "openSeconds=\(seconds)",
                    category: "files")
            }
        }
    }
}

/// Videos inside one mounted folder (recursive),
/// played in place under the mount's open scope.
struct MountedFolderDetailView: View {
    let folder: MountedFolder
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var videos: [URL] = []
    @State private var playURL: URL?
    @State private var trimURL: URL?
    @State private var searchText = ""

    private var filtered: [URL] {
        guard !searchText.isEmpty else { return videos }
        return videos.filter {
            $0.lastPathComponent
                .localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if videos.isEmpty {
                    Text(mounts.isAvailable(folder)
                         && mounts.cachedVideoCount(in: folder) == nil
                         ? "正在扫描文件夹…"
                         : "这个文件夹里没有可播放的视频。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                } else {
                    ForEach(filtered, id: \.self) { url in
                        videoRow(url)
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, 20)
                    }
                }
            }
            .padding(.bottom, 6 + PBLayout.tabClearance)
        }
        .navigationTitle(folder.name)
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索视频")
        .pbGlassBackground()
        .refreshable { await reload(force: true) }
        .onAppear { reload() }
        .fullScreenCover(item: playItemBinding) { item in
            PlayerView(url: item.url,
                       title: item.url.lastPathComponent)
        }
        .sheet(item: trimItemBinding) { item in
            VideoTrimView(
                sourceURL: item.url,
                folder: folder,
                downloadsDirectory: store.downloadsDirectory)
        }
    }

    private struct PlayItem: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    private var playItemBinding: Binding<PlayItem?> {
        Binding(get: { playURL.map(PlayItem.init) },
                set: { playURL = $0?.url })
    }

    private var trimItemBinding: Binding<PlayItem?> {
        Binding(get: { trimURL.map(PlayItem.init) },
                set: { trimURL = $0?.url })
    }

    private func videoRow(_ url: URL) -> some View {
        HStack(spacing: 4) {
            Button {
                PBHaptics.tap()
                guard FileManager.default.fileExists(
                    atPath: url.path) else {
                    AppLog.log(
                        "mount detail play: file gone "
                        + url.lastPathComponent
                        + " mount=" + folder.name,
                        category: "files", level: .warning)
                    reload()
                    return
                }
                AppLog.log(
                    "mount detail play: "
                    + url.lastPathComponent
                    + " mount=" + folder.name,
                    category: "files")
                playURL = url
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "film")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(2)
                        Text(subtitle(url))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "play.circle")
                        .foregroundStyle(PBTheme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityIdentifier(
                "mount-video-\(url.lastPathComponent)")

            if VideoTrimLogic.isTrimmable(
                fileExtension: url.pathExtension) {
                Button {
                    PBHaptics.tap()
                    trimURL = url
                } label: {
                    Image(systemName: "scissors")
                        .foregroundStyle(PBTheme.accent)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .accessibilityLabel("剪辑视频")
                .accessibilityIdentifier(
                    "mount-trim-\(url.lastPathComponent)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
    }

    private func subtitle(_ url: URL) -> String {
        let size = Int64((try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        let sizeText = ByteCountFormatter.string(
            fromByteCount: size, countStyle: .file)
        let relative = mounts.relativePath(of: url, in: folder)
        let dir = (relative as NSString)
            .deletingLastPathComponent
        return dir.isEmpty ? sizeText : "\(dir) · \(sizeText)"
    }

    private func reload() {
        Task { await reload(force: false) }
    }

    private func reload(force: Bool) async {
        let current = mounts.folders.first { $0.id == folder.id }
            ?? folder
        videos = mounts.videos(in: current)
        videos = await mounts.refreshVideos(
            in: current, force: force)
    }
}
