import SwiftUI

/// 我的 tab: cloud accounts （光鸭/115), storage, engine status,
/// cleanup, about (v1.1 cloud-first scope).
struct MeView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var guangya = GuangYaClient.shared
    @ObservedObject private var pan115 = Pan115Client.shared
    @State private var downloadsBytes: Int64 = 0
    @State private var confirmingClearFiles = false
    @State private var confirmingClearCompleted = false
    @State private var vpnMode: VPNCompatMode = VPNCompatMode.stored
    @State private var networkEnv: NetworkEnvironment = NetworkEnvironment.current()
    @State private var uploadLimit: UploadLimitMode = UploadLimitMode.stored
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

    var body: some View {
        NavigationStack(path: $navPath) {
            List {
                Section("我的收藏") {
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

                Section("云下载账号") {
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

                Section("本地下载") {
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

                Section("存储与清理") {
                    LabeledContent("下载占用", value: ByteCountFormatter.string(
                        fromByteCount: downloadsBytes, countStyle: .file))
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

                Section("主题") {
                    ForEach(PBThemeStyle.allCases) { style in
                        Button {
                            // No toast: the whole UI restyling
                            // + checkmark moving is the
                            // feedback. (The shell no longer
                            // rebuilds on switch — that .id
                            // destroyed navigation stacks.)
                            PBHaptics.tap()
                            themeStore.style = style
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
                    Text("清透玻璃和原版深色固定深色；跟随系统按系统外观自动切换浅色/深色玻璃。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("当前生效：\(themeStore.style.label)"
                         + (themeStore.style == .system
                            ? (PBTheme.isLight ? "（浅色）" : "（深色）")
                            : "（深色）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("theme-effective")
                        .accessibilityValue(
                            "\(themeStore.style.rawValue)-"
                            + (PBTheme.isLight ? "light" : "dark"))
                }

                Section("关于") {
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
            .pbToast($toast)
            .scrollContentBackground(.hidden)
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: PBLayout.tabClearance)
            }
            .listRowBackground(PBTheme.rowFill)
            .listRowSeparatorTint(Color.white.opacity(0.12))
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
            .pbRestoreNavPath($navPath, stored: $storedNavPath) {
                PBNavRestore.sanitizedMePath(
                    $0,
                    mountedIDs: Set(mounts.folders.map(\.id)))
            }
            .onAppear {
                downloadsBytes = store.downloadsSize()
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
                    downloadsBytes = store.downloadsSize()
                    toast = freed > 0
                        ? .ok("已清空下载文件，释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
                        : .warn("没有已下载文件可清空")
                }
                Button("取消", role: .cancel) {}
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
