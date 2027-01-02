// 挂载文件夹 UI — 入口文案/卡片保留 SenPlayer
// 形状（本地页右上 Menu「文件管理导入 / 挂载
// 文件夹」+ 文件夹卡片点进列视频），选取通道
// 1.8.240 换单变量 A/B：此前页面根 ZStack
// SwiftUI fileImporter [.folder]（SenPlayer 形状）
// 真机 1.8.239 仍挂不上，且导出日志只有播放器
// 行、无挂载行——取消不回调、关闭无 completion
// 时无从判别。现走 rPlayer/Apple 形状
// UIDocumentPickerViewController([.folder],
// asCopy: false)，顶层 VC 呈现、shared presenter
// 强持有 delegate，picked/cancelled/dismissed
// 三路必回调并记 openSeconds，日志带
// channel=uikit-document-picker asCopy=false
// 与旧 fileImporter 通道一眼区分。挂载绝不
// asCopy（拷贝不算挂载）；拷贝导入仍 asCopy=true
// 落 Downloads。bookmark 改 minimalBookmark
// 优先、plain 兜底（FolderMount.swift）。
// 证书签（lssign/Feather 等）身份不符时原地
// 授权必被拒（cancelled openSeconds=11 真机
// 日志），App 内修不了签名：被拒后弹兜底——
// 选文件原地挂载（不占空间，有时能过）；
// 签名判别见 SigningDiagnostics，
// 文件夹内文件页右上角可切换列表 / 封面网格
// 展示（选择持久化，封面为视频缩略图，异步
// 生成 + 内存缓存，见 MountedVideoThumbnailer）。
import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    /// 原地授权被拒后的兜底弹窗（选文件原地
    /// 挂载 / 文件管理导入拷贝视频）。
    @State private var showMountFallback = false
    @State private var fallbackReason = ""
    @State private var fallbackGuidance = ""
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
    }

    private var header: some View {
        HStack {
            Text("挂载文件夹")
                .font(.headline)
                .accessibilityIdentifier("mounted-section")
            Spacer()
            // Entry: top-right menu on the local
            // page. 文件管理导入 = copy-import
            // (UIKit picker asCopy=true, files land
            // in Downloads, explicitly not a mount);
            // 挂载文件夹 = UIKit picker [.folder]
            // asCopy=false (in-place grant).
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
        // node; the mount picker is presented by
        // UIKit from the topmost VC, never stacked
        // with this dialog.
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
        // 原地授权被拒兜底：只在用户已选完、
        // 系统明确拒绝后才弹。绝不预检拦截：
        // 点挂载必须先弹系统选择器（1.8.250
        // 预检把选择器拦死，真机直接弹失败）。
        .confirmationDialog(
            "没挂载上，换个方式？",
            isPresented: $showMountFallback,
            titleVisibility: .visible
        ) {
            Button("选视频原地挂载（不占空间）") {
                mountFilesFallback()
            }
            .accessibilityIdentifier("mount-fallback-files")
            Button("文件管理导入视频（拷贝，占空间）") {
                showMountFallback = false
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 350_000_000)
                    copyImportVideos()
                }
            }
            .accessibilityIdentifier(
                "mount-fallback-copy-import")
            Button("取消", role: .cancel) {}
        } message: {
            Text(fallbackReason + fallbackGuidance
                + "「选视频原地挂载」多选视频逐个"
                + "挂载，不占空间；也可以用「文件"
                + "管理导入」把视频拷贝进来播放"
                + "（占一份空间，不是挂载）。")
        }
    }

    /// Mount pick: single UIKit channel
    /// ([.folder], asCopy=false) from the topmost
    /// VC, delegate strongly held by the shared
    /// presenter. Menu-dismiss delay matches the
    /// proven copy-import presenter path. Every
    /// outcome calls back: picked mounts
    /// synchronously in the callback (security
    /// scope + bookmark minted in the same call
    /// stack that received the grant), cancelled
    /// logs openSeconds and stays silent in UI,
    /// failed toasts the reason — never a dead tap.
    private func presentFolderImporter() {
        AppLog.log(
            "mount menu: presenting picker "
            + "channel=uikit-document-picker "
            + "types=public.folder asCopy=false",
            category: "files")
        // 签名诊断只记日志，绝不拦截：无论
        // verdict 如何都先弹系统选择器，用户
        // 选完系统给不给授权再处理结果。
        _ = SigningDiagnostics
            .logSummary(context: "mount-present")
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 350_000_000)
            DocumentPickerPresenter.shared.present(
                request: .mount
            ) { result in
                switch result {
                case .cancelled:
                    AppLog.log(
                        "mount picker cancelled "
                        + "(user cancel, no mount)",
                        category: "files")
                case .failed(let message):
                    PBHaptics.warning()
                    toast = .warn(
                        "没挂载上：\(message)"
                        + MountedFolderStore
                            .failureGuidance)
                case .refusedGrant:
                    // 系统拒绝原地授权（证书签身份
                    // 不符等）：弹兜底，不只报失败。
                    PBHaptics.warning()
                    presentMountFallback(
                        reason: result
                            .refusedGrantMessage)
                case .picked(let urls):
                    guard let url = urls.first else {
                        PBHaptics.warning()
                        toast = .warn(
                            "没挂载上：没有选到文件夹。"
                            + MountedFolderStore
                                .failureGuidance)
                        return
                    }
                    var addError: String?
                    let raised = PBRunCatchingException {
                        addError = mounts.add(url: url)
                    }
                    if let raised {
                        PBHaptics.warning()
                        presentMountFallback(
                            reason: "挂载处理被系统异常"
                                + "打断（" + raised
                                + "），已拦下不闪退。")
                        return
                    }
                    if let error = addError {
                        // 选到了但读不到/Inbox 拷贝：
                        // 同样是原地授权没给，弹兜底。
                        PBHaptics.warning()
                        presentMountFallback(
                            reason: error)
                        return
                    }
                    PBHaptics.success()
                    let sessionOnly =
                        mounts.folders.contains {
                            $0.name
                                == url.lastPathComponent
                                && $0.bookmark == nil
                        }
                    toast = .ok(sessionOnly
                        ? "已挂载「\(url.lastPathComponent)」"
                            + "（本次会话有效，重启后需重新挂载）"
                        : "已挂载「\(url.lastPathComponent)」")
                }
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
                    .audio],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .cancelled:
                AppLog.log("copy-import cancelled",
                           category: "files")
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            case .refusedGrant:
                PBHaptics.warning()
                toast = .warn(result.refusedGrantMessage)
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

    /// 被拒后弹兜底弹窗。等选择器关闭动画结束
    /// 再弹，同 runloop 叠弹窗会被系统吞掉。
    /// 判别话按当场签名身份生成（证书签坏法
    /// 各不相同），不写死巨魔说法。
    private func presentMountFallback(reason: String) {
        let identity = SigningDiagnostics.logSummary(
            context: "mount-fallback")
        fallbackReason = reason
        fallbackGuidance = SigningDiagnostics
            .guidance(for: identity)
            + MountedFolderStore.failureGuidance
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 450_000_000)
            showMountFallback = true
        }
    }

    /// 兜底一：多选视频原地挂载（asCopy=false，
    /// 不占空间）。同样先弹系统选择器，选完
    /// 再处理，不做身份预检拦截。
    private func mountFilesFallback() {
        // Close the fallback dialog first; the
        // picker must not present from its
        // UIAlertController while it dismisses
        // (presenter also waits/retries on that).
        showMountFallback = false
        _ = SigningDiagnostics
            .logSummary(context: "mount-files-present")
        AppLog.log(
            "mount-files fallback presenting "
            + "asCopy=false multiple=true",
            category: "files")
        Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: 350_000_000)
            DocumentPickerPresenter.shared.present(
                request: .mountFiles
            ) { result in
                switch result {
                case .cancelled:
                    AppLog.log(
                        "mount-files cancelled",
                        category: "files")
                case .failed(let message):
                    PBHaptics.warning()
                    toast = .warn(message)
                case .refusedGrant:
                    PBHaptics.warning()
                    presentMountFallback(
                        reason: "选文件原地挂载也被系统"
                            + "拒绝了。 "
                            + result.refusedGrantMessage)
                case .picked(let urls):
                    var mounted = 0
                    var refused = 0
                    for url in urls {
                        // 与主入口同守卫：系统异常
                        // 拦下计 refused，不闪退。
                        var addError: String?
                        let raised =
                            PBRunCatchingException {
                                addError = mounts
                                    .add(url: url)
                            }
                        if raised == nil,
                           addError == nil {
                            mounted += 1
                        } else {
                            refused += 1
                            if let raised {
                                AppLog.log(
                                    "mount-files add "
                                    + "exception "
                                    + url
                                        .lastPathComponent
                                    + ": " + raised,
                                    category: "files",
                                    level: .warning)
                            }
                        }
                    }
                    AppLog.log(
                        "mount-files done mounted="
                        + "\(mounted) refused=\(refused)",
                        category: "files")
                    if mounted > 0 {
                        PBHaptics.success()
                        toast = .ok(
                            "已原地挂载 \(mounted) 个视频"
                            + (refused > 0
                               ? "，\(refused) 个没挂上"
                               : ""))
                    } else {
                        PBHaptics.warning()
                        presentMountFallback(
                            reason: "选中的视频都没挂上"
                                + "（系统没给原地授权）。")
                    }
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
    /// 列表 / 封面展示选择，跨文件夹、跨重启
    /// 持久化（UserDefaults）。
    @AppStorage(MountedFolderDisplayMode.storageKey)
    private var displayModeRaw =
        MountedFolderDisplayMode.list.rawValue

    private var displayMode: MountedFolderDisplayMode {
        get {
            MountedFolderDisplayMode(
                storedRawValue: displayModeRaw)
        }
        nonmutating set {
            displayModeRaw = newValue.rawValue
        }
    }

    private var filtered: [URL] {
        guard !searchText.isEmpty else { return videos }
        return videos.filter {
            $0.lastPathComponent
                .localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        ScrollView {
            Group {
                if videos.isEmpty {
                    emptyText(
                        mounts.isAvailable(folder)
                        && mounts.cachedVideoCount(
                            in: folder) == nil
                        ? "正在扫描文件夹…"
                        : "这个文件夹里没有可播放的视频。")
                } else if filtered.isEmpty {
                    emptyText("没有匹配「\(searchText)」的视频。")
                } else if displayMode == .cover {
                    coverGrid
                } else {
                    listRows
                }
            }
            .padding(.bottom, 6 + PBLayout.tabClearance)
        }
        .navigationTitle(folder.name)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                displayModeToggle
            }
        }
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

    /// Right-top toggle: icon/label name the mode
    /// a tap switches TO （列表 ↔ 封面）.
    private var displayModeToggle: some View {
        Button {
            PBHaptics.tap()
            withAnimation(.easeInOut(duration: 0.2)) {
                displayMode = displayMode.toggled
            }
            AppLog.log(
                "mount detail display mode: "
                + displayMode.rawValue
                + " mount=" + folder.name,
                category: "files")
        } label: {
            Image(systemName: displayMode.toggleIconName)
        }
        .accessibilityLabel(displayMode.toggleAccessibilityLabel)
        .accessibilityIdentifier("mount-display-mode-toggle")
    }

    private func emptyText(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
    }

    private var listRows: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(filtered, id: \.self) { url in
                videoRow(url)
                Divider()
                    .overlay(Color.white.opacity(0.12))
                    .padding(.leading, 20)
            }
        }
    }

    /// 封面网格：手机两列、iPad 自动多列；封面
    /// 为视频缩略图（异步生成 + 缓存，生成中 /
    /// 生成不了显示 film 占位）。
    private var coverGrid: some View {
        LazyVGrid(
            columns: [GridItem(
                .adaptive(minimum: 160), spacing: 14)],
            spacing: 16
        ) {
            ForEach(filtered, id: \.self) { url in
                videoCoverCell(url)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private func videoCoverCell(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Button {
                    play(url)
                } label: {
                    MountedVideoThumbnailView(url: url)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.white)
                                .shadow(radius: 3)
                                .padding(6)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .accessibilityLabel(url.lastPathComponent)
                .accessibilityIdentifier(
                    "mount-video-\(url.lastPathComponent)")

                Button {
                    FileSharePresenter.present(url: url)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(
                            Circle().fill(
                                Color.black.opacity(0.45)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .padding(6)
                .frame(maxWidth: .infinity,
                       alignment: .topLeading)
                .accessibilityLabel("分享文件")
                .accessibilityIdentifier(
                    "mount-share-\(url.lastPathComponent)")

                if VideoTrimLogic.isTrimmable(
                    fileExtension: url.pathExtension) {
                    Button {
                        PBHaptics.tap()
                        trimURL = url
                    } label: {
                        Image(systemName: "scissors")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(
                                Circle().fill(
                                    Color.black.opacity(0.45)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pbPlain)
                    .padding(6)
                    .accessibilityLabel("剪辑视频")
                    .accessibilityIdentifier(
                        "mount-trim-\(url.lastPathComponent)")
                }
            }
            Text(url.lastPathComponent)
                .font(.subheadline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(subtitle(url))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func play(_ url: URL) {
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
    }

    private func videoRow(_ url: URL) -> some View {
        HStack(spacing: 4) {
            Button {
                play(url)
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

            Button {
                FileSharePresenter.present(url: url)
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .foregroundStyle(PBTheme.accent)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityLabel("分享文件")
            .accessibilityIdentifier(
                "mount-share-\(url.lastPathComponent)")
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
        let sizeText = PBFormat.bytes(size)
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

/// 挂载文件夹内文件的展示方式：列表 / 封面
/// 网格。选择经 @AppStorage 持久化，跨文件夹、
/// 跨重启保留；存了未知值时回退列表。
enum MountedFolderDisplayMode: String, CaseIterable {
    case list
    case cover

    static let storageKey =
        "pb-mounted-folder-display-mode-v1"

    init(storedRawValue: String) {
        self = MountedFolderDisplayMode(
            rawValue: storedRawValue) ?? .list
    }

    var toggled: MountedFolderDisplayMode {
        self == .list ? .cover : .list
    }

    /// Toggle button shows the mode a tap switches
    /// TO, not the current one.
    var toggleIconName: String {
        toggled == .cover
            ? "square.grid.2x2" : "list.bullet"
    }

    var toggleAccessibilityLabel: String {
        toggled == .cover ? "切换到封面展示" : "切换到列表展示"
    }
}

/// 16:9 cover for one mounted video: placeholder
/// until the thumbnail lands (or forever, for
/// containers AVFoundation cannot decode, e.g.
/// some mkv — the cell still plays via the
/// player cores).
struct MountedVideoThumbnailView: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        // Overlay, not ZStack: a scaledToFill image
        // must not widen the grid cell; the 16:9
        // base fixes layout, overflow is clipped.
        Color.white.opacity(0.08)
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "film")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: url) {
            // Cache hit returns immediately; a miss
            // generates off the main thread. A cell
            // scrolled away mid-generation still
            // warms the cache for its return.
            image = await MountedVideoThumbnailer
                .shared.thumbnail(for: url)
        }
    }
}

/// Video-thumbnail generation for mounted-folder
/// covers. Everything runs off the main thread:
/// cache lookup first, identical in-flight
/// requests share one generation, at most 4
/// generations run at once (a big folder must not
/// jank scrolling or heat the phone), and
/// failures are remembered per file version so
/// undecodable files are not retried on every
/// scroll pass. Reads happen under the mount's
/// already-open security scope, same as playback.
final class MountedVideoThumbnailer: @unchecked Sendable {
    static let shared = MountedVideoThumbnailer()

    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        // ~480px covers: bound decoded memory.
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private let lock = NSLock()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var failedKeys: Set<String> = []
    private let gate = GenerationGate(permits: 4)
    // 1.8.297: paused while a mounted/local video
    // plays. The mount list stays alive under the
    // player, and up to 4 cover generations kept
    // competing for VideoToolbox + file IO with
    // playback on iPad (挂载本地视频一抽一抽).
    private var playbackPaused = false
    private var activeGenerators:
        [ObjectIdentifier: AVAssetImageGenerator] = [:]

    func setPlaybackPaused(_ paused: Bool) {
        lock.lock()
        playbackPaused = paused
        let generators = paused
            ? Array(activeGenerators.values) : []
        lock.unlock()
        // Cancel in-flight covers at once; queued
        // ones wait in generate() until resumed.
        generators.forEach {
            $0.cancelAllCGImageGeneration()
        }
    }

    private var isPlaybackPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return playbackPaused
    }

    private init() {}

    /// Cache identity includes size + modification
    /// time, so a replaced file regenerates instead
    /// of showing the old cover (or old failure).
    static func cacheKey(
        path: String, fileSize: Int64,
        modifiedSeconds: Double
    ) -> String {
        "\(path)|\(fileSize)|\(Int(modifiedSeconds))"
    }

    /// Grab a frame a little into the video (intros
    /// are often black), capped so long files do
    /// not seek far. Unknown/short durations grab
    /// at (near) the start.
    static func thumbnailTimeSeconds(
        durationSeconds: Double
    ) -> Double {
        guard durationSeconds.isFinite,
              durationSeconds > 1 else { return 0 }
        return min(5, max(1, durationSeconds * 0.1))
    }

    func thumbnail(for url: URL) async -> UIImage? {
        // Nonisolated async: resource lookup and
        // generation stay off the main thread.
        let values = try? url.resourceValues(
            forKeys: [.fileSizeKey,
                      .contentModificationDateKey])
        let key = Self.cacheKey(
            path: url.path,
            fileSize: Int64(values?.fileSize ?? 0),
            modifiedSeconds: values?
                .contentModificationDate?
                .timeIntervalSince1970 ?? 0)
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }

        lock.lock()
        if failedKeys.contains(key) {
            lock.unlock()
            return nil
        }
        if let existing = inFlight[key] {
            lock.unlock()
            return await existing.value
        }
        let task = Task<UIImage?, Never> {
            await self.generate(for: url, key: key)
        }
        inFlight[key] = task
        lock.unlock()
        return await task.value
    }

    private func generate(
        for url: URL, key: String
    ) async -> UIImage? {
        while isPlaybackPaused {
            try? await Task.sleep(
                nanoseconds: 500_000_000)
        }
        await gate.acquire()
        let image = await makeThumbnail(for: url)
        await gate.release()

        lock.lock()
        inFlight[key] = nil
        // A cover cancelled by playback pause is
        // not a failure: do not blacklist it.
        if image == nil, !playbackPaused {
            if failedKeys.count > 1000 {
                failedKeys.removeAll()
            }
            failedKeys.insert(key)
        }
        lock.unlock()

        if let image {
            let cost = Int(image.size.width
                           * image.size.height * 4)
            cache.setObject(image, forKey: key as NSString,
                            cost: cost)
        }
        return image
    }

    private func makeThumbnail(
        for url: URL
    ) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))
            .map(CMTimeGetSeconds) ?? 0
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480,
                                       height: 480)
        generator.requestedTimeToleranceBefore =
            CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter =
            CMTime(seconds: 2, preferredTimescale: 600)
        let time = CMTime(
            seconds: Self.thumbnailTimeSeconds(
                durationSeconds: duration),
            preferredTimescale: 600)
        // One requested time = exactly one callback.
        // The handler captures the generator: a
        // deallocated generator cancels generation
        // and may never call back, which would leak
        // the continuation and a gate permit. The
        // generator releases the handler (and thus
        // itself) once generation finishes.
        lock.lock()
        activeGenerators[ObjectIdentifier(generator)]
            = generator
        let paused = playbackPaused
        lock.unlock()
        if paused {
            generator.cancelAllCGImageGeneration()
        }
        defer {
            lock.lock()
            activeGenerators[
                ObjectIdentifier(generator)] = nil
            lock.unlock()
        }
        return await withCheckedContinuation { continuation in
            generator.generateCGImagesAsynchronously(
                forTimes: [NSValue(time: time)]
            ) { [generator] _, image, _, result, _ in
                _ = generator
                if result == .succeeded, let image {
                    continuation.resume(
                        returning: UIImage(cgImage: image))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Counting semaphore for async callers:
    /// waiters suspend instead of blocking a
    /// cooperative thread. A waiter whose cell
    /// scrolled away still runs eventually and
    /// warms the cache; the permit count bounds
    /// total work regardless.
    private actor GenerationGate {
        private var permits: Int
        private var waiters:
            [CheckedContinuation<Void, Never>] = []

        init(permits: Int) { self.permits = permits }

        func acquire() async {
            if permits > 0 {
                permits -= 1
                return
            }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release() {
            if waiters.isEmpty {
                permits += 1
            } else {
                waiters.removeFirst().resume()
            }
        }
    }
}
