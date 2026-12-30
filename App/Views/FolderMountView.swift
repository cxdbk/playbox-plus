// 挂载文件夹 UI (1.8.236 rewrite). ONE channel,
// the rPlayer shape: UIKit
// UIDocumentPickerViewController([.folder],
// asCopy: false), single-select, no start-directory override,
// presented from the top view controller which
// strongly retains the delegate (associated
// object) for the picker's lifetime. The delegate
// callback mounts synchronously — startAccessing
// + minimalBookmark happen inside
// MountedFolderStore.add in the same call stack,
// no runloop hop. The old dual channel (SwiftUI
// importer primary + UIKit fallback with a
// deferred delegate) is deleted.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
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
            HStack {
                Text("挂载文件夹")
                    .font(.headline)
                    .accessibilityIdentifier("mounted-section")
                Spacer()
                Button {
                    PBHaptics.tap()
                    mountFolder()
                } label: {
                    Label("挂载文件夹",
                          systemImage: "folder.badge.plus")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-folder-add")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)

            HStack(spacing: 16) {
                Button {
                    PBHaptics.tap()
                    copyImportVideos()
                } label: {
                    Label("拷贝导入视频（不是挂载）",
                          systemImage: "square.and.arrow.down")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("copy-import-videos")
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            if mounts.folders.isEmpty {
                Text("点「挂载文件夹」进到目标文件夹，点右上角「打开」授权，原地播放不拷贝。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            } else {
                ForEach(mounts.folders) { folder in
                    mountRow(folder)
                    Divider()
                        .overlay(Color.white.opacity(0.12))
                        .padding(.leading, 20)
                }
            }
        }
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

    /// The single mount channel. The completion
    /// runs synchronously inside the picker
    /// delegate callback, so mounts.add opens the
    /// security scope and mints the bookmark while
    /// the grant is being delivered.
    private func mountFolder() {
        FolderMountPresenter.present { result in
            switch result {
            case .picked(let url):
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
            case .cancelled(let openSeconds):
                // Instant close = user cancel, stay
                // silent. Close after navigating in
                // (>=2s) is how iOS reports a refused
                // in-place grant （点了「打开」仍关闭）:
                // say so, with the discriminating
                // checks. The presenter log separates
                // the two cases explicitly.
                guard openSeconds >= 2 else { return }
                PBHaptics.warning()
                toast = .warn(
                    "没挂载上：选择器关闭但系统没给原地授权"
                    + "（点了「打开」仍关闭）。"
                    + MountedFolderStore.failureGuidance)
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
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

    private func mountRow(_ folder: MountedFolder) -> some View {
        let available = mounts.isAvailable(folder)
        let count = available
            ? mounts.cachedVideoCount(in: folder) : nil
        return HStack(spacing: 12) {
            NavigationLink(value: mountedRoute(folder)) {
                HStack(spacing: 12) {
                    Image(systemName: available
                          ? "folder.fill"
                          : "folder.badge.questionmark")
                        .foregroundStyle(available
                                         ? PBTheme.accent
                                         : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name).lineLimit(1)
                        Text(available
                             ? ((count.map { "\($0) 个视频" }
                                 ?? "正在统计视频…")
                                + (folder.bookmark == nil
                                   ? " · 本次会话，重启需重新挂载"
                                   : ""))
                             : "授权失效，移除后重新挂载")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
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
                Image(systemName: "minus.circle")
                    .foregroundStyle(.red.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityLabel("移除挂载")
            .accessibilityIdentifier("mount-remove-\(folder.name)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .task(id: folder.id) {
            if available,
               mounts.cachedVideoCount(in: folder) == nil {
                await mounts.refreshVideos(in: folder)
            }
        }
    }
}

/// UIKit folder picker for in-place mount, rPlayer
/// shape: [.folder] only, asCopy=false (system
/// mints a security-scoped grant for the original
/// folder, nothing copied), single selection, no
/// start-directory override. One presenter per pick;
/// the top view controller strongly retains it
/// (associated object) until the outcome is
/// delivered, and the outcome is delivered
/// synchronously inside the delegate callback.
final class FolderMountPresenter: NSObject,
    UIDocumentPickerDelegate,
    UIAdaptivePresentationControllerDelegate {

    enum Result {
        case picked(URL)
        case cancelled(openSeconds: Int)
        case failed(String)
    }

    private var completion: ((Result) -> Void)?
    private var presentedAt = Date()
    private weak var retainingViewController: UIViewController?
    private static var current: FolderMountPresenter?
    private static var retentionKey: UInt8 = 0

    static func present(completion: @escaping (Result) -> Void) {
        guard current == nil else {
            completion(.failed("文件夹选择器已打开，请先完成选择。"))
            return
        }
        guard let top = topViewController(),
              !(top is UIDocumentPickerViewController)
        else {
            AppLog.log(
                "mount picker present failed: no top VC",
                category: "files", level: .warning)
            completion(.failed(
                "文件夹选择器没能打开，请回到本页再点一次「挂载文件夹」。"))
            return
        }
        let presenter = FolderMountPresenter()
        presenter.completion = completion
        presenter.presentedAt = Date()
        presenter.retainingViewController = top
        current = presenter
        // Top VC strongly holds the delegate for the
        // picker's whole lifetime.
        objc_setAssociatedObject(
            top, &retentionKey, presenter,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.folder],
            asCopy: false)
        picker.delegate = presenter
        picker.allowsMultipleSelection = false
        picker.presentationController?.delegate = presenter
        AppLog.log(
            "mount picker presenting types=public.folder "
            + "asCopy=false multi=false",
            category: "files")
        top.present(picker, animated: true) {
            AppLog.log("mount picker presented",
                       category: "files")
        }
    }

    private var openSeconds: Int {
        Int(Date().timeIntervalSince(presentedAt))
    }

    /// Deliver synchronously (still inside the
    /// delegate callback), then release retention.
    private func finish(_ result: Result) {
        let done = completion
        completion = nil
        done?(result)
        if let retainingViewController {
            objc_setAssociatedObject(
                retainingViewController,
                &Self.retentionKey, nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        retainingViewController = nil
        if Self.current === self { Self.current = nil }
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        AppLog.log(
            "mount picker picked: "
            + (urls.first?.lastPathComponent ?? "none")
            + " openSeconds=\(openSeconds)",
            category: "files")
        // Synchronous: mounts.add opens the scope +
        // mints the bookmark in this call stack.
        if let url = urls.first {
            finish(.picked(url))
        } else {
            finish(.failed("没选到文件夹，请再点一次「挂载文件夹」。"))
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        // Also delivered when 打开 was tapped but iOS
        // refused the grant. Log the two cases under
        // different names so a device log separates
        // user cancel from grant refusal.
        let seconds = openSeconds
        AppLog.log(
            seconds >= 2
                ? "mount picker cancelled-after-navigating "
                    + "(possible grant refusal) "
                    + "openSeconds=\(seconds)"
                : "mount picker cancelled-quick "
                    + "(likely user cancel) "
                    + "openSeconds=\(seconds)",
            category: "files",
            level: seconds >= 2 ? .warning : .info)
        finish(.cancelled(openSeconds: seconds))
    }

    func presentationControllerDidDismiss(
        _ presentationController: UIPresentationController) {
        guard completion != nil else { return }
        let seconds = openSeconds
        AppLog.log(
            "mount picker swipe-dismissed "
            + "openSeconds=\(seconds)",
            category: "files")
        finish(.cancelled(openSeconds: seconds))
    }

    private static func topViewController()
        -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        if top is UIAlertController {
            top = top?.presentingViewController
        }
        return top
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
