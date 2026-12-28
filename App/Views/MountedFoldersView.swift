import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Folder picker presented directly from the topmost view
/// controller. SwiftUI's fileImporter attached inside the
/// keep-alive tab stacks could silently never present
/// (tap 挂载文件夹， nothing happens) because the section
/// also exists in a hidden stack. UIKit presentation from
/// the visible window always shows; asCopy=false keeps
/// the security-scoped authorization for the bookmark.
final class FolderPickerPresenter: NSObject,
    UIDocumentPickerDelegate {
    static let shared = FolderPickerPresenter()

    enum Result {
        case picked(URL)
        case cancelled
        case failed(String)
    }

    private var completion: ((Result) -> Void)?
    /// The picker currently on screen, if any. A
    /// pending completion with no live picker means a
    /// previous presentation was dismissed without a
    /// delegate callback (interactive swipe-dismiss
    /// of the form sheet); that stale state must not
    /// block every later tap with 已打开 forever.
    /// Strong: a weak picker deallocated before the
    /// delegate callback would eat the pick silently
    /// (点打开没反应, no log). Released in finish().
    private var presentedPicker:
        UIDocumentPickerViewController?
    private var presentedAt: Date?

    func present(folderOnly: Bool = true,
                 completion: @escaping (Result) -> Void) {
        // Stale-state recovery: a pending completion
        // whose picker never actually presented (dropped
        // presentation, swipe-dismiss without delegate)
        // must not block every later tap forever — that
        // reads as 点打开没反应 with no error at all.
        if self.completion != nil {
            let pickerGone = presentedPicker == nil
                || (presentedPicker?
                        .presentingViewController == nil
                    && !(presentedPicker?
                            .isBeingPresented ?? false)
                    && Date().timeIntervalSince(
                        presentedAt ?? .distantPast) > 2)
            if pickerGone {
                AppLog.log(
                    "folder picker stale state reset",
                    category: "files", level: .warning)
                self.completion = nil
                presentedPicker = nil
                presentedAt = nil
            }
        }
        guard self.completion == nil else {
            completion(.failed("文件夹选择器已打开，请先完成选择。"))
            return
        }
        self.completion = completion
        // Folder and file pickers are separate
        // entries with separate type lists
        // (v1.8.143): mixing .folder with file types
        // made the nav-bar 打开 button unreliable on
        // device — taps produced a cancelled
        // callback or nothing at all (log 13:41).
        // .folder alone is the documented shape for
        // "enter folder, tap 打开 to select it".
        // File pick also names the container types
        // iOS has no system UTType for (declared as
        // imported types in Info.plist): without them
        // mkv/rmvb/flv files are greyed out and the
        // 选视频挂载 fallback cannot select them.
        let mediaTypes: [UTType] =
            [.movie, .video, .audiovisualContent, .audio]
            + ["mkv", "webm", "flv", "wmv", "rmvb",
               "rm", "ts", "m2ts", "avi"]
                .compactMap { UTType(filenameExtension: $0) }
        let types: [UTType] = folderOnly
            ? [.folder] : mediaTypes
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types,
            asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        // Match the working Audio Edit import
        // picker EXACTLY (v1.8.161): it sets no
        // modalPresentationStyle, no
        // isModalInPresentation and no
        // presentationController delegate — just
        // delegate + present. Every extra knob we
        // added (fullScreen, isModal, adaptive
        // presentation delegate) correlated with
        // 打开 arriving as cancelled or not at
        // all on device (1.8.150/1.8.156/1.8.160
        // iPad video: inside a folder, 打开 blue
        // but dead). The other half of the fix is
        // Info.plist LSSupportsOpeningDocuments-
        // InPlace=true: folder mount is in-place
        // security-scoped access (asCopy=false),
        // and declaring false told the system this
        // app cannot open documents in place —
        // Audio Edit import worked only because
        // asCopy=true needs no in-place grant.
        let inPlace = Bundle.main.infoDictionary?[
            "LSSupportsOpeningDocumentsInPlace"]
            as? Bool ?? false
        AppLog.log(
            "folder picker presenting "
            + "folderOnly=\(folderOnly) "
            + "asCopy=false inPlace=\(inPlace)",
            category: "files")
        guard let top = Self.topViewController(),
              !(top is UIDocumentPickerViewController) else {
            self.completion = nil
            completion(.failed(
                "文件夹选择器没能打开，请回到本页再点一次「挂载文件夹」。"))
            return
        }
        // No popover anchor either (1.8.170 review):
        // the working import picker sets none, and
        // every extra presentation knob has correlated
        // with 打开 arriving as cancelled on device.
        presentedPicker = picker
        presentedAt = Date()
        // Present on the next runloop turn: a tap
        // landing mid navigation/sheet transition
        // otherwise drops the presentation silently.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.presentedPicker === picker,
                  picker.presentingViewController == nil
            else { return }
            AppLog.log(
                "folder picker present from "
                + "\(type(of: top))",
                category: "files")
            top.present(picker, animated: true) {
                [weak self] in
                // Verify the presentation actually took:
                // a dropped present (mid-transition top
                // VC) otherwise leaves a pending
                // completion and every later tap dead.
                guard picker.presentingViewController
                        != nil else {
                    AppLog.log(
                        "folder picker presentation "
                        + "dropped, failing visibly",
                        category: "files",
                        level: .warning)
                    self?.finish(.failed(
                        "文件夹选择器没能打开，请再点一次「挂载文件夹」。"))
                    return
                }
                AppLog.log(
                    "folder picker presented",
                    category: "files")
            }
        }
    }

    private func finish(_ result: Result) {
        let done = completion
        completion = nil
        presentedPicker = nil
        presentedAt = nil
        done?(result)
    }

    func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]) {
        // Dismiss explicitly: with formSheet +
        // isModalInPresentation on iPad the picker
        // could stay on screen after 打开， reading
        // as "点打开没反应" even though the pick
        // was delivered (device report v1.8.137).
        controller.dismiss(animated: true)
        AppLog.log(
            "folder picker picked: "
            + (urls.first?.lastPathComponent ?? "none"),
            category: "files")
        if let url = urls.first {
            finish(.picked(url))
        } else {
            finish(.failed("没选到文件夹，请再点一次「挂载文件夹」。"))
        }
    }

    func documentPickerWasCancelled(
        _ controller: UIDocumentPickerViewController) {
        AppLog.log("folder picker cancelled (delegate)",
                   category: "files")
        finish(.cancelled)
    }


    private static func topViewController()
        -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        // Foreground-active scene first: on iPad a
        // background scene's key window is not the
        // one the user is looking at.
        let ordered = scenes.sorted {
            $0.activationState == .foregroundActive
                && $1.activationState != .foregroundActive
        }
        let window = ordered
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? ordered.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController,
              !presented.isBeingDismissed {
            top = presented
        }
        // A controller mid-dismissal cannot present;
        // fall back to its presenter.
        if let current = top, current.isBeingDismissed {
            top = current.presentingViewController
        }
        return top
    }
}

/// v1.8.73: 挂载文件夹 section (top of 已下载文件 page) +
/// per-folder video list. Picking a folder authorizes it
/// once; the bookmark in MountedFolderStore keeps it
/// available across relaunches. Removing a mount only
/// drops the authorization — files are never touched.
/// Generic over the host tab's route type: the folder
/// row pushes a value route (built by the host) so the
/// stack stays homogeneous and restorable. The route
/// carries only the mount id — never the bookmark.
struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    @Binding var toast: PBToast?
    let mountedRoute: (MountedFolder) -> Route

    init(mountedRoute: @escaping (MountedFolder) -> Route,
         toast: Binding<PBToast?>) {
        self.mountedRoute = mountedRoute
        _toast = toast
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
                    presentPicker(folderOnly: true) { result in
                        switch result {
                        case .cancelled:
                            toast = .warn("没挂载上：点进要挂载的文件夹后，点右上角「打开」完成授权，不要点取消。")
                        case .failed(let message):
                            PBHaptics.warning()
                            toast = .warn(message)
                        case .picked(let url):
                            // mounts.folders is @Published:
                            // the row appears in the list
                            // as soon as add() returns.
                            if let error = mounts.add(url: url) {
                                PBHaptics.warning()
                                toast = .warn(error)
                            } else {
                                PBHaptics.success()
                                let count = mounts.folders
                                    .last.map {
                                        mounts.videos(in: $0).count
                                    } ?? 0
                                toast = .ok(
                                    "已挂载「\(url.lastPathComponent)」，\(count) 个视频")
                            }
                        }
                    }
                } label: {
                    Label("挂载文件夹", systemImage: "folder.badge.plus")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-folder-add")
                // Fallback that always works on device:
                // folder picker's 打开 can be dead on
                // iPad (1.8.160/1.8.164 logs: presented
                // then cancelled, 打开 no response),
                // while picking a file works (import
                // path proven). Pick any video inside
                // the folder; mount its parent folder,
                // or the file itself if the parent is
                // not readable under the file grant.
                Button {
                    PBHaptics.tap()
                    presentPicker(folderOnly: false) { result in
                        switch result {
                        case .cancelled:
                            toast = .warn("没挂载上：选文件夹里的任意一个视频即可挂载整个文件夹。")
                        case .failed(let message):
                            PBHaptics.warning()
                            toast = .warn(message)
                        case .picked(let url):
                            let parent = url
                                .deletingLastPathComponent()
                            AppLog.log(
                                "mount via video pick: "
                                + url.lastPathComponent
                                + " parent="
                                + parent.lastPathComponent,
                                category: "files")
                            if mounts.add(url: parent) == nil {
                                PBHaptics.success()
                                toast = .ok("已挂载文件夹「\(parent.lastPathComponent)」")
                            } else if mounts.add(url: url) == nil {
                                PBHaptics.success()
                                toast = .ok("已挂载「\(url.lastPathComponent)」")
                            } else {
                                PBHaptics.warning()
                                toast = .warn("挂载失败：选中的视频读不到，请换一个再试。")
                            }
                        }
                    }
                } label: {
                    Label("选视频挂载", systemImage: "film")
                        .font(.subheadline)
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("mount-via-video")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)

            if mounts.folders.isEmpty {
                Text("选手机里的文件夹原地播放，不用拷贝：点进要挂载的文件夹，再点右上角「打开」完成授权。授权会记住，重启 App 还在。")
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

    private func presentPicker(
        folderOnly: Bool,
        completion: ((FolderPickerPresenter.Result)
            -> Void)? = nil) {
        FolderPickerPresenter.shared.present(
            folderOnly: folderOnly) { result in
            if let completion {
                completion(result)
                return
            }
            switch result {
            case .cancelled:
                break
            case .failed(let message):
                PBHaptics.warning()
                toast = .warn(message)
            case .picked(let url):
                if let error = mounts.add(url: url) {
                    PBHaptics.warning()
                    toast = .warn(error)
                } else {
                    PBHaptics.success()
                    let count = mounts.folders.last.map {
                        mounts.videos(in: $0).count
                    } ?? 0
                    toast = .ok(
                        "已挂载「\(url.lastPathComponent)」，\(count) 个视频")
                }
            }
        }
    }

    private func mountRow(_ folder: MountedFolder) -> some View {
        let available = mounts.isAvailable(folder)
        let count = available ? mounts.videos(in: folder).count : 0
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
                             ? "\(count) 个视频"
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
    }
}

/// Videos inside one mounted folder (recursive). Tap plays
/// in place; the mount's security scope stays open in the
/// store, so playback keeps access.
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
                    Text("这个文件夹里没有可播放的视频。")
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
        .refreshable { reload() }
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

    private func reload() {
        // Re-resolve by id: the store's copy may carry a
        // refreshed bookmark.
        let current = mounts.folders.first { $0.id == folder.id }
            ?? folder
        videos = mounts.videos(in: current)
    }
}

