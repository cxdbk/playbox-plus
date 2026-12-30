// Mount replica, SenPlayer 6.2.3 shape:
// single-select folder pick -> startAccessing ->
// minimal bookmark in MountedFolderStore ->
// resolve on relaunch. DUAL channel since the
// UIKit-only build (1.8.234) still would not
// mount on device:
//  1. Primary = SenPlayer's own channel,
//     SwiftUI .fileImporter([.folder],
//     single-select), attached to this
//     section's root (not a row / dialog) so
//     the keep-alive tab hierarchy cannot
//     swallow it the way the 2026-12-30
//     18:14 video showed (打开 tapped, picker
//     closed, no row, no toast). That silent
//     close is now DETECTED: isPresented
//     falling with no completion after
//     navigating (>=2s) toasts and points at
//     channel 2 instead of vanishing.
//  2. 备用通道 button = UIKit
//     UIDocumentPickerViewController
//     ([.folder, .directory], asCopy=false)
//     from the top view controller; its
//     delegate always fires (picked /
//     cancelled / swipe-dismissed).
// Either channel lands in mounts.add, which
// no longer lets bookmark minting veto a
// live readable grant (session-only mount).
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    /// SenPlayer channel (fileImporter) state.
    /// generation/handledGeneration pair lets
    /// the silent-close detector tell "picker
    /// closed, completion never came" apart
    /// from a handled pick/failure.
    @State private var showFolderImporter = false
    @State private var importerPresentedAt = Date()
    @State private var importerGeneration = 0
    @State private var importerHandled = 0
    @Binding var toast: PBToast?
    let mountedRoute: (MountedFolder) -> Route
    /// Copy-import landed files in Downloads:
    /// the host page reloads its 已下载文件 list
    /// (it otherwise only reloads onAppear, so an
    /// import from this section looked lost).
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
                    Label("挂载文件夹", systemImage: "folder.badge.plus")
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
                          systemImage:
                            "square.and.arrow.down")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier(
                    "copy-import-videos")
                Button {
                    PBHaptics.tap()
                    mountFolderUIKit()
                } label: {
                    Label("备用通道挂载",
                          systemImage: "folder")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier(
                    "mount-folder-add-fallback")
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            if mounts.folders.isEmpty {
                Text("点「挂载文件夹」进到目标文件夹，点右上角「打开」授权，原地播放不拷贝。挂不上时可用「拷贝导入视频」在下方播放（占空间）。")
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
        // SenPlayer channel, outermost modifier
        // on the section root — a different view
        // layer than confirmationDialog, so the
        // two presentations cannot shadow each
        // other, and no LazyVStack row identity
        // is involved in presenting it.
        .fileImporter(
            isPresented: $showFolderImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            importerHandled = importerGeneration
            switch result {
            case .success(let urls):
                AppLog.log(
                    "mount fileImporter picked: "
                    + (urls.first?
                        .lastPathComponent ?? "none"),
                    category: "files")
                if let url = urls.first {
                    finishMount(url)
                } else {
                    PBHaptics.warning()
                    toast = .warn(
                        "没选到文件夹，请再点一次「挂载文件夹」，或用「备用通道挂载」。")
                }
            case .failure(let error):
                AppLog.log(
                    "mount fileImporter failed: "
                    + error.localizedDescription,
                    category: "files",
                    level: .warning)
                PBHaptics.warning()
                toast = .warn(
                    "挂载失败：\(error.localizedDescription)。"
                    + "可改用「备用通道挂载」再试一次。")
            }
        }
        .onChange(of: showFolderImporter) { presented in
            // Silent-close detector: fileImporter
            // does not call its completion on
            // cancel, and a refused grant closes
            // the same way (2026-12-30 video).
            // If it closed after navigating
            // (>=2s) and no completion landed
            // within 1.5s, say so and point at
            // the UIKit channel instead of
            // vanishing. An instant cancel stays
            // silent, as a cancel should.
            guard !presented else { return }
            let generation = importerGeneration
            let openSeconds = Int(
                Date().timeIntervalSince(
                    importerPresentedAt))
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 1.5) {
                guard importerHandled < generation,
                      openSeconds >= 2
                else { return }
                importerHandled = generation
                AppLog.log(
                    "mount fileImporter silent close"
                    + " openSeconds=\(openSeconds)",
                    category: "files",
                    level: .warning)
                PBHaptics.warning()
                toast = .warn(
                    "没挂载上：选择器关闭但系统没给原地授权。"
                    + "请点「备用通道挂载」再选一次；"
                    + "还不行就到文件 App 长按文件夹选「用 PlayBox+ 打开」，"
                    + "或用「拷贝导入视频」播放（占空间，不是挂载）。")
            }
        }
    }

    /// Primary channel: SenPlayer's shape,
    /// SwiftUI .fileImporter([.folder],
    /// single-select). Presentation state is
    /// armed here; the modifier + silent-close
    /// detector live on the section root.
    private func mountFolder() {
        importerGeneration += 1
        importerPresentedAt = Date()
        AppLog.log(
            "mount fileImporter presenting"
            + " types=public.folder multi=false",
            category: "files")
        showFolderImporter = true
    }

    /// Shared landing for both channels.
    /// Session-only success (bookmark minting
    /// refused, grant live) is said out loud
    /// so a restart losing the row is not a
    /// surprise.
    private func finishMount(_ url: URL) {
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
            ? "已挂载「\(url.lastPathComponent)」（本次会话有效，重启后需重新挂载）"
            : "已挂载「\(url.lastPathComponent)」")
    }

    /// Fallback channel: UIKit document picker
    /// ([.folder, .directory], asCopy=false,
    /// single-select). Every outcome is
    /// visible: picked mounts or toasts the
    /// store's refusal; a close after
    /// navigating (openSeconds >= 2) is a
    /// refused grant, not a user cancel, and
    /// toasts the checks that can change it —
    /// the Files-and-Folders privacy toggle,
    /// and Files-app open-with (public.folder
    /// Viewer declaration in Info.plist;
    /// FileImportCoordinator mounts a folder
    /// opened that way).
    private func mountFolderUIKit() {
        FolderMountPresenter.shared.present { result in
            switch result {
            case .picked(let url):
                finishMount(url)
            case .cancelled(let openSeconds):
                guard openSeconds >= 2 else { return }
                PBHaptics.warning()
                toast = .warn(
                    "没挂载上：点了「打开」仍关闭，系统没给原地授权。"
                    + "先看设置→隐私与安全性→文件和文件夹，"
                    + "确认 PlayBox+ 是打开的；"
                    + "也可到文件 App 长按文件夹选「用 PlayBox+ 打开」。"
                    + "还不行就用「拷贝导入视频」播放（占空间，不是挂载）。")
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            }
        }
    }

    /// The always-works local-video route when
    /// the in-place grant is refused/stripped:
    /// asCopy=true multi-select (Audio Edit
    /// device-proven shape, no grant needed),
    /// each file moved into Downloads and played
    /// from 已下载文件. Explicitly labelled
    /// 拷贝导入， never a mount; costs a second
    /// copy of the space.
    private func copyImportVideos() {
        AppLog.log("copy-import presenting",
                   category: "files")
        DocumentPickerPresenter.shared.present(
            types: [.movie, .video,
                    .audiovisualContent, .audio,
                    .data],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .cancelled:
                AppLog.log(
                    "copy-import cancelled",
                    category: "files")
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            case .picked(let urls):
                store.ensureDownloadsDirectory()
                var imported: [String] = []
                var skipped: [String] = []
                for url in urls {
                    guard MountedFolderStore
                        .mediaExtensions.contains(
                            url.pathExtension
                                .lowercased())
                    else {
                        skipped.append(
                            url.lastPathComponent)
                        continue
                    }
                    let destination = FileImportCoordinator
                        .uniqueDestination(
                            for: url.lastPathComponent,
                            in: store
                                .downloadsDirectory)
                    do {
                        // asCopy pick already lives
                        // in the sandbox: move, not
                        // copy, so no third copy.
                        try FileManager.default
                            .moveItem(
                                at: url,
                                to: destination)
                        imported.append(
                            destination
                                .lastPathComponent)
                    } catch {
                        skipped.append(
                            url.lastPathComponent)
                        AppLog.log(
                            "copy-import move failed "
                            + url.lastPathComponent
                            + ": "
                            + error
                                .localizedDescription,
                            category: "files",
                            level: .warning)
                    }
                }
                AppLog.log(
                    "copy-import done imported="
                    + "\(imported.count) skipped="
                    + "\(skipped.count) (not a mount)",
                    category: "files")
                if imported.isEmpty {
                    PBHaptics.warning()
                    toast = .warn(
                        "没导入：选中的不是可播放的视频文件。")
                } else {
                    PBHaptics.success()
                    onCopyImported?()
                    toast = .ok(
                        "已拷贝导入 \(imported.count) 个视频到下方「已下载文件」（占一份空间，不是挂载）"
                        + (skipped.isEmpty
                           ? ""
                           : "；跳过 \(skipped.count) 个非视频/失败文件"))
                }
            }
        }
    }

    private func mountRow(_ folder: MountedFolder) -> some View {
        let available = mounts.isAvailable(folder)
        // Cache only: rendering a row must never
        // recurse the mount (1.8.222). nil count
        // = first background scan still pending.
        let count = available
            ? mounts.cachedVideoCount(in: folder) : nil
        return HStack(spacing: 12) {
            NavigationLink(value: mountedRoute(folder)) {
                HStack(spacing: 12) {
                    Image(systemName: available
                          ? "folder.fill" : "folder.badge.questionmark")
                        .foregroundStyle(available
                                         ? PBTheme.accent : .secondary)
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
            // Safety net: add()/launch already
            // kick the scan; if this row renders
            // with no cache (scan dropped), start
            // one. Cached rows never rescan here.
            if available,
               mounts.cachedVideoCount(in: folder)
                   == nil {
                await mounts.refreshVideos(in: folder)
            }
        }
    }
}

/// UIKit folder picker for in-place mount,
/// mirroring DocumentPickerPresenter (the
/// copy-import picker proven on device in the
/// same 2026-12-30 video): strongly retained
/// picker + delegate, presented from the top
/// view controller on the next runloop turn.
/// The only deliberate differences are the ones
/// that make it a mount: types [.folder] only,
/// asCopy=false (system mints a security-scoped
/// grant for the original folder, nothing is
/// copied), single selection (navigate in, tap
/// 打开), and no directoryURL / extension /
/// modal extras. Delegate fires on pick, on
/// cancel, and on swipe-dismiss, so no outcome
/// is silent.
final class FolderMountPresenter: NSObject,
    UIDocumentPickerDelegate,
    UIAdaptivePresentationControllerDelegate {
    static let shared = FolderMountPresenter()

    enum Result {
        case picked(URL)
        case cancelled(openSeconds: Int)
        case failed(String)
    }

    private var completion: ((Result) -> Void)?
    private var presentedPicker:
        UIDocumentPickerViewController?
    private var presentedAt = Date()

    func present(
        completion: @escaping (Result) -> Void) {
        if self.completion != nil,
           presentedPicker == nil {
            self.completion = nil
        }
        guard self.completion == nil else {
            completion(.failed(
                "文件夹选择器已打开，请先完成选择。"))
            return
        }
        self.completion = completion
        presentedAt = Date()
        // [.folder, .directory]: if this
        // install's public.folder handling is
        // the broken part (we declare a Folder
        // document type, SenPlayer does not),
        // public.directory still mints an
        // in-place grant for the same folder.
        // Both are directory-only types; no
        // file can be picked here.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.folder,
                                     .directory],
            asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .automatic
        picker.isModalInPresentation = false
        picker.presentationController?.delegate = self
        AppLog.log(
            "mount picker presenting"
            + " types=public.folder,public.directory"
            + " asCopy=false multi=false",
            category: "files")
        presentedPicker = picker
        // Resolve the presenter on the next
        // runloop turn, not before it: a
        // confirmation dialog / toast layer
        // captured early can be mid-dismissal
        // by presentation time, and presenting
        // from a dying controller drops the
        // picker silently.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.presentedPicker === picker,
                  picker.presentingViewController == nil
            else { return }
            guard let top = Self.topViewController(),
                  !(top is UIDocumentPickerViewController)
            else {
                self.finish(.failed(
                    "文件夹选择器没能打开，请回到本页再点一次「备用通道挂载」。"))
                return
            }
            top.present(picker, animated: true) {
                AppLog.log(
                    "mount picker presented",
                    category: "files")
            }
        }
    }

    private var openSeconds: Int {
        Int(Date().timeIntervalSince(presentedAt))
    }

    private func finish(_ result: Result) {
        let done = completion
        completion = nil
        presentedPicker = nil
        done?(result)
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        AppLog.log(
            "mount picker picked: "
            + (urls.first?.lastPathComponent ?? "none")
            + " openSeconds=\(openSeconds)",
            category: "files")
        // Next runloop turn: mounting mutates
        // @Published state; doing it inside the
        // delegate while UIKit dismisses the
        // picker is the old 点打开闪退 path. The
        // grant URL stays valid across the hop.
        if let url = urls.first {
            DispatchQueue.main.async { [weak self] in
                self?.finish(.picked(url))
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finish(.failed(
                    "没选到文件夹，请再点一次「挂载文件夹」。"))
            }
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        // Also delivered when 打开 was tapped but
        // iOS refused the security-scoped grant;
        // openSeconds separates an instant Cancel
        // tap from a close after navigating in.
        AppLog.log(
            "mount picker closed without pick"
            + " (delegate cancelled) openSeconds="
            + "\(openSeconds)",
            category: "files", level: .warning)
        let seconds = openSeconds
        DispatchQueue.main.async { [weak self] in
            self?.finish(
                .cancelled(openSeconds: seconds))
        }
    }

    func presentationControllerDidDismiss(
        _ presentationController:
            UIPresentationController) {
        guard completion != nil else { return }
        AppLog.log(
            "mount picker swipe-dismissed"
            + " openSeconds=\(openSeconds)",
            category: "files")
        finish(.cancelled(openSeconds: openSeconds))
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
        // Never present from an alert: UIKit
        // drops presentations anchored on a
        // UIAlertController that is itself
        // being dismissed.
        if top is UIAlertController {
            top = top?.presentingViewController
        }
        return top
    }
}

/// Videos inside one mounted folder (recursive),
/// played in place under the mount's open
/// security scope.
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
            $0.lastPathComponent.localizedCaseInsensitiveContains(
                searchText)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if videos.isEmpty {
                    Text(mounts.isAvailable(folder)
                         && mounts.cachedVideoCount(
                             in: folder) == nil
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
                // A mount whose copy container was
                // cleaned up must not hand a dead URL
                // to the player (crash on open).
                guard FileManager.default.fileExists(
                    atPath: url.path) else {
                    AppLog.log(
                        "mount detail play: file gone "
                        + url.lastPathComponent
                        + " mount=" + folder.name,
                        category: "files",
                        level: .warning)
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

            // Simple trim entry, mp4/mov/m4v only: those are
            // the containers AVAssetExportSession can write;
            // mkv/avi/audio rows get no scissors rather than
            // an export that can only fail.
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
        let dir = (relative as NSString).deletingLastPathComponent
        return dir.isEmpty ? sizeText : "\(dir) · \(sizeText)"
    }

    /// Show the cache instantly, then refresh
    /// off the main thread (1.8.222): opening
    /// a big mount no longer recurses it
    /// synchronously before first paint.
    /// Pull-to-refresh forces a fresh scan
    /// and waits for it.
    private func reload() {
        Task { await reload(force: false) }
    }

    private func reload(force: Bool) async {
        // Re-resolve by id: the store's copy may carry a
        // refreshed bookmark.
        let current = mounts.folders.first { $0.id == folder.id }
            ?? folder
        videos = mounts.videos(in: current)
        videos = await mounts.refreshVideos(
            in: current, force: force)
    }
}

