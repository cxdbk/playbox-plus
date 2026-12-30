import SwiftUI
import UniformTypeIdentifiers

/// Media files already in the app sandbox (Documents/Downloads).
/// Files arrive via downloads or by copying through the Files app
/// (file sharing is enabled in Info.plist).
///
/// v1.8: delete support — swipe-to-delete, long-press menu, and
/// multi-select batch delete, all behind a confirmation that
/// names the files and the space freed. Deletion also clears
/// resume records and task-file state (TaskStore.deleteLocalFiles).
/// Generic over the host tab's route type (see
/// MountedFoldersSection): 首页/我的 both push this page
/// and its mounted-folder detail as value routes.
struct LocalFilesView<Route: Hashable>: View {
    let mountedRoute: (MountedFolder) -> Route

    init(mountedRoute: @escaping (MountedFolder) -> Route) {
        self.mountedRoute = mountedRoute
    }

    @EnvironmentObject private var store: TaskStore
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @State private var files: [URL] = []
    @State private var history: [PlayHistoryEntry] = []
    @State private var selecting = false
    @State private var selected: Set<URL> = []
    @State private var deleteTargets: [URL] = []
    @State private var showDeleteConfirm = false
    @State private var menuTarget: URL?
    @State private var showRowMenu = false
    /// Long-press release must not fall through to the row tap
    /// (which would start playback under the menu).
    @State private var suppressTapUntil = Date.distantPast
    @State private var toast: PBToast?
    /// Dedicated mount fileImporter Bool, owned
    /// here so the importer host is the page-root
    /// ZStack (SenPlayer FilePhyView shape), not
    /// the mount section inside the ScrollView.
    @State private var showFolderImporter = false
    @State private var playURL: URL?
    @State private var trimURL: URL?
    /// Custom swipe-to-delete offsets per file (run #41:
    /// List swipeActions never revealed under XCUI across
    /// runs #28-#41 whatever the row structure — hierarchy
    /// shows the cell untouched, no swipe action element).
    /// A hand-rolled horizontal drag revealing a delete
    /// button works the same for a real finger.
    @State private var swipeOffsets: [URL: CGFloat] = [:]
    @State private var lastSwipeEnd = Date.distantPast
    @State private var swipeStart: [URL: CGFloat] = [:]
    /// Whole-page drop highlight while a folder/video
    /// drag hovers (split-view drag from Files).

    /// UI-test mock: seed three media files so delete flows can
    /// be asserted without a real download.
    private static var isMock: Bool {
        ProcessInfo.processInfo.arguments
            .contains("--uitest-local-files")
    }

    var body: some View {
        // Page-root ZStack hosts the mount
        // fileImporter (FolderMountImporter) as its
        // only presentation — SenPlayer's
        // FilePhyView shape. The ScrollView and
        // its cover/sheet/dialogs are the inner
        // node; the importer is NOT inside the
        // scroll content any more (silent-close:
        // picker presented, 「打开」 closed it with
        // no completion, iPad split detail).
        ZStack {
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            // Mount section OUTSIDE the LazyVStack,
            // and its fileImporter is not here at
            // all: the importer host is the page-root
            // ZStack (FolderMountImporter), SenPlayer
            // FilePhyView shape. This section only
            // renders the menu/cards and flips the
            // page-owned Bool synchronously.
            MountedFoldersSection(
                mountedRoute: mountedRoute,
                toast: $toast,
                showFolderImporter: $showFolderImporter,
                onCopyImported: { reload() })
            LazyVStack(alignment: .leading, spacing: 0) {
                sectionHeader("已下载文件", id: "local-downloaded-section")
                if files.isEmpty {
                    Text("还没有下载完成的文件。本地或云端下载到本地完成后会出现在这里；也可以拷贝导入：在「文件」App 把视频拷进 PlayBox+ 的 Downloads 文件夹（浏览→我的 iPad/iPhone→PlayBox+→Downloads），回本页即可播放。拷贝导入会多占一份空间，不是原地挂载。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                } else {
                    ForEach(files, id: \.self) { url in
                        row(url)
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, 20)
                    }
                }
                HStack {
                    sectionHeader("播放记录", id: "play-history-section")
                    Spacer()
                    if !history.isEmpty {
                        Button("清除记录") {
                            PlayHistory.clear()
                            history = []
                            PBHaptics.tap()
                            toast = .ok("播放记录已清除，文件不受影响")
                        }
                        .font(.subheadline)
                        .accessibilityIdentifier("history-clear")
                        .padding(.trailing, 20)
                    }
                }
                if history.isEmpty {
                    Text("暂无播放记录，播过的视频会出现在这里（只是记录，不占文件空间）。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                } else {
                    ForEach(history) { entry in
                        historyRow(entry)
                        Divider()
                            .overlay(Color.white.opacity(0.12))
                            .padding(.leading, 20)
                    }
                }
            }
          }
            .padding(.top, 6)
            .padding(.bottom, 6 + PBLayout.tabClearance)
        }
        .navigationTitle("已下载文件")
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
            .listRowBackground(themeStore.rowFill)
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
        .pbGlassBackground()
        .toolbar { toolbarContent }
        .safeAreaInset(edge: .bottom) {
            if selecting { selectionBar }
        }
        .pbToast($toast)
        .refreshable { reload() }
        .onAppear {
            if Self.isMock { seedMockFiles() }
            reload()
        }
        .fullScreenCover(item: playItemBinding) { item in
            PlayerView(url: item.url, title: item.url.lastPathComponent)
        }
        .sheet(item: trimItemBinding, onDismiss: { reload() }) { item in
            VideoTrimView(
                sourceURL: item.url,
                downloadsDirectory: store.downloadsDirectory)
        }
        .confirmationDialog(
            menuTarget?.lastPathComponent ?? "本地文件",
            isPresented: $showRowMenu,
            titleVisibility: .visible
        ) {
            Button("播放") {
                if let menuTarget { playURL = menuTarget }
                menuTarget = nil
            }
            if let menuTarget,
               VideoTrimLogic.isTrimmable(
                   fileExtension: menuTarget.pathExtension) {
                Button("剪辑") {
                    trimURL = menuTarget
                    self.menuTarget = nil
                }
            }
            Button("删除", role: .destructive) {
                if let menuTarget { deleteTargets = [menuTarget] }
                menuTarget = nil
                // Present after the menu dismisses; stacking
                // two dialogs in the same runloop can drop the
                // second one.
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.35) {
                    showDeleteConfirm = true
                }
            }
            Button("取消", role: .cancel) { menuTarget = nil }
        }
        .confirmationDialog(
            "删除本地文件？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除 \(deleteTargets.count) 个文件",
                   role: .destructive) {
                performDelete()
            }
            .accessibilityIdentifier("local-delete-confirm")
            Button("取消", role: .cancel) { deleteTargets = [] }
        } message: {
            Text("将删除：\(deleteTargets.map(\.lastPathComponent).joined(separator: "、"))，释放 \(ByteCountFormatter.string(fromByteCount: totalSize(deleteTargets), countStyle: .file))。云盘里的文件不受影响。")
        }
        }
        .modifier(FolderMountImporter(
            isPresented: $showFolderImporter,
            toast: $toast))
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

    private func row(_ url: URL) -> some View {
        // Custom swipe-to-delete (run #41 evidence: List
        // swipeActions never revealed in runs #28-#41 under
        // any row structure; failure hierarchy shows the cell
        // untouched with no swipe-action element). The row
        // content slides left over a red delete button; a
        // real finger and XCUI both drive the same drag.
        let offset = swipeOffsets[url] ?? 0
        return ZStack(alignment: .trailing) {
            if !selecting, offset < -4 {
                Button(role: .destructive) {
                    PBHaptics.tap()
                    swipeOffsets[url] = 0
                    deleteTargets = [url]
                    showDeleteConfirm = true
                } label: {
                    Label("删除", systemImage: "trash")
                        .foregroundStyle(.white)
                        .frame(width: 84)
                        .frame(maxHeight: .infinity)
                        .background(Color.red.opacity(0.9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("local-swipe-delete")
            }
            HStack(spacing: 12) {
                Button {
                    guard Date() >= suppressTapUntil,
                          Date().timeIntervalSince(lastSwipeEnd) > 0.35
                    else { return }
                    PBHaptics.tap()
                    if selecting {
                        if selected.contains(url) {
                            selected.remove(url)
                        } else {
                            selected.insert(url)
                        }
                    } else if offset < -4 {
                        withAnimation(.easeOut(duration: 0.2)) {
                            swipeOffsets[url] = 0
                        }
                    } else {
                        playURL = url
                    }
                } label: {
                    HStack(spacing: 12) {
                        if selecting {
                            Image(systemName: selected.contains(url)
                                  ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(selected.contains(url)
                                                 ? PBTheme.accent : .secondary)
                        }
                        Image(systemName: "film")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent).lineLimit(2)
                            Text(fileSizeText(url))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !selecting {
                            Image(systemName: "play.circle")
                                .foregroundStyle(PBTheme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                if !selecting,
                   VideoTrimLogic.isTrimmable(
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
                        "local-trim-\(url.lastPathComponent)")
                }
                if !selecting {
                    Button {
                        PBHaptics.tap()
                        deleteTargets = [url]
                        showDeleteConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.red.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.pbPlain)
                    .accessibilityLabel("删除文件")
                    .accessibilityIdentifier(
                        "local-delete-\(url.lastPathComponent)")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .background {
                // Opaque base so the delete button behind does
                // not show through the translucent glass fill.
                (themeStore.isLight ? Color.white : PBTheme.background)
                themeStore.rowFill
            }
            .offset(x: offset)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.6,
                                 maximumDistance: 5)
                    .onEnded { _ in
                        guard !selecting else { return }
                        PBHaptics.tap()
                        suppressTapUntil =
                            Date().addingTimeInterval(1)
                        menuTarget = url
                        showRowMenu = true
                    })
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard !selecting,
                              abs(value.translation.width)
                                > abs(value.translation.height)
                        else { return }
                        if swipeStart[url] == nil {
                            swipeStart[url] = swipeOffsets[url] ?? 0
                        }
                        swipeOffsets[url] = min(
                            0, max(-84, (swipeStart[url] ?? 0)
                                   + value.translation.width))
                    }
                    .onEnded { value in
                        guard !selecting else { return }
                        swipeStart[url] = nil
                        lastSwipeEnd = Date()
                        let open = (swipeOffsets[url] ?? 0) < -40
                            || value.predictedEndTranslation.width
                                < -120
                        withAnimation(.easeOut(duration: 0.2)) {
                            swipeOffsets[url] = open ? -84 : 0
                        }
                    })
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-file-\(url.lastPathComponent)")
    }

    private func sectionHeader(_ title: String, id: String) -> some View {
        Text(title)
            .font(.headline)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
            .accessibilityIdentifier(id)
    }

    private func historyRow(_ entry: PlayHistoryEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                PBHaptics.tap()
                if let url = entry.url { playURL = url }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: entry.isLocal
                          ? "film" : "cloud")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title).lineLimit(2)
                        Text(historySubtitle(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "play.circle")
                        .foregroundStyle(PBTheme.accent)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            Button {
                PBHaptics.tap()
                PlayHistory.remove(urlString: entry.urlString)
                history = PlayHistory.all()
                toast = .ok("记录已删除，文件不受影响")
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(.red.opacity(0.85))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pbPlain)
            .accessibilityLabel("删除记录")
            .accessibilityIdentifier("history-delete-\(entry.title)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("history-entry-\(entry.title)")
    }

    private func historySubtitle(_ entry: PlayHistoryEntry) -> String {
        let date = entry.lastPlayed.formatted(
            date: .abbreviated, time: .shortened)
        let pos = entry.position > 5
            ? " · 看到 \(Int(entry.position) / 60):\(String(format: "%02d", Int(entry.position) % 60))"
            : ""
        return (entry.isLocal ? "本地文件" : "云端/在线") + " · " + date + pos
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(selecting ? "完成" : "选择") {
                selecting.toggle()
                if !selecting { selected.removeAll() }
                PBHaptics.tap()
            }
            .accessibilityIdentifier("local-select-toggle")
            .disabled(files.isEmpty)
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 18) {
            Text("已选 \(selected.count)")
                .font(.subheadline.bold())
                .accessibilityIdentifier("local-selected-count")
            Spacer()
            Button(role: .destructive) {
                deleteTargets = files.filter { selected.contains($0) }
                showDeleteConfirm = true
            } label: { Label("删除", systemImage: "trash") }
            .disabled(selected.isEmpty)
            .accessibilityIdentifier("local-batch-delete")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pbGlassBottomBar()
        // Above the floating tab capsule (run #54: batch-delete
        // at y807-828 under the capsule, tap swallowed).
        .padding(.bottom, PBLayout.tabClearance)
    }

    private func performDelete() {
        let targets = deleteTargets
        deleteTargets = []
        guard !targets.isEmpty else { return }
        let freed = store.deleteLocalFiles(targets)
        selected.subtract(targets)
        if selecting, selected.isEmpty { selecting = false }
        reload()
        PBHaptics.success()
        toast = .ok("已删除 \(targets.count) 个文件，释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
    }

    private func reload() {
        files = store.localMediaFiles()
        history = PlayHistory.all()
        selected.formIntersection(files)
    }

    private func totalSize(_ urls: [URL]) -> Int64 {
        urls.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    private func fileSizeText(_ url: URL) -> String {
        ByteCountFormatter.string(fromByteCount: totalSize([url]),
                                  countStyle: .file)
    }

    private func seedMockFiles() {
        let dir = store.downloadsDirectory
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        for name in ["uitest-a.mp4", "uitest-b.mp4", "uitest-c.mp4"] {
            let url = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                try? Data(repeating: 0, count: 1024).write(to: url)
            }
        }
        PlayHistory.seedMock(
            url: dir.appendingPathComponent("uitest-history.mp4"),
            title: "uitest-history.mp4")
        MountedFolderStore.shared.seedMockMount(in: dir)
    }
}
