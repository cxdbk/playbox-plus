// 挂载文件夹 UI — SenPlayer shape, replicated
// as demonstrated on device (本地页右上菜单
// 「挂载文件夹」→ 文件选择器进目标文件夹点右上
// 「打开」→ 本地页出现文件夹卡片 → 点进列视频
// 播放):
//   Entry: a Menu in the mount section header
//     （文件管理导入 / 挂载文件夹）, like
//     SenPlayer's top-right local-page menu.
//   Pick: SwiftUI .fileImporter(
//     allowedContentTypes: [.folder],
//     allowsMultipleSelection: false) — single
//     folder, in-place grant, nothing copied.
//   Result: folder cards in a grid; tap a card
//     to list/play its videos in place; remove
//     stays on the card. Bookmark persistence is
//     MountedFolderStore's job, unchanged.
//
// Why 「点打开无反应」 happened before, and what
// is structurally different now (the picker DID
// present; the selection was never delivered —
// fileImporter silent close, no onCompletion):
//  1. Presentation modifiers stacked on one view
//     (fileImporter + confirmationDialog/sheet on
//     the same node) let SwiftUI drop one
//     presentation's completion. Here fileImporter
//     is the ONLY presentation on the section root;
//     the remove confirmation hangs off the header
//     row, a different node.
//  2. The importer lived inside the page's
//     LazyVStack, whose children SwiftUI may
//     dispose/recreate on state refresh (theme,
//     file list reload, mounts @Published) while
//     the picker is up — orphaning the completion
//     and leaving the binding stuck true, so the
//     next tap was also dead. The section now sits
//     outside the LazyVStack (LocalFilesView), the
//     importer Bool is dedicated to this one
//     importer (never reused for copy-import), and
//     a stuck-true binding self-heals on re-tap.
//  3. Setting the presentation Bool inside the
//     Menu action races the menu's own dismissal.
//     Presentation is deferred ~0.3s past the menu
//     closing, with a log line at each step.
// Cancel vs refused grant: fileImporter has no
// cancel callback on iOS 16, so onChange of the
// binding (true→false) plus a completion-fired
// flag discriminates: completion = picked/failed;
// no completion + quick close = user cancel (stay
// silent); no completion after navigating (>=2s)
// = 点了「打开」仍关闭 (grant refused / silent
// close) — logged under its own name and toasted
// with the discriminating checks.
import SwiftUI
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    /// Dedicated to the folder fileImporter only.
    /// Never shared with copy-import or any other
    /// presentation — a reused Bool is how a stuck
    /// true silently kills the next presentation.
    @State private var showFolderImporter = false
    @State private var importerPresentedAt: Date?
    @State private var importerCompletionFired = false
    @Binding var toast: PBToast?
    let mountedRoute: (MountedFolder) -> Route
    /// Copy-import landed files in Downloads: the
    /// host page reloads its 已下载文件 list.
    var onCopyImported: (() -> Void)?

    init(mountedRoute: @escaping (MountedFolder) -> Route,
         toast: Binding<PBToast?>,
         onCopyImported: (() -> Void)? = nil) {
        self.mountedRoute = mountedRoute
        _toast = toast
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
        // The one and only presentation on the
        // section root. Single-select .folder, the
        // SenPlayer shape; onCompletion runs
        // mounts.add synchronously so the security
        // scope opens and the bookmark is minted in
        // the same call stack that got the grant.
        .fileImporter(
            isPresented: $showFolderImporter,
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
        .onChange(of: showFolderImporter) { presented in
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
        // node, NOT the section root — stacking it
        // with fileImporter on one view is one of
        // the ways the importer completion got
        // swallowed (see file header).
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

    private var importerOpenSeconds: Int {
        guard let importerPresentedAt else { return 0 }
        return Int(Date().timeIntervalSince(
            importerPresentedAt))
    }

    /// Present the folder importer after the menu
    /// has dismissed. A binding already true here
    /// means a previous presentation died without
    /// resetting it (the old 点打开无反应 state):
    /// log it, force it down, then present fresh
    /// instead of no-oping on true→true.
    private func presentFolderImporter() {
        let wasStuck = showFolderImporter
        if wasStuck {
            AppLog.log(
                "mount fileImporter binding stuck true "
                + "on re-tap; resetting before present",
                category: "files", level: .warning)
            showFolderImporter = false
        }
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 350_000_000)
            AppLog.log(
                "mount fileImporter presenting "
                + "types=public.folder multi=false"
                + (wasStuck ? " after-stuck-reset" : ""),
                category: "files")
            showFolderImporter = true
        }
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
