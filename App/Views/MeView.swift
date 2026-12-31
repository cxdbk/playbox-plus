import SwiftUI

/// 我的 tab: cloud accounts （光鸭/115), storage, engine status,
/// cleanup, about (v1.1 cloud-first scope).
struct MeView: View {
    private static var didResetExpandedForUITest = false
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var guangya = GuangYaClient.shared
    @ObservedObject private var pan115 = Pan115Client.shared
    /// nil while the background size walk runs.
    @State private var downloadsBytes: Int64?
    @State private var downloadsSizeGeneration = 0
    @State private var confirmingClearFiles = false
    @State private var confirmingClearCompleted = false
    @State private var vpnMode: VPNCompatMode = VPNCompatMode.stored
    @State private var networkEnv: NetworkEnvironment = NetworkEnvironment.current()
    @State private var uploadLimit: UploadLimitMode = UploadLimitMode.stored
    @State private var seekStep: Double = SeekStepSettings.seconds
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @ObservedObject private var themeStore = PBThemeStore.shared
    @State private var toast: PBToast?
    @State private var reannouncing = false
    /// Inline confirmation under the network segments, shown
    /// alongside the toast: a transient banner alone is easy
    /// to miss (and was invisible in CI run #40 when a previous
    /// toast's timer cleared it); persistent inline text is
    /// the reliable signal the tap took effect.
    @State private var networkStatusText: String?
    @Namespace private var networkLens
    @ObservedObject private var mounts =
        MountedFolderStore.shared
    @State private var navPath: [MeRoute] = []
    @SceneStorage("pb-nav-me-v1")
    private var storedNavPath = ""
    /// Expanded >3-row groups (comma-joined ids, see
    /// MeSectionFolding). AppStorage/UserDefaults, not
    /// @State: the expanded state must survive 切后台
    /// (scene recycle) and process death, same as the
    /// navigation restoration beside it.
    @AppStorage("pb-me-expanded-sections-v1")
    private var expandedSectionsRaw = ""

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                meSection(id: "favorites", title: "我的收藏",
                          rowCount: 1) {
                    NavigationLink(value: MeRoute.favorites) {
                        HStack {
                            Label("我的收藏", systemImage: "star.fill")
                            Spacer()
                            Text("\(favorites.items.count) 条")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("me-favorites")
                }

                meSection(id: "playback", title: "播放",
                          rowCount: 1) {
                    Picker("快进/快退秒数",
                           selection: $seekStep) {
                        ForEach(SeekStepSettings.options,
                                id: \.self) { v in
                            Text("\(Int(v)) 秒").tag(v)
                        }
                    }
                    .accessibilityIdentifier("me-seek-step")
                    .onChange(of: seekStep) { v in
                        SeekStepSettings.seconds = v
                        PBHaptics.tap()
                        toast = .ok("快进/快退：\(Int(v)) 秒，已生效")
                    }
                }

                povSection

                meSection(id: "cloud-accounts", title: "云下载账号",
                          rowCount: 2) {
                    NavigationLink(value: MeRoute.guangyaLogin) {
                        HStack {
                            Label("光鸭云盘", systemImage: CloudProvider.guangya.systemImage)
                            Spacer()
                            Text(guangya.isLoggedIn
                                 ? (guangya.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(guangya.isLoggedIn ? .green : .secondary)
                        }
                    }
                    NavigationLink(value: MeRoute.pan115Login) {
                        HStack {
                            Label("115 网盘", systemImage: CloudProvider.pan115.systemImage)
                            Spacer()
                            Text(pan115.isLoggedIn
                                 ? (pan115.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(pan115.isLoggedIn ? .green : .secondary)
                        }
                    }
                    Text("凭据只存在本机钥匙串；云下载消耗离线配额。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                meSection(id: "local-download", title: "本地下载",
                          rowCount: 7) {
                    // Custom segmented control, not Picker: tapping
                    // the already-selected segment of a Picker
                    // fires no onChange, so the tap produced zero
                    // feedback (CI run #33: stored mode was already
                    // VPN 兼容 from an earlier run, tap -> no toast,
                    // 12s timeout; same dead tap on a real device).
                    // Every tap here re-applies the profile and
                    // toasts, selected or not.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("网络模式")
                        HStack(spacing: 4) {
                            ForEach(VPNCompatMode.allCases) { mode in
                                Button {
                                    applyNetworkMode(mode)
                                } label: {
                                    Text(mode.label)
                                        .font(.subheadline
                                            .weight(vpnMode == mode
                                                    ? .bold : .regular))
                                        .foregroundStyle(
                                            vpnMode == mode
                                                ? PBTheme.accent
                                                : Color.secondary)
                                        .scaleEffect(vpnMode == mode
                                                     ? 1.04 : 1.0)
                                        .frame(maxWidth: .infinity,
                                               minHeight: 44)
                                        .background {
                                            // v1.8.23: sliding
                                            // liquid lens instead
                                            // of a solid block.
                                            if vpnMode == mode {
                                                PBLiquidLens(
                                                    shape: RoundedRectangle(
                                                        cornerRadius: 10,
                                                        style: .continuous))
                                                    .matchedGeometryEffect(
                                                        id: "network-lens",
                                                        in: networkLens)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.pbPlain)
                                .accessibilityIdentifier(
                                    "me-network-\(mode.rawValue)")
                                .accessibilityAddTraits(
                                    vpnMode == mode
                                        ? .isSelected : [])
                            }
                        }
                        .padding(4)
                        .pbGlassRow(cornerRadius: 12)
                        // No identifier on the container: an
                        // identified container merges its children
                        // into one accessibility element, so the
                        // segment buttons (me-network-*) vanished
                        // from the tree and neither XCUI nor
                        // VoiceOver could reach them (CI run #39).
                        // .contain keeps each segment separate.
                        .accessibilityElement(children: .contain)
                        if let networkStatusText {
                            Label(networkStatusText,
                                  systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .accessibilityIdentifier(
                                    "me-network-status")
                        }
                    }
                    LabeledContent(
                        "当前网络",
                        value: "\(networkMonitor.pathLabel)"
                            + (networkEnv.vpnInterfaces.isEmpty
                               ? " · 未检测到 VPN" : " · 有 VPN"))
                    LabeledContent(
                        "引擎模式",
                        value: networkEnv.vpnCompatActive ? "VPN 兼容档" : "直连档")
                    Picker("上传限速", selection: $uploadLimit) {
                        ForEach(UploadLimitMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .accessibilityIdentifier("me-upload-limit")
                    .onChange(of: uploadLimit) { newValue in
                        PBHaptics.tap()
                        toast = .ok("上传限速：\(newValue.label)，已立即生效")
                        UploadLimitMode.stored = newValue
                        if let adapter = EngineRegistry.shared.bitTorrent
                            as? LibtorrentEngineAdapter {
                            networkEnv = adapter.refreshNetworkProfile()
                        }
                    }
                    Button {
                        guard !reannouncing else { return }
                        reannouncing = true
                        let count = store.reannounceAllLocal()
                        networkEnv = NetworkEnvironment.current()
                        toast = count > 0
                            ? .ok("已对 \(count) 个下载中任务重新找源")
                            : .warn("没有下载中的本地任务，无需重新找源")
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            reannouncing = false
                        }
                    } label: {
                        PBActionLabel(
                            title: "立即重新找源",
                            systemImage: "antenna.radiowaves.left.and.right",
                            busyTitle: "正在重新找源…",
                            isBusy: reannouncing)
                    }
                    .disabled(reannouncing)
                    .accessibilityIdentifier("me-reannounce")
                    Text("上传限速默认自动，避免上行占满拖慢下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("开 VPN 卡 0 peer 时用兼容模式走 HTTPS Tracker + TCP，不用关 VPN。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    engineRow(EngineRegistry.shared.bitTorrent)
                    engineRow(EngineRegistry.shared.ed2k)
                }

                meSection(id: "storage", title: "存储与清理",
                          rowCount: 5) {
                    LabeledContent("下载占用", value: downloadsBytes
                        .map(PBFormat.bytes) ?? "计算中…")
                    LabeledContent("任务数", value: "\(store.tasks.count)")
                    NavigationLink(value: MeRoute.localFiles) {
                        Text("本地文件")
                    }
                    Button("清除已完成任务记录") {
                        confirmingClearCompleted = true
                    }
                    Button("清空已下载文件", role: .destructive) {
                        confirmingClearFiles = true
                    }
                    Text("清空文件保留任务记录，可重新下载。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Exactly three rows （清透玻璃/原版深色/跟随系统）.
                // The theme-effective probe used to be a 4th
                // Color.clear row — List gave it a full-height
                // black grouped bar （多出一栏）. It now lives
                // on the section header, not a row.
                meSection(id: "theme", title: "主题",
                          rowCount: PBThemeStyle.allCases.count,
                          probeID: "theme-effective",
                          probeValue: "\(themeStore.style.rawValue)-"
                            + (themeStore.isLight
                               ? "light" : "dark")) {
                    ForEach(PBThemeStyle.allCases) { style in
                        Button {
                            // No toast: the whole UI restyling
                            // + checkmark moving is the
                            // feedback. (The shell no longer
                            // rebuilds on switch — that .id
                            // destroyed navigation stacks.)
                            // Animated so the restyle is
                            // visibly immediate on tap.
                            PBHaptics.tap()
                            withAnimation(
                                .easeInOut(duration: 0.25)) {
                                themeStore.style = style
                            }
                        } label: {
                            HStack {
                                Label(style.label,
                                      systemImage: style.systemImage)
                                    .foregroundStyle(
                                        themeStore.style == style
                                            ? PBTheme.accent
                                            : Color.primary)
                                Spacer()
                                if themeStore.style == style {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.bold())
                                        .foregroundStyle(PBTheme.accent)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background {
                                if themeStore.style == style {
                                    PBLiquidLens(
                                        shape: Capsule(
                                            style: .continuous))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.pbPlain)
                        .accessibilityIdentifier(
                            "theme-\(style.rawValue)")
                        .accessibilityAddTraits(
                            themeStore.style == style
                                ? .isSelected : [])
                    }
                }

                meSection(id: "about", title: "关于",
                          rowCount: 5) {
                    NavigationLink(value: MeRoute.feedback) {
                        Label("反馈(文字+图片)",
                              systemImage: "paperplane")
                    }
                    .accessibilityIdentifier("me-feedback")
                    NavigationLink(value: MeRoute.logExport) {
                        Label("导出日志（查修 bug）",
                              systemImage: "doc.text.magnifyingglass")
                    }
                    .accessibilityIdentifier("me-export-log")
                    LabeledContent("应用", value: "PlayBox+ 解析版")
                    LabeledContent("版本", value: Self.versionText)
                    LabeledContent("最低系统", value: "iOS 16.0")
                }
            }
            // Row background directly on the List (and again
            // per-section in meSection): it used to sit
            // outside pbToast/safeAreaInset wrappers with the
            // near-invisible PBTheme.rowFill, so rows kept
            // the default black grouped background on device
            // and a theme switch only showed after 切 App.
            // PBGlassRowBackground observes themeStore
            // itself, so rows restyle on tap in place.
            .listRowBackground(PBGlassRowBackground())
            .listRowSeparatorTint(themeStore.isLight
                ? Color.black.opacity(0.12)
                : Color.white.opacity(0.12))
            .scrollContentBackground(.hidden)
            .pbToast($toast)
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: PBLayout.tabClearance)
            }
            .pbContentWidth(sizeClass == .regular
                            ? PBLayout.column : .infinity)
            .pbGlassBackground()
            .navigationTitle("我的")
        .pbGlassBar(.navigationBar)
            .navigationDestination(for: MeRoute.self) { route in
                destination(route)
            }
            .onReceive(NotificationCenter.default
                .publisher(for: .pbPopToRoot)) { note in
                if note.object as? Int == 3 {
                    navPath = []
                    if !PBNavRestore.isUITest {
                        storedNavPath = ""
                    }
                }
            }
            .pbRestoreNavPath(
                $navPath, stored: $storedNavPath,
                storageKey: PBNavRestore.meKey) {
                PBNavRestore.sanitizedMePath(
                    $0,
                    mountedIDs: Set(mounts.folders.map(\.id)))
            }
            .onAppear {
                // UI tests share one container: expanded
                // groups from an earlier test lengthened
                // the list until theme rows were
                // unreachable (CI #127). Reset once per
                // launch; folding itself is asserted by
                // testMeSectionFolding.
                if PBNavRestore.isUITest,
                   !Self.didResetExpandedForUITest {
                    Self.didResetExpandedForUITest = true
                    expandedSectionsRaw = ""
                }
                refreshDownloadsBytes()
                vpnMode = VPNCompatMode.stored
                uploadLimit = UploadLimitMode.stored
                networkEnv = NetworkEnvironment.current()
            }
            .confirmationDialog("清除已完成任务记录？",
                                isPresented: $confirmingClearCompleted,
                                titleVisibility: .visible) {
                Button("清除", role: .destructive) {
                    let removed = store.clearCompletedTasks()
                    toast = removed > 0
                        ? .ok("已清除 \(removed) 条已完成任务记录")
                        : .warn("没有已完成任务记录")
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空已下载文件？",
                                isPresented: $confirmingClearFiles,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    let freed = store.clearDownloadedFiles()
                    refreshDownloadsBytes()
                    toast = freed > 0
                        ? .ok("已清空下载文件，释放 \(PBFormat.bytes(freed))")
                        : .warn("没有已下载文件可清空")
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    /// 下载占用 off the main actor: the recursive
    /// walk over Downloads must not hitch tab entry.
    /// Generation guard drops stale results when the
    /// page re-appears / files are cleared mid-walk.
    private func refreshDownloadsBytes() {
        downloadsSizeGeneration += 1
        let generation = downloadsSizeGeneration
        let directory = store.downloadsDirectory
        Task.detached(priority: .utility) {
            let bytes = TaskStore.directorySize(
                at: directory)
            await MainActor.run {
                if generation == downloadsSizeGeneration {
                    downloadsBytes = bytes
                }
            }
        }
    }

    /// 主观视角片单 entry (bundled offline page).
    /// Split out of body: MeView's List expression is
    /// already near the type-checker limit (CI #142
    /// class of timeout), new sections stay separate.
    @ViewBuilder
    private var povSection: some View {
        meSection(id: "pov-list", title: "主观视角片单",
                  rowCount: 1) {
            NavigationLink(value: MeRoute.povList) {
                HStack {
                    Label("主观视角片单",
                          systemImage: "list.bullet.rectangle")
                    Spacer()
                    Text("离线")
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("me-pov-list")
        }
    }

    /// One 我的 group. Groups with more than 3 rows fold
    /// into a single first-level entry row (title + 条数 +
    /// chevron); tapping expands/collapses in place and
    /// the state persists (expandedSectionsRaw). Groups
    /// of 3 or fewer render flat exactly as before.
    /// rowCount counts real rows, not caption footnotes.
    @ViewBuilder
    private func meSection<Content: View>(
        id: String, title: String, rowCount: Int,
        probeID: String? = nil, probeValue: String? = nil,
        @ViewBuilder content: () -> Content) -> some View {
        if MeSectionFolding.shouldFold(rowCount: rowCount) {
            let expanded = MeSectionFolding
                .decode(expandedSectionsRaw).contains(id)
            Section {
                Button {
                    PBHaptics.tap()
                    withAnimation(.easeInOut(duration: 0.25)) {
                        expandedSectionsRaw =
                            MeSectionFolding.toggled(
                                id, in: expandedSectionsRaw)
                    }
                } label: {
                    HStack {
                        Text(title)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Text("\(rowCount) 条")
                            .foregroundStyle(.secondary)
                        Image(systemName: expanded
                              ? "chevron.down"
                              : "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.pbPlain)
                .accessibilityIdentifier("me-section-\(id)")
                .accessibilityValue(expanded ? "已展开" : "已收起")
                .accessibilityAddTraits(
                    expanded ? .isSelected : [])
                .listRowBackground(
                    PBGlassRowBackground())
                if expanded {
                    content()
                        .listRowBackground(
                            PBGlassRowBackground())
                }
            }
        } else {
            Section {
                content()
                    .listRowBackground(
                        PBGlassRowBackground())
            } header: {
                // Probe (theme-effective) rides the header
                // text instead of a 4th invisible row.
                if let probeID {
                    Text(title)
                        .accessibilityIdentifier(probeID)
                        .accessibilityValue(probeValue ?? "")
                } else {
                    Text(title)
                }
            }
        }
    }

    @ViewBuilder
    private func destination(_ route: MeRoute) -> some View {
        switch route {
        case .favorites:
            FavoritesView(sourceRoute: { MeRoute.source($0) })
        case .guangyaLogin:
            GuangYaLoginView()
        case .pan115Login:
            Pan115LoginView()
        case .localFiles:
            LocalFilesView(
                mountedRoute: { MeRoute.mountedFolder($0.id) })
        case .feedback:
            FeedbackView()
        case .logExport:
            LogExportView()
        case .povList:
            POVListView()
        case .source(let video):
            SourceDetailView(video: video)
        case .mountedFolder(let id):
            if let folder = mounts.folders.first(
                where: { $0.id == id }) {
                MountedFolderDetailView(folder: folder)
            } else {
                Text("挂载已移除").foregroundStyle(.secondary)
            }
        }
    }

    private func applyNetworkMode(_ mode: VPNCompatMode) {
        PBHaptics.tap()
        withAnimation(.spring(response: 0.42,
                              dampingFraction: 0.68)) {
            vpnMode = mode
        }
        VPNCompatMode.stored = mode
        networkStatusText = "网络模式：\(mode.label)，已立即生效"
        toast = .ok("网络模式：\(mode.label)，已立即生效")
        if let adapter = EngineRegistry.shared.bitTorrent
            as? LibtorrentEngineAdapter {
            networkEnv = adapter.refreshNetworkProfile()
        } else {
            networkEnv = NetworkEnvironment.current()
        }
    }

    @ViewBuilder
    private func engineRow(_ engine: DownloadEngine) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: engine.isAvailable
                      ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(engine.isAvailable ? .green : .orange)
                Text(engine.displayName)
                Spacer()
                Text(engine.isAvailable ? "已链接" : "尚未链接")
                    .foregroundStyle(.secondary)
            }
            if let reason = engine.unavailableReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}


extension MeView {
    fileprivate static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String
            ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "\(version) (\(build))"
    }
}

/// Pure folding rules for the 我的 groups (unit-tested):
/// >3 rows fold into one entry, <=3 stay flat; the
/// expanded set persists as a comma-joined id list.
enum MeSectionFolding {
    static let threshold = 3

    static func shouldFold(rowCount: Int) -> Bool {
        rowCount > threshold
    }

    static func decode(_ raw: String) -> Set<String> {
        Set(raw.split(separator: ",")
            .map(String.init)
            .filter { !$0.isEmpty })
    }

    static func encode(_ ids: Set<String>) -> String {
        ids.sorted().joined(separator: ",")
    }

    static func toggled(_ id: String,
                        in raw: String) -> String {
        var ids = decode(raw)
        if ids.contains(id) {
            ids.remove(id)
        } else {
            ids.insert(id)
        }
        return encode(ids)
    }
}
