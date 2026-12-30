import ImageIO
import SwiftUI

/// 光鸭云盘文件管理 (v1.7): nine-grid （九宫格） browsing of the
/// user's own GuangYa drive — folders, rename, delete, move
/// (menu or drag onto a folder), download, cloud play, new
/// folder, multi-select batch ops.
///
/// Real ops go through GuangYaClient file-management endpoints
/// (documented shapes, not yet verified on a real account —
/// failures surface the server message, never fake success).
/// `--uitest-guangya-drive` swaps in in-memory mock files so CI
/// can assert grid rendering / context menu / multi-select /
/// rename dialog without an account.
struct GuangYaDriveView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var client = GuangYaClient.shared
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    static var isMock: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--uitest-guangya-drive")
            || args.contains("--uitest-guangya-flaky")
            || args.contains("--uitest-guangya-error")
    }
    /// Mock load-failure injection (v1.8): flaky fails the first
    /// attempt only (auto-retry must recover silently); error
    /// fails the first two (initial + auto-retry) so the error
    /// page + manual 重试 path is exercised.
    private static var mockFailuresBeforeSuccess: Int {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--uitest-guangya-error") { return 2 }
        if args.contains("--uitest-guangya-flaky") { return 1 }
        return 0
    }

    /// Breadcrumb level (id = parentId, "" = root).
    /// Shared Codable type so the chain persists and
    /// restores like a tab navigation stack — it used
    /// to be plain @State, so process death / view
    /// recreation inside a folder dropped the user
    /// back at the drive root （切后台返回上一级）.
    private typealias Crumb = GuangYaCrumb

    enum SortMode: String, CaseIterable {
        case name = "名称"
        case size = "大小"
        case time = "时间"
    }

    @State private var path: [Crumb] = [.root]
    /// Persisted breadcrumb chain (scene + durable
    /// mirror, see NavigationRestoration). Restored
    /// once per view instance before the first load,
    /// then validated against the server so a folder
    /// deleted/moved while away truncates the chain.
    @SceneStorage("pb-nav-guangya-v1")
    private var storedPath = ""
    @State private var didRestorePath = false
    @State private var needsRestoredPathValidation = false
    @State private var files: [GuangYaClient.CloudFile] = []
    @State private var loading = false
    @State private var loadError: String?
    @State private var search = ""
    @State private var sort: SortMode = .name
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var busy = false
    @State private var toast: PBToast?
    @State private var showLogin = false
    @SceneStorage("pb-sheet-cloud-login-v1")
    private var storedShowLogin = false
    @Environment(\.dismiss) private var dismissDrive

    @State private var renameTarget: GuangYaClient.CloudFile?
    @State private var renameText = ""
    @State private var deleteTargets: [GuangYaClient.CloudFile] = []
    @State private var showDeleteConfirm = false
    @State private var moveTargets: [GuangYaClient.CloudFile] = []
    @State private var showMovePicker = false
    @State private var showNewFolder = false
    @State private var newFolderText = ""
    @State private var playItem: CloudPlayItem?
    /// Reload generation: only the newest reload may publish
    /// results/errors. Overlapping reloads (.task + breadcrumb +
    /// pull-to-refresh + login sheet) used to race, and a slow
    /// earlier failure could overwrite a later success with an
    /// error toast — "进光鸭云盘有概率报错" (v1.8).
    @State private var loadGeneration = 0
    // Process-wide, not @State: on iPad the split-view detail
    // can recreate this view, resetting @State attempts so the
    // manual-retry reload failed its injected failures all over
    // again and the grid never loaded (Codemagic iPad run).
    private static var mockLoadAttempts = 0
    @State private var downloadProgress: Double?
    @State private var dropTargetID: String?
    /// Drag-select （滑动连续勾选）: cell frames in the grid's
    /// coordinate space, plus the in-flight drag's target state
    /// (select vs deselect, decided by the first cell touched)
    /// and the cells already applied during this drag.
    @State private var cellFrames: [String: CGRect] = [:]
    @State private var dragSelectActive = false
    @State private var dragSelectDecided = false
    @State private var dragSelectTarget: Bool?
    @State private var dragVisited: Set<String> = []

    // Mock backing store (UI tests only).
    @State private var mockFiles: [String: [GuangYaClient.CloudFile]] =
        GuangYaDriveView.mockSeed

    private var currentParentID: String { path.last?.id ?? "" }

    private var visibleFiles: [GuangYaClient.CloudFile] {
        var list = files
        let query = search.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            list = list.filter {
                $0.name.localizedCaseInsensitiveContains(query)
            }
        }
        return list.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            switch sort {
            case .name:
                return a.name.localizedStandardCompare(b.name)
                    == .orderedAscending
            case .size:
                return a.size > b.size
            case .time:
                return (a.modifiedAt ?? .distantPast)
                    > (b.modifiedAt ?? .distantPast)
            }
        }
    }

    var body: some View {
        Group {
            if !Self.isMock && !client.isLoggedIn {
                loginPrompt
            } else {
                driveContent
            }
        }
        .pbGlassBackground()
        .navigationTitle(path.last?.name ?? "光鸭云盘")
        .pbGlassBar(.navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .pbToast($toast)
        .sheet(isPresented: $showLogin) {
            CloudLoginSheet(provider: .guangya) {
                Task { await reload() }
            }
        }
        // 登录界面常驻：切后台/进程回收回来还在。
        .pbRestorePresented(
            $showLogin, stored: $storedShowLogin,
            storageKey: PBNavRestore.cloudLoginKey)
        // 点底栏「首页」退出云盘回首页：root 的
        // onReceive 在 push 后可能不活跃，这里
        // 在云盘页自己接住并 dismiss。
        .onReceive(NotificationCenter.default
            .publisher(for: .pbPopToRoot)) { note in
            if note.object as? Int == 0 {
                dismissDrive()
            }
        }
        .sheet(isPresented: $showMovePicker) {
            MovePickerView(
                loadFolders: { parentID in
                    try await loadFolderList(parentID: parentID)
                },
                onPick: { target in
                    showMovePicker = false
                    performMove(to: target)
                })
        }
        .fullScreenCover(item: $playItem) { item in
            PlayerView(cloudItem: item)
        }
        .alert("重命名", isPresented: renamePresented) {
            TextField("新名称", text: $renameText)
                .accessibilityIdentifier("gy-rename-field")
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") { performRename() }
                .accessibilityIdentifier("gy-rename-confirm")
        } message: {
            Text("修改云端文件名")
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名称", text: $newFolderText)
                .accessibilityIdentifier("gy-newfolder-field")
            Button("取消", role: .cancel) {}
            Button("创建") { performNewFolder() }
        }
        .confirmationDialog(
            "删除云端文件？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除 \(deleteTargets.count) 项", role: .destructive) {
                performDelete()
            }
            .accessibilityIdentifier("gy-delete-confirm")
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从光鸭云盘删除：\(deleteTargets.map(\.name).joined(separator: "、"))。本地文件不受影响。")
        }
        .task {
            // Restore the folder chain before the first
            // load so it lists the restored folder, not
            // the root. A fresh instance (relaunch after
            // process kill, iPad shell switch recreating
            // the detail) restores; in-process background
            // return keeps @State as-is.
            restorePathIfNeeded()
            if Self.isMock || client.isLoggedIn { await reload() }
        }
        .onChange(of: path) { newPath in
            guard !PBNavRestore.isUITest else { return }
            let encoded =
                PBNavRestore.encodeGuangYaPath(newPath)
            storedPath = encoded
            PBNavRestore.setDurableValue(
                encoded, forKey: PBNavRestore.guangyaKey)
        }
    }

    private func restorePathIfNeeded() {
        guard !didRestorePath else { return }
        didRestorePath = true
        guard !PBNavRestore.isUITest,
              path.count <= 1 else { return }
        let candidate = PBNavRestore.restoreCandidate(
            sceneValue: storedPath,
            storageKey: PBNavRestore.guangyaKey)
        guard let restored =
                PBNavRestore.decodeGuangYaPath(candidate)
        else {
            if !candidate.isEmpty {
                storedPath = ""
                PBNavRestore.setDurableValue(
                    "", forKey: PBNavRestore.guangyaKey)
            }
            return
        }
        path = restored
        needsRestoredPathValidation = true
    }

    /// Check each restored level still exists under its
    /// parent; truncate at the first dead folder. A
    /// listing failure (network/auth) is unknown, not
    /// dead: the chain is kept and reload()'s own
    /// error/retry path handles it. Runs inside the
    /// first reload() so login-gated restores validate
    /// after login, not before.
    private func validateRestoredPath() async {
        let snapshot = path
        guard snapshot.count > 1 else { return }
        var childrenByParent: [String: [Crumb]] = [:]
        for index in 1..<snapshot.count {
            let parentID = snapshot[index - 1].id
            do {
                let children =
                    try await loadFolderList(parentID: parentID)
                        .map { Crumb(id: $0.fileID, name: $0.name) }
                childrenByParent[parentID] = children
                if !children.contains(
                    where: { $0.id == snapshot[index].id }) {
                    break
                }
            } catch {
                break
            }
        }
        // The user navigated while validation was in
        // flight; their chain wins.
        guard path == snapshot else { return }
        let clean = PBNavRestore.sanitizedGuangYaPath(
            snapshot, childrenByParent: childrenByParent)
        if clean != snapshot {
            path = clean
            selected.removeAll()
            if clean.count < snapshot.count {
                toast = .warn(
                    "原文件夹已不存在，已回到「\(clean.last?.name ?? "光鸭云盘")」")
            }
        }
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }

    // MARK: - Chrome

    private var loginPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "cloud.fill")
                .font(.system(size: 48))
                .foregroundStyle(PBTheme.accent)
            Text("登录光鸭云盘后，这里会以九宫格显示你云盘里的文件，可重命名、删除、拖动移动、下载和云端播放。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                showLogin = true
            } label: {
                Label("登录光鸭云盘", systemImage: "person.crop.circle.badge.checkmark")
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.pbProminent())
            .accessibilityIdentifier("gy-login")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            Menu {
                ForEach(SortMode.allCases, id: \.self) { mode in
                    Button {
                        sort = mode
                        toast = .ok("按\(mode.rawValue)排序")
                    } label: {
                        Label("按\(mode.rawValue)排序",
                              systemImage: sort == mode
                                  ? "checkmark" : "arrow.up.arrow.down")
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            .accessibilityIdentifier("gy-sort")
            Button {
                showNewFolder = true
                newFolderText = ""
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .accessibilityIdentifier("gy-new-folder")
            Button(selecting ? "完成" : "选择") {
                selecting.toggle()
                if !selecting { selected.removeAll() }
                PBHaptics.tap()
            }
            .accessibilityIdentifier("gy-select-toggle")
        }
    }

    private var driveContent: some View {
        VStack(spacing: 0) {
            breadcrumb
            if loading && files.isEmpty {
                skeletonGrid
            } else if let loadError, files.isEmpty {
                Spacer()
                EmptyStateView(title: "加载失败",
                               systemImage: "exclamationmark.icloud",
                               message: loadError,
                               fills: false)
                Button("重试") { Task { await reload() } }
                    .buttonStyle(.pbProminent())
                    .accessibilityIdentifier("gy-retry")
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                Spacer()
            } else if visibleFiles.isEmpty {
                Spacer()
                EmptyStateView(
                    title: search.isEmpty ? "这个文件夹是空的" : "没有匹配的文件",
                    systemImage: "folder",
                    message: search.isEmpty
                        ? "云下载完成的文件会出现在这里。" : "换个关键词试试。")
                Spacer()
            } else {
                grid
            }
            if let downloadProgress {
                ProgressView(value: downloadProgress) {
                    Text("下载到本地 \(Int(downloadProgress * 100))%")
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            if selecting { selectionBar }
        }
        // Lift grid bottom / selection bar above the floating
        // tab capsule on iPhone (pushed page: no inherited inset).
        .padding(.bottom, PBLayout.tabClearance)
        .searchable(text: $search, prompt: "搜索当前文件夹")
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(path.enumerated()), id: \.offset) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(crumb.name) {
                        guard index < path.count - 1 else { return }
                        path = Array(path.prefix(index + 1))
                        selected.removeAll()
                        Task { await reload() }
                    }
                    .font(.subheadline.bold())
                    .foregroundStyle(index == path.count - 1
                                     ? PBTheme.accent : .secondary)
                    .accessibilityIdentifier("gy-crumb-\(index)")
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    /// Placeholder grid while the first load is in flight, so
    /// entering the drive shows structure immediately instead of
    /// a bare spinner (v1.8).
    private var skeletonGrid: some View {
        ScrollView {
            LazyVGrid(
                columns: gridColumns,
                spacing: 18
            ) {
                ForEach(0..<12, id: \.self) { _ in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(themeStore.rowFill)
                            .aspectRatio(4 / 3, contentMode: .fit)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(themeStore.rowFill)
                            .frame(height: 12)
                            .padding(.horizontal, 10)
                    }
                }
            }
            .padding(16)
            .pbContentWidth(PBLayout.wide)
            .accessibilityIdentifier("gy-skeleton")
        }
        .overlay {
            ProgressView("正在加载云盘文件…")
                .padding(14)
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: 14))
        }
    }

    // MARK: - Grid

    private var grid: some View {
        ScrollView {
            LazyVGrid(
                columns: gridColumns,
                spacing: 18
            ) {
                ForEach(visibleFiles) { file in
                    cell(file)
                }
            }
            .padding(16)
            .pbContentWidth(PBLayout.wide)
            .accessibilityIdentifier("gy-grid")
            .coordinateSpace(name: "gyGrid")
            .onPreferenceChange(GYCellFramePreference.self) {
                cellFrames = $0
            }
            // Drag-select runs simultaneously with scrolling
            // and only takes over once the finger moves
            // sideways/diagonally across cells; a mostly
            // vertical swipe stays a scroll (see
            // dragSelectChanged). While it is active the
            // scroll view is locked so the grid does not run
            // away under the finger.
            .simultaneousGesture(
                DragGesture(minimumDistance: 14,
                            coordinateSpace: .named("gyGrid"))
                    .onChanged { dragSelectChanged($0) }
                    .onEnded { _ in dragSelectEnded() })
        }
        .scrollDisabled(dragSelectActive)
        .refreshable { await reload() }
    }

    /// Slide across cells to check/uncheck them in one motion:
    /// the first cell touched decides whether this drag selects
    /// or deselects, every new cell entered follows, with a
    /// haptic tick per cell. Vertical-dominant drags are left
    /// to scrolling, so the folder stays browsable while
    /// selecting; tap still toggles single cells.
    private func dragSelectChanged(_ value: DragGesture.Value) {
        guard selecting else { return }
        if !dragSelectDecided {
            let dx = abs(value.translation.width)
            let dy = abs(value.translation.height)
            guard max(dx, dy) >= 14 else { return }
            dragSelectDecided = true
            // Sideways or diagonal across the grid selects;
            // straight up/down scrolls.
            dragSelectActive = dx >= dy * 0.6
            guard dragSelectActive else { return }
        }
        guard dragSelectActive else { return }
        guard let fileID = cellFrames.first(where: {
            $0.value.contains(value.location)
        })?.key, !dragVisited.contains(fileID) else { return }
        dragVisited.insert(fileID)
        if dragSelectTarget == nil {
            dragSelectTarget = !selected.contains(fileID)
        }
        if dragSelectTarget == true {
            selected.insert(fileID)
        } else {
            selected.remove(fileID)
        }
        PBHaptics.tap()
    }

    private func dragSelectEnded() {
        dragSelectActive = false
        dragSelectDecided = false
        dragSelectTarget = nil
        dragVisited.removeAll()
    }

    @ViewBuilder
    private func cell(_ file: GuangYaClient.CloudFile) -> some View {
        let isSelected = selected.contains(file.fileID)
        let content = VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                cover(file)
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(themeStore.rowFill)
                    .clipShape(RoundedRectangle(cornerRadius: 16,
                                                style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16,
                                         style: .continuous)
                            .stroke(themeStore.isLight
                                    ? Color.black.opacity(0.08)
                                    : Color.white.opacity(0.14),
                                    lineWidth: 1))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(dropTargetID == file.fileID
                                    ? PBTheme.accent : .clear,
                                    lineWidth: 3))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(isSelected ? PBTheme.accent : .clear,
                                    lineWidth: 2))
                if selecting {
                    Image(systemName: isSelected
                          ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected
                                         ? PBTheme.accent : .secondary)
                        .padding(6)
                        .accessibilityIdentifier(
                            "gy-check-\(file.fileID)")
                }
            }
            Text(file.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 30, alignment: .top)
            Text(subtitle(file))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .onTapGesture { tap(file) }
        // Frame in grid coordinates for drag-select hit-testing.
        .background {
            GeometryReader { geo in
                Color.clear.preference(
                    key: GYCellFramePreference.self,
                    value: [file.fileID:
                                geo.frame(in: .named("gyGrid"))])
            }
        }
        // While selecting, long-press menu and drag-to-move
        // would fight drag-select, so they are only attached
        // outside multi-select mode.
        if selecting {
            content
                .accessibilityIdentifier("gy-cell-\(file.fileID)")
        } else {
            content
                .contextMenu { contextMenu(file) }
                .draggable(file.fileID) {
                    Label(file.name, systemImage: iconName(file))
                        .padding(8)
                        .background(.ultraThinMaterial,
                                    in: RoundedRectangle(cornerRadius: 10))
                }
                .dropDestination(for: String.self) { ids, _ in
                    guard file.isDir else { return false }
                    let moving = files.filter {
                        ids.contains($0.fileID) && $0.fileID != file.fileID
                    }
                    guard !moving.isEmpty else { return false }
                    moveTargets = moving
                    performMove(to: (id: file.fileID, name: file.name))
                    return true
                } isTargeted: { targeted in
                    dropTargetID = targeted && file.isDir ? file.fileID : nil
                    if targeted && file.isDir { PBHaptics.tap() }
                }
                .accessibilityIdentifier("gy-cell-\(file.fileID)")
        }
    }

    /// Fixed 3 columns on iPhone (adaptive minimum squeezed
    /// columns together and covers overlapped neighbours,
    /// v1.8.7 report); iPad gets roomier adaptive columns.
    private var gridColumns: [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.adaptive(minimum: 150), spacing: 16)]
        }
        return Array(
            repeating: GridItem(.flexible(), spacing: 14), count: 3)
    }

    @ViewBuilder
    private func cover(_ file: GuangYaClient.CloudFile) -> some View {
        // Color.clear pins the cell size; the image fills via
        // overlay and is clipped to the cell. Plain
        // AsyncImage+scaledToFill sized itself to the cover's
        // intrinsic pixels and overflowed into adjacent cells.
        Color.clear
            .overlay {
                if let coverURL = file.coverURL, !file.isDir {
                    CoverImage(url: coverURL) { iconView(file) }
                } else {
                    iconView(file)
                }
            }
            .clipped()
    }

    private func iconView(_ file: GuangYaClient.CloudFile) -> some View {
        Image(systemName: iconName(file))
            .font(.system(size: 38))
            .foregroundStyle(iconColor(file))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func iconName(_ file: GuangYaClient.CloudFile) -> String {
        if file.isDir { return "folder.fill" }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if file.isMedia && !["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"].contains(ext) {
            return "play.rectangle.fill"
        }
        if ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus"].contains(ext) {
            return "music.note"
        }
        if ["jpg", "jpeg", "png", "gif", "heic", "webp", "bmp"].contains(ext) {
            return "photo.fill"
        }
        if ["zip", "rar", "7z", "tar", "gz"].contains(ext) {
            return "archivebox.fill"
        }
        if ["pdf"].contains(ext) { return "doc.richtext.fill" }
        if ["srt", "ass", "vtt"].contains(ext) { return "captions.bubble.fill" }
        return "doc.fill"
    }

    private func iconColor(_ file: GuangYaClient.CloudFile) -> Color {
        if file.isDir { return .yellow }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if file.isMedia { return PBTheme.accent }
        if ["jpg", "jpeg", "png", "gif", "heic", "webp"].contains(ext) {
            return .green
        }
        return .secondary
    }

    private func subtitle(_ file: GuangYaClient.CloudFile) -> String {
        if file.isDir { return "文件夹" }
        var parts = [PBFormat.bytes(file.size)]
        if let duration = file.durationSeconds, duration > 0 {
            parts.append(String(format: "%d:%02d",
                                duration / 60, duration % 60))
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func contextMenu(_ file: GuangYaClient.CloudFile) -> some View {
        if file.isDir {
            Button {
                openFolder(file)
            } label: { Label("打开", systemImage: "folder") }
        } else if file.isMedia {
            Button {
                play(file)
            } label: { Label("云端播放", systemImage: "play.circle.fill") }
        }
        if !file.isDir {
            Button {
                download([file])
            } label: { Label("下载到本地", systemImage: "arrow.down.circle") }
        }
        Button {
            renameText = file.name
            renameTarget = file
        } label: { Label("重命名", systemImage: "pencil") }
        Button {
            moveTargets = [file]
            showMovePicker = true
        } label: { Label("移动到…", systemImage: "folder.badge.gearshape") }
        Button(role: .destructive) {
            deleteTargets = [file]
            showDeleteConfirm = true
        } label: { Label("删除", systemImage: "trash") }
    }

    /// Every visible (search-filtered) file is checked.
    private var allVisibleSelected: Bool {
        !visibleFiles.isEmpty
            && visibleFiles.allSatisfy { selected.contains($0.fileID) }
    }

    private var selectionBar: some View {
        HStack(spacing: 14) {
            Text("已选 \(selected.count)")
                .font(.subheadline.bold())
                .accessibilityIdentifier("gy-selected-count")
            Button(allVisibleSelected ? "取消全选" : "全选") {
                if allVisibleSelected {
                    selected.subtract(visibleFiles.map(\.fileID))
                } else {
                    selected.formUnion(visibleFiles.map(\.fileID))
                }
                PBHaptics.tap()
            }
            .font(.subheadline)
            .accessibilityIdentifier("gy-select-all")
            .disabled(visibleFiles.isEmpty || busy)
            Spacer()
            Button {
                download(files.filter { selected.contains($0.fileID) && !$0.isDir })
            } label: { Label("下载", systemImage: "arrow.down.circle") }
            .disabled(selected.isEmpty || busy)
            Button {
                moveTargets = files.filter { selected.contains($0.fileID) }
                showMovePicker = true
            } label: { Label("移动", systemImage: "folder.badge.gearshape") }
            .disabled(selected.isEmpty || busy)
            Button(role: .destructive) {
                deleteTargets = files.filter { selected.contains($0.fileID) }
                showDeleteConfirm = true
            } label: { Label("删除", systemImage: "trash") }
            .disabled(selected.isEmpty || busy)
            .accessibilityIdentifier("gy-batch-delete")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pbGlassBottomBar()
    }

    // MARK: - Actions

    private func tap(_ file: GuangYaClient.CloudFile) {
        PBHaptics.tap()
        if selecting {
            if selected.contains(file.fileID) {
                selected.remove(file.fileID)
            } else {
                selected.insert(file.fileID)
            }
            return
        }
        if file.isDir {
            openFolder(file)
        } else if file.isMedia {
            play(file)
        } else {
            toast = .ok("长按可下载、重命名、移动或删除")
        }
    }

    private func openFolder(_ file: GuangYaClient.CloudFile) {
        path.append(Crumb(id: file.fileID, name: file.name))
        selected.removeAll()
        Task { await reload() }
    }

    /// Load the current folder with generation guard + one
    /// automatic retry (backoff) before surfacing an error.
    /// Transient failures and token expiry (handled in the
    /// client) must not land the user on a dead error page.
    private func reload() async {
        if needsRestoredPathValidation {
            needsRestoredPathValidation = false
            loading = true
            await validateRestoredPath()
        }
        loadGeneration += 1
        let generation = loadGeneration
        let parentID = currentParentID
        loading = true
        defer { if generation == loadGeneration { loading = false } }
        var lastError: Error?
        for attempt in 0..<2 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard generation == loadGeneration else { return }
            }
            do {
                let loaded: [GuangYaClient.CloudFile]
                if Self.isMock {
                    Self.mockLoadAttempts += 1
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if Self.mockLoadAttempts
                        <= Self.mockFailuresBeforeSuccess {
                        throw GuangYaClient.GuangYaError.server(
                            "模拟加载失败（自测注入）")
                    }
                    loaded = mockFiles[parentID] ?? []
                } else {
                    loaded = try await client.listFiles(
                        parentID: parentID)
                }
                guard generation == loadGeneration else { return }
                files = loaded
                loadError = nil
                return
            } catch {
                lastError = error
            }
        }
        guard generation == loadGeneration else { return }
        let message = lastError?.localizedDescription ?? "未知错误"
        loadError = message
        // Only toast when there is nothing on screen; with files
        // already shown the error page is not displayed either.
        if files.isEmpty {
            toast = .warn("加载失败：\(message)")
        }
    }

    private func loadFolderList(parentID: String) async throws
        -> [GuangYaClient.CloudFile] {
        if Self.isMock {
            return (mockFiles[parentID] ?? []).filter(\.isDir)
        }
        return try await client.listFiles(parentID: parentID)
            .filter(\.isDir)
    }

    private func runOp(_ busyText: String,
                       _ op: @escaping () async throws -> String) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                let done = try await op()
                PBHaptics.success()
                toast = .ok(done)
                selected.removeAll()
                if selecting { selecting = false }
                await reload()
            } catch {
                PBHaptics.warning()
                toast = .warn("\(busyText)失败：\(error.localizedDescription)")
            }
            busy = false
        }
    }

    private func performRename() {
        guard let target = renameTarget else { return }
        let newName = renameText.trimmingCharacters(in: .whitespaces)
        renameTarget = nil
        guard !newName.isEmpty, newName != target.name else {
            toast = .warn("名称未改变")
            return
        }
        runOp("重命名") {
            if Self.isMock {
                mockMutate { list in
                    list = list.map {
                        $0.fileID == target.fileID
                            ? renamed($0, to: newName) : $0
                    }
                }
            } else {
                try await client.renameFile(fileID: target.fileID,
                                            newName: newName)
            }
            return "已重命名为 \(newName)"
        }
    }

    private func performDelete() {
        let targets = deleteTargets
        deleteTargets = []
        guard !targets.isEmpty else { return }
        runOp("删除") {
            if Self.isMock {
                mockMutate { list in
                    list.removeAll {
                        targets.map(\.fileID).contains($0.fileID)
                    }
                }
            } else {
                try await client.deleteFiles(
                    fileIDs: targets.map(\.fileID))
                // Async server task possible; give it a beat,
                // then reload() in runOp confirms the result.
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            return "已删除 \(targets.count) 项"
        }
    }

    private func performMove(to target: (id: String, name: String)) {
        let targets = moveTargets
        moveTargets = []
        guard !targets.isEmpty else { return }
        if targets.contains(where: { $0.fileID == target.id }) {
            toast = .warn("不能移动到它自己里面")
            return
        }
        runOp("移动") {
            if Self.isMock {
                let moving = (mockFiles[currentParentID] ?? []).filter {
                    targets.map(\.fileID).contains($0.fileID)
                }
                mockMutate { list in
                    list.removeAll {
                        targets.map(\.fileID).contains($0.fileID)
                    }
                }
                mockFiles[target.id, default: []] += moving
            } else {
                try await client.moveFiles(
                    fileIDs: targets.map(\.fileID),
                    toParentID: target.id)
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
            return "已移动 \(targets.count) 项到「\(target.name)」"
        }
    }

    private func performNewFolder() {
        let name = newFolderText.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            toast = .warn("文件夹名称不能为空")
            return
        }
        runOp("新建文件夹") {
            if Self.isMock {
                mockMutate { list in
                    list.append(GuangYaClient.CloudFile(
                        fileID: "mock-\(UUID().uuidString)",
                        name: name, size: 0, isDir: true))
                }
            } else {
                try await client.createDirectory(
                    name: name, parentID: currentParentID)
            }
            return "已创建文件夹「\(name)」"
        }
    }

    private func download(_ targets: [GuangYaClient.CloudFile]) {
        let downloadable = targets.filter { !$0.isDir }
        guard !downloadable.isEmpty else {
            toast = .warn("文件夹不能直接下载，请进入后选文件")
            return
        }
        guard !busy else { return }
        busy = true
        downloadProgress = 0
        Task {
            var done = 0
            var failures: [String] = []
            for file in downloadable {
                do {
                    if Self.isMock {
                        for step in 1...4 {
                            try? await Task.sleep(
                                nanoseconds: 150_000_000)
                            downloadProgress = Double(step) / 4
                        }
                    } else {
                        _ = try await DownloadQueue.shared.perform(
                            title: file.name,
                            totalBytes: file.size
                        ) { report, control in
                            try await client.downloadToLocal(
                                file: file,
                                downloadsDirectory:
                                    store.downloadsDirectory,
                                control: control
                            ) { info in
                                report(info)
                                Task { @MainActor in
                                    downloadProgress = info.fraction
                                }
                            }
                        }
                    }
                    done += 1
                } catch is CancellationError {
                    // Deleted from the queue: skip silently.
                } catch {
                    failures.append("\(file.name)：\(error.localizedDescription)")
                }
            }
            downloadProgress = nil
            busy = false
            if failures.isEmpty {
                PBHaptics.success()
                toast = .ok("已下载 \(done) 个文件到本地")
                selected.removeAll()
                if selecting { selecting = false }
            } else {
                PBHaptics.warning()
                toast = .warn("下载失败 \(failures.count) 个：\(failures.first ?? "")")
            }
        }
    }

    /// v1.8 instant-open: present the player immediately; the
    /// signed URL resolves inside it (loading stage, back to
    /// cancel, 15s deadline, error overlay with retry).
    private func play(_ file: GuangYaClient.CloudFile) {
        let client = client
        playItem = CloudPlayItem(title: file.name) {
            if Self.isMock {
                try await Task.sleep(nanoseconds: 1_200_000_000)
                guard let sample = Bundle.main.url(
                    forResource: "uitest-sample",
                    withExtension: "mp4") else {
                    throw GuangYaClient.GuangYaError
                        .emptyResponse("自测样本")
                }
                return (sample, [:])
            }
            let url = try await withThrowingTaskGroup(
                of: URL.self
            ) { group in
                group.addTask {
                    try await client.downloadURL(fileID: file.fileID)
                }
                group.addTask {
                    try await Task.sleep(
                        nanoseconds: 15_000_000_000)
                    throw GuangYaClient.GuangYaError.server(
                        "获取播放地址超时（15 秒）")
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            return (url, [:])
        }
    }

    // MARK: - Mock helpers

    private func mockMutate(
        _ change: (inout [GuangYaClient.CloudFile]) -> Void
    ) {
        var list = mockFiles[currentParentID] ?? []
        change(&list)
        mockFiles[currentParentID] = list
    }

    private func renamed(_ file: GuangYaClient.CloudFile,
                         to name: String) -> GuangYaClient.CloudFile {
        GuangYaClient.CloudFile(
            fileID: file.fileID, name: name, size: file.size,
            isDir: file.isDir, modifiedAt: file.modifiedAt,
            coverURL: file.coverURL,
            durationSeconds: file.durationSeconds)
    }

    private static var mockSeed: [String: [GuangYaClient.CloudFile]] {
        func f(_ id: String, _ name: String, _ size: Int64,
               dir: Bool = false, duration: Int? = nil)
            -> GuangYaClient.CloudFile {
            GuangYaClient.CloudFile(
                fileID: id, name: name, size: size, isDir: dir,
                modifiedAt: Date(timeIntervalSince1970: 1_767_000_000),
                durationSeconds: duration)
        }
        return [
            "": [
                f("mock-dir-movies", "电影", 0, dir: true),
                f("mock-dir-music", "音乐", 0, dir: true),
                f("mock-bbb", "Big Buck Bunny.mp4",
                  289_000_000, duration: 596),
                f("mock-mkv", "纪录片.mkv", 1_500_000_000,
                  duration: 3600),
                f("mock-poster", "poster.jpg", 310_000),
                f("mock-song", "主题曲.mp3", 8_000_000),
                f("mock-srt", "字幕.srt", 140),
                f("mock-zip", "资料包.zip", 52_000_000),
                f("mock-pdf", "说明书.pdf", 2_000_000),
            ],
            "mock-dir-movies": [
                f("mock-inner", "内层影片.mp4", 700_000_000,
                  duration: 5400),
            ],
            "mock-dir-music": [],
        ]
    }
}

/// Folder picker for move: browse folders from root, pick the
/// current level as destination.
private struct MovePickerView: View {
    // Theme-dependent row fill: observe the store so a
    // switch restyles in place (see Theme.swift).
    @ObservedObject private var themeStore = PBThemeStore.shared
    let loadFolders: (String) async throws -> [GuangYaClient.CloudFile]
    let onPick: ((id: String, name: String)) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var stack: [(id: String, name: String)] =
        [("", "光鸭云盘")]
    @State private var folders: [GuangYaClient.CloudFile] = []
    @State private var loading = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                if loading {
                    HStack { ProgressView(); Text("加载文件夹…") }
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                ForEach(folders) { folder in
                    Button {
                        stack.append((folder.fileID, folder.name))
                        Task { await load() }
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.yellow)
                            Text(folder.name)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("gy-move-folder-\(folder.fileID)")
                }
                if !loading && folders.isEmpty && errorText == nil {
                    Text("这一层没有子文件夹")
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .listRowBackground(themeStore.rowFill)
            .pbGlassBackground()
            .navigationTitle("移动到「\(stack.last?.name ?? "")」")
        .pbGlassBar(.navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if stack.count > 1 {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("上级") {
                            stack.removeLast()
                            Task { await load() }
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("移到这里") {
                        if let top = stack.last { onPick(top) }
                    }
                    .accessibilityIdentifier("gy-move-here")
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            folders = try await loadFolders(stack.last?.id ?? "")
            errorText = nil
        } catch {
            folders = []
            errorText = "加载失败：\(error.localizedDescription)"
        }
    }
}


/// Cover thumbnail with memory cache + downsampling: covers
/// are decoded at cell size off the main thread instead of
/// AsyncImage decoding full-size posters during scroll,
/// which stuttered the drive grid (v1.8.7 流畅度 report).
struct CoverImage<Placeholder: View>: View {
    let url: URL
    @ViewBuilder var placeholder: () -> Placeholder
    @State private var image: UIImage?

    private static var cache: NSCache<NSURL, UIImage> {
        CoverImageCache.shared
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            if let cached = Self.cache.object(forKey: url as NSURL) {
                image = cached
                return
            }
            // Shared gate: merge identical in-flight
            // covers, cap concurrency across grids, and
            // don't retry a just-failed cover on every
            // scroll pass (CoverLoadGate).
            let loaded = await CoverLoadGate.shared.load(
                key: "gy|" + url.absoluteString
            ) {
                await Self.load(url)
            }
            if let loaded {
                Self.cache.setObject(
                    loaded, forKey: url as NSURL,
                    cost: CoverLoadGate.cost(of: loaded))
                image = loaded
            }
        }
    }

    private static func load(_ url: URL) async -> UIImage? {
        var request = URLRequest(url: url)
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, _) = try? await URLSession.shared
            .data(for: request) else { return nil }
        return await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(
                data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(
                source, 0, options as CFDictionary)
            else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }
}

enum CoverImageCache {
    static let shared: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 300
        // 360px thumbnails: bound decoded memory too.
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
}

/// Cell frames in the grid's coordinate space, collected for
/// drag-select hit-testing in GuangYaDriveView.
struct GYCellFramePreference: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect],
                       nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
