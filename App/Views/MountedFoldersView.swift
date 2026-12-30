// SenPlayer 6.2.3 mount replica: SwiftUI
// .fileImporter(allowedContentTypes: [.folder])
// single-select -> startAccessing -> minimal
// bookmark in MountedFolderStore -> resolve on
// relaunch. No UIKit picker / paste / drop /
// video-pick channels (deleted 2026-12-30).
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MountedFoldersSection<Route: Hashable>: View {
    @ObservedObject private var mounts = MountedFolderStore.shared
    @EnvironmentObject private var store: TaskStore
    @State private var removeTarget: MountedFolder?
    @State private var showRemoveConfirm = false
    @State private var showFileImporter = false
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
                // SenPlayer 6.2.3 primary channel:
                // SwiftUI fileImporter [.folder]
                // single-select (2026-12-30 video:
                // UIKit picker 打开 closes cancelled
                // on this re-signed build).
                Button {
                    PBHaptics.tap()
                    AppLog.log(
                        "mount via fileImporter presenting",
                        category: "files")
                    showFileImporter = true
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
                Text("拷进 Downloads 播放")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    AppLog.log(
                        "mount via fileImporter: "
                        + "success with no URL",
                        category: "files",
                        level: .warning)
                    toast = .warn("没选到文件夹，请再点一次「挂载文件夹」。")
                    return
                }
                AppLog.log(
                    "mount via fileImporter picked: "
                    + url.lastPathComponent,
                    category: "files")
                if let error = mounts.add(url: url) {
                    PBHaptics.warning()
                    toast = .warn(error)
                } else {
                    PBHaptics.success()
                    toast = .ok(
                        "已挂载「\(url.lastPathComponent)」")
                }
            case .failure(let error):
                // Also delivered on user cancel;
                // the log line distinguishes this
                // channel from the UIKit picker.
                AppLog.log(
                    "mount via fileImporter closed: "
                    + error.localizedDescription,
                    category: "files", level: .warning)
                toast = .warn("没挂载上：系统没给原地授权。可用「拷贝导入视频」在下方播放（占空间，不是挂载）。")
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
                             ? (count.map { "\($0) 个视频" }
                                ?? "正在统计视频…")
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

/// Shared drag/paste in-place mount loader, used by
/// the mounted section's paste button and by
/// LocalFilesView's whole-page drop target.
/// In place only: the bookmark is minted
/// synchronously inside the load handler, while the
/// provider's security scope is still valid.
/// isInPlace=false means the system vended a sandbox
/// copy — refused outright, a copy is not a mount.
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

