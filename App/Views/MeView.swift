import SwiftUI

/// 我的 tab: cloud accounts （光鸭/115), storage, engine status,
/// cleanup, about (v1.1 cloud-first scope).
struct MeView: View {
    @EnvironmentObject private var store: TaskStore
    @ObservedObject private var guangya = GuangYaClient.shared
    @ObservedObject private var pan115 = Pan115Client.shared
    @State private var downloadsBytes: Int64 = 0
    @State private var confirmingClearFiles = false
    @State private var confirmingClearCompleted = false
    @State private var vpnMode: VPNCompatMode = VPNCompatMode.stored
    @State private var networkEnv: NetworkEnvironment = NetworkEnvironment.current()
    @State private var uploadLimit: UploadLimitMode = UploadLimitMode.stored
    @ObservedObject private var networkMonitor = NetworkMonitor.shared

    var body: some View {
        NavigationStack {
            List {
                Section("云下载账号") {
                    NavigationLink {
                        GuangYaLoginView()
                    } label: {
                        HStack {
                            Label("光鸭云盘", systemImage: CloudProvider.guangya.systemImage)
                            Spacer()
                            Text(guangya.isLoggedIn
                                 ? (guangya.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(guangya.isLoggedIn ? .green : .secondary)
                        }
                    }
                    NavigationLink {
                        Pan115LoginView()
                    } label: {
                        HStack {
                            Label("115 网盘", systemImage: CloudProvider.pan115.systemImage)
                            Spacer()
                            Text(pan115.isLoggedIn
                                 ? (pan115.accountLabel ?? "已登录") : "未登录")
                                .foregroundStyle(pan115.isLoggedIn ? .green : .secondary)
                        }
                    }
                    Text("云下载把磁力/ed2k/http 链接提交到你的光鸭/115 账号离线下载：服务器已缓存的资源秒完成，没缓存的由云端慢慢下。会消耗云盘离线配额；使用第三方客户端有账号风控风险，请自行评估。凭据只存在本机钥匙串。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("存储") {
                    LabeledContent("下载占用", value: ByteCountFormatter.string(
                        fromByteCount: downloadsBytes, countStyle: .file))
                    LabeledContent("任务数", value: "\(store.tasks.count)")
                    NavigationLink("本地文件") { LocalFilesView() }
                }

                Section("本地下载") {
                    Picker("网络模式", selection: $vpnMode) {
                        ForEach(VPNCompatMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: vpnMode) { newValue in
                        VPNCompatMode.stored = newValue
                        if let adapter = EngineRegistry.shared.bitTorrent
                            as? LibtorrentEngineAdapter {
                            networkEnv = adapter.refreshNetworkProfile()
                        } else {
                            networkEnv = NetworkEnvironment.current()
                        }
                    }
                    LabeledContent(
                        "当前网络",
                        value: "\(networkMonitor.pathLabel)"
                            + (networkEnv.vpnInterfaces.isEmpty
                               ? " · 未检测到 VPN"
                               : " · VPN 接口 \(networkEnv.interfaceNames.joined(separator: ", "))"))
                    LabeledContent(
                        "引擎模式",
                        value: networkEnv.vpnCompatActive ? "VPN 兼容档" : "直连档")
                    Picker("上传限速", selection: $uploadLimit) {
                        ForEach(UploadLimitMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .onChange(of: uploadLimit) { newValue in
                        UploadLimitMode.stored = newValue
                        if let adapter = EngineRegistry.shared.bitTorrent
                            as? LibtorrentEngineAdapter {
                            networkEnv = adapter.refreshNetworkProfile()
                        }
                    }
                    Button("立即重新找源", systemImage: "antenna.radiowaves.left.and.right") {
                        store.reannounceAllLocal()
                        networkEnv = NetworkEnvironment.current()
                    }
                    Text("上传限速默认自动：直连 1 MB/s、VPN 256 KB/s，避免上行占满拖慢下载。改完点「立即重新找源」让正在下载的任务马上按新参数找源；网络或 VPN 状态变化时也会自动重新评估。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(networkEnv.pathDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("开着 VPN 时 UDP 找源（UDP Tracker、DHT、uTP）常被隧道挡住，磁链会卡在 0 peer。兼容模式改走 HTTPS/HTTP Tracker + TCP 连接 + 网页种子，不用关 VPN。自动模式按接口检测开关；检测不准时可手动开启或关闭。切换后对正在下载的任务点一次「重新找源」生效最快。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("引擎状态") {
                    engineRow(EngineRegistry.shared.bitTorrent)
                    engineRow(EngineRegistry.shared.ed2k)
                    Text("BitTorrent 由 libtorrent 驱动，ed2k 为自研协议层（暂无 Kad/LowID）；两者均支持边下边播。播放器三内核：系统 / VLC / mpv，MKV/HEVC 等自动走 mpv。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("清理") {
                    Button("清除已完成任务记录") {
                        confirmingClearCompleted = true
                    }
                    Button("清空已下载文件", role: .destructive) {
                        confirmingClearFiles = true
                    }
                    Text("清空文件会删除 Downloads 里的下载内容，保留任务记录和 .torrent 副本，可重新下载。建议先暂停正在下载的任务。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("关于") {
                    LabeledContent("应用", value: "PlayBox+ 解析版")
                    LabeledContent("版本", value: "1.4.0 (VLC/mpv 双内核播放器)")
                    LabeledContent("最低系统", value: "iOS 16.0")
                    Text("v1.3 范围：磁力 / ed2k / torrent / http 解析，光鸭与 115 云下载优先（云端播放/下载到本地），本地 P2P 下载与边下边播兜底（含 0 peer 连接诊断、重新找源与 VPN 兼容模式），任务与本地文件管理。原 PlayBox 的视频源未在本版复刻，后续版本再逐步补。本应用只处理你自己提供的链接和文件，不内置任何资源站或片源。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PBTheme.background)
            .navigationTitle("我的")
            .onAppear {
                downloadsBytes = store.downloadsSize()
                vpnMode = VPNCompatMode.stored
                uploadLimit = UploadLimitMode.stored
                networkEnv = NetworkEnvironment.current()
            }
            .confirmationDialog("清除已完成任务记录？",
                                isPresented: $confirmingClearCompleted,
                                titleVisibility: .visible) {
                Button("清除", role: .destructive) { store.clearCompletedTasks() }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog("清空已下载文件？",
                                isPresented: $confirmingClearFiles,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    store.clearDownloadedFiles()
                    downloadsBytes = store.downloadsSize()
                }
                Button("取消", role: .cancel) {}
            }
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
