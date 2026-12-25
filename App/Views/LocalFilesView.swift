import SwiftUI

/// Media files already in the app sandbox (Documents/Downloads).
/// Files arrive via downloads or by copying through the Files app
/// (file sharing is enabled in Info.plist).
///
/// v1.8: delete support — swipe-to-delete, long-press menu, and
/// multi-select batch delete, all behind a confirmation that
/// names the files and the space freed. Deletion also clears
/// resume records and task-file state (TaskStore.deleteLocalFiles).
struct LocalFilesView: View {
    @EnvironmentObject private var store: TaskStore
    @State private var files: [URL] = []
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
    @State private var playURL: URL?

    /// UI-test mock: seed three media files so delete flows can
    /// be asserted without a real download.
    private static var isMock: Bool {
        ProcessInfo.processInfo.arguments
            .contains("--uitest-local-files")
    }

    var body: some View {
        Group {
            if files.isEmpty {
                EmptyStateView(
                    title: "本地暂无媒体文件",
                    systemImage: "folder",
                    message: "下载完成的文件会出现在这里；也可以通过「文件」App 把视频拷进本应用的 Downloads 文件夹。")
            } else {
                List {
                    ForEach(files, id: \.self) { url in
                        row(url)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("本地文件")
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
            .listRowBackground(PBTheme.rowFill)
            .listRowSeparatorTint(Color.white.opacity(0.12))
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
        .confirmationDialog(
            menuTarget?.lastPathComponent ?? "本地文件",
            isPresented: $showRowMenu,
            titleVisibility: .visible
        ) {
            Button("播放") {
                if let menuTarget { playURL = menuTarget }
                menuTarget = nil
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

    private struct PlayItem: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    private var playItemBinding: Binding<PlayItem?> {
        Binding(get: { playURL.map(PlayItem.init) },
                set: { playURL = $0?.url })
    }

    private func row(_ url: URL) -> some View {
        // Plain HStack row (CI runs #28/#29: both the
        // onTapGesture row and the Button row failed to reveal
        // swipe actions under XCUI — a Button cell with
        // contextMenu makes the List treat the whole row as a
        // control whose recognizers fight the swipe). Plain
        // content + swipeActions is the configuration List
        // handles natively; long-press menu kept, and a visible
        // trash button guarantees delete is reachable even if a
        // swipe is missed.
        HStack(spacing: 12) {
            // Standard List row: main area is a plain Button.
            // The previous onTapGesture + onLongPressGesture on
            // cell content installs SwiftUI gesture recognizers
            // that swallow the List swipe pan — swipe-to-delete
            // never revealed in CI runs #28-#40 (run #40 failure
            // hierarchy: rows untouched, no swipe action, after
            // four swipe attempts). Buttons inside a cell are
            // what List swipeActions are built for. Long-press
            // menu is a simultaneousGesture below so it cannot
            // block the pan either.
            Button {
                guard Date() >= suppressTapUntil else { return }
                PBHaptics.tap()
                if selecting {
                    if selected.contains(url) {
                        selected.remove(url)
                    } else {
                        selected.insert(url)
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
            .buttonStyle(.plain)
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
                .buttonStyle(.plain)
                .accessibilityLabel("删除文件")
                .accessibilityIdentifier(
                    "local-delete-\(url.lastPathComponent)")
            }
        }
        // Long-press menu via simultaneousGesture +
        // confirmationDialog, NOT .contextMenu and NOT
        // .onLongPressGesture: both install recognizers that
        // fight the List swipe pan (swipe-to-delete never
        // revealed in CI runs #28-#40). Simultaneous lets the
        // pan run; maximumDistance 5 fails the long-press as
        // soon as a swipe actually moves.
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.6,
                             maximumDistance: 5)
                .onEnded { _ in
                    guard !selecting else { return }
                    PBHaptics.tap()
                    suppressTapUntil = Date().addingTimeInterval(1)
                    menuTarget = url
                    showRowMenu = true
                })
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deleteTargets = [url]
                showDeleteConfirm = true
            } label: { Label("删除", systemImage: "trash") }
            .accessibilityIdentifier("local-swipe-delete")
        }
        // .contain: an identified container otherwise merges
        // the row into one accessibility element, swallowing
        // the trash button and confusing the List swipe
        // recognizer's element frame (CI run #39).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-file-\(url.lastPathComponent)")
        .listRowBackground(Color.clear)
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
    }
}
